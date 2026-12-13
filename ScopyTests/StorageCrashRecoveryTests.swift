import AppKit
import Darwin
import XCTest
@testable import ScopyKit

/// What a crash or a second process can leave in a storage root, and how the next start handles
/// it: atomic-write siblings, aged managed temporaries, pending ingest envelopes, and the
/// cross-process writer lock.
@MainActor
final class StorageCrashRecoveryTests: XCTestCase {
    private var directories: [URL] = []
    private var stack: RealStack?

    override func tearDown() async throws {
        await stack?.tearDown()
        stack = nil
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
        directories.removeAll()
    }

    // MARK: - Atomic writes and temporaries

    func testWriteAtomicallyReplacesThroughAUniqueHiddenSiblingAndLeavesNothingBehind() throws {
        let directory = try makeTemporaryDirectory(prefix: "scopy-atomic-write")
        let target = directory.appendingPathComponent("\(UUID().uuidString).png")

        try StorageService.writeAtomically(Data([1, 2, 3]), to: target.path)
        try StorageService.writeAtomically(Data([4, 5]), to: target.path)

        XCTAssertEqual(try Data(contentsOf: target), Data([4, 5]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [target.lastPathComponent])

        // A directory in the way is reported, never removed, and the temporary sibling is gone.
        let blocked = directory.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertThrowsError(try StorageService.writeAtomically(Data([6]), to: blocked.path))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
            [target.lastPathComponent, "blocked"]
        )

        let id = UUID().uuidString
        XCTAssertEqual(StorageService.atomicWriteTarget(ofTemporaryName: ".\(id).png.\(UUID().uuidString).tmp"), "\(id).png")
        XCTAssertNil(StorageService.atomicWriteTarget(ofTemporaryName: "\(id).png.tmp"))
        XCTAssertNil(StorageService.atomicWriteTarget(ofTemporaryName: ".\(id).png.not-a-uuid.tmp"))
    }

