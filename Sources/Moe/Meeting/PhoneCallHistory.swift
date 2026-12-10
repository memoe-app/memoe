import Foundation
import MoeMeeting
import SQLite3

/// The Mac's Phone call history — iPhone calls relayed to this Mac — read
/// for one thing: who a phone call recorded on the microphone was with,
/// to offer on the meeting's page ("Name the caller …"). Read-only, on
/// this Mac; nothing from it goes to the notes or off the machine.
///
/// It needs Full Disk Access, the same as the Phone calls connection.
/// Without it, or without the history, the answer is nothing, and the
/// page offers nothing.
enum PhoneCallHistory {
    static var databaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CallHistoryDB/CallHistory.storedata")
    }

    /// Calls that began within `around` of the window, newest first.
    /// `ZDATE` is Core Data's clock: seconds since 2001-01-01.
    static func calls(from start: Date, to end: Date, around: TimeInterval = 3600,
                      at url: URL = databaseURL) -> [PhoneCall] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        let sql = """
            SELECT ZDATE, ZDURATION, ZNAME, ZADDRESS, ZANSWERED FROM ZCALLRECORD
            WHERE ZDATE BETWEEN ? AND ? ORDER BY ZDATE DESC LIMIT 50
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, start.timeIntervalSinceReferenceDate - around)
        sqlite3_bind_double(stmt, 2, end.timeIntervalSinceReferenceDate + around)
        func text(_ i: Int32) -> String? {
            guard let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }
        var out: [PhoneCall] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(PhoneCall(start: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 0)),
                                 seconds: sqlite3_column_double(stmt, 1),
                                 name: text(2), address: text(3),
                                 answered: sqlite3_column_int(stmt, 4) == 1))
        }
        return out
    }

    /// The caller to offer for a phone call recorded from `start` for
    /// `duration` seconds, when one call in the history plainly is it.
    static func caller(start: Date, duration: Double) -> String? {
        let end = start.addingTimeInterval(duration)
        return PhoneCallMatch.best(calls(from: start, to: end), meetingStart: start, duration: duration)?.label
    }
}
