import Foundation

/// Settings › Privacy › Patient information (docs/HIPAA.md): what this Mac
/// can say about being used with patient information. Pure — the view draws
/// these lines and the tests read them, so the words the screen shows are
/// the words the tests check.
///
/// Memoe warns and never blocks: nothing here turns a feature off. Each
/// line says what is true and, when it is not good, what the person can do.
enum PatientInfoReadiness {

    static let groupTitle = "Patient information"

    /// The docs section these rows are explained in (doc.md, Privacy ›
    /// Patient information; `site/docs/build.py` makes the anchor).
    static let docsURL = URL(string: "https://docs.memoe.app/privacy#patient-information")!

    enum Tone: String, Equatable { case good, warn, unknown }

    struct Line: Equatable {
        var title: String
        var detail: String
        var tone: Tone
    }

    // MARK: - The disk

    /// What `fdesetup status` said. Only its two exact answers count: any
    /// other output — an error, a new wording, a conversion in progress, a
    /// tool that did not run — is `unknown` and is said to be unknown,
    /// never read as on.
    enum DiskEncryption: Equatable {
        case on, off
        case unknown
    }

    /// `/usr/bin/fdesetup status` (no root needed): "FileVault is On." or
    /// "FileVault is Off.", alone on the first line.
    static func parseFileVault(_ output: String, exitStatus: Int32) -> DiskEncryption {
        guard exitStatus == 0 else { return .unknown }
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // Encryption or decryption still running is neither answer yet.
        guard let first = lines.first, !lines.contains(where: { $0.localizedCaseInsensitiveContains("in progress") })
        else { return .unknown }
        switch first {
        case "FileVault is On.": return .on
        case "FileVault is Off.": return .off
        default: return .unknown
        }
    }

    /// Runs `fdesetup status`. Blocking; call it off the main thread.
    static func checkFileVault() -> DiskEncryption {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/fdesetup")
        p.arguments = ["status"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return .unknown }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return parseFileVault(String(decoding: data, as: UTF8.self), exitStatus: p.terminationStatus)
    }

    static let diskTitle = "Your Mac's disk is encrypted"

    static func disk(_ state: DiskEncryption) -> Line {
        switch state {
        case .on:
            return Line(title: diskTitle,
                        detail: "FileVault is on, so your meetings and what Moe remembers are encrypted "
                            + "on this Mac.",
                        tone: .good)
        case .off:
            return Line(title: diskTitle,
                        detail: "FileVault is off. Your meetings and what Moe remembers are stored on this "
                            + "Mac, so turn on FileVault in System Settings › Privacy & Security.",
                        tone: .warn)
        case .unknown:
            return Line(title: diskTitle,
                        detail: "Moe couldn't tell whether FileVault is on. Check System Settings › "
                            + "Privacy & Security: your meetings and what Moe remembers are stored on this Mac.",
                        tone: .unknown)
        }
    }

    // MARK: - The AI

    static let aiTitle = "Your AI"

    /// Anthropic and OpenAI do sign BAAs, on some business plans (checked
    /// 2026-12-09 against their help centres; personal plans never), so a
    /// sign-in can be covered and the line says so. It stays a warning — the
    /// Mac cannot see which plan it is — and never a block: whether to talk
    /// about patients without a BAA is the person's call, and their
    /// responsibility (owner, 2026-12-09; BAA section 2.2).
    static let monthlyPlanWarning = "You're signed in with a Claude or ChatGPT plan. It's covered only if "
        + "your plan includes a business associate agreement (BAA) with Anthropic or OpenAI, and personal "
        + "plans don't. If you talk about patients without one, that's your responsibility, not Memoe's."

    static func apiKeyDetail(_ company: String) -> String {
        "Covered when you have a BAA with \(company). Without one, what you send it is your "
            + "responsibility, not Memoe's."
    }

    static func ai(_ provider: BrainProviderKind) -> Line {
        switch provider.access {
        case .claudeSignIn, .codexSignIn:
            return Line(title: aiTitle, detail: monthlyPlanWarning, tone: .warn)
        case .apiKey:
            return Line(title: aiTitle,
                        detail: apiKeyDetail(provider.shortName),
                        tone: .good)
        case .localServer:
            return Line(title: aiTitle,
                        detail: "Runs on this Mac; nothing goes to an AI company.",
                        tone: .good)
        }
    }

    // MARK: - The link

    static let docsTitle = "Using Memoe with patient information"
    static let docsDetail = "What these lines mean, and what a team needs in place."
}
