import SQLite3
import XCTest
@testable import ScopyKit

final class SQLiteSchemaTests: XCTestCase {
    /// A current `user_version` does not vouch for the tables: the search engine refuses a
    /// database that lost any table its queries, triggers, or counters need.
    func testEngineRejectsDatabaseMissingRequiredTables() async throws {
        let intact = SearchEngineImpl(dbPath: try makeMigratedDatabase())
        try await intact.open()
        await intact.close()

        for table in ["clipboard_items", "clipboard_fts", "clipboard_fts_trigram", "scopy_meta", "ingest_receipts"] {
            let path = try makeMigratedDatabase()
            let connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READWRITE)
            try connection.execute("DROP TABLE \(table)")
            connection.close()

            let engine = SearchEngineImpl(dbPath: path)
            do {
                try await engine.open()
                XCTFail("Opened a database without \(table)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("'\(table)'"), "\(table): \(error)")
            }
            await engine.close()
        }
    }

    /// A version-9 database (no `deleted_at`, full indexes, per-column counter triggers, drifted
    /// counters) upgrades to live-row partial indexes, the unified triggers, and exact counters.
    func testVersionNineDatabaseMigratesToSoftDeleteSchema() throws {
        let connection = try SQLiteConnection(path: try makeMigratedDatabase(), flags: SQLITE_OPEN_READWRITE)
        defer { connection.close() }
        try Self.downgradeToVersionNine(connection)
        try insertRow(connection, text: "live unpinned", pinned: false, size: 10)
        try insertRow(connection, text: "live pinned external", pinned: true, size: 30, storageRef: "/content/a.png")
        try connection.execute(
            "UPDATE scopy_meta SET item_count = 99, unpinned_count = 99, total_size_bytes = 99, external_size_bytes = 99"
        )

        try SQLiteMigrations.migrateIfNeeded(connection)

        XCTAssertEqual(try SQLiteMigrations.readUserVersion(connection), 10)
        XCTAssertEqual(try counters(connection), [2, 1, 40, 30], "The migration recounts instead of trusting drifted counters")
        XCTAssertEqual(
            try strings(connection, "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'scopy_meta_%' ORDER BY name"),
            ["scopy_meta_clipboard_ad", "scopy_meta_clipboard_ai", "scopy_meta_clipboard_au"]
        )
        for index in ["idx_recent_order", "idx_plain_text_bytes"] {
            let sql = try strings(connection, "SELECT sql FROM sqlite_master WHERE name = '\(index)'").first ?? ""
            XCTAssertTrue(sql.hasSuffix("WHERE deleted_at IS NULL"), "\(index): \(sql)")
        }
        XCTAssertEqual(try strings(connection, "SELECT name FROM sqlite_master WHERE name = 'idx_deleted_at'"), ["idx_deleted_at"])

        // A legacy trigger left behind would count this insert twice.
        try insertRow(connection, text: "after migration", pinned: false, size: 5)
        XCTAssertEqual(try counters(connection), [3, 2, 45, 30])
        try assertFTSIntegrity(connection)
    }

    /// Every transition that moves a row into or out of the live set, alone or together with a
    /// pin or size change, keeps each counter equal to a recount of the live rows.
    func testCounterTriggersTrackOnlyLiveRows() throws {
        let connection = try SQLiteConnection(path: try makeMigratedDatabase(), flags: SQLITE_OPEN_READWRITE)
        defer { connection.close() }
        let external = try insertRow(connection, text: "external", pinned: false, size: 10, storageRef: "/content/e.png")
        let pinned = try insertRow(connection, text: "pinned", pinned: true, size: 20)
        let plain = try insertRow(connection, text: "plain", pinned: false, size: 5)
        try assertCountersMatchLiveRows(connection, expected: [3, 2, 35, 10])

        let steps: [(String, String, [Int])] = [
            ("soft delete", "UPDATE clipboard_items SET deleted_at = 1 WHERE id = '\(external)'", [2, 1, 25, 0]),
            ("pin a deleted row", "UPDATE clipboard_items SET is_pinned = 1 WHERE id = '\(external)'", [2, 1, 25, 0]),
            ("resize a deleted row", "UPDATE clipboard_items SET size_bytes = 70 WHERE id = '\(external)'", [2, 1, 25, 0]),
            ("restore", "UPDATE clipboard_items SET deleted_at = NULL WHERE id = '\(external)'", [3, 1, 95, 70]),
            ("delete, pin, and resize at once",
             "UPDATE clipboard_items SET deleted_at = 2, is_pinned = 1, size_bytes = 50 WHERE id = '\(plain)'", [2, 0, 90, 70]),
            ("revive with a new size and pin state",
             "UPDATE clipboard_items SET deleted_at = NULL, is_pinned = 0, size_bytes = 7 WHERE id = '\(plain)'", [3, 1, 97, 70]),
            ("drop the external ref of a live row",
             "UPDATE clipboard_items SET storage_ref = NULL WHERE id = '\(external)'", [3, 1, 97, 0]),
            ("soft delete then purge",
             "UPDATE clipboard_items SET deleted_at = 3 WHERE id = '\(pinned)'; DELETE FROM clipboard_items WHERE deleted_at IS NOT NULL",
             [2, 1, 77, 0]),
            ("physically delete a live row", "DELETE FROM clipboard_items WHERE id = '\(plain)'", [1, 0, 70, 0]),
        ]
        for (name, sql, expected) in steps {
            try connection.execute(sql)
            try assertCountersMatchLiveRows(connection, expected: expected, name)
        }
    }

