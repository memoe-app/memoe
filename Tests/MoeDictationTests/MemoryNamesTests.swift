import Foundation
import Testing
@testable import MoeDictation

/// What counts as a name in Moe's memory (`MemoryNames`). Every term becomes
/// a case-insensitive rule and a rescoring target, so the misses that matter
/// are the everyday words that must *not* get in.
struct MemoryNamesTests {

    /// The profile's own shape: one fact per line, people in bold first.
    let people = """
    # People

    - **Siobhan Kearney** — runs design at Figma [calendar, 2026-11-18, high]
    - **Nithya** — sister, lives in Reykjavik [whatsapp, 2026-11-23, med]
    """

    @Test func boldNamesAreThePeopleAndComeFirst() {
        let names = MemoryNames.extract([people])
        #expect(Array(names.prefix(3)) == ["Siobhan", "Kearney", "Nithya"])
        #expect(names.contains("Figma"))
        #expect(names.contains("Reykjavik"))
    }

    @Test func theProvenanceTailIsNotAName() {
        let names = MemoryNames.extract(["- Works with Priyanka on the launch [Calendar, 2026-11-18, High]"])
        #expect(names == ["Priyanka"])
    }

    /// "Talked to Joaquin" — the capital on "Talked" says nothing; the one on
    /// "Joaquin" is the name.
    @Test func aSentenceInitialCapitalIsSkipped() {
        let names = MemoryNames.extract(["Talked to Joaquin about Kubernetes. Booked the flight."])
        #expect(names == ["Joaquin", "Kubernetes"])
    }

    @Test func everydayWordsWeekdaysAndMonthsStayOut() {
        let common = CommonWords(["will", "bank"])
        let names = MemoryNames.extract(["Prefers calls on Monday in March with Will at The Bank and Anwen"],
                                        common: common)
        #expect(names == ["Anwen"])
    }

    @Test func aPossessiveIsTheName() {
        #expect(MemoryNames.extract(["Picked up Dmitri's keys"]) == ["Dmitri"])
    }

    @Test func theMostMentionedSurviveTheCap() {
        let text = "Met Aoife. Met Kwame and Kwame again with Kwame. Saw Ngozi and Ngozi."
        #expect(MemoryNames.extract([text], cap: 2) == ["Kwame", "Ngozi"])
    }

    @Test func hermesSeparatorsAndHeadingsAreIgnored() {
        let names = MemoryNames.extract(["# Memory\n§\nThe owner uses Cloudflare for DNS\n---"])
        #expect(names == ["Cloudflare", "DNS"])
    }

    @Test func nothingRememberedIsNoNames() {
        #expect(MemoryNames.extract([]).isEmpty)
        #expect(MemoryNames.extract(["", "# People\n"]).isEmpty)
    }
}
