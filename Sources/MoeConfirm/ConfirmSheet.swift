import MoeDesign
import SwiftUI

/// "Send this?" — drawn by Moe rather than by AppleScript.
///
/// What was here before was `display dialog`: a system alert with a caution
/// triangle, the blue folder icon macOS picks when a script has no bundle of
/// its own, the tool's raw id in the first line ("Send this
/// mcp__moe__gmail_send message?"), and the message pasted in as a wall of
/// text that had to be *cut off* at 1,800 characters because that dialog does
/// not scroll. The most consequential question the app ever asks looked like
/// an error from a script somebody left running.
///
/// Three things change here, and only one of them is decoration:
///
/// 1. **The message scrolls.** Nothing is truncated, so nobody is asked to
///    approve words the dialog itself admitted it was not showing them.
/// 2. **The recipient is the loudest thing on screen**, because it is the one
///    fact that decides whether a send is fine or a disaster.
/// 3. It looks like Moe — the same paper, ink, serif and periwinkle as the
///    rest of the app — so an approval prompt is recognisably *from the thing
///    you are talking to*. That is most of what a person has to go on when
///    the alternative is a convincing fake.
/// What a person changed before clicking Send. `nil` for a field they left
/// as it was, so a caller only ever rewrites what was actually rewritten.
struct ConfirmEdits {
    var body: String?
    var subject: String?
    var isEmpty: Bool { body == nil && subject == nil }
}

struct ConfirmSheet: View {
    let request: ConfirmRequest
    /// Send — with the person's edits when there are any, `nil` when the
    /// message goes exactly as it was shown.
    let onSend: (ConfirmEdits?) -> Void
    let onCancel: () -> Void
    /// "Always allow": run it, and never ask about this tool again. Offered
    /// only for acts — a message can never be allowed for good from here.
    let onAlways: () -> Void
    /// "Allow everything this session": send this, and let every browser
    /// and screen action in this conversation run unasked until it has been
    /// quiet for an hour. Offered only for sessions. Asked for on
    /// 2026-09-16 after a run of nine dialogs in four minutes over one X
    /// thread: "for this session … allow it to bypass all of this and do
    /// everything autonomously. There should be an option for that on the
    /// pop-up."
    let onAllowSession: () -> Void
    /// Called after "Show details" opens or closes, so the window can take
    /// the card's new height (main.swift). A no-op for a snapshot.
    let onResize: () -> Void

    /// The code or the arguments behind the card, shown on request. Closed by
    /// default: the sentence above it is what a person decides on.
    @State private var showDetail = false

    /// The picture of the page, read once when the card opens: the hook
    /// deletes the file as soon as the card is answered.
    private let picture: NSImage?
    /// The picture drawn large — the card widens to hold it. A click on it
    /// toggles this; nothing about the answer depends on it.
    @State private var bigPicture = false

    /// The tick under the question: "Always allow" on an act, "Allow
    /// everything this session" on a session. Off every time a card opens;
    /// when it is on, the answer button gives that wider answer.
    @State private var remember = false

    /// The message and subject as the person has them now. Seeded from the
    /// request, compared against it on Send: the dialog was read-only from
    /// the day it was written, and the one thing a person could do with a
    /// message that was nearly right was cancel it and ask again — which is
    /// a whole round trip, and a model that may write it differently the
    /// second time. Now the words can be fixed in place and go as fixed.
    @State private var editedBody: String
    @State private var editedSubject: String

    init(request: ConfirmRequest,
         onSend: @escaping (ConfirmEdits?) -> Void,
         onCancel: @escaping () -> Void,
         onAlways: @escaping () -> Void,
         onAllowSession: @escaping () -> Void = {},
         onResize: @escaping () -> Void = {}) {
        self.request = request
        self.onSend = onSend
        self.onCancel = onCancel
        self.onAlways = onAlways
        self.onAllowSession = onAllowSession
        self.onResize = onResize
        self.picture = request.loadImage()
        let parts = request.fields
        _editedBody = State(initialValue: parts.body)
        _editedSubject = State(initialValue: Self.subject(in: parts.headers) ?? "")
    }

