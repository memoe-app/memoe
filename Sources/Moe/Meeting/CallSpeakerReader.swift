import AppKit
import ApplicationServices
import Foundation
import MoeMeeting

/// Reads who is in the call and who is lit from the call window itself,
/// while a meeting records, and writes `speaker-lights.ndjson` into the
/// meeting's folder. At the end, `SpeakerLightMatch` lines it up with the
/// voices and the notes get real names (see SpeakerLights.swift).
///
/// **It only reads.** Every call here copies attribute values. The one
/// write is `AXManualAccessibility = true` on the call app's application
/// element, which is how a non-VoiceOver client asks Chromium and Electron
/// to build the web page's accessibility tree at all; it changes nothing on
/// screen (unlike `AXEnhancedUserInterface`, which is never set: that is
/// the "VoiceOver is on" flag and slows window animations). Nothing is
/// typed, clicked, focused, raised, scrolled or opened — a People panel
/// that is closed stays closed.
///
/// **It cannot stall the recording.** It runs on its own queue, every AX
/// call is bounded by a 250 ms messaging timeout, a whole read by a
/// deadline, and the recording never waits on it: a hung call app costs a
/// row that says `read_failed`.
///
/// **What it has not been checked against.** The shapes it reads were taken
/// from another notetaker's binary and logs, not from a tree dumped on this
/// Mac. `Moe --call-speakers-probe` on a live call is the check, and until
/// it has been run, every reading here is a hypothesis with a log behind
/// it.
final class CallSpeakerReader: @unchecked Sendable {

    // MARK: - Where the call is

    struct Target: CustomStringConvertible {
        var pid: pid_t
        var bundleID: String
        var appName: String
        var platform: CallPlatform
        /// The call's web area (a browser tab) or window (a native app).
        var root: AXUIElement
        var source: String
        var url: String?
        var title: String?
        var description: String {
            "\(appName) (\(bundleID), pid \(pid)) — \(platform.rawValue), \(source)"
                + (url.map { ", \($0)" } ?? "") + (title.map { ", window \u{201C}\($0)\u{201D}" } ?? "")
        }
    }

