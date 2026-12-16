import AppKit
import Foundation
import MoeErase

/// A build that is not the installed Moe must not be able to BE Moe.
///
/// Every guard written on 2026-09-03 asks whether an install should be
/// allowed, and all of them worked: the receipts show each later install
/// going to Moe Dev, and `/Applications/Memoe.app` was never replaced by
/// anything older. The owner's Moe still went backwards, because nobody
/// installed anything.
///
/// A build was launched straight out of `~/moe/dist/Memoe.app` — a worktree's
/// build directory, made on 2026-09-02, carrying no `MoeCommit` at all — and
/// it took the Dock, the menu bar and the hotkeys. It could, because its
/// `CFBundleIdentifier` is `com.memoe.app`: to macOS that IS Moe. Same
/// icon, same name, same everything, and for a day and a half it was the
/// only Moe running on the Mac while the correct one sat installed and
/// unopened. There is no way to see this from the outside, which is why it
/// was diagnosed as "my app went back to an old version" about thirty times.
///
/// So the identity is checked where every such build must pass, in the
/// binary itself: a bundle claiming the release identifier has to be at an
/// installed location. Not a warning — a refusal, because a warning in a log
/// is what the last thirty of these had.
///
/// **There are two installed locations, not one.** `/Applications/Memoe.app`
/// and `~/Applications/Memoe.app`. A Mac account that is not an
/// administrator cannot write `/Applications` (root:admin, 775), so until
/// 2026-12-16 such a person could neither move Memoe there nor run it from
/// anywhere else: the move failed, and a copy dragged into their own
/// Applications folder met this refusal. `~/Applications` is macOS's own
/// per-person Applications folder — Launch Services and Spotlight treat it
/// as one, and Sparkle replaces an app in place wherever it is — so it is
/// installed, and nothing else is. `installedLocation` is the one place both
/// are named; every other reader (`InstanceLock`'s rank, the open-at-login
/// job, `MoveToApplications`) asks it rather than spelling a path.
///
/// **What this cannot do.** A build made before this code existed does not
/// contain it, and will still launch and still take the Dock. That is the
/// honest limit: this stops the next one, not the ones already lying in
/// somebody's `dist/`. `scripts/install.sh` and `scripts/catch-up.sh` guard
/// the other route.
enum RunningFromHere {

    static let releaseIdentifier = MacEraseIdentity.releaseBundleID

    /// The Applications folder every account shares. Needs an administrator.
    static let systemInstalledPath = "/Applications/Memoe.app"

    /// The Applications folder in this person's home: where Memoe goes when
    /// this account cannot write the shared one.
    static func userInstalledPath(home: String = NSHomeDirectory()) -> String {
        URL(fileURLWithPath: home).appendingPathComponent("Applications/Memoe.app").path
    }

