import Foundation
import Testing
import MoeIsland
@testable import Moe

/// `silenceSeconds`, `useModifierTap` and `meetingSessionID` were decoded,
/// written back and read by nothing. They are gone; a config file written by
/// an older Memoe still has them and must load as it always did.
struct ConfigRetiredKeysTests {
    @Test func anOldConfigThatStillHasThemLoadsAndKeepsItsOtherSettings() throws {
        let old = #"""
        {"silenceSeconds": 2.5, "useModifierTap": false, "meetingSessionID": "abc-123",
         "hotKeyModifiers": 2048, "meetingSendTelegram": true}
        """#
        let config = try JSONDecoder().decode(Config.self, from: Data(old.utf8))
        #expect(config.hotKeyModifiers == 2048)
        #expect(config.meetingSendTelegram)
    }

    /// `notchHoverOpens` became `notchHover` (`NotchHover.saved`). Whatever
    /// either holds, the rest of the file still loads.
    @Test func theOldHoverSwitchIsReadAndKeptForAnOlderApp() throws {
        let cases: [(String, NotchHover)] = [
            (#""notchHoverOpens": true,"#, .arrow),
            (#""notchHoverOpens": false,"#, .nothing),
            ("", .arrow),
            (#""notchHover": "open", "notchHoverOpens": false,"#, .open),
            (#""notchHover": "nothing", "notchHoverOpens": true,"#, .nothing),
            (#""notchHover": "sideways", "notchHoverOpens": false,"#, .arrow),
            (#""notchHover": 7,"#, .arrow),
            (#""notchHoverOpens": "no","#, .arrow),
        ]
        for (json, want) in cases {
            let c = try JSONDecoder().decode(Config.self, from: Data("{\(json) \"hotKeyModifiers\": 2048}".utf8))
            #expect(c.notchHover == want, "\(json)")
            #expect(c.hotKeyModifiers == 2048, "\(json) lost the rest")
            // Written back, read again, and what an older Memoe would see.
            let data = try JSONEncoder().encode(c)
            #expect(try JSONDecoder().decode(Config.self, from: data).notchHover == want)
            let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(saved["notchHoverOpens"] as? Bool == (want != .nothing))
        }
        var c = Config()
        c.notchHover = .nothing
        #expect(!c.notchHoverOpens)
        c.notchHover = .open
        #expect(c.notchHoverOpens)
    }

    @Test func aConfigWrittenNowNoLongerCarriesThem() throws {
        let json = String(decoding: try JSONEncoder().encode(Config()), as: UTF8.self)
        for key in ["silenceSeconds", "useModifierTap", "meetingSessionID"] {
            #expect(!json.contains("\"\(key)\""))
        }
    }
}
