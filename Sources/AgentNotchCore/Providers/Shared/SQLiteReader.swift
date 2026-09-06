import Foundation
import SQLite3

/// Read-only access to a database another application owns, for the providers
/// whose state lives in SQLite rather than in transcript files.
///
/// Both stores read this way run in write-ahead-log mode, and the two ways of
/// opening such a file read-only fail in different situations. `immutable=1`
/// ignores the log, so it answers with whatever was true at the last checkpoint,
/// which is how a run that finished a minute ago still reads as running. `mode=ro`
/// sees the log but needs the `-shm` sidecar, which exists only while the owning
/// application is running, so once it has quit and checkpointed the open fails
/// outright. `mode=ro` is tried first and `immutable=1` second: the fallback is
/// only reached when there is no log left to miss.
///
/// Every query is a prepared statement with bound parameters, and the connection is
/// closed after the call, so a scan never holds a handle into a live database.
public enum SQLiteReader {
    public typealias Row = [String: String]

    /// Every row of `sql`, each column as text, or nil when the file is missing or
    /// cannot be opened. An empty array is a real answer; nil means the reader could
    /// not ask, and callers fall back to whatever they did before the index existed.
    public static func rows(in url: URL, sql: String, parameters: [String] = []) -> [Row]? {
        guard FileManager.default.fileExists(atPath: url.path), let db = open(url) else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        for (index, parameter) in parameters.enumerated() {
            // SQLITE_TRANSIENT: SQLite copies the string before the call returns.
            sqlite3_bind_text(statement, Int32(index + 1), parameter, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let columnCount = Int(sqlite3_column_count(statement))
        let names = (0..<columnCount).map { String(cString: sqlite3_column_name(statement, Int32($0))) }
        var rows: [Row] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: Row = [:]
            for column in 0..<columnCount {
                guard let text = sqlite3_column_text(statement, Int32(column)) else { continue }
                row[names[column]] = String(cString: text)
            }
            rows.append(row)
        }
        return rows
    }

    /// One text value, for a key-value table such as VS Code's `ItemTable`.
    public static func value(in url: URL, sql: String, parameters: [String] = []) -> String? {
        rows(in: url, sql: sql, parameters: parameters)?.first?.values.first
    }

    private static func open(_ url: URL) -> OpaquePointer? {
        for mode in ["mode=ro", "immutable=1"] {
            var db: OpaquePointer?
            let uri = "file:\(url.path)?\(mode)"
            if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db {
                return db
            }
            sqlite3_close(db)
        }
        return nil
    }
}
