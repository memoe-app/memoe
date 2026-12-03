import Foundation
import MoeBrain
import SQLite3

/// Hermes's own record of its background helpers, read and never written.
///
/// `async_delegations` in `$HERMES_HOME/state.db` (hermes-agent
/// `tools/async_delegation.py`): one row per helper, `parent_session_id` the
/// session Moe sent as `X-Hermes-Session-Id`, `state` Hermes's word for
/// where it got to. Opened read-only with a short busy timeout; a database
/// that cannot be opened, or a table that is not there, is `nil` — "could
/// not look" — and never an empty list, which would read as "nothing is
/// running" and end things that are.
///
/// The helper's live transcript (`cache/delegation/live/<id>/task-N.log`)
/// is where its current step comes from: Hermes writes a line for every
/// step a helper begins, so the step is free to show and no plugin has to
/// write a progress file.
enum HermesDelegations {

    static var home: URL { HermesUpgrade.hermesHome }

    /// Rows for `sessions`, dispatched since `since`; nil when unreadable.
    static func rows(sessions: [String], since: Date, home: URL? = nil) -> [DelegationRow]? {
        guard !sessions.isEmpty else { return [] }
        let path = (home ?? self.home).appendingPathComponent("state.db").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        let marks = Array(repeating: "?", count: sessions.count).joined(separator: ",")
        let sql = """
            SELECT delegation_id, COALESCE(parent_session_id, ''), state, dispatched_at,
                   completed_at, COALESCE(task_json, '')
            FROM async_delegations
            WHERE parent_session_id IN (\(marks)) AND dispatched_at >= ?
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, s) in sessions.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), s, -1, transient)
        }
        sqlite3_bind_double(stmt, Int32(sessions.count + 1), since.timeIntervalSince1970)
        var out: [DelegationRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            func text(_ c: Int32) -> String {
                sqlite3_column_text(stmt, c).map { String(cString: $0) } ?? ""
            }
            let completed: Date? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            out.append(DelegationRow(id: text(0), parentSession: text(1), state: text(2),
                                     dispatchedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                                     completedAt: completed, goal: goal(inTask: text(5))))
        }
        return out
    }

    /// `task_json`'s goal (or its first goal, for a batch).
    static func goal(inTask json: String) -> String {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        if let g = obj["goal"] as? String, !g.isEmpty { return g }
        if let gs = obj["goals"] as? [String], let g = gs.first { return g }
        return ""
    }

    /// The helper's latest step and when its transcript was last written.
    static func live(_ delegationID: String, home: URL? = nil) -> (step: String?, updated: Date?) {
        let dir = (home ?? self.home).appendingPathComponent("cache/delegation/live/\(delegationID)")
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return (nil, nil) }
        var newest: (url: URL, at: Date)?
        for name in names where name.hasPrefix("task-") && name.hasSuffix(".log") {
            let url = dir.appendingPathComponent(name)
            guard let at = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { continue }
            if newest == nil || at > newest!.at { newest = (url, at) }
        }
        guard let newest else { return (nil, nil) }
        return (tail(newest.url).flatMap(HelperTranscript.lastStep(in:)), newest.at)
    }

    /// The last 8 KB of a file, as text.
    private static func tail(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 8192 ? size - 8192 : 0)
        guard let data = try? h.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
