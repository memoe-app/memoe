import FluidAudio
import Foundation
import MoeComponents

/// FluidAudio's revision marker on the speaker-diarization folder.
///
/// Since FluidAudio 0.15.8 the diarizer repository is pinned to one commit,
/// and a cache folder counts as present only when it carries a
/// `.fluidaudio-revision` file naming that commit. Every folder Memoe has
/// ever put on a Mac predates the pin, so none carries one: the bundled
/// copy, the copy a `prepare` build kept outside the app, and the one
/// `ComponentFetcher` downloads (pinned and hash-checked by Memoe, but by its
/// own manifest, not this marker). Without the marker FluidAudio would, on a
/// meeting's first diarization,
///
/// - offline: refuse the folder as missing, and the notes lose speaker names;
/// - online: re-list the repository and write into the folder — which, when
///   it is a link into Memoe.app, is a write into a signed bundle.
///
/// So the marker is put there by Memoe, and only where it is true: the
/// pinned commit is one whose model files are byte-identical to the ones
/// Memoe ships (`equivalent`), and every file of the component is present at
/// its pinned size. A pin that is not in that set is left alone — a newer
/// FluidAudio pinning different weights must not be vouched for by a list
/// written before it existed.
public enum DiarizerRevision {

    /// The marker's name in FluidAudio (`ModelCache.revisionMarkerName`, internal).
    public static let markerName = ".fluidaudio-revision"

    /// Diarizer commits whose model files are the ones Memoe ships. Measured
    /// 2026-11-25 from the Hugging Face tree listings: df2625ac (FluidAudio's
    /// pin from 0.15.8 through 0.18.3, 0.17.4 included) and 7eab74f3 (Memoe's component pin) differ only in
    /// README.md and NOTICE.md, and the staged folder's 13 files match
    /// df2625ac by size and LFS sha256.
    public static let equivalent: Set<String> = [
        "df2625ac79a7ac6b65ad868fee6d80f320da4232",
    ]

    public enum Outcome: Equatable, Sendable {
        /// Marker already there, or no folder.
        case nothingToDo
        /// Marker written into a real folder.
        case vouched
        /// A link with no marker was removed (only when asked), so the
        /// library downloads a real folder of its own instead of writing
        /// through the link.
        case unlinked
        /// Not vouched: the pin is not a known-equivalent commit, the folder
        /// is incomplete, or it is a link (never written through).
        case refused(String)
    }

    /// - Parameters:
    ///   - root: FluidAudio's Application Support models root.
    ///   - pin: the revision the linked FluidAudio pins (`Repo.diarizer.revision`).
    ///   - unlinkLinks: remove a link that has no marker rather than leave it.
    ///     `--fetch-models` asks for this; the app never does, because a link
    ///     into the running app is the model it is about to use.
    public static func prepare(root: URL, pin: String = Repo.diarizer.revision,
                               component: Component = ComponentCatalog.speakerDiarization,
                               unlinkLinks: Bool = false) -> Outcome {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(component.folder, isDirectory: true)
        let isLink = (try? fm.destinationOfSymbolicLink(atPath: folder.path)) != nil
        guard isLink || fm.fileExists(atPath: folder.path) else { return .nothingToDo }
        if fm.fileExists(atPath: folder.appendingPathComponent(markerName).path) { return .nothingToDo }
        if pin == "main" { return .nothingToDo }
        if isLink {
            if unlinkLinks, (try? fm.removeItem(at: folder)) != nil { return .unlinked }
            return .refused("a link, never written through")
        }
        // Either a commit measured to serve the same files, or the very
        // commit the component itself was fetched from (its files are
        // hash-checked against that commit, so the marker is simply true).
        guard equivalent.contains(pin) || pinnedRevision(of: component) == pin else {
            return .refused("pin \(pin.prefix(8)) is not a known-equivalent commit")
        }
        guard ComponentFetcher.presence(of: component, in: root) == .present else {
            return .refused("the folder is incomplete")
        }
        do {
            try Data((pin + "\n").utf8).write(to: folder.appendingPathComponent(markerName), options: .atomic)
            return .vouched
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    /// The commit in a component's `…/resolve/<commit>/` base, or nil.
    public static func pinnedRevision(of component: Component) -> String? {
        let parts = component.base.path.split(separator: "/")
        guard let i = parts.firstIndex(of: "resolve"), i + 1 < parts.count else { return nil }
        let rev = String(parts[i + 1])
        return rev.count == 40 && rev.allSatisfy(\.isHexDigit) ? rev : nil
    }
}
