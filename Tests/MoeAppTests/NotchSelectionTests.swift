import AppKit
import Foundation
import SwiftUI
import Testing
import MoeChat
import MoeIsland
@testable import Moe

/// Dragging across the notch's text, with mouse events sent through the real
/// panel to the real view (the owner, 2026-11-29: a short reply could not be
/// selected). The panel is ordered in off every display, at zero opacity, and
/// can never take the keyboard of the Mac running the tests, so what these do
/// not show is macOS itself making the panel key.
@MainActor
@Suite(.serialized)
struct NotchSelectionTests {

    /// Each test that sends events runs in a process of its own. Reading
    /// AppKit's event queue leaves the main run loop stoppable by any later
    /// event, and Swift's async main exits 0 when it stops: every test still
    /// to come was dropped and the run looked green (2026-11-29). A body ends
    /// with this code, so a process that stops early fails its test instead.
    private static let ran: Int32 = 42

    /// Believes what it is told about having the keyboard.
    private final class OffScreenPanel: IslandPanel {
        var key = true
        override var canBecomeKey: Bool { false }
        override var isKeyWindow: Bool { key }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    @MainActor
    private final class Notch {
        let conductor: Conductor
        let panel: OffScreenPanel
        let host: IslandHostingView
        let draft = IslandDraft()
        var state = Conductor.SnapshotState()
        var taps = 0
        var textPresses = 0
        var down = false

        init(_ turns: [Turn], _ presentation: NotchIsland.Presentation = .expanded) throws {
            try StallGuardConductorTests.requireScratchHome()
            _ = NSApplication.shared
            state.turns = turns
            conductor = Conductor(config: Config())
            conductor.pose(state)
            panel = OffScreenPanel(contentRect: NSRect(x: -30000, y: -30000, width: 460, height: 500),
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
            host = IslandHostingView(rootView: Self.root(conductor, presentation, draft, 300, {}))
            host.hoverZone = CGSize(width: 460, height: 500)
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.alphaValue = 0
            panel.contentView = host
            panel.buttonIsDown = { [unowned self] in down }
            panel.onTextPressed = { [unowned self] in textPresses += 1 }
            show(presentation)
            panel.orderFrontRegardless()
            settle()
        }

        private static func root(_ c: Conductor, _ p: NotchIsland.Presentation, _ draft: IslandDraft,
                                 _ height: CGFloat, _ onTap: @escaping () -> Void) -> IslandView {
            IslandView(conductor: c, presentation: p, notchSize: CGSize(width: 180, height: 32),
                       contentSize: CGSize(width: 420, height: height), draft: draft, takesFocus: true,
                       onTap: onTap, onHover: { _ in })
        }

        func show(_ p: NotchIsland.Presentation, height: CGFloat = 300) {
            host.rootView = Self.root(conductor, p, draft, height) { [unowned self] in taps += 1 }
            settle()
        }

        func settle(_ t: TimeInterval = 0.3) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(t))
            host.layoutSubtreeIfNeeded()
        }

        /// The selectable texts, top to bottom.
        func fields() -> [NSTextField] {
            func all(_ v: NSView) -> [NSTextField] {
                v.subviews.flatMap { (($0 as? NSTextField).map { [$0] } ?? []) + all($0) }
            }
            return all(host).sorted { top($0) < top($1) }
        }
        func top(_ v: NSView) -> CGFloat { -v.convert(v.bounds, to: nil).maxY }

        func at(_ v: NSView, _ x: CGFloat) -> NSPoint {
            let r = v.convert(v.bounds, to: nil)
            return NSPoint(x: r.minX + x, y: r.midY)
        }

        func hit(_ p: NSPoint) -> NSView? { host.hitTest(host.superview!.convert(p, from: nil)) }

        func send(_ type: NSEvent.EventType, _ p: NSPoint) {
            down = type != .leftMouseUp
            panel.sendEvent(NSEvent.mouseEvent(
                with: type, location: p, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: down ? 1 : 0)!)
        }

        /// A press, and a drag when `to` is elsewhere. The drag is queued
        /// first, for a view that reads it from the queue itself, and what it
        /// leaves there goes to the window, as it does in the app.
        func press(_ from: NSPoint, _ to: NSPoint? = nil, during: () -> Void = {}) {
            func queued(_ type: NSEvent.EventType, _ p: NSPoint) {
                NSApp.postEvent(NSEvent.mouseEvent(
                    with: type, location: p, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!,
                    atStart: false)
            }
            let end = to ?? from
            if to != nil {
                for f in [0.25, 0.5, 0.75, 1.0] {
                    queued(.leftMouseDragged, NSPoint(x: from.x + (end.x - from.x) * f, y: from.y))
                }
            }
            queued(.leftMouseUp, end)
            send(.leftMouseDown, from)
            while let e = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                          until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) {
                if e.type == .leftMouseUp { during(); down = false }
                panel.sendEvent(e)
            }
            down = false
            settle(0.15)
        }

