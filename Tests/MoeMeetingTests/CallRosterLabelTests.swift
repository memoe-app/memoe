import Foundation
import Testing
@testable import MoeMeeting

/// What a call window shows that is not a person, and the nameless tile that
/// is one. Synthetic names throughout; the shape is the 2026-12-08 Teams
/// call, where the reader took 66 "participants" from a call of eleven —
/// the tab's app rail, the chat sidebar once it was opened, the meeting's
/// title — read "Favorites" as the owner's own tile, and named a guest's
/// badge, "Unverified", as a speaker for fifteen minutes. Every real
/// speaker's tile lit at least once; none of the others ever did.
struct CallRosterLabelTests {

    static func log(_ rows: [String]) -> SpeakerLightLog {
        SpeakerLightLog.parse(rows.joined(separator: "\n"))!
    }

    /// `n` ten-second readings, lighting `pid(i)` at reading i.
    static func readings(_ n: Int, _ pid: (Int) -> String?) -> [String] {
        (0..<n).map { i in
            let lit = pid(i).map { "\"\($0)\"" } ?? ""
            return #"{"obs":{"tMs":\#(i * 10000),"speaking":[\#(lit)]}}"#
        } + [#"{"end":{"tMs":\#(n * 10000)}}"#]
    }

    // MARK: Badges

    /// Revert: the `isBadgeOnly` guard in `normalise` and a bare
    /// "Unverified" comes back as a name.
    @Test func aBadgeOnItsOwnIsNoOne() {
        for badge in ["Unverified", "External", "(Guest)", "Organizer", "External, Organizer", "unverified"] {
            #expect(SpeakerLightNames.normalise(badge) == nil, "\(badge) is a badge, not a person")
        }
        // Beside a name it still only comes off.
        #expect(SpeakerLightNames.normalise("Sam Rivers Unverified")?.name == "Sam Rivers")
        #expect(SpeakerLightNames.normalise("Sam Rivers (Guest)")?.name == "Sam Rivers")
    }

    // MARK: Who counts as a participant

    static let busyWindow: [String] = [
        #"{"participant":{"pid":"p1","name":"Person A","self":false}}"#,
        #"{"participant":{"pid":"p2","name":"Person O","self":true}}"#,
        #"{"participant":{"pid":"p3","name":"Favorites","self":true}}"#,
        #"{"participant":{"pid":"p4","name":"Copilot","self":false}}"#,
        #"{"participant":{"pid":"p5","name":"Weekly Sync","self":false}}"#,
        #"{"participant":{"pid":"p6","name":"Kim Lee","self":false}}"#,
        #"{"participant":{"pid":"p7","name":"Tal Oren","self":false}}"#,
    ]

    /// Revert: the `!lit.contains(p.pid), !onInvite` line in `people` and
    /// the rail, the title and a chat contact are people again — and the
    /// cleanup is handed them as names to correct towards.
    @Test func onlyATileThatLitOrAnInviteeIsAParticipant() {
        // Person A and the owner light; Kim Lee is a chat contact who never
        // does; Tal Oren is invited and never speaks.
        let l = Self.log(Self.busyWindow + Self.readings(10) { $0 % 2 == 0 ? "p1" : "p2" })
        let names = Set(SpeakerLightMatch.people(l, invited: ["Tal Oren"]).values.map(\.name))
        #expect(names == ["Person A", "Person O", "Tal Oren"])
        let roster = CleanupContext.rosterNames(l)
        #expect(!roster.contains("Copilot"))
        #expect(!roster.contains("Favorites"))
        #expect(!roster.contains("Weekly Sync"))
        #expect(!roster.contains("Kim Lee"))
    }

    /// Revert the same line and the owner is "Favorites", by roster.
    @Test func theOwnerIsTheSelfTileThatLitNotAnotherMarkedSelf() {
        let l = Self.log(Self.busyWindow + Self.readings(10) { $0 % 2 == 0 ? "p1" : "p2" })
        let segs = [Segment(start: 0, end: 9, speaker: .them(1), text: ""),
                    Segment(start: 20, end: 29, speaker: .them(1), text: "")]
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0, segments: segs)
        #expect(r.owner == "Person O")
        #expect(r.ownerFrom == "roster")
    }

