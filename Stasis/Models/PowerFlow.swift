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
