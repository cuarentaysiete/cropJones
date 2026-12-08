import SwiftUI

struct MatchRowView: View {
    @Binding var record: MatchRecord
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

    private var badge: some View {
        Text(record.matchType.rawValue)
            .font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(Capsule().fill(badgeColor.opacity(0.2)))
            .foregroundStyle(badgeColor)
            .frame(width: 96)
    }

    private var badgeColor: Color {
        switch record.matchType {
        case .exactName: return .green
        case .idMatch: return .blue
        case .visualMatch: return .purple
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