    /// Where no light was ever readable there is nothing to tell a tile
    /// from a label by, and the roster is taken as read, as it always was.
    @Test func withNoLightAtAllTheRosterIsTakenAsRead() {
        let l = Self.log(Self.busyWindow + [#"{"obs":{"tMs":0,"speaking":null,"reason":"indicator_unavailable"}}"#,
                                            #"{"end":{"tMs":10000}}"#])
        let names = Set(SpeakerLightMatch.people(l, invited: []).values.map(\.name))
        #expect(names.contains("Person A"))
        #expect(names.contains("Kim Lee"))
    }

    // MARK: The nameless tile

    /// A guest's tile that carried only its badge, lit while someone
    /// spoke. Drop nameless tiles from `people` altogether (the
    /// `isBadgeOnly` branch there) and Person A, who holds 40 % of this
    /// voice's light, takes it with 100 % and is named.
    @Test func aNamelessTileHoldsItsLightAndNamesNobody() {
        let rows = [#"{"participant":{"pid":"a","name":"Person A"}}"#,
                    #"{"participant":{"pid":"g","name":"Unverified"}}"#]
            + Self.readings(10) { $0 < 6 ? "g" : "a" }
        let r = SpeakerLightMatch.match(log: Self.log(rows), clockOffset: 0,
                                        segments: [Segment(start: 0, end: 100, speaker: .them(1), text: "")])
        #expect(r.voice(1)?.name == nil)
        #expect(r.voice(1)?.top?.anonymous == true)
        #expect(r.voice(1)?.shares.contains { $0.name == "Unverified" } == false)
    }

    /// All of a voice's light on the nameless tile: before, this voice was
    /// named after the badge.
    @Test func aVoiceLitOnlyByANamelessTileIsNotNamedAfterItsBadge() {
        let rows = [#"{"participant":{"pid":"a","name":"Person A"}}"#,
                    #"{"participant":{"pid":"g","name":"Unverified"}}"#]
            + Self.readings(10) { $0 < 9 ? "g" : "a" }
        let r = SpeakerLightMatch.match(log: Self.log(rows), clockOffset: 0,
                                        segments: [Segment(start: 0, end: 80, speaker: .them(1), text: ""),
                                                   Segment(start: 90, end: 100, speaker: .them(2), text: "")])
        #expect(r.voice(1)?.name == nil)
        #expect(r.voice(1)?.verdict == .unsure)
        // And it is no candidate either.
        var book = SpeakerNameBook(names: [])
        book.applyPlatform(r)
        #expect(book.entry(for: 1)?.candidates.contains { $0.lowercased().contains("tile") || $0 == "Unverified" } != true)
    }

    /// Lines lit only by the nameless tile stay where the diarizer put
    /// them: it may be a room of people on one guest's computer. Revert the
    /// `nameless` guard in `SpeakerLightRefine.holder` and those lines are
    /// carved out into a new voice of their own.
    @Test func theLinePassMovesNothingToANamelessTile() {
        let rows = [#"{"participant":{"pid":"a","name":"Person A"}}"#,
                    #"{"participant":{"pid":"g","name":"Unverified"}}"#]
            + Self.readings(12) { $0 < 9 ? "a" : "g" }
        let segs = (0..<12).map { i in Segment(start: Double(i * 10), end: Double(i * 10 + 9), speaker: .them(1), text: "line \(i)") }
        let out = SpeakerLightRefine.refine(log: Self.log(rows), clockOffset: 0, segments: segs)
        #expect(Set(out.segments.map(\.speaker)) == [.them(1)])
        #expect(out.result.voice(1)?.name == "Person A")
    }

    // MARK: The owner's name, for the captions

    /// Revert: `selfIds.intersection(everLit)` → `selfIds` and "Favorites"
    /// is the owner's name the captions are given.
    @Test func theWriterKnowsTheOwnerOnlyOnceTheirOwnTileHasLit() {
        var w = SpeakerLightWriter(heartbeat: 10)
        let people = [(id: "favorites", name: "Favorites", isSelf: true),
                      (id: "person o", name: "Person O", isSelf: true),
                      (id: "sam rivers", name: "Sam Rivers", isSelf: false)]
        _ = w.lines(for: CallRead(source: "teams_tab", people: people, speaking: ["sam rivers"]), at: 0)
        #expect(w.ownerName == nil)
        _ = w.lines(for: CallRead(source: "teams_tab", people: people, speaking: ["person o"]), at: 1)
        #expect(w.ownerName == "Person O")
    }

    /// Revert the owner sentence in `CaptureCaption.user` and the caption
    /// is not told which tile is "you".
    @Test func theCaptionIsToldTheOwnerIsYou() {
        #expect(CaptureCaption.system.contains("call them \"you\""))
        let u = CaptureCaption.user(reason: "slide", recentLines: "", owner: "Person O")
        #expect(u.contains("\"Person O\" on the call is you"))
        #expect(!CaptureCaption.user(reason: "slide", recentLines: "").contains("is you"))
    }
}
