import Foundation
import Testing

/// The send card (`moe-confirm`), 2026-09-25, the owner: pasting into the
/// subject did nothing, and the card stayed on the desktop it arrived on.
/// Read off the source, because the card is its own AppKit process.
struct ConfirmCardWiringTests {

    private static var main: String? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try? String(contentsOf: root.appendingPathComponent("Sources/MoeConfirm/main.swift"),
                           encoding: .utf8)
    }

    /// An accessory app has no menu bar, so ⌘V had no Edit menu to match.
    @Test func pasteReachesTheFields() throws {
        let src = try #require(Self.main)
        #expect(src.contains("application.mainMenu = mainMenu"))
        #expect(src.contains(#"#selector(NSText.paste(_:)), keyEquivalent: "v""#))
        // Nothing in that menu may answer the card.
        #expect(!src.contains("terminate(_:)), keyEquivalent"))
    }

    /// On every Space, not only the one it arrived on.
    @Test func theCardFollowsYouToEveryDesktop() throws {
        let src = try #require(Self.main)
        #expect(src.contains("window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]"))
        #expect(!src.contains("window.collectionBehavior = [.moveToActiveSpace"))
    }

    private static func source(_ name: String) -> String? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try? String(contentsOf: root.appendingPathComponent("Sources/MoeConfirm/\(name)"),
                           encoding: .utf8)
    }

    /// 2026-09-25, the owner: "Cancel did nothing." The half-second guard
    /// held Cancel too, and a .plain pill hit-tested only its hairline.
    @Test func cancelIsNeverHeldAndTheWholePillTakesTheClick() throws {
        let src = try #require(Self.main)
        #expect(src.contains("onCancel: { exit(CONFIRM_CANCELLED) },"))
        #expect(!src.contains("onCancel: { if Approval.ready"))
        // Send is still held.
        #expect(src.contains("guard Approval.ready else { return }"))
        let sheet = try #require(Self.source("ConfirmSheet.swift"))
        let cancel = try #require(sheet.range(of: "Button(action: onCancel)"))
        let shortcut = try #require(sheet.range(of: ".keyboardShortcut(.cancelAction)"))
        #expect(sheet[cancel.upperBound..<shortcut.lowerBound].contains(".contentShape("))
    }

    /// The first click on a card that is not in front is an answer, not
    /// just an activation.
    @Test func theFirstClickIsTaken() throws {
        let src = try #require(Self.main)
        #expect(src.contains("override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }"))
        #expect(src.contains("let hosting = FirstClickHostingView(rootView: sheet)"))
    }

    /// "It could not be moved": the header is a real drag handle, laid over
    /// it so selectable text cannot take the mouse-down first.
    @Test func theCardCanBeDraggedByItsHeader() throws {
        let sheet = try #require(Self.source("ConfirmSheet.swift"))
        #expect(sheet.contains(".overlay(WindowDragStrip())"))
        let drag = try #require(Self.source("WindowDrag.swift"))
        #expect(drag.contains("window?.performDrag(with: event)"))
    }

    /// 2026-12-02, the owner: "it shows up on the side of your screen, not
    /// in the center. It's just not clear." It hangs from the notch, above
    /// the island's own panel, and no longer looks at other windows.
    @Test func itHangsFromTheNotchAboveTheIsland() throws {
        let src = try #require(Self.main)
        #expect(src.contains("CGWindowLevelForKey(.statusWindow)) + 9"))
        #expect(src.contains("ConfirmPlacement.origin(card: window.frame.size, screen: screen.frame,"))
        #expect(!src.contains("CGWindowListCopyWindowInfo"))
        #expect(!src.contains("window.center()"))
        // The island is one below it (NotchIsland.swift).
        let island = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moe/NotchIsland.swift"), encoding: .utf8)
        #expect(island.contains("CGWindowLevelForKey(.statusWindow)) + 8"))
    }

    /// Two cards never share a place, and a lone card is always at the notch:
    /// a slot is a lock the kernel hands to one process.
    @Test func aSlotIsALock() throws {
        let src = try #require(Self.main)
        #expect(src.contains("flock(fd, LOCK_EX | LOCK_NB) == 0"))
    }

    /// The wider yes is a tick, and only the kind of card that offers it
    /// can give it.
    @Test func theWiderYesIsATick() throws {
        let sheet = try #require(Self.source("ConfirmSheet.swift"))
        #expect(sheet.contains("if remember, request.kind == \"act\" { onAlways(); return }"))
        #expect(sheet.contains("if remember, request.kind == \"session\" { onAllowSession(); return }"))
        #expect(sheet.contains("@State private var remember = false"))
        let src = try #require(Self.main)
        #expect(src.contains("onAlways: { if Approval.ready && request.kind == \"act\" { exit(CONFIRM_ALWAYS) } },"))
    }

    /// Bound to its requester before anything is drawn.
    @Test func theLifecycleStartsBeforeTheWindow() throws {
        let src = try #require(Self.main)
        let start = try #require(src.range(of: "\nstartLifecycle()\n"))
        let window = try #require(src.range(of: "let window = ConfirmWindow("))
        #expect(start.lowerBound < window.lowerBound)
        #expect(src.contains("exit(CONFIRM_WITHDRAWN)"))
    }
}
