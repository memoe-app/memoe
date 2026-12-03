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
            known: ["Dariusz"])
        #expect(terms == ["Siobhan Okonkwo", "Tam Lee", "Siobhan", "Okonkwo", "Tam", "Lee", "Brightwater", "Dariusz"])
        // An email's local part is not how anyone says a name; "Tam" and
        // "Lee" are words of three letters and stay; generic title words go.
        #expect(!terms.contains { $0.contains("ravi") })
        #expect(!terms.contains("Weekly") && !terms.contains("sync"))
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
