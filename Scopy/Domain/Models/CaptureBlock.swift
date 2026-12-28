import Foundation

/// Why captured content is waiting instead of being saved.
public struct CaptureBlock: Equatable, Sendable {
    public enum Reason: Sendable {
        /// An item already on disk cannot be read back.
        case unreadableItem
        /// New content cannot be written to disk or the database; it is kept and retried.
        case unwritableStorage
    }

    public let reason: Reason
    /// The waiting content has reached its limit, so new copies are not read until some is saved.
    public let isPaused: Bool

    public init(reason: Reason, isPaused: Bool) {
        self.reason = reason
        self.isPaused = isPaused
    }
}
