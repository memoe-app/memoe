import Foundation
import MoeMeeting

// The Memory page's Map (owner, 2026-12-25: "like Obsidian, where it shows a
// bunch of lines which are connected to each other, and then you are in the
// middle"). A graph view of what Moe knows: you at the centre; the people in
// your life around you; every line Moe keeps joined to the part of memory it
// belongs to (About you, Right now, From your chats) and to every person it
// names; every meeting joined to the people who were in it or are named in
// its notes.
//
// Plain data and arithmetic here, so the graph and its layout are testable
// without a window; the view is MemoryMapView.swift. Nothing is written and
// no model is asked: the map is drawn from what the page already reads,
// plus the meetings folder.

struct MapNode: Identifiable, Equatable {
    enum Kind: String { case you, hub, person, topic, line, meeting }
    let id: String
    let kind: Kind
    /// The short name drawn beside the dot.
    let label: String
    /// Everything shown when it is chosen.
    let detail: String
    /// "WhatsApp · Sep 22", "Meeting · Tue 22 Sep" — the faint line under it.
    let source: String
    /// The line it stands for, for Discuss; nil for anything else.
    var item: MemoryItem? = nil
}

struct MapEdge: Equatable, Hashable {
    let a: String
    let b: String
}

struct MemoryGraph: Equatable {
    var nodes: [MapNode] = []
    var edges: [MapEdge] = []

    static let you = "you"

    var isEmpty: Bool { nodes.count <= 1 }

    func degree() -> [String: Int] {
        var d: [String: Int] = [:]
        for e in edges { d[e.a, default: 0] += 1; d[e.b, default: 0] += 1 }
        return d
    }

    func neighbours(of id: String) -> Set<String> {
        var out: Set<String> = []
        for e in edges {
            if e.a == id { out.insert(e.b) }
            if e.b == id { out.insert(e.a) }
        }
        return out
    }

    /// One meeting, as the map needs it.
    struct Meeting: Equatable {
        let id: String
        let title: String
        let date: Date
        /// Attendees and named speakers.
        let people: [String]
        /// The notes' summary, searched for names.
        let summary: String
    }

    static func meetings(in directory: URL = Paths.meetings) -> [Meeting] {
        MeetingListing.load(directory: directory).map { r in
            let title = r.notes?.title ?? r.eventTitle ?? "A meeting"
            let names = r.attendees.compactMap { $0.name } + r.speakerNames.compactMap { $0.name }
            return Meeting(id: (r.folder as NSString).lastPathComponent, title: title, date: r.startedAt,
                           people: names.filter { !$0.contains("@") }, summary: r.notes?.summary ?? "")
        }
    }