    static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta", "com.google.Chrome.dev",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "company.thebrowser.dia",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "ai.perplexity.comet", "com.openai.atlas",
    ]
    static let webKitBrowsers: Set<String> = ["com.apple.Safari"]

    /// Every call window that can be read now, best first: the app the
    /// call offer named, then a browser tab on a meeting address, then a
    /// native call app's meeting window.
    static func locate(preferredBundleID: String?, deadline: Date) -> [Target] {
        var out: [Target] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, Date() < deadline else { continue }
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, perCallTimeout)
            if chromiumBrowsers.contains(id) || webKitBrowsers.contains(id) {
                for window in windows(axApp) {
                    // The window's title is the front tab's, and it is
                    // readable without the page's tree. Only a window that
                    // looks like a call gets the tree turned on: once on,
                    // Chromium keeps building it for that process, and a
                    // browser that is not in a call should not pay for it.
                    let title = string(window, kAXTitleAttribute) ?? ""
                    guard looksLikeACallTab(title) else { continue }
                    if chromiumBrowsers.contains(id) { enableManualAccessibility(pid) }
                    guard let area = webArea(in: window, deadline: deadline),
                          let url = urlString(area), let platform = CallPlatform.from(url: url) else { continue }
                    out.append(Target(pid: pid, bundleID: id, appName: app.localizedName ?? id, platform: platform,
                                      root: area, source: platform == .meet ? "meet_tab" : platform == .teams ? "teams_tab" : "zoom_web",
                                      url: url, title: title))
                }
            } else if let platform = CallPlatform.from(bundleID: id) {
                enableManualAccessibility(pid)
                for window in windows(axApp) {
                    let title = string(window, kAXTitleAttribute) ?? ""
                    // A native app's main window is its chat and calendar;
                    // only a meeting window is read, unless the call offer
                    // named this app, when its front window will do.
                    let meetingLike = title.localizedCaseInsensitiveContains("meeting")
                        || title.localizedCaseInsensitiveContains("call")
                        || title.localizedCaseInsensitiveContains("webinar")
                    guard meetingLike || id == preferredBundleID else { continue }
                    out.append(Target(pid: pid, bundleID: id, appName: app.localizedName ?? id, platform: platform,
                                      root: window, source: platform == .zoom ? "zoom_main" : "teams_main",
                                      url: nil, title: title))
                }
            }
        }
        return out.sorted { a, b in
            let ap = a.bundleID == preferredBundleID, bp = b.bundleID == preferredBundleID
            if ap != bp { return ap }
            return (a.url != nil) && (b.url == nil)
        }
    }

    /// A browser window whose front tab is plausibly a call: Meet's tab
    /// title starts "Meet", Teams's ends "Microsoft Teams", Zoom's web
    /// client says Zoom. Loose on purpose — the address is what decides.
    static func looksLikeACallTab(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.hasPrefix("meet") || t.contains("google meet") || t.contains("meet.google.com")
            || t.contains("microsoft teams") || t.contains("zoom")
    }

    // MARK: - AX, bounded

    static let perCallTimeout: Float = 0.25
    static let attributes = ["AXRole", "AXSubrole", "AXTitle", "AXValue", "AXDescription",
                             "AXDOMIdentifier", "AXDOMClassList", "AXChildren"] as CFArray

    private static var enabled = Set<pid_t>()
    private static var enabledResult: [pid_t: AXError] = [:]
    private static let enabledLock = NSLock()

    /// `AXManualAccessibility` on, once per process. Chromium and Electron
    /// build their web accessibility tree only for a client that asks.
    @discardableResult
    static func enableManualAccessibility(_ pid: pid_t) -> AXError {
        enabledLock.lock(); defer { enabledLock.unlock() }
        if enabled.contains(pid) { return enabledResult[pid] ?? .success }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, perCallTimeout)
        let r = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enabled.insert(pid)
        enabledResult[pid] = r
        return r
    }

    static func manualAccessibilityResult(_ pid: pid_t) -> AXError? {
        enabledLock.lock(); defer { enabledLock.unlock() }
        return enabledResult[pid]
    }

    static func string(_ e: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &ref) == .success else { return nil }
        if let s = ref as? String { return s.isEmpty ? nil : s }
        if let u = ref as? URL { return u.absoluteString }
        return nil
    }

    static func urlString(_ e: AXUIElement) -> String? { string(e, "AXURL") }

    static func elements(_ e: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &ref) == .success,
              let list = ref as? [AnyObject] else { return [] }
        return list.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeBitCast($0, to: AXUIElement.self) : nil }
    }

    static func windows(_ app: AXUIElement) -> [AXUIElement] { elements(app, kAXWindowsAttribute) }

    /// The page inside a browser window: the first `AXWebArea`, which in
    /// Chromium is the active tab's (a background tab has none — a known
    /// gap, and then the read says `source_missing`).
    static func webArea(in window: AXUIElement, deadline: Date) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 400, Date() < deadline {
            let (e, depth) = queue.removeFirst()
            seen += 1
            AXUIElementSetMessagingTimeout(e, perCallTimeout)
            if string(e, kAXRoleAttribute) == "AXWebArea" { return e }
            guard depth < 14 else { continue }
            for c in elements(e, kAXChildrenAttribute) { queue.append((c, depth + 1)) }
        }
        return nil
    }

    /// One element's attributes in one round trip.
    static func read(_ e: AXUIElement, parent: Int?) -> (node: AXNode, children: [AXUIElement])? {
        AXUIElementSetMessagingTimeout(e, perCallTimeout)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let list = values as? [AnyObject], list.count == 8 else { return nil }
        func s(_ i: Int) -> String? {
            if let v = list[i] as? String { return v.isEmpty ? nil : v }
            return nil
        }
        var children: [AXUIElement] = []
        if let kids = list[7] as? [AnyObject] {
            children = kids.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeBitCast($0, to: AXUIElement.self) : nil }
        }
        let classes = (list[6] as? [String]) ?? []
        return (AXNode(role: s(0) ?? "?", subrole: s(1), title: s(2), value: s(3), desc: s(4), domId: s(5),
                       classes: classes, parent: parent), children)
    }

    struct Walk {
        var nodes: [AXNode] = []
        var elements: [AXUIElement] = []
        var complete = true
        var failedReads = 0
        var rootInvalid = false
        var millis = 0
    }

    /// Breadth-first, bounded by a node count and a deadline.
    static func walk(_ root: AXUIElement, maxNodes: Int, deadline: Date) -> Walk {
        var w = Walk()
        let started = Date()
        var queue: [(AXUIElement, Int?)] = [(root, nil)]
        var head = 0
        while head < queue.count {
            guard w.nodes.count < maxNodes, Date() < deadline else { w.complete = false; break }
            let (e, parent) = queue[head]
            head += 1
            guard let r = read(e, parent: parent) else {
                w.failedReads += 1
                if parent == nil { w.rootInvalid = true }
                continue
            }
            let index = w.nodes.count
            w.nodes.append(r.node)
            w.elements.append(e)
            for c in r.children { queue.append((c, index)) }
        }
        w.millis = Int(Date().timeIntervalSince(started) * 1000)
        return w
    }

    // MARK: - One reading

    /// The tiles found by the last full walk, read again on every poll on
    /// their own — tens of nodes each instead of thousands.
    struct Cache {
        var target: Target
        var tiles: [AXUIElement]
        var at: Date
    }

    struct Reading {
        var read: CallRead
        var parse: CallRoster.Parse?
        var tileClasses: [Set<String>] = []
        var walk: Walk?
        var target: Target?
    }

    private(set) var markers: [String] = []
    private(set) var markerEverSeen = false
    private(set) var learner = MarkerLearner()
    private var learnedLogged = false
    private var cache: Cache?
    private var lastLocate = Date.distantPast
    var preferredBundleID: () -> String? = { nil }

    init() {}

    static let rediscoverEvery: TimeInterval = 10
    static let fullWalkNodes = 8000
    static let fullWalkBudget: TimeInterval = 1.2
    static let tileWalkNodes = 300
    static let pollBudget: TimeInterval = 0.4

    /// Read the call window once. `sounding` is whether the call audio is
    /// carrying sound now — what the Meet marker is learned against.
    func readOnce(sounding: Bool?) -> Reading {
        let now = Date()
        if cache == nil || now.timeIntervalSince(cache!.at) >= Self.rediscoverEvery {
            return discover(sounding: sounding)
        }
        guard let c = cache else { return discover(sounding: sounding) }
        if c.target.platform == .zoom { return discover(sounding: sounding) }
        // Fast path: each cached tile's own subtree.
        var nodes: [AXNode] = []
        let deadline = now.addingTimeInterval(Self.pollBudget)
        var tileClasses: [Set<String>] = []
        for tile in c.tiles {
            let w = Self.walk(tile, maxNodes: Self.tileWalkNodes, deadline: deadline)
            if w.rootInvalid {
                // A tile went away: somebody left, the layout changed.
                cache = nil
                return discover(sounding: sounding)
            }
            let offset = nodes.count
            nodes += w.nodes.map { n in var n = n; n.parent = n.parent.map { $0 + offset }; return n }
            tileClasses.append(Set(w.nodes.flatMap(\.classes)))
            if Date() >= deadline { break }
        }
        return reading(nodes: nodes, tileClasses: tileClasses, target: c.target, walk: nil, sounding: sounding)
    }

    private func discover(sounding: Bool?) -> Reading {
        let deadline = Date().addingTimeInterval(Self.fullWalkBudget)
        guard let target = Self.locate(preferredBundleID: preferredBundleID(), deadline: deadline).first else {
            cache = nil
            return Reading(read: CallRead(source: "none", speaking: nil, reason: "source_missing"))
        }
        if markers.isEmpty || !markers.contains(where: target.platform.shippedMarkers.contains) {
            markers = target.platform.shippedMarkers + markers.filter { !target.platform.shippedMarkers.contains($0) }
        }
        let w = Self.walk(target.root, maxNodes: Self.fullWalkNodes, deadline: Date().addingTimeInterval(Self.fullWalkBudget))
        guard !w.nodes.isEmpty else {
            cache = nil
            return Reading(read: CallRead(source: target.source, speaking: nil, reason: "read_failed"), walk: w, target: target)
        }
        let parse = CallRoster.parse(w.nodes, markers: markers)
        let tiles = parse.tiles.filter { $0.index >= 0 && $0.index < w.elements.count }.map { w.elements[$0.index] }
        cache = tiles.isEmpty ? nil : Cache(target: target, tiles: tiles, at: Date())
        let tileClasses = parse.tiles.filter { $0.index >= 0 }.map { t -> Set<String> in
            var set = Set<String>()
            var inside = Set([t.index])
            for i in t.index..<w.nodes.count {
                if i == t.index || (w.nodes[i].parent.map(inside.contains) ?? false) {
                    inside.insert(i); set.formUnion(w.nodes[i].classes)
                }
            }
            return set
        }
        var r = reading(nodes: w.nodes, tileClasses: tileClasses, target: target, walk: w, sounding: sounding, parsed: parse)
        if !w.complete && r.read.reason == nil && parse.tiles.isEmpty { r.read.reason = "partial_tree" }
        return r
    }

    private func reading(nodes: [AXNode], tileClasses: [Set<String>], target: Target, walk: Walk?,
                         sounding: Bool?, parsed: CallRoster.Parse? = nil) -> Reading {
        let parse = parsed ?? CallRoster.parse(nodes, markers: markers)
        if parse.markerNodes > 0 { markerEverSeen = true }
        // Meet's class is learned against the call audio, and only taken
        // when the shipped one has never matched in this meeting.
        if target.platform == .meet, let sounding {
            learner.observe(tileClasses: tileClasses, sounding: sounding)
            if !markerEverSeen, let learned = learner.learned, !markers.contains(learned) {
                markers.append(learned)
                if !learnedLogged {
                    learnedLogged = true
                    Log.write("meeting: call window — Meet's speaking class \(target.platform.shippedMarkers) never matched; learned \u{201C}\(learned)\u{201D} from the call audio")
                }
            }
        }
        let read = CallRead.from(parse, source: target.source, markerEverSeen: markerEverSeen, platform: target.platform)
        return Reading(read: read, parse: parse, tileClasses: tileClasses, walk: walk, target: target)
    }
}