    /// Soft-deleted rows keep their FTS entries, so the external-content tables stay exactly in
    /// step with `clipboard_items`; the purge removes the entries through the delete triggers.
    func testFTSStaysInSyncThroughSoftDeleteAndPurge() throws {
        let connection = try SQLiteConnection(path: try makeMigratedDatabase(), flags: SQLITE_OPEN_READWRITE)
        defer { connection.close() }
        let deleted = try insertRow(connection, text: "zebra crossing", pinned: false, size: 14)
        try insertRow(connection, text: "zebra stripes", pinned: false, size: 13)

        try connection.execute("UPDATE clipboard_items SET deleted_at = 1 WHERE id = '\(deleted)'")
        try assertFTSIntegrity(connection)
        let liveMatch = """
            SELECT clipboard_items.id FROM clipboard_fts
            JOIN clipboard_items ON clipboard_items.rowid = clipboard_fts.rowid
            WHERE clipboard_fts MATCH 'zebra' AND clipboard_items.deleted_at IS NULL
            """
        XCTAssertEqual(try strings(connection, "SELECT rowid FROM clipboard_fts WHERE clipboard_fts MATCH 'crossing'").count, 1)
        XCTAssertEqual(try strings(connection, liveMatch).count, 1)

        try connection.execute("DELETE FROM clipboard_items WHERE deleted_at IS NOT NULL")
        try assertFTSIntegrity(connection)
        XCTAssertTrue(try strings(connection, "SELECT rowid FROM clipboard_fts WHERE clipboard_fts MATCH 'crossing'").isEmpty)
        XCTAssertTrue(try strings(connection, "SELECT rowid FROM clipboard_fts_trigram WHERE clipboard_fts_trigram MATCH 'cross'").isEmpty)
        try connection.execute("INSERT INTO clipboard_fts(clipboard_fts) VALUES('rebuild')")
        try assertFTSIntegrity(connection)
    }

    // MARK: - Helpers

    /// Recreates the version-9 shape on a migrated database: no `deleted_at`, full recency and
    /// text-length indexes, and the per-column counter triggers of versions 6 and 7.
    private static func downgradeToVersionNine(_ connection: SQLiteConnection) throws {
        for statement in [
            "DROP TRIGGER scopy_meta_clipboard_ai",
            "DROP TRIGGER scopy_meta_clipboard_ad",
            "DROP TRIGGER scopy_meta_clipboard_au",
            "DROP INDEX idx_deleted_at",
            "DROP INDEX idx_recent_order",
            "DROP INDEX idx_plain_text_bytes",
            "ALTER TABLE clipboard_items DROP COLUMN deleted_at",
            "CREATE INDEX idx_recent_order ON clipboard_items(is_pinned DESC, last_used_at DESC, id ASC)",
            "CREATE INDEX idx_plain_text_bytes ON clipboard_items(LENGTH(CAST(plain_text AS BLOB)))",
            """
            CREATE TRIGGER scopy_meta_clipboard_ai AFTER INSERT ON clipboard_items BEGIN
                UPDATE scopy_meta SET item_count = item_count + 1,
                    unpinned_count = unpinned_count + CASE WHEN NEW.is_pinned = 0 THEN 1 ELSE 0 END,
                    total_size_bytes = total_size_bytes + NEW.size_bytes WHERE id = 1;
            END
            """,
            """
            CREATE TRIGGER scopy_meta_clipboard_ad AFTER DELETE ON clipboard_items BEGIN
                UPDATE scopy_meta SET item_count = item_count - 1,
                    unpinned_count = unpinned_count - CASE WHEN OLD.is_pinned = 0 THEN 1 ELSE 0 END,
                    total_size_bytes = total_size_bytes - OLD.size_bytes WHERE id = 1;
            END
            """,
            """
            CREATE TRIGGER scopy_meta_clipboard_au_size AFTER UPDATE OF size_bytes ON clipboard_items
            WHEN OLD.size_bytes IS NOT NEW.size_bytes BEGIN
                UPDATE scopy_meta SET total_size_bytes = total_size_bytes + (NEW.size_bytes - OLD.size_bytes) WHERE id = 1;
            END
            """,
            """
            CREATE TRIGGER scopy_meta_clipboard_au_pinned AFTER UPDATE OF is_pinned ON clipboard_items
            WHEN OLD.is_pinned IS NOT NEW.is_pinned BEGIN
                UPDATE scopy_meta SET unpinned_count = unpinned_count
                    + (CASE WHEN NEW.is_pinned = 0 THEN 1 ELSE 0 END)
                    - (CASE WHEN OLD.is_pinned = 0 THEN 1 ELSE 0 END) WHERE id = 1;
            END
            """,
            """
            CREATE TRIGGER scopy_meta_clipboard_ai_external AFTER INSERT ON clipboard_items BEGIN
                UPDATE scopy_meta SET external_size_bytes = external_size_bytes
                    + CASE WHEN NEW.storage_ref IS NOT NULL AND NEW.storage_ref <> '' THEN NEW.size_bytes ELSE 0 END
                WHERE id = 1;
            END
            """,
            """
            CREATE TRIGGER scopy_meta_clipboard_ad_external AFTER DELETE ON clipboard_items BEGIN
                UPDATE scopy_meta SET external_size_bytes = external_size_bytes
                    - CASE WHEN OLD.storage_ref IS NOT NULL AND OLD.storage_ref <> '' THEN OLD.size_bytes ELSE 0 END
                WHERE id = 1;
            END
            """,
            "PRAGMA user_version = 9",
        ] {
            try connection.execute(statement)
        }
    }

