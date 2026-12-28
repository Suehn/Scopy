import Foundation

enum SQLiteMigrations {
    static let currentUserVersion: Int32 = 10

    static func migrateIfNeeded(_ connection: SQLiteConnection) throws {
        let userVersion = try readUserVersion(connection)
        if userVersion >= currentUserVersion {
            return
        }

        // Baseline schema (idempotent).
        try createTables(connection)
        try createIndexes(connection)
        if userVersion < 3 {
            try addColumnIfNeeded(connection, table: "clipboard_items", column: "note", type: "TEXT")
            try addColumnIfNeeded(connection, table: "clipboard_items", column: "file_size_bytes", type: "INTEGER")
            try rebuildFTS(connection)
        } else {
            try setupFTS(connection)
        }
        if userVersion < 4 {
            try setupTrigramFTS(connection)
        }
        if userVersion < 5 {
            try setupMetaTable(connection)
        }
        if userVersion < 6 {
            try setupMetaCounters(connection)
        }
        if userVersion < 7 {
            try setupMetaExternalSizeCounter(connection)
        }
        if userVersion < 8 {
            try setupIngestReceipts(connection)
        }
        // Version 9 added `idx_plain_text_bytes`; version 10 rebuilds it as a live-row partial
        // index together with the soft-delete column, so a v8 database skips the v9 build.
        if userVersion < 10 {
            try setupSoftDelete(connection)
        }

        try connection.execute("PRAGMA user_version = \(currentUserVersion)")
    }

    static func readUserVersion(_ connection: SQLiteConnection) throws -> Int32 {
        let stmt = try connection.prepare("PRAGMA user_version")
        guard try stmt.step() else { return 0 }
        return Int32(stmt.columnInt(0))
    }