/// The reader running for one meeting: a poll on its own queue, the log
/// appended as it goes.
final class CallSpeakerRecorder: @unchecked Sendable {
    static let interval: TimeInterval = 1.0 / 3     // 3 Hz while a window reads
    static let missingInterval: TimeInterval = 3     // backing off while there is none

    private let queue = DispatchQueue(label: "moe.meeting.call-speakers", qos: .utility)
    private let reader: CallSpeakerReader
    private let url: URL
    private let epoch: Date
    private var handle: FileHandle?
    private var writer = SpeakerLightWriter()
    private var stopped = false
    private var wroteMeta = false
    private let lock = NSLock()
    private var level: Float = -200
    private var lastReason: String?
    private var preferred: String?
    private var owner: String?

    /// The owner's name as the call shows it (`SpeakerLightWriter.ownerName`),
    /// once their own tile has lit; nil before.
    var ownerName: String? { lock.lock(); defer { lock.unlock() }; return owner }

    init(folder: URL, epoch: Date) {
        url = folder.appendingPathComponent(SpeakerLightLog.fileName)
        self.epoch = epoch
        reader = CallSpeakerReader()
        reader.preferredBundleID = { [weak self] in self?.preferredBundleID }
    }

    /// The app the call offer named, when the meeting began from one: it
    /// is read first, and its front window counts even without "meeting"
    /// in the title.
    var preferredBundleID: String? {
        get { lock.lock(); defer { lock.unlock() }; return preferred }
        set { lock.lock(); preferred = newValue; lock.unlock() }
    }

