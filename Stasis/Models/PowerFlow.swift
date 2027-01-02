import Foundation

/// A single power balance. Battery watts are signed (+ charging).
/// Mac load is the residual, including conversion losses.
struct PowerFlow {
    enum Endpoint: Equatable {
        case adapter, battery, mac, port(Int), ports
    }

    struct Stream: Equatable {
        let endpoint: Endpoint
        let watts: Double
    }

    let inputs: [Stream]
    let outputs: [Stream]
    let mac: Double
    let processor: Double?
    var other: Double? { processor.map { mac - $0 } }

    init?(adapter: Double, battery: Double, ports: [Double], processor: Double?) {
        guard adapter.isFinite, adapter >= 0, battery.isFinite,
              ports.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        let load = adapter - battery
        let exported = ports.reduce(0, +)
        guard load.isFinite, load > exported else { return nil }

        var sources = [Stream]()
        if adapter > 0 { sources.append(Stream(endpoint: .adapter, watts: adapter)) }
        if battery < 0 { sources.append(Stream(endpoint: .battery, watts: -battery)) }
        inputs = sources

        // Always subtract exports, even when port visualization is hidden.
        mac = load - exported
        self.processor = processor.flatMap { $0 > 0 && $0 <= load - exported ? $0 : nil }
        var sinks = [Stream(endpoint: .mac, watts: mac)]
        if battery > 0 { sinks.append(Stream(endpoint: .battery, watts: battery)) }
        let active = ports.enumerated().filter { $0.element > 0 }
        if active.count <= 2 {
            sinks += active.map { Stream(endpoint: .port($0.offset), watts: $0.element) }
        } else {
            sinks.append(Stream(endpoint: .ports, watts: exported))
        }
        outputs = sinks
    }
}

extension PowerFlow {
    struct Band {
        let height: CGFloat
        let midY: CGFloat
        let packedY: CGFloat

        /// Center a contiguous set of streams between its outermost edges.
        static func group(_ bands: [Band]) -> Band {
            guard let first = bands.first, let last = bands.last else {
                return Band(height: 0, midY: 0, packedY: 0)
            }
            let top = first.midY - first.height / 2
            let bottom = last.midY + last.height / 2
            let packedTop = first.packedY - first.height / 2
            let packedBottom = last.packedY + last.height / 2
            return Band(height: packedBottom - packedTop, midY: (top + bottom) / 2,
                        packedY: (packedTop + packedBottom) / 2)
        }
    }

    static func diagramHeight(rows: Int, minimum: CGFloat) -> CGFloat {
        max(minimum, CGFloat(rows) * 38)
    }

    /// Reserve just enough height for small loads to fit an icon and label.
    /// Divide the remainder among unconstrained streams by measured wattage.
    static func bands(watts: [Double], height: CGFloat, gap: CGFloat) -> [Band] {
        guard !watts.isEmpty else { return [] }
        let available = height - CGFloat(watts.count - 1) * gap
        var remaining = available
        let minimum = min(26, available / CGFloat(watts.count))
        // Preserve a visible gutter even where several streams share a node.
        let packedGap = min(3, gap)
        let inset = CGFloat(watts.count - 1) * (gap - packedGap) / 2
        var sizes = Array(repeating: 0.0, count: watts.count)
        let order = watts.indices.sorted { watts[$0] < watts[$1] }
        for (index, i) in order.enumerated() {
            let total = order[index...].reduce(0.0) { $0 + watts[$1] }
            sizes[i] = max(minimum, remaining * (watts[i] / total))
            remaining -= sizes[i]
        }
        var y = 0.0
        return sizes.enumerated().map { index, size in
            defer { y += size }
            return Band(height: size, midY: y + size / 2 + CGFloat(index) * gap,
                        packedY: y + size / 2 + inset + CGFloat(index) * packedGap)
        }
    }
}
