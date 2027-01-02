import Foundation

struct PowerHistory {
    enum Activity: Equatable {
        case charging, discharging, idle, unavailable

        init(_ reading: PowerTelemetry) {
            if let watts = reading.batteryWatts {
                if watts > 0 {
                    self = .charging
                } else if watts < 0 {
                    self = .discharging
                } else {
                    self = .idle
                }
            } else if reading.isCharging == true {
                self = .charging
            } else if reading.adapterConnected == false, reading.isCharging == false {
                self = .discharging
            } else {
                self = .unavailable
            }
        }
    }

    struct Sample: Identifiable {
        let date: Date
        var id: Date { date }
        let sessionID: UUID
        let chargePercent: Int?
        let hardwarePercent: Int?
        let temperatureCelsius: Double?
        let reportedHealthPercent: Int?
        let estimatedHealthPercent: Int?
        let macWatts: Double?
        let adapterWatts: Double?
        let batteryWatts: Double?
        let outputWatts: Double?
        let activity: Activity
        let adapterConnected: Bool?
        let powerSource: PowerSource?

        init(_ reading: PowerTelemetry, at date: Date, sessionID: UUID) {
            self.date = date
            self.sessionID = sessionID
            chargePercent = reading.chargePercent
            hardwarePercent = reading.hardwarePercent
            temperatureCelsius = reading.temperatureCelsius
            reportedHealthPercent = reading.reportedHealthPercent
            estimatedHealthPercent = reading.estimatedHealthPercent
            macWatts = reading.macWatts
            adapterWatts = reading.adapterWatts
            batteryWatts = reading.batteryWatts
            outputWatts = reading.outputWatts
            activity = Activity(reading)
            adapterConnected = reading.adapterConnected
            powerSource = reading.powerSource
        }

        func matches(_ previous: Sample) -> Bool {
            activity == previous.activity && adapterConnected == previous.adapterConnected &&
                powerSource == previous.powerSource && reportedHealthPercent == previous.reportedHealthPercent &&
                chargePercent == previous.chargePercent && hardwarePercent == previous.hardwarePercent &&
                estimatedHealthPercent == previous.estimatedHealthPercent && temperatureCelsius == previous.temperatureCelsius &&
                macWatts == previous.macWatts && adapterWatts == previous.adapterWatts &&
                batteryWatts == previous.batteryWatts &&
                outputWatts == previous.outputWatts
        }
    }

    struct Interval: Identifiable {
        let start: Date
        var id: Date { start }
        var end: Date
        let activity: Activity
        let adapterConnected: Bool?
        let powerSource: PowerSource?
        let chargePercent: Int?
    }

    private(set) var samples: [Sample] = []
    private var previous: Sample?
    private var previousUptime: TimeInterval?
    private static let maximumGap: TimeInterval = 30
    private static let retention: TimeInterval = 24 * 3600

    var activities: [Interval] {
        var result: [Interval] = []
        var previousSession: UUID?
        for sample in samples {
            if previousSession == sample.sessionID {
                result[result.count - 1].end = sample.date
                if result.last?.activity == sample.activity,
                   result.last?.adapterConnected == sample.adapterConnected,
                   result.last?.powerSource == sample.powerSource { continue }
            }
            result.append(Interval(
                start: sample.date, end: sample.date, activity: sample.activity,
                adapterConnected: sample.adapterConnected, powerSource: sample.powerSource,
                chargePercent: sample.chargePercent
            ))
            previousSession = sample.sessionID
        }
        return result
    }

    mutating func record(_ reading: PowerTelemetry, at date: Date, uptime: TimeInterval? = nil) {
        guard date.timeIntervalSinceReferenceDate.isFinite,
              date != (previous?.date ?? samples.last?.date) else { return }
        if let lastDate = previous?.date ?? samples.last?.date, date < lastDate {
            // A clock correction must not leave future samples or duplicate chart IDs.
            samples.removeAll { $0.date >= date }
            endSession()
        }
        if let previous {
            let elapsed = date.timeIntervalSince(previous.date)
            // System uptime pauses during sleep. Even a short sleep interrupts history.
            if elapsed > Self.maximumGap {
                endSession()
            } else if let uptime, let previousUptime, abs(elapsed - (uptime - previousUptime)) > 1 {
                endSession()
            }
        }
        previousUptime = uptime

        let sample = Sample(reading, at: date, sessionID: previous?.sessionID ?? UUID())
        previous = sample

        // Keep both ends of a flat run so the final observed interval counts toward time on source.
        if samples.count >= 2 {
            let earlier = samples[samples.count - 2]
            let last = samples[samples.count - 1]
            if earlier.sessionID == sample.sessionID, date.timeIntervalSince(earlier.date) <= 10,
               sample.matches(last), last.matches(earlier) {
                samples.removeLast()
            }
        }
        samples.append(sample)
        let cutoff = date.addingTimeInterval(-Self.retention)
        if let first = samples.first, first.date < cutoff {
            samples.removeFirst(samples.prefix { $0.date < cutoff }.count)
        }
    }

    mutating func endSession() {
        previous = nil
        previousUptime = nil
    }
}
