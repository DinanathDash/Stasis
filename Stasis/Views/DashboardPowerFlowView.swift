import SwiftUI

struct DashboardPowerFlowView: View {
    let flow: DashboardPowerFlow
    var precise = false
    var portNumbers: [Int] = []

    private let gap: CGFloat = 4
    private let minimumHeight: CGFloat = 164

    var body: some View {
        diagram(flow)
            .padding(.vertical, 4)
    }

    private struct Branch {
        let icon: String
        let label: String
        let watts: Double
        var portNumber: Int?
    }

    private func destinations(_ flow: DashboardPowerFlow) -> [Branch] {
        var result = [Branch(icon: "laptopcomputer", label: String(localized: "Mac"), watts: flow.mac)]
        for output in flow.outputs {
            switch output.endpoint {
            case .battery:
                result.insert(Branch(icon: "battery.100.bolt", label: String(localized: "Battery"), watts: output.watts), at: 0)
            case .port(let index):
                let number = portNumbers.indices.contains(index) ? portNumbers[index] : nil
                let label = number.map { String(localized: "Port \($0)") } ?? String(localized: "Output Ports")
                result.append(Branch(icon: "cable.connector", label: label, watts: output.watts, portNumber: number))
            case .ports:
                result.append(Branch(icon: "HubIcon", label: String(localized: "Output Ports"), watts: output.watts))
            default: break
            }
        }
        return result
    }

    private func diagram(_ flow: DashboardPowerFlow) -> some View {
        let sources = Array(flow.inputs.reversed())
        let sinks = destinations(flow)
        let mixed = sources.count > 1
        let split = sinks.count > 1
        let mergeOnly = mixed && !split
        let rows = max(sources.count, sinks.count)
        let rowGap: CGFloat = sinks.count > 3 ? 6 : sinks.count > 2 ? 10 : 16
        let totalHeight = DashboardPowerFlow.diagramHeight(rows: rows, minimum: rows == 1 ? minimumHeight * 0.65 : minimumHeight)
        let labelWidth: CGFloat = precise ? 58 : 44
        let outputBands = DashboardPowerFlow.bands(watts: sinks.map(\.watts), height: totalHeight, gap: rowGap)
        let inputBands = DashboardPowerFlow.bands(watts: sources.map(\.watts), height: totalHeight, gap: 20)
        let outlet = DashboardPowerFlow.Band.group(outputBands)
        let sourceHeight = outlet.height
        // Icons need a minimum hit area. Ribbons use one independent scale on
        // both sides so a small port load cannot look like a second Mac.
        let inputScale = zip(inputBands, sources).map { $0.height / $1.watts }.min()
        let outputScale = zip(outputBands, sinks).map { $0.height / $1.watts }.min()
        let scale = min(inputScale ?? 0, outputScale ?? 0)
        return VStack(spacing: 6) {
            GeometryReader { geometry in
                let nodeWidth: CGFloat = 52
                let sourceWidth = !mixed && split ? max(nodeWidth, labelWidth) : nodeWidth
                let centerWidth = mixed ? max(nodeWidth, labelWidth) : nodeWidth
                let left = sourceWidth + gap
                let right = geometry.size.width - nodeWidth - gap
                let middle = (left + right) / 2
                let centerLeft = mergeOnly ? geometry.size.width - centerWidth - gap : middle - centerWidth / 2 - gap
                let centerRight = middle + centerWidth / 2 + gap
                ZStack(alignment: .topLeading) {
                    if mixed {
                        ForEach(sources.indices, id: \.self) { index in
                            let band = inputBands[index]
                            let source = sources[index]
                            let battery = source.endpoint == .battery
                            node(battery ? "battery.100" : "powerplug.fill",
                                 label: battery ? String(localized: "Battery") : String(localized: "Power Adapter"),
                                 width: nodeWidth, height: band.height, left: true)
                                .position(x: nodeWidth / 2, y: band.midY)
                            ribbon(from: left, to: centerLeft, start: band.midY,
                                   end: band.packedY, thickness: source.watts * scale, watts: source.watts)
                        }
                    } else if let source = sources.first {
                        let battery = source.endpoint == .battery
                        node(battery ? "battery.100" : "powerplug.fill",
                             label: battery ? String(localized: "Battery") : String(localized: "Power Adapter"),
                             width: sourceWidth, height: sourceHeight, left: true,
                             watts: split ? source.watts : nil)
                            .position(x: sourceWidth / 2, y: totalHeight / 2)
                    }

                    if mergeOnly {
                        let merge = DashboardPowerFlow.Band.group(inputBands)
                        node("laptopcomputer", label: String(localized: "Mac"), width: centerWidth, height: merge.height,
                             left: false, watts: flow.mac)
                            .position(x: geometry.size.width - centerWidth / 2, y: merge.midY)
                    } else {
                        if mixed {
                            node("bolt.fill",
                                 label: String(localized: "Power Source"),
                                 width: centerWidth, height: outlet.height,
                                 left: nil)
                                .position(x: middle, y: outlet.midY)
                        }
                        ForEach(sinks.indices, id: \.self) { index in
                            let sink = sinks[index]
                            let band = outputBands[index]
                            ribbon(from: mixed ? centerRight : left, to: right, start: band.packedY, end: band.midY,
                                   thickness: sink.watts * scale, watts: sink.watts)
                            node(sink.icon, label: sink.label, width: nodeWidth, height: band.height,
                                 left: false, portNumber: sink.portNumber)
                                .position(x: right + gap + nodeWidth / 2, y: band.midY)
                        }
                    }
                }
            }
            .frame(height: totalHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Power distribution diagram"))
            .accessibilityValue(summary(flow, sinks: sinks))
        }
    }

    private func summary(_ flow: DashboardPowerFlow, sinks: [Branch]) -> String {
        var readings = flow.inputs.map { source in
            let name = source.endpoint == .battery ? String(localized: "Discharging") : String(localized: "Power Adapter")
            return name + " " + powerText(source.watts)
        }
        readings += sinks.map { sink in
            let name = sink.icon == "battery.100.bolt" ? String(localized: "Charging") : sink.label
            return name + " " + powerText(sink.watts)
        }
        return readings.formatted(.list(type: .and))
    }

    private func powerText(_ value: Double) -> String {
        DashboardFormat.flowWatts(value, precise: precise)
    }

    private func watts(_ value: Double) -> some View {
        Text(powerText(value))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.82)
    }

