import Foundation

// The pure half of reading a call window: what an accessibility tree says
// about who is in the call and who is lit, and the change-only log that
// becomes `speaker-lights.ndjson`.
//
// **What is measured and what is not.** The DOM class names below are not
// guesses: `kssMZb` (Meet's speaking marker), `vdi-frame-occlusion` and
// `calling-roster-item-` (Teams) are what Wispr Flow's helper binary and its
// own logs carry for the 2026-12-07 calls (research_notes/Meeting accuracy
// architecture/01-call-window-speakers.md §1). How those classes sit in the
// tree — whether the marker is inside the tile, where the name text is — has
// NOT been seen on this Mac: no live tree has been dumped through Memoe yet.
// So nothing here hard-codes a tree shape. A tile is found by what it
// contains (one person's name, and nobody else's), the marker by its class,
// and the Meet marker can be learned at runtime when the shipped class has
// gone stale. The tests use small synthetic trees and say so; the falsifier
// is `Moe --call-speakers-probe` on a live call.

/// One node of an accessibility tree, as far as reading a call needs.
public struct AXNode: Equatable, Codable, Sendable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var value: String?
    /// `AXDescription`: where a web page's aria-label lands.
    public var desc: String?
    /// `AXDOMIdentifier`: the element's id, on Chromium web content.
    public var domId: String?
    /// `AXDOMClassList`.
    public var classes: [String]
    /// Index of the parent in the same list; nil for the root. Children
    /// always come after their parent.
    public var parent: Int?

    public init(role: String, subrole: String? = nil, title: String? = nil, value: String? = nil,
                desc: String? = nil, domId: String? = nil, classes: [String] = [], parent: Int? = nil) {
        self.role = role; self.subrole = subrole; self.title = title; self.value = value
        self.desc = desc; self.domId = domId; self.classes = classes; self.parent = parent
    }

    /// The words a person would read off this node.
    var texts: [String] {
        var out: [String] = []
        if role == "AXStaticText" { if let v = value { out.append(v) } else if let t = title { out.append(t) } }
        else if let t = title { out.append(t) }
        if let d = desc { out.append(d) }
        return out
    }
}

public enum CallPlatform: String, Sendable, CaseIterable {
    case meet = "google_meet"
    case teams
    case zoom

    /// The meeting a browser tab is on, from its address.
    public static func from(url: String) -> CallPlatform? {
        guard let host = URL(string: url)?.host?.lowercased() else { return nil }
        if host == "meet.google.com" { return .meet }
        if host == "teams.microsoft.com" || host == "teams.live.com" || host == "teams.cloud.microsoft"
            || host.hasSuffix(".teams.microsoft.com") { return .teams }
        if host == "app.zoom.us" || host.hasSuffix(".zoom.us") && url.contains("/wc/") { return .zoom }
        return nil
    }

    /// The call app a native process is, or nil for a browser or anything
    /// else.
    public static func from(bundleID: String) -> CallPlatform? {
        switch bundleID {
        case "us.zoom.xos": return .zoom
        case "com.microsoft.teams2", "com.microsoft.teams": return .teams
        default: return nil
        }
    }

    /// The speaking-marker classes each platform shipped with on
    /// 2026-12-07. Meet's is obfuscated and changes across releases, which
    /// is why `MarkerLearner` exists.
    public var shippedMarkers: [String] {
        switch self {
        case .meet: return ["kssMZb"]
        case .teams: return ["vdi-frame-occlusion"]
        case .zoom: return []
        }
    }
}

public enum CallRoster {