    /// The graph of the page's sections and the meetings.
    static func build(sections: [MemorySection], meetings: [Meeting] = []) -> MemoryGraph {
        var g = MemoryGraph()
        var seen: Set<String> = []
        func add(_ n: MapNode) {
            if seen.insert(n.id).inserted { g.nodes.append(n) }
        }
        func link(_ a: String, _ b: String) {
            guard a != b else { return }
            let e = a < b ? MapEdge(a: a, b: b) : MapEdge(a: b, b: a)
            if !g.edges.contains(e) { g.edges.append(e) }
        }
        add(MapNode(id: you, kind: .you, label: "You", detail: "You", source: ""))

        let byTab = Dictionary(sections.map { ($0.id, $0.items) }, uniquingKeysWith: { a, _ in a })
        // People first: every other line is joined to the people it names.
        var people: [(id: String, name: String, keys: [String])] = []
        for item in byTab[MemoryTab.people.rawValue] ?? [] {
            guard let line = item.line else { continue }
            let name = MemoryReader.boldName(line.text) ?? personName(item.text)
            guard !name.isEmpty else { continue }
            let id = "p:" + name.lowercased()
            guard !seen.contains(id) else { continue }
            add(MapNode(id: id, kind: .person, label: name, detail: item.text,
                        source: MemoryReader.sourceWords(line.source, line.date), item: item))
            link(you, id)
            people.append((id, name, nameKeys(name)))
        }
        func named(_ text: String) -> [String] {
            let words = Set(tokens(text))
            let cased = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted))
            let lower = text.lowercased()
            return people.filter { p in
                p.keys.contains { key in
                    if key.contains(" ") { return lower.contains(key) }
                    // "Mark" the brother, never "mark the anniversary".
                    if commonWords.contains(key) { return cased.contains(key.prefix(1).uppercased() + key.dropFirst()) }
                    return words.contains(key)
                }
            }.map(\.id)
        }

        let hubs: [(MemoryTab, String)] = [(.you, "About you"), (.now, "Right now"), (.chats, "From your chats")]
        for (tab, title) in hubs {
            let items = (byTab[tab.rawValue] ?? []).filter { $0.line != nil }
            guard !items.isEmpty else { continue }
            let hub = "h:" + tab.rawValue
            add(MapNode(id: hub, kind: .hub, label: title, detail: tab.subtitle, source: ""))
            link(you, hub)
            for item in items {
                let id = "l:" + item.id
                add(MapNode(id: id, kind: .line, label: shortLabel(item.text), detail: item.text,
                            source: item.line.map { MemoryReader.sourceWords($0.source, $0.date) } ?? "",
                            item: item))
                link(hub, id)
                for p in named(item.text) { link(id, p) }
            }
        }

        var meetingText: [String: String] = [:]
        if !meetings.isEmpty {
            let hub = "h:meetings"
            add(MapNode(id: hub, kind: .hub, label: "Meetings", detail: "The meetings Moe sat in on.", source: ""))
            link(you, hub)
            let day = DateFormatter()
            day.dateFormat = "EEE d MMM yyyy"
            for m in meetings {
                let id = "m:" + m.id
                add(MapNode(id: id, kind: .meeting, label: shortLabel(m.title), detail: m.summary.isEmpty ? m.title : m.title + "\n\n" + m.summary,
                            source: "Meeting · " + day.string(from: m.date)))
                link(hub, id)
                meetingText[id] = m.title + ". " + m.summary
                let fromNames = people.filter { p in
                    m.people.contains { n in nameKeys(n).contains { p.keys.contains($0) } }
                }.map(\.id)
                for p in Set(fromNames + named(m.title + " " + m.summary)) { link(id, p) }
            }
        }

        // The names and things that come up again and again — Pulse, Colin,
        // HIPAA — joining every line and meeting that mentions them. Without
        // them a memory with no People section draws four separate bursts.
        var texts: [(String, String)] = g.nodes.filter { $0.kind == .line }.map { ($0.id, $0.detail) }
        texts += meetingText.map { ($0.key, $0.value) }
        let known = Set(people.flatMap(\.keys))
        var seenIn: [String: (shown: String, ids: Set<String>)] = [:]
        for (id, text) in texts {
            for name in capitalised(text) where !known.contains(name.lowercased()) {
                let key = name.lowercased()
                seenIn[key, default: (name, [])].ids.insert(id)
            }
        }
        let topics = seenIn.filter { $0.value.ids.count >= 3 }
            .sorted { $0.value.ids.count != $1.value.ids.count ? $0.value.ids.count > $1.value.ids.count : $0.key < $1.key }
            .prefix(maxTopics)
        for (key, v) in topics {
            let id = "t:" + key
            add(MapNode(id: id, kind: .topic, label: v.shown,
                        detail: "\(v.shown) comes up in \(v.ids.count) things Moe knows.", source: ""))
            for item in v.ids { link(id, item) }
        }
        return g
    }

    static let maxTopics = 28

    /// Capitalised words inside a sentence (not its first word), and runs
    /// of them ("Rite Care"): the names a note mentions.
    static func capitalised(_ text: String) -> [String] {
        var out: [String] = []
        var run: [String] = []
        var sentenceStart = true
        func flush() {
            if !run.isEmpty { out.append(run.joined(separator: " ")) }
            run = []
        }
        let scanner = text.replacingOccurrences(of: "\n", with: ". ")
        var word = ""
        func end(_ boundary: Character?) {
            if !word.isEmpty {
                let first = word.first!
                let isName = first.isUppercase && word.count >= 3 && !sentenceStart
                    && !notNames.contains(word.lowercased())
                if isName { run.append(word) } else { flush() }
                sentenceStart = false
            }
            word = ""
            if let b = boundary {
                if ".!?:;(\"“".contains(b) { flush(); sentenceStart = ".!?:;".contains(b) }
                else if b != " " && b != "-" && b != "'" && b != "’" { flush() }
            }
        }
        for ch in scanner {
            if ch.isLetter || ch.isNumber { word.append(ch) } else { end(ch) }
        }
        end(nil); flush()
        return Array(Set(out.filter { $0.split(separator: " ").count <= 3 }))
    }

    /// Capitalised mid-sentence for reasons other than being a name.
    static let notNames: Set<String> = [
        "the", "you", "your", "and", "but", "moe", "memoe", "owner", "person", "user", "assistant",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "wed", "thu", "fri", "sat", "sun",
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep",
        "sept", "oct", "nov", "dec", "meeting", "standup", "daily", "notes", "call", "new", "next"]

    // MARK: Names

    /// "Dana Roth — runs the studio" → "Dana Roth".
    static func personName(_ text: String) -> String {
        let cut = text.components(separatedBy: CharacterSet(charactersIn: "—–:(,")).first ?? text
        let name = cut.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.count <= 40 ? name : ""
    }

    /// What a mention of the person looks like: the whole name, and the
    /// first name when it is long enough not to be a common word.
    static func nameKeys(_ name: String) -> [String] {
        let whole = name.lowercased().trimmingCharacters(in: .whitespaces)
        guard !whole.isEmpty else { return [] }
        let parts = tokens(whole)
        var keys = [whole]
        if let first = parts.first, first.count >= 3, !commonWords.contains(first), first != whole {
            keys.append(first)
        }
        return keys
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// First names that are also ordinary words, never matched alone.
    static let commonWords: Set<String> = ["the", "and", "you", "mom", "dad", "will", "may", "june", "april",
                                           "art", "bill", "rose", "mark", "grace", "joy", "hope", "ray", "sky"]

    static func shortLabel(_ text: String, limit: Int = 34) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ")
        guard one.count > limit else { return one }
        let cut = one.prefix(limit)
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > limit / 2 {
            return String(cut[..<space]) + "…"
        }
        return String(cut) + "…"
    }
}