    /// Every read: which call the window showed (its platform and
    /// address), or nil when none was in front, at seconds into the
    /// meeting. On the reader's own queue. `CallSwitch` decides from it
    /// when the meeting has moved on to another call.
    var onCallSeen: (@Sendable (CallPlatform?, String?, Double) -> Void)?

    /// The call audio's level now, from the meeting's own meters.
    func noteSystemLevel(_ db: Float) { lock.lock(); level = db; lock.unlock() }
    private var sounding: Bool { lock.lock(); defer { lock.unlock() }; return level > -50 }

    func start() {
        queue.async { [self] in
            guard AXIsProcessTrusted() else {
                Log.write("meeting: call window not read — Accessibility is not allowed for Memoe, so speakers keep their numbers")
                return
            }
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            handle = try? FileHandle(forWritingTo: url)
            tick()
        }
    }

    private func tick() {
        guard !stopped else { return }
        let r = reader.readOnce(sounding: sounding)
        let t = Date().timeIntervalSince(epoch)
        if !wroteMeta, let target = r.target {
            wroteMeta = true
            append([SpeakerLightWriter.metaLine(platform: target.platform, client: target.url == nil ? "app" : "browser",
                                                startedAt: epoch, markers: reader.markers)])
            Log.write("meeting: reading the call window — \(target)")
        }
        if wroteMeta {
            append(writer.lines(for: r.read, at: t))
            let name = writer.ownerName
            lock.lock(); owner = name; lock.unlock()
        }
        onCallSeen?(r.target?.platform, r.target?.url, t)
        if r.read.reason != lastReason {
            lastReason = r.read.reason
            if let reason = r.read.reason, wroteMeta { Log.write("meeting: call window \(reason) at \(Timeline.clock(t))") }
        }
        let next = r.read.reason == "source_missing" ? Self.missingInterval : Self.interval
        queue.asyncAfter(deadline: .now() + next) { [weak self] in self?.tick() }
    }

