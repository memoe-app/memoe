import FluidAudio
import Foundation
import MoeDictation
import MoeVoice

/// `Moe --stt-engines <dir> [--terms <file>] [--whisper]` — every engine a
/// voice turn can be read by, on the same clips, scored side by side.
///
/// `--stt-bench` scores the engine the router would pick. This answers the
/// question the free path needed: **how far apart are the engines a turn can
/// land on**, on one set of audio:
///
/// - `accurate` — the accurate on-device model, as a turn reads it once it
///   has loaded, without the vocabulary;
/// - `+vocab` — the same decode rescored with the terms in `--terms` (one
///   per line: the names and words a person's contacts and calendar would
///   give). Without `--terms` the column is the accurate one again;
/// - `endpointer` — the 160 ms streaming recogniser's words, fed through the
///   app's own `AudioPipeline` in 20 ms pieces, which is what a turn stands
///   on while the accurate model is still loading (`TurnEngine.endpointer`);
/// - `earlier` — the accurate model's predecessor (`MOE_BENCH_EARLIER=1`),
///   so a model change is measured before and after on the same clips;
/// - `universal` — the multilingual model (`--whisper`), with the terms as
///   its prompt. It downloads ~630 MB on first use; point `MOE_WHISPER_DIR`
///   at a scratch directory in a debug build to keep it out of the home.
///
/// No cloud column: the cloud recogniser needs a credential, and minting one
/// spends the person's allowance. Synthetic speech is easy speech — rank the
/// engines with this, never quote it as a person's accuracy.
enum SttEngineBench {

