import Charts
import SwiftUI

private extension PercentageFormatter {
    nonisolated static func string(from ratio: Double, maximumFractionDigits: Int) -> String {
        ratio.formatted(.percent.precision(.fractionLength(0...maximumFractionDigits)))
    }
}

struct DashboardHistoryView: View {
    let samples: [PowerHistory.Sample]
    var historyError: String?
    var useRawHealth = false
    var chartHeight: CGFloat = 150
    @State private var metric = HistoryMetric.charge
    @State private var minutes = 60
    @State private var cursorDate: Date?
    @State private var showStatistics = false

    var body: some View {
        let series = HistorySeries(samples: samples, metric: metric, minutes: minutes, useRawHealth: useRawHealth)
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    title(series)
                    metricPicker
                    Spacer(minLength: 4)
                    periodPicker
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        title(series)
                        Spacer()
                        metricPicker
                    }
                    periodPicker
                }
            }
            if series.points.isEmpty {
                Label("No readings in this range", systemImage: "chart.xyaxis.line")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: chartHeight)
            } else {
                chart(series)
                HistorySummary(series: series, metric: metric, cursorDate: $cursorDate)
            }
            VStack(alignment: .leading, spacing: 4) {
                if metric == .battery {
                    Text("Battery power is positive while charging and negative while discharging.")
                }
                Text("History covers the last 24 hours. Gaps indicate missing readings.")
                if let historyError {
                    Label(historyError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.primary)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func title(_ series: HistorySeries) -> some View {
        HStack(spacing: 6) {
            Label("History", systemImage: "chart.xyaxis.line")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Button { showStatistics.toggle() } label: {
                Label("Details", systemImage: "info.circle")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Details")
            .popover(isPresented: $showStatistics) {
                let statistics = series.batteryStatistics()
                let unavailable = String(localized: "Unavailable")
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Battery idle time", value: statistics.idle.map(HistorySummary.formatDuration) ?? unavailable)
                    LabeledContent("Average discharge per hour", value: statistics.dischargePerHour.map {
                        PercentageFormatter.string(from: $0 / 100, maximumFractionDigits: $0 < 0.1 ? 2 : 1)
                    } ?? unavailable)
                }
                .monospacedDigit()
                .padding(16)
            }
        }
        .fixedSize()
    }

    private var metricPicker: some View {
        Picker("History", selection: $metric) {
            ForEach(HistoryMetric.allCases, id: \.self) { metric in
                Text(metric.title).tag(metric)
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }

    private var periodPicker: some View {
        Picker("Time Range", selection: $minutes) {
            ForEach([15, 60, 360, 1440], id: \.self) { minutes in
                Text(Duration.seconds(minutes * 60).formatted(
                    .units(allowed: [.hours, .minutes], width: .narrow)
                )).tag(minutes)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .fixedSize()
    }

    private func chart(_ series: HistorySeries) -> some View {
        Chart {
            ForEach(series.points) { point in
                if metric.percentage {
                    AreaMark(
                        x: .value("Time of Day", point.date),
                        y: .value(metric.title, point.value),
                        series: .value("Recorded", point.segment),
                        stacking: .unstacked
                    )
                    .foregroundStyle(LinearGradient(
                        colors: [Color.primary.opacity(0.13), Color.primary.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom
                    ))
                    .accessibilityHidden(true)
                }
                LineMark(
                    x: .value("Time of Day", point.date),
                    y: .value(metric.title, point.value),
                    series: .value("Recorded", point.segment)
                )
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .accessibilityLabel(point.date.formatted(date: .abbreviated, time: .standard))
                .accessibilityValue(metric.format(point.value))

                if point.isolated || point.id == series.points.last?.id {
                    PointMark(x: .value("Time of Day", point.date), y: .value(metric.title, point.value))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .symbolSize(24)
                        .accessibilityHidden(true)
                }
            }
        }
        .chartXScale(domain: series.domain)
        .chartYScale(domain: series.valueRange)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) {
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { tick in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                if let value = tick.as(Double.self) {
                    AxisValueLabel {
                        Text(metric.format(value))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            HistoryCursor(proxy: proxy, metric: metric, series: series, cursorDate: $cursorDate)
        }
        .frame(height: chartHeight)
        .accessibilityLabel(metric.title)
    }
}

private struct HistorySummary: View {
    let series: HistorySeries
    let metric: HistoryMetric
    @Binding var cursorDate: Date?

    var body: some View {
        if let sample = series.sample(at: cursorDate) {
            HStack(alignment: .top, spacing: 8) {
                item("Charge", sample.chargePercent?.formattedPercentage, icon: "percent")
                item("Temperature", sample.temperatureCelsius.map(DashboardFormat.temperature), icon: "thermometer")
                item("Adapter", sample.adapterWatts.map(DashboardFormat.watts), icon: "powerplug")
                item("Mac", sample.macWatts.map(DashboardFormat.watts), icon: "laptopcomputer")
                item("Battery", sample.batteryWatts.map(DashboardFormat.signedWatts), icon: "battery.100")
            }
        } else {
            summary
        }
    }

    private var summary: some View {
        let durations = series.sourceDurations()
        return HStack(alignment: .top, spacing: 8) {
            item("Minimum", metric.format(series.minimum), date: series.lowDate)
            item("Maximum", metric.format(series.maximum), date: series.peakDate)
            item("Time on Adapter", durations.flatMap { $0.formatted($0.adapter) })
            item("Time on Battery", durations.flatMap { $0.formatted($0.battery) })
        }
    }

    private func item(_ label: LocalizedStringKey, _ value: String?, date: Date? = nil, icon: String? = nil) -> some View {
        let timestamp = date?.formatted(date: .abbreviated, time: .standard)
        return VStack(alignment: .leading, spacing: 4) {
            Group {
                if let icon {
                    ViewThatFits(in: .horizontal) {
                        Text(label)
                        Image(systemName: icon)
                    }
                } else {
                    Text(label)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(value ?? "—")
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .font(.callout.weight(.medium))
                .monospacedDigit()
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue([value ?? String(localized: "Unavailable"), timestamp].compactMap { $0 }.joined(separator: ", "))
        .help(timestamp.map { Text($0) } ?? Text(label))
    }

    nonisolated static func formatDuration(_ elapsed: TimeInterval) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = elapsed < 60 ? [.seconds] : [.hours, .minutes]
        return Duration.seconds(elapsed).formatted(.units(allowed: units, width: .abbreviated))
    }
}

// Keep pointer updates local so hovering never rebuilds the history or its chart marks.
private struct HistoryCursor: View {
    let proxy: ChartProxy
    let metric: HistoryMetric
    let series: HistorySeries
    @Binding var cursorDate: Date?
    @FocusState private var focused: Bool
    @State private var pointerFocus = false

    private var keyboardFocus: Bool { focused && !pointerFocus }

    var body: some View {
        GeometryReader { geometry in
            if let anchor = proxy.plotFrame {
                let frame = geometry[anchor]
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard !keyboardFocus else { return }
                        switch phase {
                        case .active(let location):
                            inspect(location, in: frame)
                        case .ended:
                            cursorDate = nil
                            if pointerFocus {
                                focused = false
                                pointerFocus = false
                            }
                        }
                    }
                    .onTapGesture { location in
                        pointerFocus = true
                        focused = true
                        inspect(location, in: frame)
                    }
                if let point = series.point(at: cursorDate), let position = proxy.position(forX: point.date) {
                    let center = position + frame.minX
                    Rectangle()
                        .fill(Color.secondary)
                        .frame(width: 1, height: frame.height)
                        .position(x: center, y: frame.midY)
                        .allowsHitTesting(false)
                    HStack(spacing: 8) {
                        Text(point.date.formatted(date: .omitted, time: .standard))
                        Text(metric.format(point.value)).fontWeight(.semibold)
                    }
                    .font(.callout.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        if keyboardFocus {
                            RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
                        }
                    }
                    .position(x: min(frame.maxX - 80, max(frame.minX + 80, center)), y: frame.minY + 12)
                    .allowsHitTesting(false)
                }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onChange(of: focused) { _, isFocused in
            if !isFocused {
                pointerFocus = false
                cursorDate = nil
            } else if !pointerFocus {
                cursorDate = series.points.last?.date
            }
        }
        .onKeyPress(.leftArrow) {
            step(forward: false)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            step(forward: true)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.title)
        .accessibilityValue(accessibilityReading)
        .accessibilityAdjustableAction { direction in
            step(forward: direction == .increment)
        }
    }

    private func inspect(_ location: CGPoint, in frame: CGRect) {
        cursorDate = frame.contains(location) ? proxy.value(atX: location.x - frame.minX) : nil
    }

    private func step(forward: Bool) {
        pointerFocus = false
        cursorDate = series.step(from: cursorDate, forward: forward)
    }

    private var accessibilityReading: String {
        guard let point = series.point(at: cursorDate ?? series.points.last?.date) else {
            return String(localized: "Unavailable")
        }
        return [point.date.formatted(date: .abbreviated, time: .standard), metric.format(point.value)]
            .joined(separator: ", ")
    }
}

enum HistoryMetric: CaseIterable {
    case charge, hardware, mac, adapter, battery, ports, temperature, health

    var title: LocalizedStringKey {
        switch self {
        case .charge: "Charge"
        case .hardware: "Hardware Percentage"
        case .mac: "Mac Power"
        case .adapter: "Adapter Power"
        case .battery: "Battery Power"
        case .ports: "Output Ports"
        case .temperature: "Temperature"
        case .health: "Battery Health"
        }
    }

    var percentage: Bool { self == .charge || self == .hardware || self == .health }

    func value(_ sample: PowerHistory.Sample, rawHealth: Bool) -> Double? {
        switch self {
        case .charge: sample.chargePercent.map(Double.init)
        case .hardware: sample.hardwarePercent.map(Double.init)
        case .mac: sample.macWatts
        case .adapter: sample.adapterWatts
        case .battery: sample.batteryWatts
        case .ports: sample.outputWatts
        case .temperature: sample.temperatureCelsius
        case .health: (rawHealth ? sample.estimatedHealthPercent : sample.reportedHealthPercent).map(Double.init)
        }
    }

    func format(_ value: Double) -> String {
        if percentage { return PercentageFormatter.string(from: value / 100) }
        if self == .temperature { return DashboardFormat.temperature(value) }
        return DashboardFormat.watts(value)
    }
}

struct HistorySeries {
    struct Point: Identifiable {
        let date: Date
        let sampleIndex: Int
        let value: Double
        let segment: Int
        var isolated = false
        var id: Date { date }
    }

    let domain: ClosedRange<Date>
    let valueRange: ClosedRange<Double>
    let minimum: Double
    let maximum: Double
    let lowDate: Date?
    let peakDate: Date?
    let points: [Point]
    private let readings: [Point]
    private let samples: [PowerHistory.Sample]

    init(samples: [PowerHistory.Sample], metric: HistoryMetric, minutes: Int, useRawHealth: Bool = false, now: Date = .now) {
        self.samples = samples
        let end = samples.last.flatMap { (0...30).contains(now.timeIntervalSince($0.date)) ? $0.date : nil } ?? now
        let start = end.addingTimeInterval(-Double(minutes) * 60)
        domain = start...end

        var session: UUID?
        // Keep the entire trace and its extrema on the same health sensor as the latest reading.
        let rawHealth: Bool
        if metric == .health, let latest = samples.last(where: {
            $0.estimatedHealthPercent != nil || $0.reportedHealthPercent != nil
        }) {
            rawHealth = latest.reportedHealthPercent == nil || (useRawHealth && latest.estimatedHealthPercent != nil)
        } else {
            rawHealth = useRawHealth
        }
        var segment = 0
        var readings = [Point]()
        for (index, sample) in samples.enumerated() where sample.date >= start && sample.date <= end {
            guard let value = metric.value(sample, rawHealth: rawHealth), value.isFinite else {
                session = nil
                continue
            }
            if session != sample.sessionID {
                segment += 1
                session = sample.sessionID
            }
            readings.append(Point(date: sample.date, sampleIndex: index, value: value, segment: segment))
        }
        self.readings = readings
        let low = readings.min { $0.value < $1.value }
        let peak = readings.max { $0.value < $1.value }
        minimum = low?.value ?? 0
        maximum = peak?.value ?? 0
        lowDate = low?.date
        peakDate = peak?.date
        if metric.percentage {
            valueRange = 0...100
        } else {
            let padding = max(1, (maximum - minimum) * 0.1)
            let lower = metric == .temperature || minimum < 0 ? minimum - padding : 0
            valueRange = lower...max(lower + 1, maximum + padding)
        }
        points = Self.plotPoints(readings, domain: start...end)
    }

    func sample(at date: Date?) -> PowerHistory.Sample? {
        point(at: date).map { samples[$0.sampleIndex] }
    }

    struct SourceDurations {
        var adapter: TimeInterval = 0
        var battery: TimeInterval = 0
        var incomplete = false

        func formatted(_ seconds: TimeInterval) -> String? {
            guard incomplete else { return HistorySummary.formatDuration(seconds) }
            guard seconds >= 1 else { return nil }
            // A partial total is a lower bound, so never round it up to the next minute.
            let unit: TimeInterval = seconds < 60 ? 1 : 60
            return "≥" + HistorySummary.formatDuration(floor(seconds / unit) * unit)
        }
    }

    func sourceDurations() -> SourceDurations? {
        var result = SourceDurations()
        for (start, end) in zip(samples, samples.dropFirst()) where start.sessionID == end.sessionID {
            let duration = min(domain.upperBound, end.date).timeIntervalSince(max(domain.lowerBound, start.date))
            guard duration > 0 else { continue }
            switch start.powerSource {
            case .acAdapter, .both: result.adapter += duration
            case .battery: result.battery += duration
            case nil:
                // Charging confirms external power even when the adapter wattmeter is unavailable.
                if (start.adapterWatts ?? 0) > 0 ||
                    (start.adapterWatts == nil && start.adapterConnected == true && start.activity == .charging) {
                    result.adapter += duration
                } else {
                    result.incomplete = true
                }
            }
        }
        return result.adapter + result.battery > 0 ? result : nil
    }

    func batteryStatistics() -> (idle: TimeInterval?, dischargePerHour: Double?) {
        var idle: TimeInterval?
        var dischargeTime: TimeInterval = 0
        var drop = 0
        for (start, end) in zip(samples, samples.dropFirst()) where start.sessionID == end.sessionID {
            let duration = min(domain.upperBound, end.date).timeIntervalSince(max(domain.lowerBound, start.date))
            guard duration > 0, start.activity != .unavailable else { continue }
            idle = (idle ?? 0) + (start.activity == .idle ? duration : 0)

            // Never interpolate a percentage across a gap, mode change or window boundary.
            guard start.activity == .discharging, end.activity == .discharging,
                  domain.contains(start.date), domain.contains(end.date),
                  let before = start.chargePercent, let after = end.chargePercent else { continue }
            dischargeTime += duration
            drop += before - after
        }
        // Whole-percent samples make a very short extrapolation unreliable.
        guard dischargeTime >= 300, drop > 0 else { return (idle, nil) }
        return (idle, Double(drop) * 3600 / dischargeTime)
    }

    func step(from date: Date?, forward: Bool) -> Date? {
        guard let date else { return readings.last?.date }
        if forward {
            return readings.first { $0.date > date }?.date ?? readings.last?.date
        }
        return readings.last { $0.date < date }?.date ?? readings.first?.date
    }

    func point(at date: Date?) -> Point? {
        guard let date, domain.contains(date), !readings.isEmpty else { return nil }
        var lower = 0
        var upper = readings.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if readings[middle].date < date {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let earlier = readings[max(0, lower - 1)]
        let later = readings[min(lower, readings.count - 1)]
        let closest = abs(earlier.date.timeIntervalSince(date)) < abs(later.date.timeIntervalSince(date)) ? earlier : later
        if earlier.segment != later.segment || earlier.date == later.date {
            // Allow a small hit target for isolated points without filling in missing readings.
            guard abs(closest.date.timeIntervalSince(date)) < 1 else { return nil }
        }
        return closest
    }

    // Keep each interval's extrema visible at day scale, without joining gaps.
    private static func plotPoints(_ readings: [Point], domain: ClosedRange<Date>) -> [Point] {
        let width = domain.upperBound.timeIntervalSince(domain.lowerBound) / 300
        var points = [Point]()
        var index = 0
        while index < readings.count {
            let first = index
            let point = readings[first]
            var lowest = first
            var highest = first
            index += 1
            while index < readings.count, readings[index].segment == point.segment,
                  readings[index].date.timeIntervalSince(point.date) < width {
                if readings[index].value < readings[lowest].value { lowest = index }
                if readings[index].value > readings[highest].value { highest = index }
                index += 1
            }
            if first == index - 1 {
                var single = point
                single.isolated = (first == 0 || readings[first - 1].segment != point.segment)
                    && (index == readings.count || readings[index].segment != point.segment)
                points.append(single)
            } else {
                for retained in Set([first, lowest, highest, index - 1]).sorted() {
                    points.append(readings[retained])
                }
            }
        }
        return points
    }
}