    private func append(_ lines: [String]) {
        guard !lines.isEmpty, let handle else { return }
        handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// Stops reading and closes the file with its `end` row. Returns once
    /// the queue has finished the read in hand, so the file is complete for
    /// the notes — and never blocks a thread while it waits.
    func stop() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in close(); done.resume() }
        }
    }

    /// The same, for a path that cannot wait: the meeting is being
    /// abandoned or saved without notes.
    func stopSoon() { queue.async { [self] in close() } }

    private func close() {
        guard !stopped else { return }
        stopped = true
        if wroteMeta { append([SpeakerLightWriter.endLine(at: Date().timeIntervalSince(epoch))]) }
        try? handle?.close()
        handle = nil
        // A meeting the window never showed leaves no file: no lights is
        // the honest record of that, and the notes do not change.
        if !wroteMeta { try? FileManager.default.removeItem(at: url) }
    }
}

// MARK: - The probe

/// `Moe --call-speakers-probe [seconds] [dump.json]` and
/// `Moe --speaker-lights <meeting folder>`: what the reader can see right
/// now, and what the match made of a saved meeting. For the owner on a live
/// call; nothing here records, and nothing leaves the Mac.
enum CallSpeakerProbe {
    static func say(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }

    static func run(seconds: Double, dump: URL?) -> Int32 {
        say("call-speakers-probe: reading the call window for \(Int(seconds)) s. Nothing is clicked, typed or recorded.")
        guard AXIsProcessTrusted() else {
            say("""
                ✗ This process is not allowed to use Accessibility, so every window reads as empty —
                  which looks exactly like a call app that exposes nothing. Allow it under
                  System Settings › Privacy & Security › Accessibility, then run this again.
                """)
            return 2
        }
        let deadline = Date().addingTimeInterval(4)
        let targets = CallSpeakerReader.locate(preferredBundleID: nil, deadline: deadline)
        say("\n1. Call windows found: \(targets.count)")
        for t in targets {
            let manual = CallSpeakerReader.manualAccessibilityResult(t.pid)
            say("   • \(t)")
            say("     AXManualAccessibility: \(manual.map { $0 == .success ? "set" : "refused (AXError \($0.rawValue))" } ?? "not needed")")
        }
        if targets.isEmpty {
            let browsers = NSWorkspace.shared.runningApplications.filter {
                CallSpeakerReader.chromiumBrowsers.contains($0.bundleIdentifier ?? "") || CallSpeakerReader.webKitBrowsers.contains($0.bundleIdentifier ?? "")
            }
            say("""
                   None. A Meet or Teams call must be the FRONT tab of a browser window (a background
                   tab has no page tree), or the Zoom/Teams app must have its meeting window open.
                   Browser windows seen: \(browsers.map { app in
                       CallSpeakerReader.windows(AXUIElementCreateApplication(app.processIdentifier))
                           .map { "\u{201C}\(CallSpeakerReader.string($0, kAXTitleAttribute) ?? "")\u{201D}" }.joined(separator: ", ")
                   }.joined(separator: "; "))
                """)
            return 3
        }
        let target = targets[0]

        // One full walk, described.
        let w = CallSpeakerReader.walk(target.root, maxNodes: CallSpeakerReader.fullWalkNodes,
                                       deadline: Date().addingTimeInterval(3))
        say("\n2. Full read of \(target.source): \(w.nodes.count) nodes in \(w.millis) ms"
            + (w.complete ? "" : " (stopped early at the cap or the deadline)")
            + (w.failedReads > 0 ? ", \(w.failedReads) reads failed" : ""))
        let withClasses = w.nodes.filter { !$0.classes.isEmpty }.count
        let withIds = w.nodes.filter { $0.domId != nil }.count
        say("   nodes with AXDOMClassList: \(withClasses); with AXDOMIdentifier: \(withIds)")
        if withClasses == 0 {
            say("   ✗ No DOM classes at all: the page tree is not exposed (AXManualAccessibility did not take,")
            say("     or this is not a Chromium page). The marker classes cannot be seen this way.")
        }
        var counts: [String: Int] = [:]
        for n in w.nodes { for c in n.classes { counts[c, default: 0] += 1 } }
        say("   most common classes: " + counts.sorted { $0.value > $1.value }.prefix(30).map { "\($0.key)×\($0.value)" }.joined(separator: " "))
        let roster = w.nodes.filter { $0.domId?.hasPrefix("calling-roster-item-") == true }
        if !roster.isEmpty { say("   Teams roster items: \(roster.count)") }
        let markers = target.platform.shippedMarkers
        let parse = CallRoster.parse(w.nodes, markers: markers)
        say("\n3. Speaking marker \(markers.isEmpty ? "(none for this platform; label-based)" : markers.joined(separator: ", ")): "
            + "on \(parse.markerNodes) node(s), \(parse.unplacedMarkers) not inside any tile")
        say("   Tiles (a tile = the largest part of the page holding one name and no other):")
        for t in parse.tiles {
            var classes: [String] = []
            if t.index >= 0 { classes = w.nodes[t.index].classes }
            say("   • \(t.name)\(t.isSelf ? " (you)" : "")\(t.lit ? "  ← LIT" : "")  [\(t.index >= 0 ? w.nodes[t.index].role : "label")\(classes.isEmpty ? "" : " ." + classes.prefix(4).joined(separator: "."))]")
        }
        if parse.tiles.isEmpty { say("   none — no text on the page looked like a person's name.") }
        if let dump {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
            if (try? enc.encode(w.nodes).write(to: dump)) != nil {
                say("   The whole read is in \(dump.path) — it holds participants' names; scrub before sharing.")
            }
        }

        // Then poll, as a meeting would.
        say("\n4. Polling at 3 Hz for \(Int(seconds)) s — each change of who is lit:")
        let reader = CallSpeakerReader()
        reader.preferredBundleID = { target.bundleID }
        let started = Date()
        var last = ""
        var reads = 0, unknown = 0, lit = 0
        var toggles: [String: (on: Int, changes: Int, last: Bool)] = [:]
        while Date().timeIntervalSince(started) < seconds {
            let r = reader.readOnce(sounding: nil)
            reads += 1
            if r.read.speaking == nil { unknown += 1 } else if r.read.speaking?.isEmpty == false { lit += 1 }
            let names = (r.parse?.speaking ?? []).joined(separator: ", ")
            let line = r.read.reason.map { "unknown (\($0))" } ?? (names.isEmpty ? "nobody lit" : "lit: \(names)")
            if line != last {
                say(String(format: "   [%5.1f s] ", Date().timeIntervalSince(started)) + line)
                last = line
            }
            // Classes that come and go on some tiles but not all: the
            // candidates for a speaking marker if the shipped one is stale.
            let total = r.tileClasses.count
            for c in Set(r.tileClasses.flatMap { $0 }) {
                let on = r.tileClasses.filter { $0.contains(c) }.count
                let isOn = on > 0 && (total == 1 || on < total)
                var s = toggles[c] ?? (0, 0, false)
                if isOn { s.on += 1 }
                if isOn != s.last { s.changes += 1 }
                s.last = isOn
                toggles[c] = s
            }
            Thread.sleep(forTimeInterval: CallSpeakerRecorder.interval)
        }
        say("\n5. \(reads) reads: \(lit) with someone lit, \(reads - lit - unknown) with nobody, \(unknown) unknown.")
        let movers = toggles.filter { $0.value.changes >= 4 }.sorted { $0.value.changes > $1.value.changes }.prefix(10)
        if !movers.isEmpty {
            say("   Classes that came and went on some tiles (if the marker above never lit, the real one is likely here):")
            for (c, s) in movers { say("   • \(c): on in \(s.on) reads, changed \(s.changes) times") }
        }
        say("""

            What to send back (no names needed): the counts in 2, whether 3 found the marker and the
            right number of tiles, and whether 4 lit the right person when each person spoke.
            """)
        return 0
    }

