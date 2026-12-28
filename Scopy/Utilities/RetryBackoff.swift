/// The waits between attempts at an operation that may recover on its own: quick at first, then
/// every 30 seconds for as long as it takes.
struct RetryBackoff {
    private static let delays: [Duration] = [
        .milliseconds(100), .milliseconds(300), .seconds(1), .seconds(3), .seconds(10), .seconds(30)
    ]
    private var attempt = 0

    mutating func next() -> Duration {
        defer { attempt = min(attempt + 1, Self.delays.count - 1) }
        return Self.delays[attempt]
    }
}
