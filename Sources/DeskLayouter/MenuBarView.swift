import DeskLayouterCore
import SwiftUI

struct MenuBarView: View {
    static let width: CGFloat = 408

    @ObservedObject var model: EditorModel
    let openEditor: () -> Void
    let selectedDestination: DesktopAddress?

    init(model: EditorModel, openEditor: @escaping () -> Void, selectedDestination: DesktopAddress? = nil) {
        self.model = model
        self.openEditor = openEditor
        self.selectedDestination = selectedDestination
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Desk Layouter", systemImage: "rectangle.3.group")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: openEditor) {
                    Label("Open Editor", systemImage: "arrow.up.right.square")
                }
                .help("Open or focus the Desk Layouter editor")
            }

            if let pending = model.pendingPresetSwitch, pending.origin == .menuBar {
                switchConfirmation(pending)
            } else {
                presetSelector
                if model.hasAssignments {
                    MenuBarDisplayMap(model: model, selectedDestination: selectedDestination)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No Assignments").fontWeight(.semibold)
                        Text("Open the editor to assign apps to Desktops.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                }
                actions
            }

            status
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var presetSelector: some View {
        ViewThatFits(in: .horizontal) {
            if model.presets.count <= 3 {
                HStack(spacing: 5) {
                    ForEach(model.presets) { preset in
                        let selected = preset.id == model.selectedPresetID
                        Button {
                            model.selectPreset(id: preset.id, origin: .menuBar)
                        } label: {
                            Text(selected ? model.presetSelectionLabel : preset.name)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(selected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.16))
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
            }

            Menu {
                ForEach(model.presets) { preset in
                    Button {
                        model.selectPreset(id: preset.id, origin: .menuBar)
                    } label: {
                        if preset.id == model.selectedPresetID {
                            Label(preset.name, systemImage: "checkmark")
                        } else {
                            Text(preset.name)
                        }
                    }
                }
            } label: {
                Text(model.presetSelectionLabel)
                    .lineLimit(1)
            }
            .accessibilityLabel("Preset selector, currently \(model.presetSelectionLabel)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Presets")
    }

    private func switchConfirmation(_ pending: PendingPresetSwitch) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Switch to “\(pending.targetName)”?")
                .fontWeight(.semibold)
            Text("Save the changes to “\(pending.currentPresetName)” before switching?")
                .foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { model.cancelPresetSwitch() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Discard and Switch", role: .destructive) { model.confirmDiscardAndSwitch() }
                Button("Update and Switch") { model.confirmUpdateAndSwitch() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
    }

    private var actions: some View {
        HStack(spacing: 6) {
            Button {
                model.arrange()
            } label: {
                Label("Arrange", systemImage: "rectangle.split.2x1")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canArrange)
            .help("Position windows on visible Desktops now and on other Desktops when visited.")

            Button {
                model.apply()
            } label: {
                Label("Apply", systemImage: "arrow.down.to.line")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canApply)
            .help("Apply Desktop Assignments for future app launches.")
        }
    }

    private var status: some View {
        let status = model.statusPresentation
        let isSuccess: Bool = if case .success = model.feedback { true } else { false }
        let color: Color = status.isFailure ? .red : (isSuccess ? .green : .secondary)
        return HStack(alignment: .top, spacing: 5) {
            if status.isFailure || isSuccess {
                Image(systemName: status.isFailure ? "exclamationmark.circle" : "checkmark.circle")
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            }
            Text(status.message)
                .foregroundStyle(status.isFailure || isSuccess ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(color.opacity(isSuccess || status.isFailure ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}
