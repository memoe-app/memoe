import Foundation
import Testing
@testable import Moe

/// **Memory › Map** (owner, 2026-12-25): a graph view with you in the middle.
///
/// Falsifiers: stop joining a line to the person it names, join a name that
/// is an ordinary word when it is written as the word, lose a meeting's people, or let the layout move
/// you off the centre or change between two runs, and a test here goes red.
@Suite("Memory › Map")
struct MemoryMapTests {

    func line(_ id: String, _ text: String, file: String, kind: MemoryLine.Kind = .stable,
              origin: MemoryLine.Origin? = nil) -> MemoryLine {
        MemoryLine(id: id, section: file == "people" ? .things : .you, text: text,
                   origin: origin ?? .claim(id: id), source: "gmail", sureness: .sure,
                   file: file, kind: kind, support: 2, date: "2026-12-01")
    }

    var lines: [MemoryLine] {
        [line("p1", "**Dana Roth** — runs the studio with you", file: "people"),
         line("p2", "**Mark** — your brother", file: "people"),
         line("i1", "Runs a two-person web studio with Dana", file: "identity"),
         line("i2", "Wants to mark the anniversary quietly", file: "identity"),
         line("t1", "Moving house in November with Dana Roth's help", file: "threads", kind: .event)]
    }

    var graph: MemoryGraph {
        let meeting = MemoryGraph.Meeting(id: "2026-12-01-1000", title: "Pricing review", date: Date(),
                                          people: ["Dana Roth", "sam@example.com"], summary: "Prices stay.")
        let other = MemoryGraph.Meeting(id: "2026-12-02-1000", title: "Catch-up with Mark",
                                        date: Date(), people: [], summary: "")
        return MemoryGraph.build(sections: MemoryReader.sections(lines: lines, checks: []),
                                 meetings: [meeting, other])
    }

    func joined(_ g: MemoryGraph, _ a: String, _ b: String) -> Bool {
        g.neighbours(of: a).contains(b)
    }

    @Test func youAreTheCentreAndThePeopleAreAroundYou() {
        let g = graph
        #expect(g.nodes.first?.kind == .you)
        #expect(joined(g, "you", "p:dana roth") && joined(g, "you", "p:mark"))
        #expect(joined(g, "you", "h:you") && joined(g, "you", "h:now") && joined(g, "you", "h:meetings"))
    }

    @Test func aLineIsJoinedToItsPartAndToEveryoneItNames() {
        let g = graph
        #expect(joined(g, "l:i1", "h:you"))
        #expect(joined(g, "l:i1", "p:dana roth"))      // by first name
        #expect(joined(g, "l:t1", "h:now") && joined(g, "l:t1", "p:dana roth"))
        // "mark the anniversary" is a verb, not the brother
        #expect(!joined(g, "l:i2", "p:mark"))
    }

    @Test func aMeetingIsJoinedToItsPeopleByRecordOrByName() {
        let g = graph
        #expect(joined(g, "m:2026-12-01-1000", "p:dana roth"))
        #expect(joined(g, "m:2026-12-01-1000", "h:meetings"))
        #expect(!g.nodes.contains { $0.label.contains("@") })
        // Mark is a common word: named with a capital, he is there
        #expect(joined(g, "m:2026-12-02-1000", "p:mark"))
    }

    @Test func nothingKnownIsAnEmptyMap() {
        #expect(MemoryGraph.build(sections: MemoryReader.sections(lines: [], checks: [])).isEmpty)
    }

    @Test func theLayoutKeepsYouInTheMiddleAndIsTheSameEveryTime() {
        let g = graph
        let a = MapLayout.positions(g, iterations: 120)
        let b = MapLayout.positions(g, iterations: 120)
        #expect(a == b)
        #expect(a["you"] == .zero)
        #expect(Set(a.keys) == Set(g.nodes.map(\.id)))
        // and spread out: no two dots on top of each other
        let pts = Array(a.values)
        for i in pts.indices { for j in pts.indices where j > i {
            #expect(hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y) > 1)
        } }
    }

    @Test func theDatabaseIsRecallsIndexInMoesHome() {
        #expect(MemoryReader.database.path.hasSuffix("/recall/index.sqlite"))
        #expect(MemoryReader.database.path.hasPrefix(Paths.home.path))
    }
}

@Suite("Memory › Map › names that come up")
struct MemoryMapTopicTests {
    @Test func capitalisedWordsInsideASentenceAreNamesAndRunsStayTogether() {
        let names = Set(MemoryGraph.capitalised("Client Rite Care worried about HIPAA. Owner sends the deck to Michael on Monday."))
        #expect(names.contains("Rite Care") && names.contains("HIPAA") && names.contains("Michael"))
        #expect(!names.contains("Client") && !names.contains("Owner") && !names.contains("Monday"))
    }

    @Test func aNameInThreeThingsJoinsThem() {
        func l(_ id: String, _ t: String) -> MemoryLine {
            MemoryLine(id: id, section: .things, text: t, origin: .hermes(group: "memory"), source: "",
                       sureness: nil)
        }
        let lines = [l("a", "Deck for the PVC pilot with Colin."), l("b", "Ask Colin about the guard."),
                     l("c", "Standup with Colin and Sarah."), l("d", "Sarah owns the grid.")]
        let g = MemoryGraph.build(sections: MemoryReader.sections(lines: lines, checks: []))
        #expect(g.neighbours(of: "t:colin").count == 3)
        #expect(!g.nodes.contains { $0.id == "t:sarah" })      // only twice
    }
}

@Suite("Memory › a long note has a headline")
struct MemoryLeadTests {
    @Test func aLongNoteSplitsAtItsFirstClauseAndAShortOneIsWhole() {
        let long = "Eli and Meir are the founders; the person is considering asking about getting an ownership stake. Project Atlas (Pulse, uncle Eli's co): client Rite Care worried about HIPAA handling."
        let split = MemoryReader.lead(long)
        #expect(split?.0 == "Eli and Meir are the founders; ")
        #expect(split.map { $0.0 + $0.1 } == long)
        #expect(MemoryReader.lead("Sister Bailee's birthday is Dec 24.") == nil)
    }
}
