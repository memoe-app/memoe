import Foundation
import Testing
@testable import MoeMeeting

// The pure half of reading a call window (`CallRoster`, `MarkerLearner`,
// `SpeakerLightWriter`).
//
// **These trees are synthetic.** No live Meet or Teams tree has been dumped
// through Memoe yet, so they test the rules — a tile is the highest
// ancestor of one name, a marker class lights what contains it, unknown is
// not nobody — and not Meet's real shape. The class names are the ones
// Wispr's logs carry for the 2026-12-07 calls. `Moe --call-speakers-probe`
// on a live call is what checks the shape; when it has been run, its dump
// belongs here, scrubbed.

struct CallRosterTests {

    /// A grid: root → grid → tile × 3, each tile holding a name label and,
    /// for whoever is speaking, a node carrying the marker class.
    static func grid(lit: Set<String>, marker: String = "kssMZb", names: [String] = ["Sam Rivers", "Tal Oren", "Person O (You)"]) -> [AXNode] {
        var nodes = [AXNode(role: "AXWebArea"), AXNode(role: "AXGroup", classes: ["grid"], parent: 0)]
        for name in names {
            let tile = nodes.count
            nodes.append(AXNode(role: "AXGroup", classes: ["tile"], parent: 1))
            nodes.append(AXNode(role: "AXGroup", classes: ["video"], parent: tile))
            nodes.append(AXNode(role: "AXButton", desc: "More options for \(name)", parent: tile))
            nodes.append(AXNode(role: "AXStaticText", value: name, parent: tile))
            nodes.append(AXNode(role: "AXGroup", classes: lit.contains(name) ? ["ring", marker] : ["ring"], parent: tile))
        }
        // Controls bar, outside the grid.
        nodes.append(AXNode(role: "AXButton", desc: "Turn off microphone", parent: 0))
        nodes.append(AXNode(role: "AXButton", desc: "Leave call", parent: 0))
        return nodes
    }

    @Test func eachPersonIsOneTileAndTheMarkerLightsTheirs() {
        let p = CallRoster.parse(Self.grid(lit: ["Tal Oren"]), markers: ["kssMZb"])
        #expect(p.names == ["Sam Rivers", "Tal Oren", "Person O"])
        #expect(p.speaking == ["Tal Oren"])
        #expect(p.tiles.first { $0.name == "Person O" }?.isSelf == true)
        #expect(p.markerNodes == 1)
        #expect(p.unplacedMarkers == 0)
        // The tile is the whole tile, not the name label: the reader polls
        // that subtree alone between full reads, and the marker has to be
        // inside it. Revert the climb and this is the label (index 5).
        #expect(p.tiles.first?.index == 2)
        #expect(p.tiles.map { nodesRole(Self.grid(lit: []), $0.index) } == ["AXGroup", "AXGroup", "AXGroup"])
    }

    func nodesRole(_ nodes: [AXNode], _ i: Int) -> String { nodes[i].role }

    @Test func controlsAreNotPeople() {
        for label in ["Turn off microphone", "Leave call", "More options", "Present now", "Raise hand",
                      "Meeting details", "Chat with everyone", "You", "10:32 AM", "3"] {
            #expect(!CallRoster.isNameLike(label), "\(label)")
        }
        for name in ["Sam Rivers", "Tal", "Ana de la Cruz", "O'Neil", "Jean-Luc Picard", "דני"] {
            #expect(CallRoster.isNameLike(name), "\(name)")
        }
    }

    @Test func aMarkerBesideTheTileIsPlacedOnTheOneNameAboveIt() {
        // The ring as a sibling of the tile, inside a wrapper that holds
        // only that tile.
        var nodes = [AXNode(role: "AXWebArea"), AXNode(role: "AXGroup", parent: 0)]
        nodes.append(AXNode(role: "AXGroup", parent: 1))                       // wrapper 2
        nodes.append(AXNode(role: "AXGroup", parent: 2))                       // tile 3
        nodes.append(AXNode(role: "AXStaticText", value: "Sam Rivers", parent: 3))
        nodes.append(AXNode(role: "AXGroup", parent: 1))                       // wrapper 5
        nodes.append(AXNode(role: "AXStaticText", value: "Tal Oren", parent: 5))
        nodes.append(AXNode(role: "AXGroup", classes: ["vdi-frame-occlusion"], parent: 2))
        let p = CallRoster.parse(nodes, markers: ["vdi-frame-occlusion"])
        #expect(p.speaking == ["Sam Rivers"])
    }

    @Test func zoomsActiveSpeakerLabelLightsTheName() {
        let nodes = [AXNode(role: "AXWindow"),
                     AXNode(role: "AXStaticText", value: "Sam Rivers", parent: 0),
                     AXNode(role: "AXGroup", desc: "Active speaker, Tal Oren", parent: 0)]
        let p = CallRoster.parse(nodes, markers: [])
        #expect(p.speaking == ["Tal Oren"])
    }

