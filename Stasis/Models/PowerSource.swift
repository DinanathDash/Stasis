nonisolated enum PowerSource: Int, Codable, Sendable {
    // These values are persisted in local battery history.
    case battery = 1
    case acAdapter = 2
    case both = 3
}
