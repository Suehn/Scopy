import Foundation
import SQLite3
import XCTest
@testable import ScopyKit

enum TestFixture {
    struct HistoryRow {
        let id: UUID
        let text: String
        var note: String?
        let app: String
        var type: ClipboardItemType = .text
        let t: TimeInterval
        var pinned = false
    }

    /// Install pre-existing history before opening any readers. Migrations, indexes and
    /// counters are production SQLite's. Live captures and mutations must go through the service.
    static func seedHistory(_ rows: [HistoryRow], at path: String) throws {
        let connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { connection.close() }
        try SQLiteMigrations.migrateIfNeeded(connection)
        try connection.execute("BEGIN")
        do {
            let insert = try connection.prepare(
                """
                INSERT INTO clipboard_items
                    (id, type, content_hash, plain_text, note, app_bundle_id, created_at, last_used_at,
                     use_count, is_pinned, size_bytes)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
                """
            )
            for row in rows {
                insert.reset()
                try insert.bindText(row.id.uuidString, at: 1)
                try insert.bindText(row.type.rawValue, at: 2)
                try insert.bindText("fixture-\(row.id.uuidString)", at: 3)
                try insert.bindText(row.text, at: 4)
                try insert.bindText(row.note, at: 5)
                try insert.bindText(row.app, at: 6)
                try insert.bindDouble(row.t, at: 7)
                try insert.bindDouble(row.t, at: 8)
                try insert.bindInt(row.pinned ? 1 : 0, at: 9)
                try insert.bindInt(row.text.utf8.count, at: 10)
                XCTAssertFalse(try insert.step())
            }
        }
        try connection.execute("COMMIT")
    }

    enum Error: Swift.Error, CustomStringConvertible {
        case missing(String, bundlePath: String)

        var description: String {
            switch self {
            case let .missing(relativePath, bundlePath):
                return "Missing test fixture '\(relativePath)' in \(bundlePath)"
            }
        }
    }

    static func data(_ relativePath: String) throws -> Data {
        try Data(contentsOf: url(relativePath), options: [.mappedIfSafe])
    }

    static func url(_ relativePath: String) throws -> URL {
        let bundle = Bundle(for: BundleToken.self)
        let path = relativePath as NSString
        let filename = path.lastPathComponent as NSString
        let pathExtension = filename.pathExtension
        let resourceName = filename.deletingPathExtension
        let subdirectory = path.deletingLastPathComponent
        let normalizedSubdirectory = subdirectory == "." || subdirectory.isEmpty
            ? nil
            : subdirectory

        // Xcode may preserve a resource subdirectory or flatten its files depending on how the
        // project is generated. Support both layouts while keeping all reads inside DerivedData;
        // reading fixtures through #filePath can block XCTest on macOS Documents TCC/file
        // coordination before the test body starts.
        let candidates = [
            bundle.url(
                forResource: resourceName,
                withExtension: pathExtension.isEmpty ? nil : pathExtension,
                subdirectory: normalizedSubdirectory
            ),
            bundle.url(
                forResource: resourceName,
                withExtension: pathExtension.isEmpty ? nil : pathExtension
            )
        ]

        guard let resolved = candidates.compactMap({ $0 }).first else {
            throw Error.missing(relativePath, bundlePath: bundle.bundlePath)
        }
        return resolved
    }

    private final class BundleToken {}
}