    private static func subject(in headers: [(String, String)]) -> String? {
        headers.first(where: { $0.0.caseInsensitiveCompare("Subject") == .orderedSame })?.1
    }

    /// What changed, or nothing. Compared against the request rather than
    /// against a "dirty" flag: a person who edits and then edits back has
    /// changed nothing, and the message should go exactly as it was asked.
    private var edits: ConfirmEdits? {
        guard request.editable else { return nil }
        let parts = request.fields
        var out = ConfirmEdits()
        if editedBody != parts.body { out.body = editedBody }
        if request.subjectEditable, let original = Self.subject(in: parts.headers),
           editedSubject != original {
            out.subject = editedSubject
        }
        return out.isEmpty ? nil : out
    }

    @Environment(\.colorScheme) private var scheme

    private var service: (label: String, icon: String) {
        Service.identify(channel: request.channel, tool: request.tool, hint: request.service)
    }

    /// The table row that was matched, which is what `macNative` is keyed on.
    private var serviceKey: String {
        Service.identified(channel: request.channel, tool: request.tool,
                           hint: request.service).key
    }

    /// Apple's own channels have no brand mark to ship, and never will, so
    /// they get an SF Symbol instead. Keyed on the SERVICE KEY rather than on
    /// the icon name: iMessage's row carries no icon file, so testing the
    /// icon meant this list could never match and an iMessage confirmation
    /// always drew a coloured "I".
    /// `imessage` is the only one of these that `Service.known` carries, and
    /// it is the only one a MESSAGE can be addressed to — calls, notes,
    /// reminders and calendar are things Moe reads, not things it sends. The
    /// other four were dead entries dressed as a list.
    private static let macNative = ["imessage"]

    // The card hangs from the notch in the island's own black, in both
    // appearances (the owner's pick, 2026-12-02: the old paper card "shows up
    // on the side of your screen… it's just not clear"). It is Moe asking, in
    // the one place a person already looks for Moe.
    private enum Ink {
        static let ground = Theme.Island.ground
        static let ink = Theme.Island.ink
        static let ink2 = Theme.Island.ink2
        static let ink3 = Theme.Island.ink3
        static let amber = Theme.Island.amber
        static let field = Color.white.opacity(0.06)
        static let edge = Color.white.opacity(0.12)
    }

