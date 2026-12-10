import Testing

@testable import MoeMeeting

// A meeting in a language only Whisper reads becomes a timeline through
// these tokens. Synthetic words only.
@Suite("Whisper words as meeting tokens")
struct WhisperWordsTests {

    @Test("each word opens a new word, keeps its times, and markers are dropped")
    func wordsBecomeTokens() {
        let tokens = TimedToken.fromWords([
            (word: " שלום", start: 0.0, end: 0.4),
            (word: "<|endoftext|>", start: 0.4, end: 0.4),
            (word: "  ", start: 0.4, end: 0.5),
            (word: "עולם", start: 0.5, end: 0.9),
            (word: " later", start: 2.0, end: 1.8),
        ])
        #expect(tokens == [
            TimedToken(" שלום", 0.0, 0.4),
            TimedToken(" עולם", 0.5, 0.9),
            TimedToken(" later", 2.0, 2.0),
        ])
    }

    @Test("the timeline reads them as separate words")
    func timelineSeesWords() {
        let tokens = TimedToken.fromWords([
            (word: "Hola", start: 0, end: 0.3), (word: "mundo.", start: 0.35, end: 0.8),
        ])
        #expect(tokens.map(\.token).joined() == " Hola mundo.")
        #expect(tokens.allSatisfy { $0.token.first?.isWhitespace == true })
    }
}
