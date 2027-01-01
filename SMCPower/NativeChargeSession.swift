import Foundation
import ObjectiveC
import os.log

// MARK: - Errors

public enum NativeChargeError: LocalizedError {
    case unavailable
    case unsupportedLimit
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Native charge control is unavailable on this Mac."
        case .unsupportedLimit:
            return "This charge limit is not supported by macOS (supported: 80, 85, 90, 95, 100)."
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Backend Protocol

public protocol NativeChargeBackend: AnyObject {
    var limits: [Int] { get }
    func readLimit() throws -> Int
    func writeLimit(_ value: Int) throws
}

// MARK: - Session

/// Retains the original limit across restarts while Stasis owns the current value.
public final class NativeChargeSession {
    private let backend: NativeChargeBackend
    private let defaults: UserDefaults
    private let recoveryKey = "nativeChargeOriginalLimit"

    public init(backend: NativeChargeBackend, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.defaults = defaults
    }

    public var supportedLimits: [Int] { backend.limits }

    /// Nearest supported PowerUI limit step at or below `value`. Nil if value < minimum (80).
    public func nearestLimit(atOrBelow value: Int) -> Int? {
        backend.limits.filter { $0 <= value }.max()
    }

    /// Nearest supported PowerUI limit step at or above `value`. Nil if value > maximum (100).
    public func nearestLimit(atOrAbove value: Int) -> Int? {
        backend.limits.filter { $0 >= value }.min()
    }

    // Earlier versions stored only the original value. Without the applied
    // value there is no way to distinguish a Stasis change from a manual edit.
    private let ownershipKey = "nativeChargeOwnership"

    private func clearOwnership() {
        defaults.removeObject(forKey: ownershipKey)
        defaults.removeObject(forKey: recoveryKey)
        defaults.synchronize()
    }

    private func originalLimit(ifOwned current: Int) -> Int? {
        guard let record = defaults.dictionary(forKey: ownershipKey) as? [String: Int],
              record["applied"] == current, let original = record["original"],
              backend.limits.contains(original) else {
            if defaults.object(forKey: ownershipKey) != nil || defaults.object(forKey: recoveryKey) != nil {
                clearOwnership()
            }
            return nil
        }
        return original
    }

    private func record(original: Int, applied: Int) {
        defaults.set(["original": original, "applied": applied], forKey: ownershipKey)
        defaults.synchronize()
    }

    private func verify(_ limit: Int, original: Int, previous: Int) throws {
        let actual = try backend.readLimit()
        guard actual == limit else {
            // A successful API result can still leave the previous ceiling in place.
            // Never claim a different value that the user might select later.
            if actual == previous && previous != original {
                record(original: original, applied: previous)
            } else {
                clearOwnership()
            }
            throw NativeChargeError.failed("macOS reported \(actual)% after requesting \(limit)%.")
        }
    }

    public func apply(_ limit: Int) throws {
        guard backend.limits.contains(limit) else { throw NativeChargeError.unsupportedLimit }
        let current = try backend.readLimit()
        let original = originalLimit(ifOwned: current) ?? current
        guard current != limit else { return }

        // Rejected writes must never claim ownership. Record accepted writes
        // before readback so a transient read failure can still be recovered.
        try backend.writeLimit(limit)
        record(original: original, applied: limit)
        try verify(limit, original: original, previous: current)
        if limit == original { clearOwnership() }
    }

    public func restore() throws {
        guard defaults.object(forKey: ownershipKey) != nil else {
            if defaults.object(forKey: recoveryKey) != nil { clearOwnership() }
            return
        }
        let current = try backend.readLimit()
        guard let original = originalLimit(ifOwned: current) else { return }
        if current != original {
            try backend.writeLimit(original)
            try verify(original, original: original, previous: current)
        }
        clearOwnership()
    }

}

// MARK: - PowerUI Private Framework Backend

/// Loads Apple's private PowerUI framework at runtime and calls PowerUISmartChargeClient
/// via ObjC runtime selectors. Same service client used by System Settings → Battery.
/// Fails closed: any missing selector or unavailable hardware → throws .unavailable.
public final class PowerUIChargeBackend: NativeChargeBackend {
    private static let logger = Logger(subsystem: "com.dinanathdash.stasis", category: "PowerUIChargeBackend")

    private let client: NSObject
    public let limits: [Int]
    private typealias ErrorPointer = AutoreleasingUnsafeMutablePointer<NSError?>?
    private let logger = PowerUIChargeBackend.logger