        /// What ⌘C would copy: what the panel's first responder writes out,
        /// to a pasteboard of the test's own and never the Mac's clipboard.
        var selected: String {
            guard let t = panel.firstResponder as? NSTextView, t.selectedRange.length > 0 else { return "" }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            // Its own list of types: it names plain text the old way.
            guard t.writeSelection(to: board, types: t.writablePasteboardTypes) else { return "" }
            return board.string(forType: .string) ?? ""
        }

        func close() { panel.close() }
    }

    private static let short = "Good morning — I'm here."

    @Test func aShortReplyCanBeSelectedByDragging() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.aShortReplyCanBeSelectedByDraggingBody() }
    }
    private static func aShortReplyCanBeSelectedByDraggingBody() throws {
        let n = try Notch([Turn(role: .moe, text: Self.short)])
        defer { n.close() }
        let reply = try #require(n.fields().first, "the reply is drawn as text nothing can select")
        n.press(n.at(reply, 2), n.at(reply, 80))
        #expect(!n.selected.isEmpty && n.selected != Self.short, "part of it, not all: \(n.selected)")
        #expect(Self.short.contains(n.selected))
        exit(ran)
    }

    @Test func yourOwnWordsCanBeSelectedByDragging() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.yourOwnWordsCanBeSelectedByDraggingBody() }
    }
    private static func yourOwnWordsCanBeSelectedByDraggingBody() throws {
        let n = try Notch([Turn(role: .you, text: "what is on today")])
        defer { n.close() }
        let bubble = try #require(n.fields().first)
        n.press(n.at(bubble, 2), n.at(bubble, 60))
        #expect(!n.selected.isEmpty && "what is on today".contains(n.selected), "\(n.selected)")
        exit(ran)
    }

    @Test func theFieldsTextCanBeSelectedByDragging() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.theFieldsTextCanBeSelectedByDraggingBody() }
    }
    private static func theFieldsTextCanBeSelectedByDraggingBody() throws {
        let n = try Notch([Turn(role: .moe, text: Self.short)])
        defer { n.close() }
        n.draft.text = "typed words here"
        n.settle()
        func editor(_ v: NSView) -> NSTextView? {
            for s in v.subviews {
                if let t = s as? NSTextView, t.string == "typed words here" { return t }
                if let t = editor(s) { return t }
            }
            return nil
        }
        let field = try #require(editor(n.host))
        n.press(n.at(field, 6), n.at(field, 50))
        #expect(!n.selected.isEmpty && "typed words here".contains(n.selected), "\(n.selected)")
        exit(ran)
    }

    /// Every kind of block an answer is drawn as, and Moe's own notes.
    @Test func everyPartOfAnAnswerIsSelectable() throws {
        let answer = "One paragraph.\n\nAnother one.\n\n- an item\n\n> a draft\n\n| A | B |\n|---|---|\n| 1 | 2 |"
        let n = try Notch([Turn(role: .moe, text: answer), Turn(role: .system, text: "A note")])
        defer { n.close() }
        // Two paragraphs, an item, the draft, four cells, the note.
        #expect(n.fields().count == 9, "\(n.fields().map(\.frame))")
    }

    @Test func theSelectionOutlivesWhateverThePanelDoesNext() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.theSelectionOutlivesWhateverThePanelDoesNextBody() }
    }
    private static func theSelectionOutlivesWhateverThePanelDoesNextBody() throws {
        let n = try Notch([Turn(role: .moe, text: Self.short)], .peek)
        defer { n.close() }
        let reply = try #require(n.fields().first)
        n.press(n.at(reply, 2), n.at(reply, 80))
        let words = n.selected
        try #require(!words.isEmpty)
        n.show(.peek); #expect(n.selected == words, "redrawn")
        n.show(.peek, height: 340); #expect(n.selected == words, "taller")
        n.show(.expanded, height: 340); #expect(n.selected == words, "pinned open")
        n.state.working = true; n.state.workingStep = "Reading mail"
        n.conductor.pose(n.state); n.settle(); #expect(n.selected == words, "a step")
        n.state.turns.append(Turn(role: .you, text: "thanks"))
        n.conductor.pose(n.state); n.settle(); #expect(n.selected == words, "a new message")
        exit(ran)
    }

    /// A click on text never reaches the tap gesture, so the panel reports
    /// it; a click anywhere else still does, and is reported only there.
    @Test func everyClickIsHeardOnce() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.everyClickIsHeardOnceBody() }
    }
    private static func everyClickIsHeardOnceBody() throws {
        let n = try Notch([Turn(role: .moe, text: Self.short)], .peek)
        defer { n.close() }
        let reply = try #require(n.fields().first)
        n.press(n.at(reply, 20))
        #expect((n.taps, n.textPresses) == (0, 1))
        // To the right of the answer's last word's row, under the header.
        let blank = n.host.convert(NSPoint(x: 230, y: 300), to: nil)
        try #require(!(n.hit(blank) is NSTextField || n.hit(blank) is NSText))
        n.press(blank)
        #expect((n.taps, n.textPresses) == (1, 1))
        exit(ran)
    }

    @Test func theTextIsInUseWhileDraggingAndWhileSelected() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.theTextIsInUseWhileDraggingAndWhileSelectedBody() }
    }
    private static func theTextIsInUseWhileDraggingAndWhileSelectedBody() throws {
        let n = try Notch([Turn(role: .moe, text: Self.short)])
        defer { n.close() }
        let reply = try #require(n.fields().first)
        #expect(!n.panel.textInUse)
        var midDrag = false
        n.panel.key = false
        n.press(n.at(reply, 2), n.at(reply, 80)) { midDrag = n.panel.textInUse }
        #expect(midDrag, "a drag is in use whoever has the keyboard")
        #expect(!n.panel.textInUse, "the keyboard is in another app, and so is ⌘C")
        n.panel.key = true
        #expect(n.panel.textInUse)
        exit(ran)
    }

    /// `becomesKeyOnlyIfNeeded` asks the view under the click. Text needs the
    /// keyboard for ⌘C; the rest of the panel leaves it with the app in front.
    @Test func onlyTextAsksForTheKeyboard() throws {
        let n = try Notch([Turn(role: .moe, text: Self.short)])
        defer { n.close() }
        let reply = try #require(n.fields().first)
        #expect(n.hit(n.at(reply, 20))?.needsPanelToBecomeKey == true)
        #expect(!n.host.needsPanelToBecomeKey)
        #expect(IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true).canBecomeKey)
    }

    /// Selectable or not, a link in an answer opens. The link points at
    /// nothing, and is caught before it could open.
    @Test func aLinkInAnAnswerStillOpens() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.aLinkInAnAnswerStillOpensBody() }
    }
    private static func aLinkInAnAnswerStillOpensBody() throws {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: "/nonexistent/moe-app-tests/link")
        var opened: [URL] = []
        var style = ReplyStyle.island(openWindow: nil)
        style.inline = { s in var a = AttributedString(s); a.link = url; return a }
        let view = ReplyView("Read the page", style: style)
            .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
            .frame(width: 300, height: 60)
        let host = NSHostingView(rootView: view)
        let panel = OffScreenPanel(contentRect: NSRect(x: -30000, y: -30000, width: 300, height: 60),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: 25, y: 30), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                               context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        panel.sendEvent(event(.leftMouseDown))
        while let e = NSApp.nextEvent(matching: [.leftMouseUp], until: Date().addingTimeInterval(0.1),
                                      inMode: .default, dequeue: true) { panel.sendEvent(e) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        #expect(opened == [url])
        exit(ran)
    }

    // MARK: - The real island

    /// The real `NotchIsland`, hovered open, its panel kept off the screen.
    private static func hovered() throws -> (NotchIsland, IslandPanel) {
        try StallGuardConductorTests.requireScratchHome()
        _ = NSApplication.shared
        var s = Conductor.SnapshotState()
        s.turns = [Turn(role: .moe, text: Self.short)]
        var config = Config()
        config.notchHover = .open
        let conductor = Conductor(config: config)
        conductor.pose(s)
        let island = NotchIsland(conductor: conductor)
        island.hide() // folded, and built without being put on the screen
        let panel = try #require(island.panel, "no display to build the island on")
        panel.staysOffScreen = true
        // What it follows reports its present value first, and dictation's
        // "off" folds a panel the pointer is not over.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        island.setHovering(true)
        try #require(island.presentation == .peek)
        return (island, panel)
    }

    private static func press(_ panel: IslandPanel, _ type: NSEvent.EventType, at p: NSPoint = NSPoint(x: 5, y: 5)) {
        let event = NSEvent.mouseEvent(
            with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        panel.sendEvent(event)
    }

    private static func wait(_ t: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(t * 1e9)) }

    @Test func aDragOutOfAHoverPanelDoesNotFoldIt() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.aDragOutOfAHoverPanelDoesNotFoldItBody() }
    }
    private static func aDragOutOfAHoverPanelDoesNotFoldItBody() async throws {
        let (island, panel) = try hovered()
        var down = true
        panel.buttonIsDown = { down }
        press(panel, .leftMouseDown)
        island.setHovering(false)
        await wait(0.8)
        #expect(island.presentation == .peek)
        down = false
        press(panel, .leftMouseUp)
        await wait(0.8)
        // The Mac's own pointer could be resting on the notch right now.
        if !island.cursorIsOverIsland() { #expect(island.presentation == .collapsed) }
        exit(ran)
    }

    @Test func aConversationEndingDoesNotFoldThePanelMidDrag() async {
        await #expect(processExitsWith: .exitCode(42)) { try await NotchSelectionTests.aConversationEndingDoesNotFoldThePanelMidDragBody() }
    }
    private static func aConversationEndingDoesNotFoldThePanelMidDragBody() throws {
        let (island, panel) = try hovered()
        var down = true
        panel.buttonIsDown = { down }
        press(panel, .leftMouseDown)
        island.dismiss()
        #expect(island.presentation == .peek)
        down = false
        press(panel, .leftMouseUp)
        island.dismiss()
        #expect(island.presentation == .collapsed)
        exit(ran)
    }

    @Test func aClickOnTextStillPinsAHoverPanel() throws {
        let (island, panel) = try Self.hovered()
        panel.onTextPressed?()
        #expect(island.presentation == .expanded)
        island.dismiss()
    }
}
