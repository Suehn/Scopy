import SQLite3
import XCTest
@testable import ScopyKit

/// The SQLite layer under the repository: bound values round-trip exactly, and the known data
/// version never hides a commit written by another connection.
@MainActor
final class SQLitePersistenceTests: XCTestCase {
    // MARK: - SQLite Text Fidelity

    /// Text bound with a `-1` length uses C-string semantics, which silently truncates anything a
    /// clipboard capture happens to contain past the first NUL. Storage must round-trip the bytes it
    /// was given.

    func testTextBindingRoundTripsEmbeddedNULAndEmptyStrings() throws {
        let connection = try SQLiteConnection(
            path: ":memory:",
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        )
        defer { connection.close() }

        try connection.execute("CREATE TABLE text_fidelity (value TEXT)")

        let values = [
            "a\u{0}b",
            "\u{0}leading",
            "trailing\u{0}",
            "",
            "plain ascii",
            "多字节\u{0}文本",
            "emoji 🧪\u{0}tail"
        ]

        let insert = try connection.prepare("INSERT INTO text_fidelity (value) VALUES (?)")
        for value in values {
            insert.reset()
            try insert.bindText(value, at: 1)
            XCTAssertFalse(try insert.step())
        }

        let select = try connection.prepare("SELECT value FROM text_fidelity ORDER BY rowid")
        var readBack: [String] = []
        while try select.step() {
            readBack.append(select.columnText(0) ?? "<null>")
        }

        XCTAssertEqual(readBack, values)
        XCTAssertEqual(readBack.first?.unicodeScalars.count, 3)
    }

    func testNullTextStaysDistinctFromEmptyText() throws {
        let connection = try SQLiteConnection(
            path: ":memory:",
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        )
        defer { connection.close() }

        try connection.execute("CREATE TABLE text_nullability (value TEXT)")
        let insert = try connection.prepare("INSERT INTO text_nullability (value) VALUES (?)")
        try insert.bindText(nil, at: 1)
        XCTAssertFalse(try insert.step())
        insert.reset()
        try insert.bindText("", at: 1)
        XCTAssertFalse(try insert.step())

        let select = try connection.prepare("SELECT value FROM text_nullability ORDER BY rowid")
        XCTAssertTrue(try select.step())
        XCTAssertNil(select.columnText(0))
        XCTAssertTrue(try select.step())
        XCTAssertEqual(select.columnText(0), "")
    }

    // MARK: - SQLite Integer Width

    func testSwiftIntBindingAndReadingPreserveLargeOrdinaryAndNullableValues() throws {
        let connection = try SQLiteConnection(
            path: ":memory:",
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        )
        defer { connection.close() }

        try connection.execute(
            "CREATE TABLE integer_width (required_value INTEGER NOT NULL, optional_value INTEGER)"
        )

        let justAboveInt32 = Int(Int32.max) + 1
        let fiveGiB = 5 * 1024 * 1024 * 1024
        let rows: [(Int, Int?)] = [
            (0, nil),
            (1, 50),
            (Int(Int32.max), justAboveInt32),
            (justAboveInt32, fiveGiB),
            (fiveGiB, Int.max)
        ]

        let insert = try connection.prepare(
            "INSERT INTO integer_width (required_value, optional_value) VALUES (?, ?)"
        )
        for row in rows {
            insert.reset()
            try insert.bindInt(row.0, at: 1)
            if let optionalValue = row.1 {
                try insert.bindInt(optionalValue, at: 2)
            } else {
                try insert.bindNull(2)
            }
            XCTAssertFalse(try insert.step())
        }

        let select = try connection.prepare(
            "SELECT required_value, optional_value FROM integer_width ORDER BY rowid"
        )
        for expected in rows {
            XCTAssertTrue(try select.step())
            XCTAssertEqual(select.columnInt(0), expected.0)
            XCTAssertEqual(select.columnIntOptional(1), expected.1)
        }
        XCTAssertFalse(try select.step())
    }

    // MARK: - Known Data Version External Write

    func testInternalMutationDoesNotSwallowUnobservedExternalCommits() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-known-dataversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()

        func makeTextContent(_ text: String) -> ClipboardMonitor.ClipboardContent {
            ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: text,
                payload: .none,
                appBundleID: "com.test.app",
                contentHash: "\(text)-\(UUID().uuidString)",
                sizeBytes: text.utf8.count
            )
        }

        let apple = try await storage.upsertItem(makeTextContent("apple"))

        let search = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
        try await search.open()

        _ = try await search.search(request: SearchRequest(query: "apple", mode: .fuzzy, limit: 10, offset: 0))
        #if DEBUG
        let health = await search.debugFullIndexHealth()
        XCTAssertTrue(health.isBuilt)
        #endif

        // Simulate an "external" DB write: a second storage writes the row, so its commit never
        // reaches the engine's journal.
        let external = StorageService(databasePath: dbPath)
        try await external.open()
        let banana = try await external.upsertItem(makeTextContent("banana"))
        await external.close()

        // Now perform a normal internal mutation that *is* journaled. Applying it must not swallow
        // the prior unobserved commit and keep a stale in-memory full index (missing "banana").
        _ = try await storage.upsertItem(makeTextContent("cherry"))

        let result = try await search.search(request: SearchRequest(query: "banana", mode: .fuzzy, limit: 10, offset: 0))
        XCTAssertTrue(result.items.contains { $0.id == banana.id })

        // Make sure the existing item is still searchable too (basic sanity).
        let sanity = try await search.search(request: SearchRequest(query: "apple", mode: .fuzzy, limit: 10, offset: 0))
        XCTAssertTrue(sanity.items.contains { $0.id == apple.id })

        await search.close()
        await storage.close()
    }
}