    /// Both installed locations, the shared one first.
    static func installedPaths(home: String = NSHomeDirectory()) -> [String] {
        [systemInstalledPath, userInstalledPath(home: home)]
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The installed location `bundlePath` is, or nil when it is not one.
    /// Compared resolved, so a symlinked home or `/Applications` still
    /// matches, and a look-alike (`…/Applications/Memoe.app.old`,
    /// `~/moe/dist/Memoe.app`) never does.
    static func installedLocation(of bundlePath: String, home: String = NSHomeDirectory()) -> String? {
        let here = resolved(bundlePath)
        return installedPaths(home: home).first { resolved($0) == here }
    }

    /// Where the installed Memoe is on this Mac: this bundle's own location
    /// when it is installed — so a Memoe in `~/Applications` names itself,
    /// never the shared folder it is not in — otherwise whichever installed
    /// copy exists, otherwise the shared folder.
    static func installedPath(bundlePath: String = Bundle.main.bundlePath,
                              home: String = NSHomeDirectory(),
                              exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        if let here = installedLocation(of: bundlePath, home: home) { return here }
        return installedPaths(home: home).first(where: exists) ?? systemInstalledPath
    }

    /// True when `bundlePath` sits inside a source checkout — a `dist/` or a
    /// worktree, where a developer's build lives. Only then does the refusal
    /// talk about scripts: anyone else who meets it downloaded Memoe and put
    /// it somewhere else, and `./scripts/install.sh` means nothing to them.
    static func isInsideCheckout(_ bundlePath: String,
                                 exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        var dir = URL(fileURLWithPath: bundlePath).standardizedFileURL.deletingLastPathComponent()
        while dir.path != "/" && !dir.path.isEmpty {
            if exists(dir.appendingPathComponent(".git").path) { return true }
            dir.deleteLastPathComponent()
        }
        return false
    }

    /// What the refusal says. Two audiences, told apart by where the copy is.
    static func refusal(here: String, developer: Bool) -> (title: String, text: String) {
        if developer {
            return ("This is not the installed Moe", """
            This is a build of Moe from

                \(here)

            It is not the Moe installed on this Mac, but it carries the same \
            identifier, so macOS would give it the same Dock icon, menu bar and \
            shortcuts as the real one — and there would be no way to tell them \
            apart. That is how an old build spends a day pretending to be your Moe.

            To test a change, install Moe Dev: ./scripts/install.sh
            To update the real Moe:            ./scripts/catch-up.sh
            """)
        }
        let folder = URL(fileURLWithPath: here).deletingLastPathComponent().path
        return ("Memoe needs to be in your Applications folder", """
            This copy of Memoe is in \(folder), and Memoe only runs from an \
            Applications folder — that is where it keeps itself up to date, and \
            where the things it does in the background can find it.

            Drag Memoe into Applications, then open it from there. If your Mac \
            asks for an administrator's password you don't have, use the \
            Applications folder in your home folder instead (make a folder \
            called Applications there if there isn't one) — Memoe works the \
            same from either.
            """)
    }

    /// Quits, loudly and with an explanation, when this bundle claims to be
    /// the real Moe from somewhere that is not where the real Moe lives.
    ///
    /// Returns normally in every legitimate case, and deliberately errs that
    /// way: a `swift build` binary has no bundle identifier and is not
    /// pretending to be anything, and Moe Dev has its own identifier, which
    /// is the entire point of it.
    static func enforce() {
        guard let id = Bundle.main.bundleIdentifier, id == releaseIdentifier else { return }

        let here = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        guard installedLocation(of: here) == nil else { return }

        // MOE_ALLOW_UNINSTALLED exists for one case: running the real
        // bundle under a debugger or a test harness, on purpose, by
        // someone who typed it. It is written to the log either way, so a
        // session that reaches for it leaves a record — the same shape as
        // MOE_ALLOW_STALE, and for the same reason.
        if let why = ProcessInfo.processInfo.environment["MOE_ALLOW_UNINSTALLED"],
           why != "1", !why.isEmpty {
            Log.write("running uninstalled from \(here) — allowed: \(why)")
            return
        }

        let words = refusal(here: here, developer: isInsideCheckout(here))
        let message = words.text
        Log.write("refusing to run: this bundle claims \(releaseIdentifier) "
                  + "but lives at \(here), not \(installedPaths().joined(separator: " or "))")
        FileHandle.standardError.write(Data((message + "\n").utf8))

        // An alert as well as the log, when there is a session to show it
        // in: whoever launched this is looking at a screen, and the log is
        // exactly where the last thirty of these went unread.
        if NSApp != nil, !isHeadless {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = words.title
            alert.informativeText = message
            alert.addButton(withTitle: "Quit")
            alert.runModal()
        }
        Log.flush()
        exit(2)
    }

    /// No window server, no alert — a CI machine or an ssh session, where a
    /// modal would hang forever with nobody to click it.
    private static var isHeadless: Bool {
        ProcessInfo.processInfo.environment["MOE_HEADLESS"] == "1"
            || NSApplication.shared.activationPolicy() == .prohibited
    }
}
