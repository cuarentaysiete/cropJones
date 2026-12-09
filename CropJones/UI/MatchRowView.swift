import SwiftUI
import AppKit

struct MatchRowView: View {
    @Binding var record: MatchRecord
    @ObservedObject var model: AppModel
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: $record.isSelected).labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(record.masterName).font(.body).lineLimit(1)
                Text(record.referenceName ?? "No match found")
                    .font(.caption).foregroundStyle(record.referenceName == nil ? .secondary : .primary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            badge
            confidenceIndicator
            Text(String(format: "%.1f°", record.rotation))
                .font(.system(.caption, design: .monospaced))
                .frame(width: 48, alignment: .trailing)
                .foregroundStyle(record.rotation == 0 ? Color.secondary : Color.blue)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(isSelected ? Color.blue.opacity(0.12) : Color.clear)
    }

    /// The badge doubles as the entry point for hand overrides: clicking it
    /// opens pairing / manual-crop actions for this single row. A plain Text
    /// would be a dead target, so the capsule is wrapped in a menu button.
    /// The badge keeps its original capsule look; the hand-override actions are
    /// reachable through a context menu (right-click / long press) so clicking
    /// the row still just selects it for the preview.
    @ViewBuilder
    private var badgeActions: some View {
        Button("Set crop manually…") { model.editingVariantID = record.variantID }
            .disabled(record.fullWidth < 1)
        Divider()
        Section("Assign reference") {
            ForEach(model.referenceFiles) { ref in
                Button(ref.name) {
                    model.assignReference(variantID: record.variantID, to: ref.url)
                }
            }
            if !model.referenceFiles.isEmpty { Divider() }
            Button("Choose file from disk…") { pickReference() }
        }
        Button("Retry visual match") { model.retryVisualMatch(variantID: record.variantID) }
        Divider()
        Button("Clear pairing", role: .destructive) { model.clearPairing(variantID: record.variantID) }
            .disabled(record.referenceName == nil && record.crop == nil)
    }

    private var badge: some View {
        Text(record.matchType.rawValue)
            .font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(Capsule().fill(badgeColor.opacity(0.2)))
            .foregroundStyle(badgeColor)
            .frame(width: 96)
            .contextMenu { badgeActions }
            .help("Right-click for hand overrides: assign a reference or set the crop by hand.")
    }

    private func pickReference() {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["jpg", "jpeg"]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.assignReference(variantID: record.variantID, to: url)
    }

    private var badgeColor: Color {
        switch record.matchType {
        case .exactName: return .green
        case .idMatch: return .blue
        case .visualMatch: return .purple
        case .manualPair, .manualCrop: return .orange
        case .none: return .secondary
        }
    }

    private var confidenceIndicator: some View {
        HStack(spacing: 4) {
            Circle().fill(confidenceColor).frame(width: 8, height: 8)
            Text(record.matchType == .none ? "--" : "\(Int(record.confidence * 100))%")
                .font(.system(.caption, design: .monospaced))
        }
        .frame(width: 56)
    }

    private var confidenceColor: Color {
        guard record.matchType != .none else { return .red }
        if record.confidence >= 0.7 { return .green }
        if record.confidence >= 0.4 { return .yellow }
        return .red
    }
}