    /// Words that sit on a call's controls and are not anybody's name.
    static let uiWords: Set<String> = [
        "mute", "unmute", "muted", "more", "options", "present", "presenting", "presentation", "chat",
        "people", "participants", "leave", "call", "end", "camera", "microphone", "mic", "turn", "on", "off",
        "raise", "hand", "lower", "reactions", "react", "captions", "activities", "settings", "meeting",
        "details", "host", "controls", "share", "screen", "sharing", "join", "now", "pin", "unpin", "remove",
        "you", "others", "everyone", "search", "video", "audio", "effects", "apps", "whiteboard", "record",
        "recording", "transcript", "notes", "take", "hide", "show", "close", "open", "back", "next", "main",
        "content", "google", "meet", "microsoft", "teams", "zoom", "calendar", "view", "layout", "gallery",
        "speaker", "spotlight", "full", "minimize", "maximize", "tile", "tiles", "background", "blur",
        "help", "feedback", "report", "problem", "add", "invite", "copy", "link", "info", "information",
        "you're", "your", "is", "are", "the", "a", "an", "to", "of", "in", "and", "with", "for", "from",
        "lobby", "waiting", "room", "rooms", "breakout", "timer", "poll", "polls", "q&a", "question",
        "send", "message", "messages", "type", "new", "unread", "notification", "notifications", "dismiss",
        "ok", "cancel", "got", "it", "allow", "deny", "admit", "menu", "button",
        "image", "picture", "avatar", "profile", "photo", "loading", "connecting", "reconnecting", "signal",
        "network", "stats", "noise", "suppression", "low", "light", "mode", "dark", "frame", "frames",
    ]

