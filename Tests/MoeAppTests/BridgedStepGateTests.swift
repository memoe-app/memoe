import Foundation
import Testing
@testable import Moe

/// On a Claude brain Hermes's own tools arrive as `tool_call` steps with the
/// real tool only in the label. The settings and location gates look for
/// their tool by name, so before this every "turn that setting on" and every
/// "where am I" on that brain was refused (2026-12-03; location since Nov 12).
/// The labels are the ones the owner's Memoe logged that morning.
@MainActor
struct BridgedStepGateTests {

    @Test func aBridgedSettingsStepCountsAsASettingsStep() {
        for (label, inner) in [("Moe Settings Show", "moe_settings_show"),
                               ("Moe Settings Change", "moe_settings_change"),
                               ("Moe Settings Show +1", "moe_settings_show"),
                               ("Connect Service", "connect_service")] {
            let name = Conductor.stepToolName("tool_call", detail: label)
            #expect(name == inner)
            #expect(SettingsBridge.isSettingsTool(name), "\(label) does not open the settings gate")
        }
    }

    @Test func aBridgedLocationStepCountsAsALocationStep() {
        let name = Conductor.stepToolName("tool_call", detail: "Moe Location")
        #expect(LocationBridge.isLocationTool(name))
    }

    @Test func onlyTheBridgeIsUnwrappedAndOnlyIntoMoeTools() {
        #expect(Conductor.stepToolName("terminal", detail: "Moe Settings Show") == "terminal")
        #expect(Conductor.stepToolName("tool_call", detail: "Composio") == "tool_call")
        #expect(Conductor.stepToolName("tool_call", detail: "Connect Service Now") == "tool_call")
        #expect(Conductor.stepToolName("tool_call", detail: "moe; rm -rf") == "tool_call")
        #expect(!SettingsBridge.isSettingsTool(Conductor.stepToolName("tool_call", detail: "Moe Followups")))
    }
}