    public init() throws {
        guard dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_NOW) != nil,
              let cls = NSClassFromString("PowerUISmartChargeClient") as? NSObject.Type
        else { throw NativeChargeError.unavailable }

        let allocSel = NSSelectorFromString("alloc")
        typealias Alloc = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        guard let allocMethod = class_getClassMethod(cls, allocSel),
              let allocated = unsafeBitCast(method_getImplementation(allocMethod), to: Alloc.self)(cls, allocSel)
        else { throw NativeChargeError.unavailable }

        let initSel = NSSelectorFromString("initWithClientName:")
        typealias Init = @convention(c) (Unmanaged<AnyObject>, Selector, NSString) -> Unmanaged<AnyObject>?
        guard let initMethod = class_getInstanceMethod(cls, initSel) else {
            allocated.release()
            throw NativeChargeError.unavailable
        }
        guard let initialized = unsafeBitCast(method_getImplementation(initMethod), to: Init.self)(
            allocated, initSel, "Stasis"
        )?.takeRetainedValue() as? NSObject else { throw NativeChargeError.unavailable }
        client = initialized

        for name in ["isMCLSupported", "isMCLCurrentlyEnabled:", "getMCLLimitWithError:",
                     "availableChargeLimitsWithError:", "setMCLLimit:error:"] {
            guard client.responds(to: NSSelectorFromString(name)) else { throw NativeChargeError.unavailable }
        }

        let supportedSel = NSSelectorFromString("isMCLSupported")
        typealias Supported = @convention(c) (AnyObject, Selector) -> Bool
        guard unsafeBitCast(client.method(for: supportedSel), to: Supported.self)(client, supportedSel) else {
            throw NativeChargeError.unavailable
        }

        var error: NSError?
        let availSel = NSSelectorFromString("availableChargeLimitsWithError:")
        typealias Available = @convention(c) (AnyObject, Selector, ErrorPointer) -> Unmanaged<AnyObject>?
        let values = unsafeBitCast(client.method(for: availSel), to: Available.self)(
            client, availSel, &error
        )?.takeUnretainedValue() as? [NSNumber]
        guard error == nil, let values else { throw NativeChargeError.unavailable }

        limits = values.map(\.intValue).filter { (80...100).contains($0) }.sorted()
        guard limits.contains(80), limits.contains(100) else { throw NativeChargeError.unavailable }
        try requireEnabled()
        Self.logger.info("PowerUI backend ready. Limits: \(self.limits)")
    }

    private func requireEnabled() throws {
        var error: NSError?
        let enabledSel = NSSelectorFromString("isMCLCurrentlyEnabled:")
        typealias Enabled = @convention(c) (AnyObject, Selector, ErrorPointer) -> UInt
        let isEnabled = unsafeBitCast(client.method(for: enabledSel), to: Enabled.self)(client, enabledSel, &error)
        if let error { throw error }

        // Capability probes must never enable a disabled system feature.
        guard isEnabled != 0 else { throw NativeChargeError.unavailable }
    }

    public func readLimit() throws -> Int {
        try requireEnabled()
        let sel = NSSelectorFromString("getMCLLimitWithError:")
        typealias Read = @convention(c) (AnyObject, Selector, ErrorPointer) -> UInt8
        var error: NSError?
        let result = unsafeBitCast(client.method(for: sel), to: Read.self)(client, sel, &error)
        if let error { throw error }
        // macOS returns 0 when limit is disabled (= 100%)
        let value = result == 0 ? 100 : Int(result)
        guard limits.contains(value) else { throw NativeChargeError.unsupportedLimit }
        return value
    }

    public func writeLimit(_ value: Int) throws {
        try requireEnabled()
        guard limits.contains(value) else { throw NativeChargeError.unsupportedLimit }
        let sel = NSSelectorFromString("setMCLLimit:error:")
        typealias Write = @convention(c) (AnyObject, Selector, UInt8, ErrorPointer) -> Bool
        var error: NSError?
        let raw = UInt8(value == 100 ? 0 : value)  // macOS uses 0 for "no limit"
        let success = unsafeBitCast(client.method(for: sel), to: Write.self)(client, sel, raw, &error)
        if let error { throw error }
        guard success else {
            throw NativeChargeError.failed("macOS rejected the charge-limit update to \(value)%.")
        }
        logger.info("PowerUI wrote \(value)% (raw=\(raw))")
    }
}
