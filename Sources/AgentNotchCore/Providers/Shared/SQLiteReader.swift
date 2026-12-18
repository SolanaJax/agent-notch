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
/// application is running, so once it has quit and checkpointed the query fails.
/// `mode=ro` is tried first and `immutable=1` second: the fallback is only reached
/// when there is no log left to miss.
///
/// Opening is lazy, so a `mode=ro` open can succeed and the failure only show when
/// the statement is prepared or stepped. Open, prepare, bind and step are therefore
/// one attempt, and the fallback covers the whole attempt. Only `SQLITE_DONE` is a
/// complete answer: a busy database or an I/O error part way through used to end
/// the loop the way the last row does, and a short list passed for the whole table.
///
/// Every query is a prepared statement with bound parameters, and the connection is
/// closed after the call, so a scan never holds a handle into a live database.
public enum SQLiteReader {
    public typealias Row = [String: String]

    /// Every row of `sql`, each column as text, or nil when the file is missing or
    /// cannot be read in full. An empty array is a real answer; nil means the reader
    /// could not ask, and callers fall back to whatever they did before the index
    /// existed.
    ///
    /// `allowImmutable: false` leaves out the second way for a caller that acts on
    /// the answer and must not take a checkpoint's view for the live one: SQLite
    /// itself warns that `immutable=1` on a file another program writes can return
    /// wrong answers, and a log can appear between the two attempts.
    public static func rows(in url: URL, sql: String, parameters: [String] = [], allowImmutable: Bool = true) -> [Row]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        for mode in allowImmutable ? ["mode=ro", "immutable=1"] : ["mode=ro"] {
            if let rows = attempt(url, mode: mode, sql: sql, parameters: parameters) { return rows }
        }
        return nil
    }

    /// One text value, for a key-value table such as VS Code's `ItemTable`.
    public static func value(in url: URL, sql: String, parameters: [String] = []) -> String? {
        rows(in: url, sql: sql, parameters: parameters)?.first?.values.first
    }

    private static func attempt(_ url: URL, mode: String, sql: String, parameters: [String]) -> [Row]? {
        // A path is not a URI: `?` or `#` in a folder name ends the path early and
        // `%` starts an escape, so the path is escaped before the mode is added.
        guard let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2("file:\(path)?\(mode)", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        for (index, parameter) in parameters.enumerated() {
            // SQLITE_TRANSIENT: SQLite copies the string before the call returns.
            let bound = sqlite3_bind_text(statement, Int32(index + 1), parameter, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard bound == SQLITE_OK else { return nil }
        }
        let columnCount = Int(sqlite3_column_count(statement))
        let names = (0..<columnCount).map { String(cString: sqlite3_column_name(statement, Int32($0))) }
        var rows: [Row] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                var row: Row = [:]
                for column in 0..<columnCount {
                    guard let text = sqlite3_column_text(statement, Int32(column)) else { continue }
                    row[names[column]] = String(cString: text)
                }
                rows.append(row)
            case SQLITE_DONE:
                return rows
            default:
                return nil
            }
        }
    }
}
