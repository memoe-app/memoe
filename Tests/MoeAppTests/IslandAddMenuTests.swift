import AppKit
import Testing
@testable import Moe

/// The notch's + is an AppKit menu (a SwiftUI `Menu` never opened on the
/// non-activating island). Its items are the four sources, and each one
/// fires through its own target.
@MainActor
struct IslandAddMenuTests {
    @Test func theMenuHasTheFourSourcesAndEachFires() {
        var ran = 0
        let menu = IslandAddMenu.menu { _ in ran += 1 }
        #expect(menu.items.map(\.title) == ["Photos…", "Files…", "Take a Screenshot", "Paste from Clipboard"])
        for item in menu.items.prefix(3) {
            #expect(item.isEnabled)
            _ = (item.target as AnyObject?)?.perform(item.action)
        }
        #expect(ran == 3)
    }
}
