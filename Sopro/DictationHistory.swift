import Foundation
import SQLite3

/// Every dictation, kept on this Mac only: what Whisper heard, what was cleaned,
/// what was pasted, and what the field looked like after the user's own edits.
final class DictationHistory: @unchecked Sendable {
    struct Entry: Identifiable, Equatable {
        let id: Int64
        let createdAt: Date
        let app: String?
        let language: String?
        let raw: String
        let cleaned: String
        let pasted: String
        let edited: String?
        let latencyMs: Int
        let mode: String
    }

    static let shared = DictationHistory(url: DictationHistory.defaultURL)

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Sopro", isDirectory: true)
            .appendingPathComponent("history.sqlite")
    }

    static let keepLimit = 2_000

    private var db: OpaquePointer?
    private let lock = NSLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            db = nil
            return
        }
        exec("""
        CREATE TABLE IF NOT EXISTS history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at REAL NOT NULL,
            app TEXT,
            language TEXT,
            raw TEXT NOT NULL,
            cleaned TEXT NOT NULL,
            pasted TEXT NOT NULL,
            edited TEXT,
            latency_ms INTEGER NOT NULL DEFAULT 0,
            mode TEXT NOT NULL DEFAULT 'dictation'
        )
        """)
    }

    deinit {
        sqlite3_close(db)
    }

    @discardableResult
    func record(
        app: String?,
        language: String?,
        raw: String,
        cleaned: String,
        pasted: String,
        latencyMs: Int,
        mode: String = "dictation"
    ) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        guard let statement = prepare("""
        INSERT INTO history (created_at, app, language, raw, cleaned, pasted, latency_ms, mode)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """) else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970)
        bind(statement, 2, app)
        bind(statement, 3, language)
        bind(statement, 4, raw)
        bind(statement, 5, cleaned)
        bind(statement, 6, pasted)
        sqlite3_bind_int64(statement, 7, Int64(latencyMs))
        bind(statement, 8, mode)
        guard sqlite3_step(statement) == SQLITE_DONE else { return nil }
        let id = sqlite3_last_insert_rowid(db)
        exec("DELETE FROM history WHERE id <= \(id - Int64(Self.keepLimit))")
        return id
    }

    func setEdited(_ text: String, for id: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard let statement = prepare("UPDATE history SET edited = ? WHERE id = ?") else { return }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, text)
        sqlite3_bind_int64(statement, 2, id)
        sqlite3_step(statement)
    }

    func recent(limit: Int = 20) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        guard let statement = prepare("""
        SELECT id, created_at, app, language, raw, cleaned, pasted, edited, latency_ms, mode
        FROM history ORDER BY id DESC LIMIT ?
        """) else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(limit))
        var entries: [Entry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            entries.append(Entry(
                id: sqlite3_column_int64(statement, 0),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                app: text(statement, 2),
                language: text(statement, 3),
                raw: text(statement, 4) ?? "",
                cleaned: text(statement, 5) ?? "",
                pasted: text(statement, 6) ?? "",
                edited: text(statement, 7),
                latencyMs: Int(sqlite3_column_int64(statement, 8)),
                mode: text(statement, 9) ?? "dictation"
            ))
        }
        return entries
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        exec("DELETE FROM history")
    }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        var statement: OpaquePointer?
        guard db != nil, sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return nil
        }
        return statement
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, Self.transient)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }
}