    /// Square where it meets the notch, round below.
    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 22,
                               bottomTrailingRadius: 22, topTrailingRadius: 0,
                               style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.cosy) {
            header
                .overlay(WindowDragStrip())   // the handle (WindowDrag.swift)
            content
            footer
        }
        .padding(.horizontal, Theme.Space.wide)
        .padding(.vertical, Theme.Space.roomy)
        .frame(width: bigPicture ? 820 : 440)
        .background(Ink.ground)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Ink.edge, lineWidth: Theme.Stroke.hair))
        .environment(\.colorScheme, .dark)
    }

    // MARK: - The question

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Space.snug) {
            HStack(spacing: Theme.Space.snug) {
                Circle().fill(Ink.amber).frame(width: 7, height: 7)
                // What has NOT happened, and in which app. The tool's own id
                // is one hover away, never something to read before answering.
                Text((request.sends ? "Not sent yet" : "Not done yet")
                     + " · " + ConfirmRequest.legibleLine(service.label))
                    .font(Theme.Typo.ui(11, weight: .medium))
                    .foregroundStyle(Ink.ink3)
                    .lineLimit(1)
                    .help(ConfirmRequest.legibleLine(request.tool))
                Spacer(minLength: 0)
                ServiceIcon(name: service.icon,
                            label: service.label,
                            macSymbol: Self.macNative.contains(serviceKey)
                                ? ServiceIcons.macSymbol(for: serviceKey) : nil,
                            size: 20)
            }
            // One plain question, with who or where in it: the one fact that
            // decides whether yes is fine or a disaster, at heading size.
            Text(request.question)
                .font(Theme.Typo.ui(19, weight: .semibold))
                .foregroundStyle(Ink.ink)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            if !request.origin.isEmpty {
                // Not the turn you are in (ConfirmRequest.origin).
                Text("Asked by \(ConfirmRequest.legibleLine(request.origin)), not by anything you just said.")
                    .font(Theme.Typo.ui(12, weight: .semibold))
                    .foregroundStyle(Ink.amber)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - What is being sent

    /// Past this the plain, non-scrolling branch is not worth measuring: a
    /// message this long is going to scroll whatever we decide.
    private static let scrollBeyond = 900

    private var content: some View {
        let parts = request.fields
        let shown = request.displayedBody
        // Chosen on a count, never by laying the message out twice.
        return VStack(alignment: .leading, spacing: Theme.Space.small) {
            warnings
            if !request.facts.isEmpty {
                factsBlock
            }
            if let picture {
                pictureBlock(picture)
            }
            ForEach(Array(parts.headers.enumerated()), id: \.offset) { _, header in
                if request.subjectEditable, header.0.caseInsensitiveCompare("Subject") == .orderedSame {
                    editableField("Subject", text: $editedSubject)
                } else {
                    field(header.0, header.1.isEmpty ? "—" : header.1)
                }
            }
            if request.editable {
                editableMessage
            } else if shown.count > Self.scrollBeyond
                        || shown.filter({ $0 == "\n" }).count > 12 {
                // Tall as well as long: 400 newlines is 400 characters and
                // several thousand points.
                ScrollView(.vertical) { message(shown) }
                    .frame(height: 300)
                    .background(fieldBackground)
            } else {
                message(shown).background(fieldBackground)
            }
            if !request.detail.isEmpty {
                detailBlock
            }
            if request.origin.isEmpty {
                // Saying something to Moe sets this card aside (main.swift,
                // SIGUSR1) — so a person never has to cancel to change it.
                Text(request.editable ? "Edit the words here, or tell Moe what to change."
                                      : "Not right? Tell Moe what to change.")
                    .font(Theme.Typo.ui(11))
                    .foregroundStyle(Ink.ink3)
            }
            if request.kind == "act" || request.kind == "session" {
                rememberTick
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var warnings: some View {
        if request.steered {
            // Named, not silently rewritten: the characters below can make
            // a screen show one address and send another, which is the one
            // thing this dialog exists to prevent.
            warning("Some characters here can reorder text on screen. They are shown as ⟨U+202E⟩ so they cannot.")
        }
        if let confusable = request.confusableRecipient {
            warning(confusable)
        }
        if request.question == request.unnamedQuestion {
            warning("Nobody is named. Read the message below.")
        }
        if let provenance = request.provenance, request.kind == "send" {
            provenanceNote(provenance)
        }
    }

    private func warning(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typo.ui(11))
            .foregroundStyle(Ink.amber)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func message(_ text: String) -> some View {
        Text(text.isEmpty ? "(empty message)" : text)
            .font(Theme.Typo.ui(13))
            .foregroundStyle(Ink.ink2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.small)
            .padding(.vertical, Theme.Space.small)
    }

    /// What the page says, one fact a row: "Total  $40.00". Read off the
    /// page by the hook, so it is the page's words, not Moe's account of it.
    private var factsBlock: some View {
        VStack(alignment: .leading, spacing: Theme.Space.snug) {
            ForEach(Array(request.facts.enumerated()), id: \.offset) { _, fact in
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
                    Text(ConfirmRequest.legibleLine(fact.label))
                        .font(Theme.Typo.ui(11))
                        .foregroundStyle(Ink.ink3)
                        .frame(width: 74, alignment: .leading)
                        .lineLimit(1)
                    Text(ConfirmRequest.legibleLine(fact.value))
                        .font(Theme.Typo.ui(13, weight: fact.label == "Button" ? .semibold : .regular))
                        .foregroundStyle(Ink.ink)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, Theme.Space.small)
        .padding(.vertical, Theme.Space.small)
        .background(fieldBackground)
    }

    /// The page as Moe sees it now, with the button it will press outlined.
    /// Click to see it larger; click again to go back.
    private func pictureBlock(_ picture: NSImage) -> some View {
        let width: CGFloat = bigPicture ? 772 : 392
        let ratio = picture.size.height / max(picture.size.width, 1)
        let height = min(width * ratio, bigPicture ? 560 : 280)
        return VStack(alignment: .leading, spacing: 4) {
            Button(action: {
                bigPicture.toggle()
                onResize()
            }) {
                Image(nsImage: picture)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: width, height: height)
                    .background(Color.black.opacity(0.3))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .strokeBorder(Ink.edge, lineWidth: Theme.Stroke.hair)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(bigPicture ? "Click to make it smaller" : "Click to see it larger")
            Text("The page now. What Moe will press is outlined in orange."
                 + (bigPicture ? "" : " Click to enlarge."))
                .font(Theme.Typo.ui(11))
                .foregroundStyle(Ink.ink3)
        }
    }

    /// Who named the person above: quiet when it was the person, amber when
    /// Moe chose. Its own view so the rest of the sheet does not depend on it
    /// (see `ConfirmProvenance`).
    private func provenanceNote(_ provenance: ConfirmProvenance) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(provenance.line)
                .font(Theme.Typo.ui(11))
                .foregroundStyle(provenance.isWarning ? Ink.amber : Ink.ink3)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(provenance.warnings, id: \.self) { text in
                warning(text)
            }
        }
    }

    /// The code, or the tool and what it is handed, behind "Show details":
    /// monospaced, smaller, quieter, in a box of its own that scrolls when it
    /// is long. A person who wants to read it can; a person who does not is
    /// not made to — until 2026-09-29 it was open on every card, and the
    /// owner read a card of Python as "technical and unsimple".
    private var detailBlock: some View {
        let text = ConfirmRequest.legible(request.detail).text
        let lines = text.filter { $0 == "\n" }.count + 1
        let height = min(180, max(44, CGFloat(lines) * 16 + 20))
        return VStack(alignment: .leading, spacing: Theme.Space.snug) {
            Button(action: {
                showDetail.toggle()
                onResize()
            }) {
                HStack(spacing: Theme.Space.snug) {
                    Image(systemName: showDetail ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text(showDetail ? "Hide details" : "Show details")
                        .font(Theme.Typo.ui(11, weight: .medium))
                }
                .foregroundStyle(Ink.ink3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showDetail {
                ScrollView(.vertical) {
                    Text(text)
                        .font(Theme.Typo.data(11))
                        .foregroundStyle(Ink.ink3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Theme.Space.small)
                        .padding(.vertical, Theme.Space.snug)
                }
                .frame(height: height)
                .background(fieldBackground)
            }
        }
    }

    /// A one-line field the person may rewrite: the subject.
    private func editableField(_ label: String, text: Binding<String>) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
            Text(label)
                .font(Theme.Typo.ui(11))
                .foregroundStyle(Ink.ink3)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(Theme.Typo.ui(13))
                .foregroundStyle(Ink.ink)
                .padding(.horizontal, Theme.Space.small)
                .padding(.vertical, Theme.Space.snug)
                .background(fieldBackground)
        }
    }

    /// The message, as an editor rather than a label. Sized from the text
    /// so a two-line note is not a 340pt box, and capped so a long one
    /// scrolls inside the editor instead of pushing the buttons off screen.
    private var editableMessage: some View {
        let lines = editedBody.filter { $0 == "\n" }.count + 1
        let height = min(300, max(72, CGFloat(lines) * 19 + 24))
        return TextEditor(text: $editedBody)
            .font(Theme.Typo.ui(13))
            .foregroundStyle(Ink.ink)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, Theme.Space.snug)
            .padding(.vertical, Theme.Space.snug)
            .frame(height: height)
            .background(fieldBackground)
    }

    /// A field that reads as a field on the black.
    private var fieldBackground: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
            .fill(Ink.field)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .strokeBorder(Ink.edge, lineWidth: Theme.Stroke.hair)
            )
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
            Text(label)
                .font(Theme.Typo.ui(11))
                .foregroundStyle(Ink.ink3)
            Text(value)
                .font(Theme.Typo.ui(13))
                .foregroundStyle(Ink.ink2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The wider yes, as a tick rather than a third button: the two buttons
    /// stay No and Yes on every card. No keyboard shortcut on purpose — a
    /// decision that outlives this dialog is made with the pointer. It says
    /// exactly what it grants, because that is all a person has to go on.
    private var rememberTick: some View {
        Button(action: { remember.toggle() }) {
            HStack(alignment: .top, spacing: Theme.Space.small) {
                Image(systemName: remember ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14))
                    .foregroundStyle(remember ? Ink.ink : Ink.ink3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(request.kind == "session" ? "Allow everything this session"
                                                   : "Always allow")
                        .font(Theme.Typo.ui(12, weight: .medium))
                        .foregroundStyle(Ink.ink2)
                    Text(request.kind == "session"
                         ? "browser and screen, until it goes quiet for an hour"
                         : "don’t ask about this again")
                        .font(Theme.Typo.ui(11))
                        .foregroundStyle(Ink.ink3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - The decision

    private var footer: some View {
        HStack(spacing: Theme.Space.cosy) {
            Button(action: onCancel) {
                HStack(spacing: Theme.Space.snug) {
                    Text(request.cancelLabel)
                        .font(Theme.Typo.ui(13, weight: .semibold))
                    Text("esc")
                        .font(Theme.Typo.data(10))
                        .opacity(0.6)
                }
                .foregroundStyle(Ink.ink2)
                // The same padding as Send. Bare text gave the reversible
                // answer a hit area several times smaller than the
                // irreversible one, which is backwards for a dialog whose
                // whole job is to make sending deliberate.
                .padding(.horizontal, Theme.Space.roomy)
                .padding(.vertical, Theme.Space.small)
                .background(
                    Capsule(style: .continuous)
                        .strokeBorder(Ink.edge, lineWidth: Theme.Stroke.hair)
                )
                // The whole pill, not just its outline and its letters: a
                // .plain button hit-tests only what it draws, and this
                // one draws a hairline and two words.
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            // Return is bound to nothing at all, deliberately. The
            // AppleScript dialog made it Cancel (`default button
            // "Cancel"`) on the sound instinct that the key people press
            // without reading must not be the key that sends — but doing
            // that here means an invisible zero-size button holding the
            // Return shortcut, and an unseen control that can answer this
            // dialog is not something to add on purpose. Escape cancels,
            // Return does nothing, and sending takes a click or ⌘Return.

            Spacer()

            Button(action: answer) {
                HStack(spacing: Theme.Space.snug) {
                    Text(edits == nil ? request.action : "\(request.action) edited")
                        .font(Theme.Typo.ui(13, weight: .semibold))
                    Text("⌘↩")
                        .font(Theme.Typo.ui(11))
                        .opacity(0.6)
                }
                .foregroundStyle(Ink.ground)
                .padding(.horizontal, Theme.Space.roomy)
                .padding(.vertical, Theme.Space.small)
                .background(
                    Capsule(style: .continuous)
                        .fill(Ink.ink)
                )
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            // Two keys, not one. Sending is the only thing in this dialog
            // that cannot be undone.
            .keyboardShortcut(.return, modifiers: .command)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Yes — and the wider yes only when its tick is on, and only on the
    /// kind of card that offers it (main.swift checks the kind again).
    private func answer() {
        if remember, request.kind == "act" { onAlways(); return }
        if remember, request.kind == "session" { onAllowSession(); return }
        onSend(edits)
    }
}