    /// Whether a text is plausibly a person's display name: one to five
    /// words, each one capitalised or a known name particle, letters and
    /// name punctuation only, and not a control's label.
    public static func isNameLike(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2, s.count <= 50 else { return false }
        let words = s.split(separator: " ")
        guard (1...5).contains(words.count) else { return false }
        let particles: Set<String> = ["de", "da", "di", "van", "von", "der", "den", "la", "le", "bin", "ben", "al", "el", "du"]
        var capitalised = 0
        for w in words {
            guard w.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "-" || $0 == "." || $0 == "\u{2019}" }),
                  w.contains(where: \.isLetter) else { return false }
            let lower = w.lowercased()
            if particles.contains(lower) { continue }
            guard !uiWords.contains(lower) else { return false }
            if let f = w.first, f.isUppercase { capitalised += 1 } else if let f = w.first, f.isLetter, !f.isCased {
                capitalised += 1      // scripts with no case: Hebrew, Arabic, CJK
            } else { return false }
        }
        return capitalised >= 1
    }

    public struct Tile: Equatable, Sendable {
        /// The tile's root in the node list.
        public var index: Int
        public var name: String
        public var isSelf: Bool
        public var lit: Bool
    }

    public struct Parse: Equatable, Sendable {
        public var tiles: [Tile]
        /// Nodes carrying one of the marker classes.
        public var markerNodes: Int
        /// Marker nodes that could not be put inside one person's tile.
        public var unplacedMarkers: Int
        /// Names lit, each once.
        public var speaking: [String] { var seen = Set<String>(); return tiles.filter { $0.lit && seen.insert($0.name).inserted }.map(\.name) }
        public var names: [String] { var seen = Set<String>(); return tiles.filter { seen.insert($0.name).inserted }.map(\.name) }
    }

    /// The display name a node carries, with any "(You)" badge read as
    /// self, or nil when it carries none.
    static func personName(_ node: AXNode) -> (name: String, isSelf: Bool)? {
        for text in node.texts {
            // "Sam Rivers (You)" → Sam Rivers, self. A label that is a
            // sentence ("Sam Rivers is presenting") is not a name.
            guard let n = SpeakerLightNames.normalise(text), isNameLike(n.name) else { continue }
            return n
        }
        return nil
    }

    /// Tiles and who is lit, from one read of a call's tree.
    ///
    /// A tile is the **highest ancestor of a name that contains no other
    /// name**: in a grid of people, climbing from one person's name stops
    /// just before the container that also holds the next person's. No
    /// class or role is assumed. A node is lit when one of the marker
    /// classes is on it or anywhere inside it; a marker outside every tile
    /// is put on the nearest ancestor holding exactly one name, or left
    /// unplaced.
    ///
    /// Zoom's native app labels the speaker instead ("Active speaker,
    /// Sam"), so a label of that shape lights that name directly.
    public static func parse(_ nodes: [AXNode], markers: [String]) -> Parse {
        let n = nodes.count
        var nameAt = [String?](repeating: nil, count: n)
        var selfAt = [Bool](repeating: false, count: n)
        for i in 0..<n {
            if let p = personName(nodes[i]) { nameAt[i] = p.name; selfAt[i] = p.isSelf }
        }
        // Distinct names under each node, capped at two: one is a tile,
        // two is the container above tiles.
        var under = [Set<String>](repeating: [], count: n)
        var selfUnder = [Bool](repeating: false, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            if let name = nameAt[i] { under[i].insert(MeetingAttendee.fold(name)); if selfAt[i] { selfUnder[i] = true } }
            if let p = nodes[i].parent, p >= 0, p < n {
                for x in under[i] where under[p].count < 2 { under[p].insert(x) }
                selfUnder[p] = selfUnder[p] || selfUnder[i]
            }
        }
        // A marker anywhere below a node lights it.
        let markerSet = Set(markers)
        var markedUnder = [Bool](repeating: false, count: n)
        var markerNodes = 0
        for i in stride(from: n - 1, through: 0, by: -1) {
            if !markerSet.isDisjoint(with: nodes[i].classes) { markedUnder[i] = true; markerNodes += 1 }
            if markedUnder[i], let p = nodes[i].parent, p >= 0, p < n { markedUnder[p] = true }
        }
        var display: [String: String] = [:]
        for i in 0..<n { if let name = nameAt[i] { display[MeetingAttendee.fold(name)] = display[MeetingAttendee.fold(name)] ?? name } }

        var tiles: [Tile] = []
        var tileRoots = Set<Int>()
        for i in 0..<n where nameAt[i] != nil {
            var top = i
            while let p = nodes[top].parent, p >= 0, p < n, under[p].count == 1 { top = p }
            guard tileRoots.insert(top).inserted, let key = under[top].first else { continue }
            tiles.append(Tile(index: top, name: display[key] ?? key, isSelf: selfUnder[top], lit: markedUnder[top]))
        }
        // Markers no tile contains: the nearest ancestor with one name.
        var unplaced = 0
        if markerNodes > 0 {
            var insideTile = [Bool](repeating: false, count: n)
            for i in 0..<n {
                if tileRoots.contains(i) { insideTile[i] = true }
                else if let p = nodes[i].parent, p >= 0, p < n, insideTile[p] { insideTile[i] = true }
            }
            for i in 0..<n where !insideTile[i] && !markerSet.isDisjoint(with: nodes[i].classes) {
                var a = nodes[i].parent
                var placed = false
                var steps = 0
                while let p = a, p >= 0, p < n, steps < 8 {
                    if under[p].count == 1, let key = under[p].first,
                       let t = tiles.firstIndex(where: { MeetingAttendee.fold($0.name) == key }) {
                        tiles[t].lit = true; placed = true; break
                    }
                    if under[p].count > 1 { break }
                    a = nodes[p].parent; steps += 1
                }
                if !placed { unplaced += 1 }
            }
        }
        // Zoom: "Active speaker, Sam" / "Sam, active speaker".
        for node in nodes {
            for text in node.texts {
                guard let name = activeSpeaker(in: text) else { continue }
                if let t = tiles.firstIndex(where: { MeetingAttendee.fold($0.name) == MeetingAttendee.fold(name) }) {
                    tiles[t].lit = true
                } else {
                    tiles.append(Tile(index: -1, name: name, isSelf: false, lit: true))
                }
            }
        }
        return Parse(tiles: tiles, markerNodes: markerNodes, unplacedMarkers: unplaced)
    }

    /// The name in a Zoom-style active-speaker label, or nil.
    static func activeSpeaker(in text: String) -> String? {
        guard let r = text.range(of: "active speaker", options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let trim = CharacterSet(charactersIn: " ,:;-\u{2014}")
        for part in [String(text[r.upperBound...]), String(text[..<r.lowerBound])] {
            let s = part.trimmingCharacters(in: trim)
            if let n = SpeakerLightNames.normalise(s), isNameLike(n.name) { return n.name }
        }
        return nil
    }
}

// MARK: - Learning Meet's marker

