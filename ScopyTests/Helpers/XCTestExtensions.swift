import AppKit
import XCTest

/// Two simultaneous XCTest hosts have received the same name from AppKit.
/// Release the board with releaseGlobally() once its consumers have stopped.
@MainActor
func makeTestPasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("ScopyTests.\(UUID().uuidString)"))
}

/// Wait for an observable result. The timeout is a failure bound, never a success condition.
@MainActor
func waitForCondition(
    timeout: TimeInterval = 5,
    pollInterval: TimeInterval = 0.005,
    _ condition: @MainActor () async -> Bool,
    message: String = "Condition not met",
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while !(await condition()) {
        guard !Task.isCancelled, ContinuousClock.now < deadline else {
            XCTFail("\(message) within \(timeout) seconds", file: file, line: line)
            return
        }
        try? await Task.sleep(for: .seconds(pollInterval))
    }
}

/// Hold real work at a known point. Opening before arrival is safe and releases every caller.
@MainActor
final class TestGate {
    private(set) var entered = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func pauseFirst() async {
        guard entered == 0 else { return }
        await wait()
    }

    func waitForEntry(file: StaticString = #filePath, line: UInt = #line) async {
        await waitForCondition(pollInterval: 0.001, { entered > 0 },
                               message: "Work did not reach the gate", file: file, line: line)
    }

    func open() {
        isOpen = true
        let continuations = waiting
        waiting.removeAll()
        for continuation in continuations { continuation.resume() }
    }
}