    static func run(directory path: String, termsFile: String?, whisper: Bool,
                    candidates: URL? = nil) async -> Int32 {
        setvbuf(stdout, nil, _IONBF, 0)
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        let clips = SttBench.clips(in: dir)
        guard !clips.isEmpty else { print("no clips in \(dir.path)"); return 1 }
        let terms = termsFile.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .map { $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                      .filter { !$0.isEmpty } } ?? []
        let usable = VocabularyBoost.usable(terms)
        print("\nMoe — engine bench: \(dir.path)")
        print("  \(clips.count) clips · vocabulary \(usable.count) terms\(whisper ? " · universal on" : "")")

        let router = SpeechRouter(terms: { terms })
        let asr = StreamingEouAsrManager(chunkSize: .ms160, eouDebounceMs: 400)
        let vad: VadManager
        var englishV2: AsrManager?
        var unified: UnifiedAsrManager?
        var earlier: AsrManager?
        // The model the accurate one replaced (`AccurateModel.earlier`), as
        // its own column, so a bench run states the before and the after on
        // the same clips (`MOE_BENCH_EARLIER=1`; downloads it if missing).
        let wantEarlier = ProcessInfo.processInfo.environment["MOE_BENCH_EARLIER"] != nil
        var began = Date()
        do {
            try await router.parakeet.warmUp(progress: nil)
            let loaded = await router.parakeet.loadedVersion.map(AccurateModel.name) ?? "?"
            print("  accurate model (\(loaded)) loaded in \(VoiceEngine.ms(since: began)) · resident \(residentMB()) MB")
            began = Date()
            try await asr.loadModels()
            vad = try await VadManager()
            print("  endpointer + VAD loaded in \(VoiceEngine.ms(since: began))")
            if !usable.isEmpty {
                began = Date()
                await router.boost.warmUp(terms: usable)
                print("  vocabulary model loaded in \(VoiceEngine.ms(since: began))")
            }
            if whisper {
                began = Date()
                try await router.whisper.warmUp(progress: nil)
                print("  universal model loaded in \(VoiceEngine.ms(since: began))")
            }
            if let candidates {
                // Candidate replacements, downloaded into `candidates` so the
                // shared model cache is not touched. "load" is download (the
                // first time) plus the Neural Engine compile.
                began = Date()
                let models = try await AsrModels.downloadAndLoad(
                    to: candidates.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml"), version: .v2)
                let m = AsrManager(config: .default)
                try await m.loadModels(models)
                englishV2 = m
                print("  candidate en-v2 loaded in \(VoiceEngine.ms(since: began))")
                began = Date()
                let u = UnifiedAsrManager()
                try await u.loadModels(to: candidates)
                unified = u
                print("  candidate unified loaded in \(VoiceEngine.ms(since: began))")
            }
            if wantEarlier {
                began = Date()
                let models = try await AsrModels.downloadAndLoad(version: AccurateModel.earlier)
                let m = AsrManager(config: .default)
                try await m.loadModels(models)
                earlier = m
                print("  earlier model (\(AccurateModel.name(AccurateModel.earlier))) loaded in \(VoiceEngine.ms(since: began)) · resident \(residentMB()) MB")
            }
        } catch {
            print("  ✗ could not load: \(error.localizedDescription)")
            return 1
        }

        let columns = ["accurate", "+vocab", "endpointer"] + (whisper ? ["universal"] : [])
            + (candidates != nil ? ["en-v2", "unified"] : [])
            + (wantEarlier ? ["earlier"] : [])
        var scores: [String: [WordErrorRate.Score]] = [:]
        var seconds: [String: Double] = [:]
        var audioSeconds = 0.0
        print("\n  " + pad("clip", 12) + columns.map { padLeft($0, 12) }.joined())
        for clip in clips {
            guard let samples = await Transcriber.loadSamples(path: clip.audio.path), !samples.isEmpty else {
                print("  \(clip.audio.lastPathComponent): unreadable"); continue
            }
            audioSeconds += Double(samples.count) / 16_000
            var heard: [String: String] = [:]
            do {
                var t = Date()
                let (text, timings, _) = try await router.parakeet.transcribeScored(samples16k: samples,
                                                                                    language: "en")
                seconds["accurate", default: 0] += Date().timeIntervalSince(t)
                heard["accurate"] = text
                t = Date()
                let boosted = usable.isEmpty ? nil
                    : await router.boost.boost(text: text, timings: timings, samples: samples, terms: usable)
                seconds["+vocab", default: 0] += Date().timeIntervalSince(t)
                heard["+vocab"] = boosted ?? text
                t = Date()
                let run = await TurnBench.listen(samples, vad: vad, asr: asr, tail: 1.0)
                seconds["endpointer", default: 0] += Date().timeIntervalSince(t)
                heard["endpointer"] = run.events.last(where: { ($0.text ?? "").isEmpty == false })?.text ?? ""
                if ProcessInfo.processInfo.environment["MOE_BENCH_EVENTS"] != nil {
                    for e in run.events { print(String(format: "      %6.2f %@ %@", e.t, "\(e.kind)", e.text ?? "")) }
                }
                if let englishV2 {
                    t = Date()
                    var state = try TdtDecoderState()
                    heard["en-v2"] = try await englishV2.transcribe(samples, decoderState: &state).text
                    seconds["en-v2", default: 0] += Date().timeIntervalSince(t)
                }
                if let earlier {
                    t = Date()
                    var state = try TdtDecoderState()
                    heard["earlier"] = try await earlier.transcribe(samples, decoderState: &state, language: .english).text
                    seconds["earlier", default: 0] += Date().timeIntervalSince(t)
                }
                if let unified {
                    t = Date()
                    try await unified.reset()
                    heard["unified"] = try await unified.transcribe(samples)
                    seconds["unified", default: 0] += Date().timeIntervalSince(t)
                }
                if whisper {
                    t = Date()
                    heard["universal"] = try await router.whisper.transcribe(samples16k: samples, language: "en",
                                                                             promptTerms: terms)
                    seconds["universal", default: 0] += Date().timeIntervalSince(t)
                }
            } catch {
                print("  \(clip.audio.lastPathComponent): failed \(error.localizedDescription)"); continue
            }
            var line = "  " + pad(clip.audio.deletingPathExtension().lastPathComponent, 12)
            for c in columns {
                let s = WordErrorRate.score(hypothesis: heard[c] ?? "", reference: clip.reference)
                scores[c, default: []].append(s)
                line += padLeft(pct(s.rate), 12)
            }
            print(line)
            if ProcessInfo.processInfo.environment["MOE_BENCH_VERBOSE"] != nil {
                print("      ref  \(clip.reference)")
                for c in columns { print("      \(pad(c, 11))\(heard[c] ?? "")") }
            }
        }
        print("  " + String(repeating: "─", count: 12 + 12 * columns.count))
        var total = "  " + pad("WER", 12)
        var speed = "  " + pad("× realtime", 12)
        for c in columns {
            total += padLeft(pct(WordErrorRate.total(scores[c] ?? []).rate), 12)
            speed += padLeft(String(format: "%.0f×", audioSeconds / max(seconds[c] ?? 0, 0.001)), 12)
        }
        print(total)
        print(speed)
        print(String(format: "  %.1f s of audio\n", audioSeconds))
        return 0
    }

    /// This process's resident memory, for the load lines.
    private static func residentMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1
    }

    private static func pct(_ v: Double) -> String { String(format: "%.1f%%", v * 100) }
    private static func pad(_ s: String, _ n: Int) -> String {
        s.count >= n ? String(s.prefix(n - 1)) + " " : s + String(repeating: " ", count: n - s.count)
    }
    private static func padLeft(_ s: String, _ n: Int) -> String {
        s.count >= n ? s : String(repeating: " ", count: n - s.count) + s
    }
}