    @discardableResult
    private func insertRow(
        _ connection: SQLiteConnection,
        text: String,
        pinned: Bool,
        size: Int,
        storageRef: String? = nil
    ) throws -> String {
        let id = UUID().uuidString
        let statement = try connection.prepare(
            """
            INSERT INTO clipboard_items
            (id, type, content_hash, plain_text, created_at, last_used_at, is_pinned, size_bytes, storage_ref)
            VALUES (?, 'text', ?, ?, 1, 1, ?, ?, ?)
            """
        )
        try statement.bindText(id, at: 1)
        try statement.bindText("hash-\(id)", at: 2)
        try statement.bindText(text, at: 3)
        try statement.bindInt(pinned ? 1 : 0, at: 4)
        try statement.bindInt(size, at: 5)
        try statement.bindText(storageRef, at: 6)
        _ = try statement.step()
        return id
    }

    /// item_count, unpinned_count, total_size_bytes, external_size_bytes.
    private func counters(_ connection: SQLiteConnection) throws -> [Int] {
        let statement = try connection.prepare(
            "SELECT item_count, unpinned_count, total_size_bytes, external_size_bytes FROM scopy_meta WHERE id = 1"
        )
        XCTAssertTrue(try statement.step())
        return (0..<4).map { statement.columnInt(Int32($0)) }
    }

    private func assertCountersMatchLiveRows(
        _ connection: SQLiteConnection,
        expected: [Int],
        _ step: String = "",
        line: UInt = #line
    ) throws {
        let recount = try connection.prepare(
            """
            SELECT COUNT(*),
                   COALESCE(SUM(is_pinned = 0), 0),
                   COALESCE(SUM(size_bytes), 0),
                   COALESCE(SUM(CASE WHEN storage_ref IS NOT NULL AND storage_ref <> '' THEN size_bytes ELSE 0 END), 0)
            FROM clipboard_items WHERE deleted_at IS NULL
            """
        )
        XCTAssertTrue(try recount.step())
        let live = (0..<4).map { recount.columnInt(Int32($0)) }
        XCTAssertEqual(live, expected, "recount after \(step)", line: line)
        XCTAssertEqual(try counters(connection), live, "counters after \(step)", line: line)
    }

    /// `rank = 1` also compares each FTS index with its external content table.
    private func assertFTSIntegrity(_ connection: SQLiteConnection) throws {
        try connection.execute("INSERT INTO clipboard_fts(clipboard_fts, rank) VALUES('integrity-check', 1)")
        try connection.execute("INSERT INTO clipboard_fts_trigram(clipboard_fts_trigram, rank) VALUES('integrity-check', 1)")
    }

    private func strings(_ connection: SQLiteConnection, _ sql: String) throws -> [String] {
        let statement = try connection.prepare(sql)
        var values: [String] = []
        while try statement.step() {
            values.append(statement.columnText(0) ?? "")
        }
        return values
    }

    private func makeMigratedDatabase() throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-schema-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("clipboard.db").path

        let connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { connection.close() }
        try SQLiteMigrations.migrateIfNeeded(connection)
        return path
    }
}