    // MARK: Unknown is not nobody

    /// Revert: drop the `markerEverSeen` check and a renamed marker class
    /// writes "nobody is speaking" for the whole meeting.
    @Test func noMarkerEverSeenIsUnknownNotNobody() {
        let p = CallRoster.parse(Self.grid(lit: []), markers: ["kssMZb"])
        let before = CallRead.from(p, source: "meet_tab", markerEverSeen: false, platform: .meet)
        #expect(before.speaking == nil)
        #expect(before.reason == "indicator_unavailable")
        let after = CallRead.from(p, source: "meet_tab", markerEverSeen: true, platform: .meet)
        #expect(after.speaking == [])
        #expect(after.reason == nil)
    }

    @Test func aTreeWithNoTilesIsAPartialRead() {
        let r = CallRead.from(CallRoster.parse([AXNode(role: "AXWebArea")], markers: ["kssMZb"]),
                              source: "meet_tab", markerEverSeen: true, platform: .meet)
        #expect(r.speaking == nil)
        #expect(r.reason == "partial_tree")
    }

    @Test func platformsFromAddressAndApp() {
        #expect(CallPlatform.from(url: "https://meet.google.com/abc-defg-hij") == .meet)
        #expect(CallPlatform.from(url: "https://teams.microsoft.com/v2/") == .teams)
        #expect(CallPlatform.from(url: "https://teams.live.com/v2/") == .teams)
        #expect(CallPlatform.from(url: "https://www.google.com/search?q=meet.google.com") == nil)
        #expect(CallPlatform.from(bundleID: "us.zoom.xos") == .zoom)
        #expect(CallPlatform.from(bundleID: "com.microsoft.teams2") == .teams)
        #expect(CallPlatform.from(bundleID: "com.google.Chrome") == nil)
    }
}

struct MarkerLearnerTests {

    /// Meet renamed its marker: the class that comes and goes with the call
    /// audio is learned; a class on every tile at once and a class that
    /// never moves are not. Revert the every-tile rule and `gridPulse`,
    /// which follows the audio just as well, is learned instead.
    @Test func theClassThatFollowsTheAudioIsLearned() {
        var l = MarkerLearner()
        for i in 0..<80 {
            let sounding = (i / 4) % 2 == 0
            var tiles: [Set<String>] = [["tile", "name"], ["tile", "name"], ["tile", "name", "pinned"]]
            if sounding {
                tiles[i % 2].insert("newMarkerX")
                // On every tile at once whenever anyone talks: a grid-wide
                // animation, which says nothing about who.
                for t in tiles.indices { tiles[t].insert("gridPulse") }
            }
            l.observe(tileClasses: tiles, sounding: sounding)
        }
        #expect(l.learned == "newMarkerX")
    }

    @Test func tooLittleEvidenceLearnsNothing() {
        var l = MarkerLearner()
        for i in 0..<10 { l.observe(tileClasses: [["a"], i % 2 == 0 ? ["b"] : []], sounding: i % 2 == 0) }
        #expect(l.learned == nil)
    }
}

struct SpeakerLightWriterTests {

    @Test func whatTheWriterWritesTheMatcherReads() {
        var w = SpeakerLightWriter(heartbeat: 10)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var lines = [SpeakerLightWriter.metaLine(platform: .meet, client: "chrome", startedAt: start, markers: ["kssMZb"])]
        let people = [(id: "sam rivers", name: "Sam Rivers", isSelf: false), (id: "person o", name: "Person O", isSelf: true)]
        lines += w.lines(for: CallRead(source: "meet_tab", people: people, speaking: ["sam rivers"]), at: 0)
        lines += w.lines(for: CallRead(source: "meet_tab", people: people, speaking: ["sam rivers"]), at: 0.3)
        lines += w.lines(for: CallRead(source: "meet_tab", people: people, speaking: ["sam rivers"]), at: 10.5)
        lines += w.lines(for: CallRead(source: "meet_tab", speaking: nil, reason: "source_missing"), at: 12)
        lines.append(SpeakerLightWriter.endLine(at: 20))
        // Change-only, plus the heartbeat: 0 s, 10.5 s, then the failure.
        #expect(lines.filter { $0.contains("\"obs\"") }.count == 3)
        #expect(lines.filter { $0.contains("\"participant\"") }.count == 2)
        let log = SpeakerLightLog.parse(lines.joined(separator: "\n"))
        #expect(log?.meta.heartbeat == 10)
        #expect(log?.meta.platform == "google_meet")
        #expect(log?.participants.first?.name == "Sam Rivers")
        #expect(log?.participants.last?.isSelf == true)
        #expect(log?.observations.last?.speaking == nil)
        #expect(log?.end == 20)
        #expect(log?.clockOffset(meetingStartedAt: start) == 0)
    }
}