/// Meet's speaking class is an obfuscated name that changes across Meet
/// releases. When the shipped one stops matching, the class is learned from
/// the call itself: the one that appears on a tile while the call audio is
/// sounding and goes away while it is quiet.
public struct MarkerLearner: Equatable, Sendable {
    struct Stat: Equatable, Sendable {
        var onWhileSounding = 0
        var onWhileQuiet = 0
        var toggles = 0
        var lastOn: Bool?
        var maxTiles = 0
    }
    var stats: [String: Stat] = [:]
    var soundingReads = 0
    var quietReads = 0
    var reads = 0

    public static let minSoundingReads = 30
    public static let minQuietReads = 10
    public static let minToggles = 6
    public static let minLift = 0.3

    public init() {}

    /// One read: the classes found inside each tile, and whether the call
    /// audio was sounding.
    public mutating func observe(tileClasses: [Set<String>], sounding: Bool) {
        guard tileClasses.count >= 1 else { return }
        reads += 1
        if sounding { soundingReads += 1 } else { quietReads += 1 }
        // A class on every tile is styling, not a marker.
        var onTiles: [String: Int] = [:]
        for set in tileClasses { for c in set { onTiles[c, default: 0] += 1 } }
        let all = Set(stats.keys).union(onTiles.keys)
        for c in all {
            var s = stats[c] ?? Stat()
            let count = onTiles[c] ?? 0
            let on = count > 0 && (tileClasses.count == 1 || count < tileClasses.count)
            if on { if sounding { s.onWhileSounding += 1 } else { s.onWhileQuiet += 1 } }
            if let last = s.lastOn, last != on { s.toggles += 1 }
            s.lastOn = on
            s.maxTiles = max(s.maxTiles, count)
            stats[c] = s
        }
    }

    /// The learned class, once the evidence is in.
    public var learned: String? {
        guard soundingReads >= Self.minSoundingReads, quietReads >= Self.minQuietReads else { return nil }
        let ranked = candidates.filter { $0.lift >= Self.minLift && $0.toggles >= Self.minToggles }
        return ranked.first?.name
    }

    /// Every class with its lift (P(on | sounding) − P(on | quiet)), best
    /// first, for the probe to print.
    public var candidates: [(name: String, lift: Double, toggles: Int)] {
        guard soundingReads > 0, quietReads > 0 else { return [] }
        return stats.map { (name: $0.key,
                            lift: Double($0.value.onWhileSounding) / Double(soundingReads)
                                - Double($0.value.onWhileQuiet) / Double(quietReads),
                            toggles: $0.value.toggles) }
            .sorted { $0.lift != $1.lift ? $0.lift > $1.lift : $0.name < $1.name }
    }

    public static func == (a: MarkerLearner, b: MarkerLearner) -> Bool { a.stats == b.stats && a.reads == b.reads }
}

// MARK: - The log, as it is written

/// One reading of the call window, ready for the log.
public struct CallRead: Equatable, Sendable {
    public var source: String
    /// Everyone on a tile now, as (id, name, self).
    public var people: [(id: String, name: String, isSelf: Bool)]
    /// Ids lit now; nil when the window could not be read.
    public var speaking: [String]?
    /// Why it could not be read: `source_missing`, `read_failed`,
    /// `partial_tree`, `indicator_unavailable`, `not_trusted`.
    public var reason: String?

    public init(source: String, people: [(id: String, name: String, isSelf: Bool)] = [], speaking: [String]?, reason: String? = nil) {
        self.source = source; self.people = people; self.speaking = speaking; self.reason = reason
    }

    public static func == (a: CallRead, b: CallRead) -> Bool {
        a.source == b.source && a.speaking == b.speaking && a.reason == b.reason
            && a.people.map { "\($0.id)|\($0.name)|\($0.isSelf)" } == b.people.map { "\($0.id)|\($0.name)|\($0.isSelf)" }
    }