    private static func createTables(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE TABLE IF NOT EXISTS clipboard_items (
                id TEXT PRIMARY KEY,
                type TEXT NOT NULL,
                content_hash TEXT NOT NULL,
                plain_text TEXT,
                app_bundle_id TEXT,
                created_at REAL NOT NULL,
                last_used_at REAL NOT NULL,
                use_count INTEGER DEFAULT 1,
                is_pinned INTEGER DEFAULT 0,
                size_bytes INTEGER NOT NULL,
                storage_ref TEXT,
                raw_data BLOB,
                note TEXT,
                file_size_bytes INTEGER,
                deleted_at REAL
            )
            """
        )
    }

    /// Soft delete: `deleted_at` is NULL for a live row and the deletion time (epoch seconds) for a
    /// row that stays in the table until its undo window ends and a purge removes it. Live reads
    /// filter `deleted_at IS NULL`; the FTS tables keep every row, so their external-content
    /// integrity holds and the physical purge removes the FTS entries through the delete triggers.
    private static func setupSoftDelete(_ connection: SQLiteConnection) throws {
        try addColumnIfNeeded(connection, table: "clipboard_items", column: "deleted_at", type: "REAL")
        try connection.execute(
            "CREATE INDEX IF NOT EXISTS idx_deleted_at ON clipboard_items(deleted_at) WHERE deleted_at IS NOT NULL"
        )
        // Live-row partial indexes stay index-only for the recency scans and corpus metrics: the
        // queries repeat the `deleted_at IS NULL` predicate, which the index already guarantees.
        // The expression must stay byte-identical to the one in SearchReadStore.corpusMetrics.
        try connection.execute("DROP INDEX IF EXISTS idx_recent_order")
        try connection.execute(
            """
            CREATE INDEX idx_recent_order ON clipboard_items(is_pinned DESC, last_used_at DESC, id ASC)
            WHERE deleted_at IS NULL
            """
        )
        try connection.execute("DROP INDEX IF EXISTS idx_plain_text_bytes")
        try connection.execute(
            """
            CREATE INDEX idx_plain_text_bytes ON clipboard_items(LENGTH(CAST(plain_text AS BLOB)))
            WHERE deleted_at IS NULL
            """
        )
        try setupLiveCounterTriggers(connection)
    }

    /// The `scopy_meta` counters describe live rows only. One trigger per statement kind removes
    /// the old row's live contribution and adds the new row's, so soft delete, restore, recopy
    /// revival, pin, and size changes, alone or together, keep every counter exact. A purge of a
    /// soft-deleted row contributes nothing. Triggers must NOT touch mutation_seq (bumped exactly
    /// once per commit in code).
    private static func setupLiveCounterTriggers(_ connection: SQLiteConnection) throws {
        for legacy in [
            "scopy_meta_clipboard_ai", "scopy_meta_clipboard_ad",
            "scopy_meta_clipboard_au_size", "scopy_meta_clipboard_au_pinned",
            "scopy_meta_clipboard_ai_external", "scopy_meta_clipboard_ad_external",
            "scopy_meta_clipboard_au_external", "scopy_meta_clipboard_au",
        ] {
            try connection.execute("DROP TRIGGER IF EXISTS \(legacy)")
        }

        let external = { (row: String) in
            "CASE WHEN \(row).storage_ref IS NOT NULL AND \(row).storage_ref <> '' THEN \(row).size_bytes ELSE 0 END"
        }
        try connection.execute(
            """
            CREATE TRIGGER scopy_meta_clipboard_ai
            AFTER INSERT ON clipboard_items
            WHEN NEW.deleted_at IS NULL
            BEGIN
                UPDATE scopy_meta
                SET item_count = item_count + 1,
                    unpinned_count = unpinned_count + CASE WHEN NEW.is_pinned = 0 THEN 1 ELSE 0 END,
                    total_size_bytes = total_size_bytes + NEW.size_bytes,
                    external_size_bytes = external_size_bytes + \(external("NEW"))
                WHERE id = 1;
            END
            """
        )
        try connection.execute(
            """
            CREATE TRIGGER scopy_meta_clipboard_ad
            AFTER DELETE ON clipboard_items
            WHEN OLD.deleted_at IS NULL
            BEGIN
                UPDATE scopy_meta
                SET item_count = item_count - 1,
                    unpinned_count = unpinned_count - CASE WHEN OLD.is_pinned = 0 THEN 1 ELSE 0 END,
                    total_size_bytes = total_size_bytes - OLD.size_bytes,
                    external_size_bytes = external_size_bytes - \(external("OLD"))
                WHERE id = 1;
            END
            """
        )
        try connection.execute(
            """
            CREATE TRIGGER scopy_meta_clipboard_au
            AFTER UPDATE OF deleted_at, is_pinned, size_bytes, storage_ref ON clipboard_items
            BEGIN
                UPDATE scopy_meta
                SET item_count = item_count
                        - CASE WHEN OLD.deleted_at IS NULL THEN 1 ELSE 0 END
                        + CASE WHEN NEW.deleted_at IS NULL THEN 1 ELSE 0 END,
                    unpinned_count = unpinned_count
                        - CASE WHEN OLD.deleted_at IS NULL AND OLD.is_pinned = 0 THEN 1 ELSE 0 END
                        + CASE WHEN NEW.deleted_at IS NULL AND NEW.is_pinned = 0 THEN 1 ELSE 0 END,
                    total_size_bytes = total_size_bytes
                        - CASE WHEN OLD.deleted_at IS NULL THEN OLD.size_bytes ELSE 0 END
                        + CASE WHEN NEW.deleted_at IS NULL THEN NEW.size_bytes ELSE 0 END,
                    external_size_bytes = external_size_bytes
                        - CASE WHEN OLD.deleted_at IS NULL THEN \(external("OLD")) ELSE 0 END
                        + CASE WHEN NEW.deleted_at IS NULL THEN \(external("NEW")) ELSE 0 END
                WHERE id = 1;
            END
            """
        )

        // Recount once (O(n)) so an upgraded database starts from exact live totals.
        try connection.execute(
            """
            UPDATE scopy_meta
            SET item_count = (SELECT COUNT(*) FROM clipboard_items WHERE deleted_at IS NULL),
                unpinned_count = (
                    SELECT COUNT(*) FROM clipboard_items WHERE deleted_at IS NULL AND is_pinned = 0
                ),
                total_size_bytes = COALESCE(
                    (SELECT SUM(size_bytes) FROM clipboard_items WHERE deleted_at IS NULL), 0
                ),
                external_size_bytes = COALESCE(
                    (
                        SELECT SUM(size_bytes) FROM clipboard_items
                        WHERE deleted_at IS NULL AND storage_ref IS NOT NULL AND storage_ref <> ''
                    ),
                    0
                )
            WHERE id = 1
            """
        )
    }

    private static func setupIngestReceipts(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE TABLE IF NOT EXISTS ingest_receipts (
                ingest_id TEXT PRIMARY KEY,
                item_id TEXT NOT NULL,
                committed_at REAL NOT NULL
            )
            """
        )
        try connection.execute(
            "CREATE INDEX IF NOT EXISTS idx_ingest_receipts_committed_at ON ingest_receipts(committed_at)"
        )
    }

    private static func setupMetaTable(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE TABLE IF NOT EXISTS scopy_meta (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                mutation_seq INTEGER NOT NULL DEFAULT 0
            )
            """
        )
        try connection.execute("INSERT OR IGNORE INTO scopy_meta (id, mutation_seq) VALUES (1, 0)")
    }

    /// Counter columns only; `setupLiveCounterTriggers` (version 10) installs their triggers and
    /// recounts them, and runs for every database that predates these columns.
    private static func setupMetaCounters(_ connection: SQLiteConnection) throws {
        try addColumnIfNeeded(connection, table: "scopy_meta", column: "item_count", type: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfNeeded(connection, table: "scopy_meta", column: "unpinned_count", type: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfNeeded(connection, table: "scopy_meta", column: "total_size_bytes", type: "INTEGER NOT NULL DEFAULT 0")
    }

    private static func setupMetaExternalSizeCounter(_ connection: SQLiteConnection) throws {
        try addColumnIfNeeded(connection, table: "scopy_meta", column: "external_size_bytes", type: "INTEGER NOT NULL DEFAULT 0")
    }

    private static func createIndexes(_ connection: SQLiteConnection) throws {
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_created_at ON clipboard_items(created_at DESC)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_last_used_at ON clipboard_items(last_used_at DESC)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_pinned ON clipboard_items(is_pinned DESC, last_used_at DESC)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_content_hash ON clipboard_items(content_hash)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_type ON clipboard_items(type)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_app ON clipboard_items(app_bundle_id)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_app_last_used ON clipboard_items(app_bundle_id, last_used_at DESC)")
        try connection.execute("CREATE INDEX IF NOT EXISTS idx_type_recent ON clipboard_items(type, last_used_at DESC)")
    }

    private static func setupFTS(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_fts USING fts5(
                plain_text,
                note,
                content='clipboard_items',
                content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2'
            )
            """
        )

        try connection.execute(
            """
            CREATE TRIGGER IF NOT EXISTS clipboard_ai AFTER INSERT ON clipboard_items BEGIN
                INSERT INTO clipboard_fts(rowid, plain_text, note) VALUES (NEW.rowid, NEW.plain_text, NEW.note);
            END
            """
        )

        try createFTSDeleteTrigger(connection, name: "clipboard_ad", table: "clipboard_fts")

        // Avoid FTS churn on metadata-only updates (last_used_at/use_count/is_pinned).
        // Only refresh FTS row when plain_text or note changes.
        try connection.execute("DROP TRIGGER IF EXISTS clipboard_au")
        try connection.execute(
            """
            CREATE TRIGGER clipboard_au
            AFTER UPDATE OF plain_text, note ON clipboard_items
            WHEN OLD.plain_text IS NOT NEW.plain_text OR OLD.note IS NOT NEW.note
            BEGIN
                INSERT INTO clipboard_fts(clipboard_fts, rowid, plain_text, note) VALUES('delete', OLD.rowid, OLD.plain_text, OLD.note);
                INSERT INTO clipboard_fts(rowid, plain_text, note) VALUES (NEW.rowid, NEW.plain_text, NEW.note);
            END
            """
        )
    }

    private static func createFTSDeleteTrigger(_ connection: SQLiteConnection, name: String, table: String) throws {
        try connection.execute(
            """
            CREATE TRIGGER IF NOT EXISTS \(name) AFTER DELETE ON clipboard_items BEGIN
                INSERT INTO \(table)(\(table), rowid, plain_text, note) VALUES('delete', OLD.rowid, OLD.plain_text, OLD.note);
            END
            """
        )
    }

    /// Runs a delete of most rows without the per-row full-text deletes, which cost seconds for a
    /// large history, then rebuilds both indexes from the rows that stay. The caller's transaction
    /// restores the triggers if anything fails.
    static func rebuildingFTS(_ connection: SQLiteConnection, afterDeleting delete: () throws -> Void) throws {
        let triggers = [("clipboard_ad", "clipboard_fts"), ("clipboard_trigram_ad", "clipboard_fts_trigram")]
        for (name, _) in triggers { try connection.execute("DROP TRIGGER \(name)") }
        try delete()
        for (name, table) in triggers {
            try createFTSDeleteTrigger(connection, name: name, table: table)
            try connection.execute("INSERT INTO \(table)(\(table)) VALUES('rebuild')")
        }
    }

    private static func setupTrigramFTS(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_fts_trigram USING fts5(
                plain_text,
                note,
                content='clipboard_items',
                content_rowid='rowid',
                tokenize='trigram'
            )
            """
        )

        try connection.execute(
            """
            CREATE TRIGGER IF NOT EXISTS clipboard_trigram_ai AFTER INSERT ON clipboard_items BEGIN
                INSERT INTO clipboard_fts_trigram(rowid, plain_text, note) VALUES (NEW.rowid, NEW.plain_text, NEW.note);
            END
            """
        )

        try createFTSDeleteTrigger(connection, name: "clipboard_trigram_ad", table: "clipboard_fts_trigram")

        try connection.execute("DROP TRIGGER IF EXISTS clipboard_trigram_au")
        try connection.execute(
            """
            CREATE TRIGGER clipboard_trigram_au
            AFTER UPDATE OF plain_text, note ON clipboard_items
            WHEN OLD.plain_text IS NOT NEW.plain_text OR OLD.note IS NOT NEW.note
            BEGIN
                INSERT INTO clipboard_fts_trigram(clipboard_fts_trigram, rowid, plain_text, note) VALUES('delete', OLD.rowid, OLD.plain_text, OLD.note);
                INSERT INTO clipboard_fts_trigram(rowid, plain_text, note) VALUES (NEW.rowid, NEW.plain_text, NEW.note);
            END
            """
        )

        try connection.execute("INSERT INTO clipboard_fts_trigram(clipboard_fts_trigram) VALUES('rebuild')")
    }

    private static func addColumnIfNeeded(
        _ connection: SQLiteConnection,
        table: String,
        column: String,
        type: String
    ) throws {
        let stmt = try connection.prepare("PRAGMA table_info(\(table))")
        while try stmt.step() {
            if let name = stmt.columnText(1), name == column {
                return
            }
        }
        try connection.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
    }

    private static func rebuildFTS(_ connection: SQLiteConnection) throws {
        try connection.execute("DROP TRIGGER IF EXISTS clipboard_ai")
        try connection.execute("DROP TRIGGER IF EXISTS clipboard_ad")
        try connection.execute("DROP TRIGGER IF EXISTS clipboard_au")
        try connection.execute("DROP TABLE IF EXISTS clipboard_fts")
        try setupFTS(connection)
        try connection.execute("INSERT INTO clipboard_fts(clipboard_fts) VALUES('rebuild')")
    }
}
