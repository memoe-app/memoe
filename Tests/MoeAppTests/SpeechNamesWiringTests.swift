import Foundation
import Testing
@testable import Moe
import MoeDictation

/// Names Moe remembers reach the speech engines' boost — the free path's
/// rescoring and the paid path's keyterms both read `SpeechRouter.terms` —
/// and Contacts names default on only where reading them asks nothing.
struct SpeechNamesWiringTests {

    /// The feed writes the cache `Vocabulary.shared` reads, and the router
    /// every voice turn uses hands those names to the boost. Remove the
    /// memory file from `Vocabulary.sourceFiles`, or point the feed's cache
    /// anywhere else, and this goes red.
    @MainActor @Test func rememberedNamesReachTheRoutersBoostTerms() throws {
        try StallGuardConductorTests.requireScratchHome()
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("moe-memnames-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let people = dir.appendingPathComponent("people.md")
        try "# People\n\n- **Zebulonia Quarrington** — runs the Xylotheque project [calendar, 2026-11-18, high]\n"
            .write(to: people, atomically: true, encoding: .utf8)
        let cache = MemoryVocabulary.cacheURL
        defer { try? fm.removeItem(at: cache) }

        let first = MemoryVocabulary.refresh(sources: [people], common: .basic)
        #expect(first.changed)
        #expect(first.names.contains("Zebulonia"))
        // The cache is where the shared vocabulary looks for it.
        #expect(Vocabulary.shared.sources.map(\.standardizedFileURL.path).contains(cache.standardizedFileURL.path))

        let terms = SpeechRouter.forUser().termsForBoost()
        #expect(terms.contains("Zebulonia"))
        #expect(terms.contains("Quarrington"))
        #expect(terms.contains("Xylotheque"))

        // Unchanged names leave the file alone, so the spotter is not rebuilt.
        #expect(!MemoryVocabulary.refresh(sources: [people], common: .basic).changed)
    }

    /// Memory outranks Contacts: when the cap bites, an address book of
    /// strangers must not push out the people Moe hears about.
    @Test func memoryNamesComeBeforeContacts() {
        let order = Vocabulary.sourceFiles
        let memory = order.firstIndex(of: Vocabulary.memoryFile)
        let contacts = order.firstIndex(of: Vocabulary.contactsFile)
        #expect(memory != nil && contacts != nil && memory! < contacts!)
        #expect(order.first == Vocabulary.userFile)
    }

    @Test func memoryFeedReadsSettledFilesNotQuestions() {
        let names = MemoryVocabulary.sources(memoryDir: URL(fileURLWithPath: "/m"), hermesDir: URL(fileURLWithPath: "/h"))
            .map(\.lastPathComponent)
        #expect(names.contains("people.md"))
        #expect(names.contains("USER.md"))
        #expect(names.contains("MEMORY.md"))
        #expect(!names.contains("questions.md"))
        #expect(!names.contains("check.md"))
        #expect(!names.contains("archive.md"))
    }

    // MARK: Contacts default

    @Test func untouchedFollowsWhetherAccessIsAlreadyGranted() {
        #expect(ContactsNames.enabled(choice: nil, dictation: false, access: .granted))
        // Never a prompt nobody asked for.
        #expect(!ContactsNames.enabled(choice: nil, dictation: false, access: .notAsked))
        #expect(!ContactsNames.enabled(choice: nil, dictation: false, access: .refused))
    }

    @Test func theSwitchWinsEitherWay() {
        #expect(!ContactsNames.enabled(choice: false, dictation: true, access: .granted))
        #expect(ContactsNames.enabled(choice: true, dictation: false, access: .notAsked))
    }

    @Test func someoneWhoTurnedNamesOnForDictationKeepsThem() {
        #expect(ContactsNames.enabled(choice: nil, dictation: true, access: .notAsked))
    }

    @Test func aFreshConfigHasMadeNoChoice() {
        #expect(Config().contactsNamesForSpeech == nil)
    }
}
