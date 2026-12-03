import Foundation
import Testing
@testable import Moe

/// A test run never resolves the Hermes home of whoever is at this Mac
/// (`HermesHome`). Paths only: nothing here opens a file.
struct HermesHomeTests {
    private static let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hermes").path

    private static func isReal(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        return p == real || p.hasPrefix(real + "/")
    }

    @Test func aTestRunNeverGetsTheRealHome() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-home-\(UUID().uuidString)")
        let real = home.appendingPathComponent(".hermes")
        let fm = FileManager.default
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let link = home.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)

        for process in ["swiftpm-testing-helper", "xctest"] {
            for env in [nil, "", real.path, real.path + "/", real.path + "/profiles/x",
                        home.path + "/x/../.hermes", home.path + "/.HERMES", link.path] {
                let got = HermesHome.resolve(env: env, userHome: home.path, process: process)
                #expect(got.lastPathComponent.hasPrefix("memoe-test-hermes-"), "\(env ?? "unset") gave \(got.path)")
            }
            // A scratch one, and a neighbour that only looks like it, are kept.
            for ok in ["/tmp/scratch-hermes", real.path + "-other"] {
                #expect(HermesHome.resolve(env: ok, userHome: home.path, process: process).path == ok)
            }
        }
    }

    /// Where ~/.hermes is itself a link, neither spelling is given.
    @Test func aLinkedHomeIsStillTheRealOne() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-home-\(UUID().uuidString)")
        let fm = FileManager.default
        let elsewhere = home.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try fm.createSymbolicLink(at: home.appendingPathComponent(".hermes"), withDestinationURL: elsewhere)
        // The last one is not there, so its link is never followed.
        for env in [nil, elsewhere.path, home.path + "/.hermes", home.path + "/.hermes/profiles/x"] {
            let got = HermesHome.resolve(env: env, userHome: home.path, process: "xctest")
            #expect(got.lastPathComponent.hasPrefix("memoe-test-hermes-"), "\(env ?? "unset") gave \(got.path)")
        }
    }

    /// The app itself is unaffected.
    @Test func theAppGetsWhatItAlwaysDid() {
        for process in ["Moe", "Memoe", "Moe Dev"] {
            #expect(HermesHome.resolve(env: nil, userHome: "/Users/x", process: process).path == "/Users/x/.hermes")
            #expect(HermesHome.resolve(env: "", userHome: "/Users/x", process: process).path == "/Users/x/.hermes")
            #expect(HermesHome.resolve(env: "/Users/x/.hermes", userHome: "/Users/x", process: process).path
                    == "/Users/x/.hermes")
            #expect(HermesHome.resolve(env: "/opt/data", userHome: "/Users/x", process: process).path == "/opt/data")
        }
    }

    /// Every reader of Hermes's data, as this process would resolve it, with
    /// scripts/test.sh's HERMES_HOME. `destination` and the API key's file
    /// never read HERMES_HOME, so for those it is the refusal that shows.
    @MainActor @Test func everyReaderIsAwayFromTheRealHome() {
        #expect(!Self.isReal(HermesDelegations.home))
        #expect(!Self.isReal(HermesUpgrade.hermesHome))
        #expect(!Self.isReal(HermesSeed.destination))
        #expect(!Self.isReal(HermesMemory.dir()))
        #expect(!Self.isReal(MeetingSession.hermesHome()))
        #expect(!Self.isReal(HermesKey.envURL))
    }

    /// What the tests start inherits a home that is not the real one:
    /// scripts/test.sh makes it, whatever its caller had set.
    @Test func whatTheTestsStartIsAwayFromItToo() throws {
        let env = try #require(ProcessInfo.processInfo.environment["HERMES_HOME"], "run through scripts/test.sh")
        #expect(URL(fileURLWithPath: env).lastPathComponent.hasPrefix("moe-test-hermes"))
        #expect(!Self.isReal(URL(fileURLWithPath: env).resolvingSymlinksInPath()))
    }

    /// Nothing builds ~/.hermes for itself and goes round the refusal. What
    /// is left only looks for Hermes's programs.
    @Test func nothingElseNamesTheRealHome() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Moe")
        let programs = ["/.hermes/hermes-agent/.venv/bin/", "/.hermes/bin:", "/.hermes/node/bin:"]
        var found: [String] = []
        // Closed is a link, which the walk does not follow, and the public
        // copy has none.
        let closed = root.appendingPathComponent("Closed").resolvingSymlinksInPath()
        let trees = [root] + (FileManager.default.fileExists(atPath: closed.path) ? [closed] : [])
        let files = try trees.flatMap { tree in
            try #require(FileManager.default.enumerator(at: tree, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        }
        for file in files where file.pathExtension == "swift" {
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"),
                      code.contains("\".hermes\"") || code.contains("/.hermes\"") || code.contains("\".hermes/") || code.contains("/.hermes/"),
                      code.contains("appending") || code.contains("NSHomeDirectory") || code.contains("\\(home)"),
                      !programs.contains(where: code.contains) else { continue }
                found.append("\(file.lastPathComponent): \(code)")
            }
        }
        #expect(found.count == 1 && found.first?.hasPrefix("Config.swift: .appendingPathComponent(\".hermes\"") == true,
                "use HermesHome.resolve: \(found)")
    }
}
