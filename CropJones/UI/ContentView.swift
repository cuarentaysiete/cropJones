import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                step1ReferenceFolder
                step2FetchAnalyze
                step3ResultsTable
                step4Action
            }
            .padding(16)
            .frame(minWidth: 520)

            CropPreviewView()
                .frame(minWidth: 320)
        }
        .frame(minWidth: 860, minHeight: 560)
        .alert("Confirm batch apply", isPresented: Binding(
            get: { model.confirmApplyCount != nil },
            set: { if !$0 { model.confirmApplyCount = nil } })) {
            Button("Apply \(model.confirmApplyCount ?? 0) crops") { model.confirmedApply() }
            Button("Cancel", role: .cancel) { model.confirmApplyCount = nil }
        } message: {
            Text("You are about to modify crop metadata for more than 25 variants in Capture One. Continue?")
        }
        .sheet(item: Binding(
            get: { model.editingVariantID.map { IDWrapper(id: $0) } },
            set: { model.editingVariantID = $0?.id })) { wrapper in
            ManualCropEditor(model: model, variantID: wrapper.id)
        }
    }

    // MARK: Step 1
    private var step1ReferenceFolder: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Step 1 — Reference folder").font(.system(size: 20, weight: .semibold))
            HStack { Spacer()
                Button("Choose Reference JPG Folder...") { chooseFolder() }
                    .buttonStyle(.borderedProminent).tint(.accentColor)
                Spacer() }
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .foregroundStyle(.secondary.opacity(0.5))
                VStack(spacing: 4) {
                    Image(systemName: "folder.badge.plus").font(.title2).foregroundStyle(.secondary)
                    Text(model.referenceFolder.map { "\($0.lastPathComponent) — \(model.referenceCount) JPG\(model.referenceCount == 1 ? "" : "s") found" }
                         ?? "Drop the folder of cropped reference JPGs here")
                        .multilineTextAlignment(.center).font(.callout)
                }
            }
            .frame(height: 90)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                guard let p = providers.first else { return false }
                _ = p.loadItem(forTypeIdentifier: "public.file-url") { data, _ in
                    if let d = data as? Data, let url = URL(dataRepresentation: d, relativeTo: nil) {
                        DispatchQueue.main.async { model.setReferenceFolder(url) }
                    }
                }
                return true
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { model.setReferenceFolder(url) }
    }

    // MARK: Step 2
    private var step2FetchAnalyze: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Step 2 — Match with Capture One").font(.system(size: 20, weight: .semibold))
                Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
                Text("Capture One must be open with the session loaded")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Match with Capture One Selection") { model.runAnalysis() }
                    .buttonStyle(.borderedProminent).tint(.accentColor)
                    .disabled(model.busy || model.referenceFolder == nil)
                if model.busy {
                    Button("Cancel") { model.cancel() }
                }
                Spacer()
            }
            if model.busy || !model.records.isEmpty {
                ProgressView(value: Double(model.progressDone), total: Double(max(model.progressTotal, 1)))
                HStack(spacing: 8) {
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(model.statusText).font(.caption).foregroundStyle(.secondary)
                    if model.busy { Text("Working…").font(.caption2).foregroundStyle(.tertiary) }
                }
            }
            Toggle(isOn: $model.includeAllVariants) {
                Text("Use all variants in the document (instead of my selection)").font(.caption)
            }.toggleStyle(.checkbox)
        }
    }

    // MARK: Step 3
    private var step3ResultsTable: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Step 3 — Review matches").font(.system(size: 20, weight: .semibold))
                Spacer()
                if !model.records.isEmpty {
                    Menu("Select by format") {
                        Button("Select all") { model.setSelectionAll(selected: true) }
                        Button("Deselect all") { model.setSelectionAll(selected: false) }
                        Divider()
                        ForEach(model.availableFormats, id: \.ext) { fmt in
                            // One entry per extension that flips its own state:
                            // rows of that format are on -> turn them off, and
                            // the other way round. No duplicated pairs.
                            Button {
                                model.toggleFormat(fmt.ext)
                            } label: {
                                let on = model.formatSelectionState(fmt.ext)
                                Label(fmt.ext.uppercased() + " (" + String(fmt.count) + ")",
                                      systemImage: on == .all ? "checkmark.square.fill"
                                          : (on == .some ? "square.dashed" : "square") as String)
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    Text("\(model.checkedCount) selected").font(.caption).foregroundStyle(.secondary)
                }
            }
            Table($model.records, selection: $model.selectedRecordID) {
                TableColumn("Matches") { $record in
                    MatchRowView(record: $record, model: model,
                                 isSelected: model.selectedRecordID == record.id)
                        .padding(.vertical, 2)
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .frame(maxHeight: .infinity)
        }
    }

    // MARK: Step 4
    private var step4Action: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Step 4 — Apply").font(.system(size: 20, weight: .semibold))
            HStack(spacing: 12) {
                Toggle(isOn: $model.dryRun) { Text("Dry Run (No Changes to Capture One)").bold() }
                    .toggleStyle(.switch)
                Spacer()
                if model.dryRun {
                    Button("Export Dry Run Report (CSV)") { model.exportDryRunReport() }
                        .disabled(model.records.isEmpty)
                    Button("Run Dry Run (Simulate)") { model.runDryRunOrApply() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy || model.checkedCount == 0)
                } else {
                    Button("Apply Crops to Capture One (\(model.checkedCount))") { model.runDryRunOrApply() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy || model.checkedCount == 0)
                }
            }
            if let banner = model.bannerText {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(banner).font(.callout).textSelection(.enabled)
                }
            }
            if let summary = model.summaryText {
                Text(summary).font(.callout).textSelection(.enabled)
                    .foregroundStyle(summary.contains("problem") ? Color.orange : Color.secondary)
            }
            if let error = model.errorMessage {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        Text(error).font(.callout).textSelection(.enabled).foregroundStyle(.red)
                    }
                    if model.errorNeedsAutomationPane {
                        Button("Open System Settings > Automation") { CaptureOneBridge.openAutomationSettings() }
                    }
                }
            }
        }
    }
}

/// SwiftUI `sheet(item:)` needs Identifiable; this wraps a bare variant id.
struct IDWrapper: Identifiable { let id: String }