// MARK: - Layout

/// Where each node sits: a force-directed layout (Fruchterman–Reingold),
/// you pinned at the centre, every start position taken from the node's id
/// so the same memory draws the same map every time.
enum MapLayout {
    static func positions(_ g: MemoryGraph, iterations: Int = 320) -> [String: CGPoint] {
        let n = g.nodes.count
        guard n > 0 else { return [:] }
        let index = Dictionary(uniqueKeysWithValues: g.nodes.enumerated().map { ($1.id, $0) })
        var p = g.nodes.map { node -> CGPoint in
            if node.kind == .you { return .zero }
            let h = stableHash(node.id)
            let angle = Double(h % 3600) / 3600 * 2 * .pi
            let radius = node.kind == .hub ? 120.0 : node.kind == .person ? 200.0 : 320.0
            let jitter = Double((h / 3600) % 100)
            return CGPoint(x: cos(angle) * (radius + jitter), y: sin(angle) * (radius + jitter))
        }
        let edges = g.edges.compactMap { e -> (Int, Int)? in
            guard let a = index[e.a], let b = index[e.b] else { return nil }
            return (a, b)
        }
        let area = 1100.0 * 1100.0 * max(1, Double(n) / 80)
        let k = (area / Double(n)).squareRoot()
        var deg = [Int](repeating: 0, count: n)
        for (a, b) in edges { deg[a] += 1; deg[b] += 1 }
        var temperature = 90.0
        let you = index[MemoryGraph.you]
        for _ in 0..<iterations {
            var d = [CGPoint](repeating: .zero, count: n)
            for i in 0..<n {
                for j in (i + 1)..<n {
                    var dx = p[i].x - p[j].x, dy = p[i].y - p[j].y
                    var dist = (dx * dx + dy * dy).squareRoot()
                    if dist < 0.01 { dx = 0.01 * Double(i - j); dy = 0.01; dist = 0.02 }
                    let f = k * k / dist
                    d[i].x += dx / dist * f; d[i].y += dy / dist * f
                    d[j].x -= dx / dist * f; d[j].y -= dy / dist * f
                }
            }
            for (a, b) in edges {
                let dx = p[a].x - p[b].x, dy = p[a].y - p[b].y
                let dist = max(0.01, (dx * dx + dy * dy).squareRoot())
                // A busy node's edges pull gently, or every meeting and
                // name collapses into one knot around it.
                let f = dist * dist / k / Double(max(deg[a], deg[b])).squareRoot()
                d[a].x -= dx / dist * f; d[a].y -= dy / dist * f
                d[b].x += dx / dist * f; d[b].y += dy / dist * f
            }
            for i in 0..<n where i != you {
                // A little gravity, so loose parts do not drift off the page.
                d[i].x -= p[i].x * 0.02 * k / 10; d[i].y -= p[i].y * 0.02 * k / 10
                let len = max(0.01, (d[i].x * d[i].x + d[i].y * d[i].y).squareRoot())
                let step = min(len, temperature)
                p[i].x += d[i].x / len * step; p[i].y += d[i].y / len * step
            }
            temperature = max(1.5, temperature * 0.985)
        }
        return Dictionary(uniqueKeysWithValues: g.nodes.enumerated().map { ($1.id, p[$0]) })
    }

    /// FNV-1a: Swift's own hash changes every launch.
    static func stableHash(_ s: String) -> Int {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return Int(h % UInt64(Int.max))
    }

    /// The smallest box holding every point.
    static func bounds(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var r = CGRect(origin: first, size: .zero)
        for q in points.dropFirst() { r = r.union(CGRect(origin: q, size: .zero)) }
        return r
    }
}
