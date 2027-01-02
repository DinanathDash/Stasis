import SwiftUI

struct PowerSankeyView: View {
    let flow: PowerFlow?
    var showPorts = true
    var outputIcons: [String] = []
    var precise = false

    private let gap: CGFloat = 4
    private let minimumHeight: CGFloat = 144

    var body: some View {
        Group {
            if let flow {
                diagram(flow)
            } else {
                Label("Power readings unavailable", systemImage: "bolt.slash")
                    .foregroundStyle(.secondary)
                    .frame(height: minimumHeight)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private struct Branch {
        let icon: String
        let label: String
        let watts: Double
        var isMac = false
    }

    private func destinations(_ flow: PowerFlow) -> [Branch] {
        var result = [Branch]()
        if let cpu = flow.processor, let other = flow.other {
            result.append(Branch(icon: "cpu", label: String(localized: "CPU"), watts: cpu, isMac: true))
            if other > 0 {
                result.append(Branch(icon: "ellipsis", label: String(localized: "Other"), watts: other, isMac: true))
            }
        } else {
            result.append(Branch(icon: "laptopcomputer", label: "Mac", watts: flow.mac, isMac: true))
        }
        for output in flow.outputs {
            switch output.endpoint {
            case .battery:
                result.insert(Branch(icon: "battery.100.bolt", label: String(localized: "Battery"), watts: output.watts), at: 0)
            case .port(let index) where showPorts:
                let icon = outputIcons.indices.contains(index) ? outputIcons[index] : "cable.connector"
                result.append(Branch(icon: icon, label: String(localized: "Output Ports"), watts: output.watts))
            case .ports where showPorts:
                result.append(Branch(icon: "HubIcon", label: String(localized: "Output Ports"), watts: output.watts))
            default: break
            }
        }
        return result
    }

    private func diagram(_ flow: PowerFlow) -> some View {
        let sources = Array(flow.inputs.reversed())
        let sinks = destinations(flow)
        let mixed = sources.count > 1
        let detailed = flow.processor != nil
        let split = sinks.contains { !$0.isMac }
        let mergeOnly = mixed && !detailed && !split
        let rowGap: CGFloat = sinks.count > 3 ? 5 : sinks.count > 2 ? 10 : 20
        let totalHeight = PowerFlow.diagramHeight(rows: sinks.count, minimum: detailed ? minimumHeight : minimumHeight - 23)
        let outputBands = PowerFlow.bands(watts: sinks.map(\.watts), height: totalHeight, gap: rowGap)
        let inputBands = PowerFlow.bands(watts: sources.map(\.watts), height: totalHeight, gap: 20)
        // CPU and Other share one inlet on the Mac. With two sources the
        // combined supply also carries any ports, without attributing them
        // to an individual source.
        let outletGroup = outputBands.indices.filter { mixed || sinks[$0].isMac }
        let center = PowerFlow.Band.group(outletGroup.map { outputBands[$0] })
        let sourceHeight = PowerFlow.Band.group(outputBands).height
        return VStack(spacing: 8) {
            GeometryReader { geo in
                let middle = geo.size.width / 2
                let nodeWidth: CGFloat = 34
                let centerWidth: CGFloat = mixed ? 44 : 36
                let left = nodeWidth + gap
                let right = geo.size.width - left
                let centerLeft = mergeOnly ? geo.size.width - centerWidth - gap : middle - centerWidth / 2 - gap
                let centerRight = middle + centerWidth / 2 + gap
                ZStack(alignment: .topLeading) {
                    if mixed {
                        ForEach(sources.indices, id: \.self) { i in
                            let band = inputBands[i]
                            let source = sources[i]
                            let battery = source.endpoint == .battery
                            node(battery ? "battery.100" : "powerplug.fill",
                                 label: battery ? String(localized: "Battery") : String(localized: "Power Adapter"),
                                 width: nodeWidth, height: band.height, left: true)
                                .position(x: nodeWidth / 2, y: band.midY)
                            ribbon(from: left, to: centerLeft, start: band.midY,
                                   end: band.packedY, thickness: band.height, watts: source.watts)
                        }
                    } else {
                        let battery = sources[0].endpoint == .battery
                        node(battery ? "battery.100" : "powerplug.fill",
                             label: battery ? String(localized: "Battery") : String(localized: "Power Adapter"),
                             width: nodeWidth, height: sourceHeight, left: true,
                             watts: split ? sources[0].watts : nil)
                            .position(x: nodeWidth / 2, y: totalHeight / 2)
                        if detailed {
                            ribbon(from: left, to: centerLeft, start: center.packedY, end: center.midY,
                                   thickness: center.height, watts: flow.mac)
                        }
                    }

                    if mergeOnly {
                        let merge = PowerFlow.Band.group(inputBands)
                        node("laptopcomputer", label: "Mac", width: centerWidth, height: merge.height,
                             left: false, watts: flow.mac)
                            .position(x: geo.size.width - centerWidth / 2, y: merge.midY)
                    } else {
                        if detailed || mixed {
                            let junction = mixed && !detailed
                            node(junction ? "bolt.fill" : "laptopcomputer",
                                 label: junction ? String(localized: "Power Source") : "Mac",
                                 width: centerWidth, height: center.height,
                                 left: nil, watts: mixed && detailed ? flow.mac : nil)
                                .position(x: middle, y: center.midY)
                        }
                        ForEach(sinks.indices, id: \.self) { i in
                            let sink = sinks[i]
                            let band = outputBands[i]
                            let viaMac = mixed || (detailed && sink.isMac)
                            let y = viaMac ? band.packedY + (center.midY - center.packedY) : band.packedY
                            ribbon(from: viaMac ? centerRight : left, to: right,
                                   start: y, end: band.midY, thickness: band.height, watts: sink.watts,
                                   bendUntil: detailed && !viaMac ? centerLeft : nil)
                            node(sink.icon, label: sink.label, width: nodeWidth, height: band.height, left: false)
                                .position(x: right + gap + nodeWidth / 2, y: band.midY)
                        }
                    }
                }
            }
            .frame(height: totalHeight)
            if !detailed {
                Text("CPU power unavailable").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func watts(_ value: Double) -> some View {
        let formatted = PowerValueFormatter.string(from: value, showTwoDecimalPlaces: precise)
        return Text("\(formatted) W")
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.65)
    }

    private func node(_ icon: String, label: String, width: CGFloat, height: CGFloat, left: Bool?, watts value: Double? = nil) -> some View {
        let radius = min(height / 2, 14)
        let shape = UnevenRoundedRectangle(topLeadingRadius: left == true ? radius : 4,
                                           bottomLeadingRadius: left == true ? radius : 4,
                                           bottomTrailingRadius: left == false ? radius : 4,
                                           topTrailingRadius: left == false ? radius : 4)
        return VStack(spacing: 4) {
            if icon == "HubIcon" {
                Image("HubIcon").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 20, height: 15).foregroundStyle(.secondary)
            } else {
                Image(systemName: icon)
                    .resizable().scaledToFit()
                    .frame(width: 20, height: 15)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.secondary)
            }
            if let value {
                watts(value).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
        .frame(width: width, height: height)
        .background(shape.fill(.primary.opacity(0.05)))
        .overlay(shape.strokeBorder(.primary.opacity(0.2), lineWidth: 1))
        .help(label)
        .accessibilityLabel(label)
    }

    private func ribbon(from x1: CGFloat, to x2: CGFloat, start: CGFloat, end: CGFloat,
                        thickness: CGFloat, watts value: Double, bendUntil: CGFloat? = nil) -> some View {
        let width = x2 - x1
        // Bypass streams follow the same curve as the shorter Mac inlet,
        // then continue straight past the Mac and its outgoing branches.
        return Ribbon(offsetY: end - start, thickness: thickness, bendWidth: (bendUntil ?? x2) - x1)
            .fill(.primary.opacity(0.15))
            .overlay {
                watts(value).font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                    .offset(y: bendUntil == nil ? 0 : (end - start) / 2)
            }
            .frame(width: width, height: thickness + abs(end - start))
            .position(x: (x1 + x2) / 2, y: (start + end) / 2)
    }

    /// The lower edge follows the same curve as the upper edge. Each stream
    /// keeps its thickness between endpoints, including small accessory loads.
    private nonisolated struct Ribbon: Shape {
        let offsetY: CGFloat
        let thickness: CGFloat
        let bendWidth: CGFloat

        func path(in rect: CGRect) -> Path {
            let a = max(0, -offsetY)
            let b = max(0, offsetY)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: a))
            let controlX = bendWidth / 2
            path.addCurve(to: CGPoint(x: bendWidth, y: b),
                          control1: CGPoint(x: controlX, y: a),
                          control2: CGPoint(x: controlX, y: b))
            path.addLine(to: CGPoint(x: rect.width, y: b))
            path.addLine(to: CGPoint(x: rect.width, y: b + thickness))
            path.addLine(to: CGPoint(x: bendWidth, y: b + thickness))
            path.addCurve(to: CGPoint(x: 0, y: a + thickness),
                          control1: CGPoint(x: controlX, y: b + thickness),
                          control2: CGPoint(x: controlX, y: a + thickness))
            path.closeSubpath()
            return path
        }
    }
}

#Preview {
    PowerSankeyView(flow: PowerFlow(adapter: 29.6, battery: -8.18, ports: [], processor: 18.9))
        .frame(width: 300)
}