    func testStaleSweepReclaimsAgedManagedTemporaryFilesOnly() throws {
        let directory = try makeTemporaryDirectory(prefix: "scopy-stale-temporaries")
        let now = Date()
        let id = UUID().uuidString
        let staleAtomic = directory.appendingPathComponent(".\(id).png.\(UUID().uuidString).tmp")
        let staleLegacy = directory.appendingPathComponent("\(id).png.tmp")
        let recentAtomic = directory.appendingPathComponent(".\(UUID().uuidString).png.\(UUID().uuidString).tmp")
        let unrelated = directory.appendingPathComponent("notes.tmp")
        for url in [staleAtomic, staleLegacy, recentAtomic, unrelated] {
            try Data([1]).write(to: url)
        }
        for url in [staleAtomic, staleLegacy, unrelated] {
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-(25 * 60 * 60))],
                ofItemAtPath: url.path
            )
        }

        let stale = StorageService.staleTransientContentFiles(
            externalStoragePath: directory.path,
            now: now,
            maximumAge: 24 * 60 * 60
        )

        XCTAssertEqual(
            Set(stale.map(\.lastPathComponent)),
            [staleAtomic.lastPathComponent, staleLegacy.lastPathComponent]
        )
    }

    /// A crash between writing an atomic sibling and renaming it leaves a hidden `.tmp` beside the
    /// payload. Orphan cleanup reclaims it only after the crash-recovery horizon, so a write that is
    /// still in flight keeps its sibling, and the referenced payload is untouched either way.
    func testOrphanCleanupReclaimsCrashedAtomicSiblingsButNotLiveOnes() async throws {
        let stack = try await RealStack.engine()
        self.stack = stack
        let storage = try XCTUnwrap(stack.storage)
        let payload = Data(repeating: 0x5A, count: ScopyThresholds.externalStorageBytes)
        let image = try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
            type: .image,
            plainText: "[Image]",
            payload: .data(payload),
            appBundleID: "com.test.crash",
            contentHash: "crash-\(UUID().uuidString)",
            sizeBytes: payload.count
        ))
        let content = URL(fileURLWithPath: storage.externalStorageDirectoryPath, isDirectory: true)
        let referenced = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: content.path).first { !$0.hasPrefix(".") }
        )
        let crashed = content.appendingPathComponent(".\(referenced).\(UUID().uuidString).tmp")
        let live = content.appendingPathComponent(".\(referenced).\(UUID().uuidString).tmp")
        try Data([1]).write(to: crashed)
        try Data([2]).write(to: live)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-(25 * 60 * 60))],
            ofItemAtPath: crashed.path
        )

        try await storage.cleanupOrphanedFiles()

        XCTAssertFalse(FileManager.default.fileExists(atPath: crashed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        let stored = try await storage.findByID(image.id)
        let survivor = try XCTUnwrap(stored)
        let loaded = await storage.loadPayloadData(for: survivor)
        XCTAssertEqual(loaded, payload)
    }

    // MARK: - Ingest spool replay

    /// Captures that reached the spool but not the database before a crash are committed by the
    /// next start in capture order with their capture times; a malformed envelope is quarantined
    /// and does not block them, and no pending, terminal or payload file is left behind.
    func testRestartReplaysCrashedSpoolWithCaptureTimesAndQuarantinesMalformedEnvelope() async throws {
        let stack = try await RealStack.service(start: false)
        self.stack = stack
        let ingest = stack.root.appendingPathComponent("ingest", isDirectory: true)
        try FileManager.default.createDirectory(at: ingest, withIntermediateDirectories: true)
        var expected: [(text: String, capturedAt: Date)] = []
        for index in 0..<2 {
            let text = "crashed capture \(index) \(UUID().uuidString)"
            let bytes = Data("<p>\(text)</p>".utf8)
            let envelopeURL = try IngestSpool.persistPendingEnvelope(
                for: ClipboardMonitor.RawClipboardData(
                    type: .html, plainText: text, rawData: bytes, appBundleID: nil, sizeBytes: bytes.count
                ),
                in: ingest
            )
            let envelope = try IngestSpool.loadValidatedEnvelope(
                from: envelopeURL, ingestDirectory: ingest, suffix: IngestSpool.pendingEnvelopeSuffix
            )
            expected.append((text, try XCTUnwrap(envelope.capturedAt)))
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let malformed = ingest.appendingPathComponent("\(UUID().uuidString)\(IngestSpool.pendingEnvelopeSuffix)")
        try Data("{".utf8).write(to: malformed)

        let service = try XCTUnwrap(stack.service)
        try await service.start()
        var replayed: [ClipboardItemDTO] = []
        await waitForConditionAsync(timeout: 5.0, pollInterval: 0.02) {
            replayed = (try? await service.fetchRecent(limit: 10, offset: 0)) ?? []
            return replayed.count >= expected.count
        }

        XCTAssertEqual(replayed.map(\.plainText), expected.reversed().map(\.text))
        for (item, capture) in zip(replayed, expected.reversed()) {
            XCTAssertEqual(item.createdAt.timeIntervalSince1970, capture.capturedAt.timeIntervalSince1970, accuracy: 0.001)
            XCTAssertEqual(item.lastUsedAt.timeIntervalSince1970, capture.capturedAt.timeIntervalSince1970, accuracy: 0.001)
        }
        await waitForConditionAsync(timeout: 2.0, pollInterval: 0.02) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: ingest.path)) ?? []
            return names.allSatisfy { $0.hasSuffix(".quarantine") }
        }
        let remaining = try FileManager.default.contentsOfDirectory(atPath: ingest.path)
        XCTAssertEqual(remaining.count, 1, "\(remaining)")
        XCTAssertTrue(remaining.first?.hasPrefix(malformed.lastPathComponent) ?? false, "\(remaining)")
    }

    // MARK: - Storage root lock

    /// Two independent open file descriptions stand in for two processes: `flock` must refuse the second.
    func testSecondOpenFileDescriptionCannotAcquire() throws {
        let root = try makeTemporaryDirectory(prefix: "StorageRootLockTests")
        let path = root.appendingPathComponent(StorageRootLock.lockFileName).path

        let first = try StorageRootLock.lockFile(atPath: path)
        XCTAssertThrowsError(try StorageRootLock.lockFile(atPath: path)) { error in
            XCTAssertEqual(error as? StorageRootLock.HeldByAnotherProcess, .init(rootPath: root.path))
        }

        close(first)
        let reacquired = try StorageRootLock.lockFile(atPath: path)
        close(reacquired)
    }

    /// One directory reached through a symbolic link is one in-process holder, not a second
    /// process: the lock stays held until the last spelling releases it.
    func testSymlinkedSpellingsOfOneRootShareTheInProcessHolder() throws {
        let base = try makeTemporaryDirectory(prefix: "StorageRootLockTests")
        let real = base.appendingPathComponent("real", isDirectory: true)
        let link = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let path = real.appendingPathComponent(StorageRootLock.lockFileName).path

        let first = try StorageRootLock.acquire(root: real)
        let second = try StorageRootLock.acquire(root: link)
        first.release()
        XCTAssertThrowsError(try StorageRootLock.lockFile(atPath: path), "The link holder still owns the lock") { error in
            XCTAssertTrue(error is StorageRootLock.HeldByAnotherProcess)
        }
        second.release()

        // Both holders released the descriptor, so another open file description can lock it.
        let reacquired = try StorageRootLock.lockFile(atPath: path)
        close(reacquired)
    }

    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }
}
