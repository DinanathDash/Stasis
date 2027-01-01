import SwiftUI

struct PowerSankeyView: View {
    let flow: PowerFlow?
    var showPorts = true
    var outputIcons: [String] = []
    var precise = false

    private enum Layout {
        static let nodeWidth: CGFloat = 60
        static let gap: CGFloat = 5
        static let spacerHeight: CGFloat = 20
        static let largeNodeHeight: CGFloat = 100
        static let viewHeight: CGFloat = 125
        static let flowOpacity: Double = 0.15
    }

    var body: some View {
        VStack(spacing: 7) {
            if let flow {
                let inputs = Array(flow.inputs.reversed())
                let outputs = flow.outputs.filter {
                    showPorts || $0.endpoint == .mac || $0.endpoint == .battery
                }.sorted { $0.endpoint == .battery && $1.endpoint != .battery }
                ZStack {
                    if inputs.count > 1 && outputs.count > 1 {
                        // Merge before splitting. There is no measurement attributing
                        // a particular port to just the battery or just the charger.
                        HStack(spacing: 0) {
                            ribbons(inputs, merging: true, labels: false)
                            ribbons(outputs, merging: false, labels: false)
                        }
                    } else {
                        let merge = inputs.count > 1
                        ribbons(merge ? inputs : outputs, merging: merge, labels: true)
                    }
                    HStack {
                        nodes(inputs, left: true, oppositeCount: outputs.count)
                        Spacer()
                        nodes(outputs, left: false, oppositeCount: inputs.count)
                    }
                }
                .frame(height: Layout.viewHeight)
                breakdown(flow)
            } else {
                Label("Power readings unavailable", systemImage: "bolt.slash")
                    .foregroundStyle(.secondary)
                    .frame(height: Layout.viewHeight)
                Color.clear.frame(height: 15)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func icon(_ endpoint: PowerFlow.Endpoint, left: Bool) -> String {
        switch endpoint {
        case .adapter: left && (flow?.outputs.contains { $0.endpoint == .battery } ?? false) ? "bolt.fill" : "powerplug.fill"
        case .battery: left ? "battery.100" : "battery.100.bolt"
        case .mac: "laptopcomputer"
        case .port(let index): outputIcons.indices.contains(index) ? outputIcons[index] : "cable.connector"
        case .ports: "HubIcon"
        }
    }

    private func spacing(_ count: Int) -> CGFloat {
        count > 3 ? 8 : Layout.spacerHeight
    }

    private func nodes(_ streams: [PowerFlow.Stream], left: Bool, oppositeCount: Int) -> some View {
        VStack(spacing: spacing(streams.count)) {
            ForEach(streams.indices, id: \.self) { i in
                let stream = streams[i]
                NodeView(icon: icon(stream.endpoint, left: left),
                         value: oppositeCount > 1 ? stream.watts : nil,
                         isLeftSide: left, showTwoDecimalPlaces: precise)
            }
        }
        .frame(height: streams.count == 1 && oppositeCount > 1 ? Layout.largeNodeHeight : Layout.viewHeight)
    }

    /// Keep Stasis's full-height outer ends. Only the shared end of a split
    /// or merge is divided by wattage, so small flows still have room for labels.
    private func ribbons(_ streams: [PowerFlow.Stream], merging: Bool, labels: Bool) -> some View {
        GeometryReader { geo in
            let count = streams.count
            let gap = spacing(count)
            let h = geo.size.height
            let outer = (h - CGFloat(count - 1) * gap) / CGFloat(count)
            let shared = count == 1 ? h : Layout.largeNodeHeight
            let total = streams.reduce(0) { $0 + $1.watts }
            let inset = Layout.nodeWidth + Layout.gap
            let x1 = labels || merging ? inset : 0
            let x2 = geo.size.width - (labels || !merging ? inset : 0)
            ForEach(streams.indices, id: \.self) { i in
                let preceding = streams.prefix(i).reduce(0) { $0 + $1.watts }
                let start = (h - shared) / 2 + shared * preceding / total
                let end = start + shared * streams[i].watts / total
                let top = CGFloat(i) * (outer + gap)
                let bottom = top + outer
                let leftY = merging ? top : start
                let rightY = merging ? start : top
                let leftBottom = merging ? bottom : end
                let rightBottom = merging ? end : bottom
                Canvas { context, _ in
                    drawTube(context: context,
                             topLeft: CGPoint(x: x1, y: leftY),
                             bottomLeft: CGPoint(x: x1, y: leftBottom),
                             topRight: CGPoint(x: x2, y: rightY),
                             bottomRight: CGPoint(x: x2, y: rightBottom))
                }
                if labels {
                    let left = (leftY + leftBottom) / 2
                    let right = (rightY + rightBottom) / 2
                    // On crowded splits, follow the cubic toward the wider,
                    // separated ends so adjacent small labels do not touch.
                    let t = count > 2 ? 0.68 : 0.5
                    let x = 1.5 * t - 1.5 * t * t + t * t * t
                    let y = t * t * (3 - 2 * t)
                    let slope = 6 * t * (1 - t) / (1.5 - 3 * t + 3 * t * t)
                    PowerLabel(power: streams[i].watts, showTwoDecimalPlaces: precise)
                        .scaleEffect(count > 2 ? 0.9 : 1)
                        .rotationEffect(.radians(atan2(slope * (right - left), x2 - x1)))
                        .position(x: x1 + (x2 - x1) * x, y: left + (right - left) * y)
                }
            }
        }
    }

    private func breakdown(_ flow: PowerFlow) -> some View {
        HStack(spacing: 5) {
            if let cpu = flow.processor, let other = flow.other {
                Image(systemName: "cpu").foregroundStyle(.teal)
                Text("CPU")
                Text("\(PowerValueFormatter.string(from: cpu, showTwoDecimalPlaces: precise)) W")
                Text("·")
                Text("Other")
                Text("\(PowerValueFormatter.string(from: other, showTwoDecimalPlaces: precise)) W")
            } else {
                Text("CPU power unavailable")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(height: 15)
    }

    /// Draws a unified curved "tube" between four specific corners
    private func drawTube(
        context: GraphicsContext,
        topLeft: CGPoint,
        bottomLeft: CGPoint,
        topRight: CGPoint,
        bottomRight: CGPoint
    ) {
        let controlX = topLeft.x + (topRight.x - topLeft.x) * 0.5

        let path = Path { p in
            p.move(to: topLeft)
            p.addCurve(
                to: topRight,
                control1: CGPoint(x: controlX, y: topLeft.y),
                control2: CGPoint(x: controlX, y: topRight.y)
            )
            p.addLine(to: bottomRight)
            p.addCurve(
                to: bottomLeft,
                control1: CGPoint(x: controlX, y: bottomRight.y),
                control2: CGPoint(x: controlX, y: bottomLeft.y)
            )
            p.closeSubpath()
        }

        context.fill(
            path,
            with: .color(Color.primary.opacity(Layout.flowOpacity))
        )
    }
}

struct PowerLabel: View {
    let power: Double
    var showTwoDecimalPlaces: Bool = false

    var body: some View {
        let formattedPower = PowerValueFormatter.string(
            from: power,
            showTwoDecimalPlaces: showTwoDecimalPlaces
        )
        Text("\(formattedPower) W")
            .font(.system(size: 13, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }
}

struct NodeView: View {
    let icon: String
    let value: Double?
    let isLeftSide: Bool
    var showTwoDecimalPlaces: Bool = false
    let cornerRadius: CGFloat = 16.0

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isLeftSide ? cornerRadius : 0,
            bottomLeadingRadius: isLeftSide ? cornerRadius : 0,
            bottomTrailingRadius: isLeftSide ? 0 : cornerRadius,
            topTrailingRadius: isLeftSide ? 0 : cornerRadius,
            style: .continuous
        )
        ZStack {
            shape
                .fill(Color.primary.opacity(0.05))
                .overlay(
                    shape
                        .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1)
                )
                .frame(width: 60)

            VStack(spacing: 4) {
                if icon == "HubIcon" {
                    Image("HubIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 28)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                if let value {
                    let formattedPower = PowerValueFormatter.string(
                        from: value,
                        showTwoDecimalPlaces: showTwoDecimalPlaces
                    )
                    Text("\(formattedPower) W")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

#Preview {
    VStack {
        ForEach([0.0, 17, -8, -15], id: \.self) { battery in
            PowerSankeyView(flow: PowerFlow(adapter: battery == -8 ? 0 : 30, battery: battery,
                                            ports: battery == 17 ? [3, 2] : [], processor: 4))
        }
    }.frame(width: 300)
}
