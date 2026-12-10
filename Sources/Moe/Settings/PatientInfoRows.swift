import AppKit
import MoeDesign
import SwiftUI

/// The rows under "Patient information" in Settings › Privacy — the official
/// build's page and the local one draw the same three. The words come from
/// `PatientInfoReadiness`; this only lays them out.
///
/// `posedDisk` is for `--settings-snapshot`: a snapshot shows the posed
/// answer and never runs `fdesetup` on whatever Mac it is taken on.
struct PatientInfoRows: View {
    let provider: BrainProviderKind
    var posedDisk: PatientInfoReadiness.DiskEncryption? = nil
    var last = true

    @State private var disk: PatientInfoReadiness.DiskEncryption?

    init(provider: BrainProviderKind, posedDisk: PatientInfoReadiness.DiskEncryption? = nil, last: Bool = true) {
        self.provider = provider
        self.posedDisk = posedDisk
        self.last = last
        _disk = State(initialValue: posedDisk)
    }

    var body: some View {
        Group {
            if let disk {
                row(PatientInfoReadiness.disk(disk))
            } else {
                SettingRow(title: PatientInfoReadiness.diskTitle, detail: "Checking…") { EmptyView() }
            }
            row(PatientInfoReadiness.ai(provider))
            SettingRow(title: PatientInfoReadiness.docsTitle, detail: PatientInfoReadiness.docsDetail,
                       last: last) {
                PaneButton(title: "Read", symbol: "arrow.up.right") {
                    NSWorkspace.shared.open(PatientInfoReadiness.docsURL)
                }
            }
        }
        .task {
            guard posedDisk == nil else { return }
            disk = await Task.detached(priority: .utility) { PatientInfoReadiness.checkFileVault() }.value
        }
    }

    private func row(_ line: PatientInfoReadiness.Line) -> some View {
        SettingRow(title: line.title, detail: line.detail) {
            Image(systemName: Self.symbol(line.tone))
                .font(.system(size: 14))
                .foregroundStyle(Self.color(line.tone))
                .accessibilityLabel(Self.spoken(line.tone))
        }
    }

    static func symbol(_ tone: PatientInfoReadiness.Tone) -> String {
        switch tone {
        case .good: return "checkmark.circle"
        case .warn: return "exclamationmark.triangle"
        case .unknown: return "questionmark.circle"
        }
    }

    static func color(_ tone: PatientInfoReadiness.Tone) -> Color {
        switch tone {
        case .good: return Theme.good
        case .warn: return Theme.warn
        case .unknown: return Theme.ink3
        }
    }

    static func spoken(_ tone: PatientInfoReadiness.Tone) -> String {
        switch tone {
        case .good: return "Fine"
        case .warn: return "Needs attention"
        case .unknown: return "Not known"
        }
    }
}
