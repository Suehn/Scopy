import Foundation

/// Reads that wait for a file's volume. Swift's shared task pool has one thread per core, so a few
/// reads from a volume that has stopped answering would hold up every other task in the app; a
/// dispatch queue adds threads while its threads are blocked.
public enum BlockingFileIO {
    public static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }
}
