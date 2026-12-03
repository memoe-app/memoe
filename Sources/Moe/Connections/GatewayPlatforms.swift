import Foundation

/// **Whether the live gateway is running a chat platform** — read from the
/// gateway's own record, `$HERMES_HOME/gateway_state.json`, which Hermes
/// rewrites on every platform transition (`gateway/status.py`: each platform
/// carries `state`, `updated_at` and the `writer_pid` that wrote it).
///
/// Why the Connect sheet asks this rather than the row's status: a token in
/// `.env` reads as connected the moment the script writes it, well before
/// the gateway restart has brought the platform up. Until 2026-11-25 the
/// Telegram sheet started pairing on that — "send your bot any message" —
/// while the bot nobody was polling yet could not hear it.
enum GatewayPlatforms {
    /// `platform` is connected in the gateway that wrote `state`, on a
    /// transition at or after `since` (a restart that has not happened yet
    /// leaves the old gateway's entry, which is older).
    static func running(_ platform: String, state data: Data, since: Date) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let platforms = obj["platforms"] as? [String: Any],
              let entry = platforms[platform] as? [String: Any],
              entry["state"] as? String == "connected" else { return false }
        // Written by the gateway the record belongs to, not a leftover from
        // one that has since gone.
        if let pid = obj["pid"] as? Int, let writer = entry["writer_pid"] as? Int, pid != writer { return false }
        guard let stamp = entry["updated_at"] as? String, let at = parse(stamp) else { return false }
        return at >= since.addingTimeInterval(-1)
    }

    /// The live record on this Mac.
    static func running(_ platform: String, since: Date, home: URL = HermesUpgrade.hermesHome) -> Bool {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("gateway_state.json")) else { return false }
        return running(platform, state: data, since: since)
    }

    /// The relay disables the gateway's own direct platforms (the fork's
    /// predicate, as `hermes-connections.py::relay_disables_direct` copies
    /// it): with a relay, Telegram is the cloud's, and this Mac's gateway
    /// never runs it — there is nothing local to wait for.
    static func relayHoldsPlatforms(env: String) -> Bool {
        var relay = false
        var allow = ""
        for raw in env.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("GATEWAY_RELAY_URL=") { relay = true }
            if line.hasPrefix("GATEWAY_RELAY_ALLOW_DIRECT_PLATFORMS=") {
                allow = String(line.dropFirst("GATEWAY_RELAY_ALLOW_DIRECT_PLATFORMS=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'")).lowercased()
            }
        }
        return relay && !["1", "true", "yes", "on"].contains(allow)
    }

    static func relayHoldsPlatforms(home: URL = HermesUpgrade.hermesHome) -> Bool {
        let env = (try? String(contentsOf: home.appendingPathComponent(".env"), encoding: .utf8)) ?? ""
        return relayHoldsPlatforms(env: env)
    }

    private static func parse(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