    /// From a parse: speaking is only "nobody" once the marker has been seen
    /// at least once this meeting. Before that, an empty set could as well
    /// be a marker class Meet renamed last week, and that is unknown.
    public static func from(_ parse: CallRoster.Parse, source: String, markerEverSeen: Bool,
                            platform: CallPlatform) -> CallRead {
        let people = parse.tiles.reduce(into: [(id: String, name: String, isSelf: Bool)]()) { out, t in
            let id = MeetingAttendee.fold(t.name)
            if let i = out.firstIndex(where: { $0.id == id }) { out[i].isSelf = out[i].isSelf || t.isSelf }
            else { out.append((id, t.name, t.isSelf)) }
        }
        guard !people.isEmpty else { return CallRead(source: source, speaking: nil, reason: "partial_tree") }
        let lit = parse.speaking.map(MeetingAttendee.fold)
        if lit.isEmpty && !markerEverSeen && platform != .zoom {
            return CallRead(source: source, people: people, speaking: nil, reason: "indicator_unavailable")
        }
        return CallRead(source: source, people: people, speaking: lit)
    }
}

/// Turns readings into `speaker-lights.ndjson` lines: a row when what is
/// lit changes, a participant row the first time someone appears (and again
/// if their name or self flag changes), and the current state re-written
/// every `heartbeat` seconds even when nothing changed — so that a reader
/// which died reads as unknown, not as a steady light.
public struct SpeakerLightWriter: Sendable {
    public let heartbeat: Double
    var lastState: String?
    var lastWritten: Double = -.infinity
    var known: [String: String] = [:]           // id → "name|self"
    var ids: [String: String] = [:]             // folded name → pid
    var selfIds: Set<String> = []               // folded names a read marked as self
    var everLit: Set<String> = []               // folded names whose tile has lit
    var names: [String: String] = [:]           // folded name → display name

    public init(heartbeat: Double = 10) { self.heartbeat = heartbeat }

    /// The owner's name as this call shows it: a tile the call marked as
    /// self **and** that has lit. Marked-as-self alone is not enough — on
    /// 2026-12-08 the Teams sidebar's "Favorites" was read as the self tile
    /// and never lit once, while the owner's own tile did. Nil until both
    /// have been seen. What the screenshot captions are told the owner is
    /// called, so a picture of the owner's screen does not get a second
    /// name for them read off it.
    public var ownerName: String? {
        selfIds.intersection(everLit).sorted().first.flatMap { names[$0] }
    }

    public static func metaLine(platform: CallPlatform?, client: String?, startedAt: Date, markers: [String],
                                heartbeat: Double = 10) -> String {
        var meta: [String: Any] = ["v": 1, "startedAtEpochMs": Int((startedAt.timeIntervalSince1970 * 1000).rounded()),
                                   "heartbeatMs": Int(heartbeat * 1000), "markerClasses": markers, "writer": "memoe"]
        if let platform { meta["platform"] = platform.rawValue }
        if let client { meta["client"] = client }
        return json(["meta": meta])
    }

    /// The lines one reading adds, at `t` seconds from the meeting's start.
    public mutating func lines(for read: CallRead, at t: Double) -> [String] {
        var out: [String] = []
        let ms = Int((t * 1000).rounded())
        for p in read.people {
            names[p.id] = p.name
            if p.isSelf { selfIds.insert(p.id) }
        }
        for id in read.speaking ?? [] { everLit.insert(id) }
        for p in read.people {
            let pid = ids[p.id] ?? "p\(ids.count + 1)"
            ids[p.id] = pid
            let sig = "\(p.name)|\(p.isSelf)"
            guard known[pid] != sig else { continue }
            let first = known[pid] == nil
            known[pid] = sig
            var row: [String: Any] = ["pid": pid, "name": p.name, "self": p.isSelf]
            if first { row["firstSeenMs"] = ms }
            out.append(Self.json(["participant": row]))
        }
        let speaking: Any = read.speaking.map { $0.compactMap { ids[$0] }.sorted() } ?? NSNull()
        let state = "\(read.source)|\(read.reason ?? "")|\(String(describing: speaking))"
        if state != lastState || t - lastWritten >= heartbeat {
            var obs: [String: Any] = ["tMs": ms, "source": read.source, "speaking": speaking]
            if let reason = read.reason { obs["reason"] = reason }
            out.append(Self.json(["obs": obs]))
            lastState = state
            lastWritten = t
        }
        return out
    }

    public static func endLine(at t: Double) -> String {
        json(["end": ["tMs": Int((t * 1000).rounded())]])
    }

    static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
