import AVFoundation
import AppKit
import Contacts
import CoreGraphics
import EventKit
import Foundation
import Speech

/// Whether macOS has actually granted each permission.
///
/// The Permissions pane explained what every grant was for and how to give it,
/// and then never said whether you had. That is the one question the screen
/// exists to answer — "is it on?" — and it was the one thing missing, so the
/// pane read as documentation rather than status.
///
/// Every check here is read-only and must never prompt. `AVCaptureDevice`,
/// `CNContactStore` and `EKEventStore` all expose a status query separate from
/// the request that triggers the dialog; screen recording has
/// `CGPreflightScreenCaptureAccess` for exactly this; and Full Disk Access has
/// no API at all, so it is probed by trying to read a protected file.
enum PermissionStatus {

    enum State {
        case granted
        case denied
        /// Never asked yet — different from denied, and worth saying so:
        /// nothing is broken, Moe simply has not needed it yet.
        case notAsked
        /// No way to read this one without prompting or guessing.
        case unknown

        var label: String {
            switch self {
            case .granted:  return "Allowed"
            case .denied:   return "Not allowed"
            case .notAsked: return "Not asked yet"
            case .unknown:  return "Can't tell"
            }
        }
    }

    /// Read the current state of one guide. Cheap enough to call on redraw
    /// except for Full Disk Access, which touches the disk — the pane caches.
    static func current(_ id: String) -> State {
        switch id {
        case "microphone":         return capture(.audio)
        case "speech-recognition": return speech()
        case "accessibility":      return AXIsProcessTrusted() ? .granted : .denied
        case "screen-recording":   return CGPreflightScreenCaptureAccess() ? .granted : .denied
        case "contacts":           return contacts()
        case "calendar":           return events(.event)
        case "reminders":          return events(.reminder)
        case "full-disk-access":   return fullDisk()
        // Input Monitoring and Automation have no read-only query that does
        // not either prompt or lie. Saying "can't tell" is better than
        // guessing wrong about a permission someone is trying to debug.
        default:                   return .unknown
        }
    }

    // MARK: - Individual checks

    private static func capture(_ type: AVMediaType) -> State {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized:    return .granted
        case .denied,
             .restricted:    return .denied
        case .notDetermined: return .notAsked
        @unknown default:    return .unknown
        }
    }

    private static func speech() -> State {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:    return .granted
        case .denied,
             .restricted:    return .denied
        case .notDetermined: return .notAsked
        @unknown default:    return .unknown
        }
    }

    private static func contacts() -> State {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:    return .granted
        case .denied,
             .restricted:    return .denied
        case .notDetermined: return .notAsked
        // macOS 15 added a "limited" grant; some access is access.
        default:             return .granted
        }
    }

    private static func events(_ type: EKEntityType) -> State {
        switch EKEventStore.authorizationStatus(for: type) {
        case .authorized,
             .fullAccess:    return .granted
        case .writeOnly:     return .granted
        case .denied,
             .restricted:    return .denied
        case .notDetermined: return .notAsked
        @unknown default:    return .unknown
        }
    }

    /// No API exists. The convention is to read something only Full Disk
    /// Access can reach; the Mail index is the usual choice because it is
    /// present on every Mac and protected on every recent macOS.
    ///
    /// A read that throws means not granted. It cannot be told apart from a
    /// genuinely missing file, so a missing path reports `.unknown` rather
    /// than claiming a denial.
    private static func fullDisk() -> State {
        let probe = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Mail")
        guard FileManager.default.fileExists(atPath: probe.path) else {
            // No Mail data on this Mac; fall back to another protected store.
            let safari = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Safari/Bookmarks.plist")
            guard FileManager.default.fileExists(atPath: safari.path) else { return .unknown }
            return (try? Data(contentsOf: safari)) != nil ? .granted : .denied
        }
        return (try? FileManager.default.contentsOfDirectory(atPath: probe.path)) != nil
            ? .granted : .denied
    }
}

/// CuaDriver's two grants, asked of CuaDriver. It has its own identity in
/// macOS's list, so nothing this process can ask about itself answers for it.
enum DriverPermissions {
    enum Reading {
        /// No helper on this Mac yet, so there is nothing to allow.
        case notInstalled
        case states([String: PermissionStatus.State])
    }

    static var command: String { NSHomeDirectory() + "/.local/bin/cua-driver" }

    /// Waits on a process for up to five seconds: never on the main thread.
    static func read() -> Reading {
        guard FileManager.default.isExecutableFile(atPath: command) else { return .notInstalled }
        return .states(states(from: status()))
    }

    /// One state for each of `PermissionGuide.driver`. Only a real yes or no
    /// is one: with its helper not running CuaDriver answers "unknown", and
    /// that must not read as a refusal.
    static func states(from status: [String: Any]?) -> [String: PermissionStatus.State] {
        var out: [String: PermissionStatus.State] = [:]
        for guide in PermissionGuide.driver {
            guard case .driverPermission(let key) = guide.probe else { continue }
            switch status?[key] as? Bool {
            case true?:  out[guide.id] = .granted
            case false?: out[guide.id] = .denied
            case nil:    out[guide.id] = .unknown
            }
        }
        return out
    }

    /// `cua-driver permissions status --json`. Read-only: it never prompts.
    static func status() -> [String: Any]? {
        guard FileManager.default.isExecutableFile(atPath: command) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: command)
        p.arguments = ["permissions", "status", "--json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning, Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `cua-driver permissions grant`: CuaDriver asks macOS under its own
    /// name, which is also what puts it on the two lists in System Settings.
    /// Opening a list it is not on yet would show no switch to turn on.
    /// Returns when it has finished, or after two minutes so a dialog left
    /// unanswered doesn't hold the button; it is left running. Never on the
    /// main thread.
    static func ask() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: command)
        p.arguments = ["permissions", "grant"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            Log.write("permissions: could not ask for CuaDriver (\(error.localizedDescription))")
            return
        }
        let deadline = Date().addingTimeInterval(120)
        while p.isRunning, Date() < deadline { usleep(250_000) }
        Log.write("permissions: CuaDriver asked macOS (\(p.isRunning ? "still open" : "exit \(p.terminationStatus)"))")
    }
}