    private func node(_ icon: String, label: String, width: CGFloat, height: CGFloat, left: Bool?,
                      watts value: Double? = nil, portNumber: Int? = nil) -> some View {
        let radius = min(height / 2, 14)
        let shape = UnevenRoundedRectangle(topLeadingRadius: left == true ? radius : 4,
                                           bottomLeadingRadius: left == true ? radius : 4,
                                           bottomTrailingRadius: left == false ? radius : 4,
                                           topTrailingRadius: left == false ? radius : 4)
        return VStack(spacing: 4) {
            if let portNumber {
                HStack(spacing: 2) {
                    Image(systemName: icon)
                    Text(portNumber, format: .number).monospacedDigit()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            } else if icon == "HubIcon" {
                Image("HubIcon").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 26, height: 17).foregroundStyle(.secondary)
            } else {
                Image(systemName: icon)
                    .resizable().scaledToFit()
                    .frame(width: 26, height: 17)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.secondary)
            }
            if let value {
                watts(value).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
        .frame(width: width, height: height)
        .background(shape.fill(.primary.opacity(0.05)))
        .overlay(shape.strokeBorder(.primary.opacity(0.2), lineWidth: 1))
        .help(label)
        .accessibilityLabel(label)
    }

    private func ribbon(from startX: CGFloat, to endX: CGFloat, start: CGFloat, end: CGFloat,
                        thickness: CGFloat, watts value: Double) -> some View {
        let width = endX - startX
        let stroke = max(1, thickness)
        let label = watts(value)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 3)
        return Ribbon(offsetY: end - start, thickness: stroke)
            .fill(.primary.opacity(0.15))
            .mask {
                if stroke < 20 {
                    HStack(spacing: 0) {
                        Rectangle()
                        label.fixedSize().hidden()
                        Rectangle()
                    }
                } else {
                    Rectangle()
                }
            }
            .overlay {
                label
            }
            .frame(width: width, height: stroke + abs(end - start))
            .position(x: (startX + endX) / 2, y: (start + end) / 2)
    }

    /// The lower edge follows the same curve as the upper edge. Each stream
    /// keeps its thickness between endpoints, including small accessory loads.
    private nonisolated struct Ribbon: Shape {
        let offsetY: CGFloat
        let thickness: CGFloat

        func path(in rect: CGRect) -> Path {
            let startY = max(0, -offsetY)
            let endY = max(0, offsetY)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: startY))
            let controlX = rect.width / 2
            path.addCurve(to: CGPoint(x: rect.width, y: endY),
                          control1: CGPoint(x: controlX, y: startY),
                          control2: CGPoint(x: controlX, y: endY))
            path.addLine(to: CGPoint(x: rect.width, y: endY + thickness))
            path.addCurve(to: CGPoint(x: 0, y: startY + thickness),
                          control1: CGPoint(x: controlX, y: endY + thickness),
                          control2: CGPoint(x: controlX, y: startY + thickness))
            path.closeSubpath()
            return path
        }
    }
}
