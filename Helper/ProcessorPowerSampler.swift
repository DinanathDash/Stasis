import Foundation

/// Read the aggregate CPU energy counter only. Per-cluster counters overlap it.
/// IOReport is optional and its channel names and units vary across Macs.
@MainActor
final class ProcessorPowerSampler {
    private typealias CopyGroup = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias Subscribe = @convention(c) (CFTypeRef?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<CFTypeRef>?
    private typealias Sample = @convention(c) (CFTypeRef, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Label = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias Value = @convention(c) (CFDictionary, Int32) -> Int64

    private static let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY)
    private let subscription: CFTypeRef
    private let channels: CFDictionary
    private let sample: Sample
    private let delta: Delta
    private let name: Label
    private let unit: Label
    private let value: Value
    private var previous: (data: CFDictionary, time: TimeInterval)?

    init?() {
        guard let library = Self.library else { return nil }
        func symbol<T>(_ key: String, _: T.Type) -> T? {
            guard let pointer = dlsym(library, key) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }
        guard let copy = symbol("IOReportCopyChannelsInGroup", CopyGroup.self),
              let subscribe = symbol("IOReportCreateSubscription", Subscribe.self),
              let sample = symbol("IOReportCreateSamples", Sample.self),
              let delta = symbol("IOReportCreateSamplesDelta", Delta.self),
              let name = symbol("IOReportChannelGetChannelName", Label.self),
              let unit = symbol("IOReportChannelGetUnitLabel", Label.self),
              let value = symbol("IOReportSimpleGetIntegerValue", Value.self),
              let group = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let requested = CFDictionaryCreateMutableCopy(nil, 0, group) else { return nil }
        var active: Unmanaged<CFMutableDictionary>?
        guard let subscription = subscribe(nil, requested, &active, 0, nil)?.takeRetainedValue(),
              let channels = active?.takeRetainedValue() else { return nil }
        self.subscription = subscription
        self.channels = channels
        self.sample = sample
        self.delta = delta
        self.name = name
        self.unit = unit
        self.value = value
    }

    func watts() -> Double? {
        guard let data = sample(subscription, channels, nil)?.takeRetainedValue() else {
            previous = nil
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        defer { previous = (data, now) }
        guard let previous, (0.25...5).contains(now - previous.time),
              let report = delta(previous.data, data, nil)?.takeRetainedValue(),
              let rows = (report as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return nil }
        for row in rows {
            let channel = row as CFDictionary
            guard name(channel)?.takeUnretainedValue() as String? == "CPU Energy",
                  let label = unit(channel)?.takeUnretainedValue() as String? else { continue }
            let scale: Double
            switch label {
            case "mJ": scale = 1e-3
            case "uJ", "µJ": scale = 1e-6
            case "nJ": scale = 1e-9
            default: continue
            }
            let energy = value(channel, 0)
            guard energy > 0 else { return nil }
            return Double(energy) * scale / (now - previous.time)
        }
        return nil
    }
}