    /// The match on a saved meeting: its transcript's lines against its
    /// lights file (or any Wispr-shaped log given as the second argument).
    @MainActor
    static func match(folder: URL, lights: URL?) -> Int32 {
        guard let record = try? MeetingRecord.load(folder.appendingPathComponent("meeting.json")),
              let transcript = try? String(contentsOf: folder.appendingPathComponent(record.transcriptFile), encoding: .utf8) else {
            say("speaker-lights: no meeting.json and transcript in \(folder.path)")
            return 2
        }
        let file = lights ?? folder.appendingPathComponent(SpeakerLightLog.fileName)
        guard let text = try? String(contentsOf: file, encoding: .utf8), let log = SpeakerLightLog.parse(text) else {
            say("speaker-lights: no readable lights log at \(file.path)")
            return 3
        }
        let segments = Timeline.parse(transcript, names: record.nameBook)
        let invited = SpeakerNaming.nameable(attendees: record.attendees, youName: MeetingSession.ownerName())
        let r = SpeakerLightMatch.match(log: log, clockOffset: log.clockOffset(meetingStartedAt: record.startedAt),
                                        segments: segments, youName: MeetingSession.ownerName(), invited: invited)
        say(r.line.replacingOccurrences(of: "; ", with: "\n  "))
        let roster = CleanupContext.rosterNames(log)
        say("  roster: \(log.participants.count) row(s) read, \(roster.count) taken as people: " + roster.joined(separator: ", "))
        for v in r.voices {
            if case .mixed(let splits) = v.verdict, !splits.isEmpty {
                say("  speaker \(v.speaker) changes hands at " + splits.map { "\(Timeline.clock($0.at)) \($0.from)→\($0.to)" }.joined(separator: ", "))
            }
        }
        return 0
    }
}
