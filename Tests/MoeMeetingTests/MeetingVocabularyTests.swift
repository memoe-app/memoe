import Foundation
import Testing
@testable import MoeMeeting

@Suite struct MeetingVocabularyTerms {

    private func person(_ name: String?, _ email: String? = nil) -> MeetingAttendee {
        MeetingAttendee(name: name, email: email, isSelf: false, isOrganiser: false)
    }

    @Test func inviteNamesComeFirstThenTheirPartsThenTheTitle() {
        let terms = MeetingVocabulary.terms(
            attendees: [person("Siobhan Okonkwo"), person(nil, "ravi.k@example.com"), person("Tam Lee")],
            eventTitle: "Weekly sync: Brightwater pricing with Okonkwo",
            known: ["Tam"])
        #expect(terms == ["Siobhan Okonkwo", "Ravi", "Tam Lee", "Siobhan", "Okonkwo", "Tam", "Lee", "Brightwater"])
        // "Tam" and "Lee" are three letters and stay; generic title words go.
        #expect(!terms.contains("Weekly") && !terms.contains("sync"))
    }

    /// 2026-12-07: a stand-up invite of addresses only gave the recogniser
    /// and the cleanup one title word, while speaker naming read four first
    /// names out of the same addresses.
    @Test func anInviteOfAddressesGivesTheirNames() {
        let terms = MeetingVocabulary.terms(
            attendees: [person("vantry@example.test", "vantry@example.test"),
                        person(nil, "brisa.tolm@example.test"),
                        person(nil, "ota@example.test"),
                        person(nil, "hello@example.test"),
                        person(nil, "info@example.test")],
            eventTitle: "Daily Stand Up")
        #expect(terms == ["Vantry", "Brisa Tolm", "Ota", "Brisa", "Tolm", "Stand"])
        #expect(!terms.contains { $0.contains("@") })
        #expect(!terms.contains("Hello") && !terms.contains("Info"))
    }

    /// The owner is in every meeting they record, and is named in most.
    @Test func theOwnersNameIsATerm() {
        let terms = MeetingVocabulary.terms(attendees: [person("Brisa Tolm")], eventTitle: nil,
                                            owner: "Owo Pell")
        #expect(terms == ["Brisa Tolm", "Brisa", "Tolm", "Owo Pell", "Owo", "Pell"])
        // Before the calendar is read, the owner alone.
        #expect(MeetingVocabulary.terms(attendees: [], eventTitle: nil, owner: "Owo") == ["Owo"])
    }

    /// A remembered voice nobody invited is not boosted into this call:
    /// on 2026-12-07 one such name stood where "closing", "scoping",
    /// "columns" and "cousins" were said.
    @Test func aRememberedVoiceOnlyWhenTheInviteBacksItUp() {
        let terms = MeetingVocabulary.terms(
            attendees: [person("Brisa Tolm"), person(nil, "vantry.quell@example.test")],
            eventTitle: nil,
            known: ["Corvin", "Brisa", "Vantry Quell", "Brisa Marsh", "Lenk Ortho"],
            owner: "Owo")
        #expect(!terms.contains("Corvin"))
        #expect(!terms.contains("Brisa Marsh"))
        #expect(!terms.contains("Lenk Ortho"))
        #expect(terms.contains("Brisa") && terms.contains("Vantry Quell"))
        // With no invite at all, the book adds nothing.
        #expect(MeetingVocabulary.terms(attendees: [], eventTitle: nil, known: ["Corvin"]).isEmpty)
    }

    @Test func nothingKnownIsAnEmptyList() {
        #expect(MeetingVocabulary.terms(attendees: [], eventTitle: nil).isEmpty)
        #expect(MeetingVocabulary.terms(attendees: [], eventTitle: "Quick call").isEmpty)
    }

    @Test func theListIsCapped() {
        let many = (0..<100).map { person("Person\($0) Surname\($0)") }
        #expect(MeetingVocabulary.terms(attendees: many, eventTitle: nil, limit: 60).count == 60)
    }

    @Test func theBoxIsFilledLater() {
        let box = MeetingTerms(["Dariusz"])
        #expect(box.current() == ["Dariusz"])
        box.set(["Siobhan", "Dariusz"])
        #expect(box.current() == ["Siobhan", "Dariusz"])
    }
}
