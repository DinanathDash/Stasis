import Foundation

public struct SMCBatteryReading: Sendable {
    public let batteryVoltage: Double
    public let batteryCurrent: Double
    public let batteryPower: Double

    public init(
        batteryVoltage: Double,
        batteryCurrent: Double,
        batteryPower: Double
    ) {
        self.batteryVoltage = batteryVoltage
        self.batteryCurrent = batteryCurrent
        self.batteryPower = batteryPower
    }
}

public struct SMCAdapterReading: Sendable {
    public let adapterVoltage: Double
    public let adapterCurrent: Double
    public let adapterPower: Double

    public init(
        adapterVoltage: Double,
        adapterCurrent: Double,
        adapterPower: Double
    ) {
        self.adapterVoltage = adapterVoltage
        self.adapterCurrent = adapterCurrent
        self.adapterPower = adapterPower
    }
}

public struct DeviceCapabilities: Sendable {
    public let chargingControl: Bool
    public let adapterControl: Bool
    public let hasMagSafe: Bool
    public let magsafeLEDControl: Bool
    public let nativeMode: Bool
    public let chargeLimits: [Int]

    // A preference saved on another Mac may fall between the steps
    // advertised by this one. Both the daemon and the UI need the same target.
    public static func effectiveChargeLimit(_ requested: Int, supported: [Int]) -> Int? {
        supported.filter { $0 <= requested }.max() ?? supported.min()
    }

    public func effectiveChargeLimit(_ requested: Int) -> Int? {
        Self.effectiveChargeLimit(requested, supported: chargeLimits)
    }

    public func nativeSailingDrops(for requested: Int) -> [Int] {
        guard nativeMode, let target = effectiveChargeLimit(requested) else { return [] }
        return chargeLimits.filter { $0 < target }.reversed().map { target - $0 }
    }

    /// True when this Mac has no charge-inhibit key and no working native (PowerUI) limit —
    /// only force-discharge is available (macOS 15.8 with the new firmware). The charge limit
    /// can only be held by bouncing the AC adapter; it is not enforced unless automatic
    /// discharge is also enabled.
    public let dischargeOnlyFallback: Bool

    public init(
        chargingControl: Bool,
        adapterControl: Bool,
        hasMagSafe: Bool,
        magsafeLEDControl: Bool,
        nativeMode: Bool = false,
        nativeLimits: [Int] = [],
        dischargeOnlyFallback: Bool = false
    ) {
        self.chargingControl = chargingControl
        self.adapterControl = adapterControl
        self.hasMagSafe = hasMagSafe
        self.magsafeLEDControl = magsafeLEDControl
        self.nativeMode = nativeMode
        if nativeMode {
            chargeLimits = Set(nativeLimits.filter { (80...100).contains($0) }).sorted()
        } else {
            chargeLimits = chargingControl || dischargeOnlyFallback ? Array(50...100) : []
        }
        self.dischargeOnlyFallback = dischargeOnlyFallback
    }

    public static func from(
        battery: BatteryCapabilities,
        adapter: AdapterCapabilities
    ) -> DeviceCapabilities {
        DeviceCapabilities(
            chargingControl: battery.inhibitChargeControl,
            adapterControl: battery.forceDischargeControl,
            hasMagSafe: adapter.magSafeControl,
            magsafeLEDControl: adapter.magSafeControl
        )
    }
}

/// Tracks whether a plugged-in charging session has reached `limit` before allowing
/// sailing mode to pause charging inside `[threshold, limit)`.
public struct SailingLatch: Sendable {
    public private(set) var hasReachedLimit = false
    private var lastEvaluatedLimit: UInt8?

    public init() {}

    public mutating func reset() {
        hasReachedLimit = false
        lastEvaluatedLimit = nil
    }

    public mutating func shouldPause(
        percent: UInt8,
        limit: UInt8,
        threshold: UInt8?,
        active: Bool
    ) -> Bool {
        // Raising the charge limit mid-cycle invalidates a prior reach of the lower limit.
        if let previousLimit = lastEvaluatedLimit, limit > previousLimit {
            hasReachedLimit = false
        }
        lastEvaluatedLimit = limit

        guard active, let threshold, threshold < limit else {
            hasReachedLimit = false
            return false
        }

        if percent >= limit {
            hasReachedLimit = true
            return false
        }

        if percent < threshold {
            hasReachedLimit = false
            return false
        }

        return hasReachedLimit
    }
}

