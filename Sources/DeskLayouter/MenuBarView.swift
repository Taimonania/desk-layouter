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
                .buttonStyle(MenuBarActionStyle())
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

    private var presetSelector: some View {
        ViewThatFits(in: .vertical) {
            presetPills
            ScrollViewReader { proxy in
                ScrollView { presetPills }
                    .frame(height: 110)
                    .onAppear { proxy.scrollTo(model.selectedPresetID) }
                    .onChange(of: model.selectedPresetID) { proxy.scrollTo($0) }
            }
        }
        .frame(maxHeight: 110, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Presets")
    }

    private var presetPills: some View {
        MenuBarPillRows {
            ForEach(model.presets) { preset in
                let selected = preset.id == model.selectedPresetID
                MenuBarPill(title: selected ? model.presetSelectionLabel : preset.name, isSelected: selected) {
                    model.selectPreset(id: preset.id, origin: .menuBar)
                }
                .id(preset.id)
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity, alignment: .leading)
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
            .buttonStyle(MenuBarActionStyle())
            .disabled(!model.canArrange)
            .help("Position windows on visible Desktops now and on other Desktops when visited.")

            Button {
                model.apply()
            } label: {
                Label("Apply", systemImage: "arrow.down.to.line")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(MenuBarActionStyle(prominent: true))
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

struct MenuBarPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(minHeight: 25)
        }
        .buttonStyle(MenuBarPillStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help(title)
    }
}

private struct MenuBarPillStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.indigo.opacity(configuration.isPressed ? 0.25 : (isSelected ? 0.15 : 0.02)), in: Capsule())
            .overlay {
                Capsule().strokeBorder(isSelected ? Color.indigo.opacity(0.65) : Color.primary.opacity(0.2))
            }
            .contentShape(Capsule())
    }
}

private struct MenuBarActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        let filled = prominent && isEnabled
        let shape = RoundedRectangle(cornerRadius: 7)
        return configuration.label
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .foregroundStyle(filled ? Color.white : (isEnabled ? Color.primary : Color.secondary))
            .background(filled ? Color.indigo : Color.primary.opacity(configuration.isPressed ? 0.12 : 0.045), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(isEnabled ? 0.18 : 0.08)) }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}

struct MenuBarPillRows: SwiftUI.Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 5

    private struct Row {
        let items: Range<Int>
        let width: CGFloat
        let height: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (rows, _) = measure(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(
            width: rows.map(\.width).max() ?? 0,
            height: rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * spacing
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (rows, sizes) = measure(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX + (alignment == .center ? (bounds.width - row.width) / 2 : 0)
            for index in row.items {
                let size = sizes[index]
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func measure(width: CGFloat, subviews: Subviews) -> ([Row], [CGSize]) {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil)) }
        var rows: [Row] = []
        var start = 0
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            if index > start, rowWidth + spacing + size.width > width {
                rows.append(Row(items: start..<index, width: rowWidth, height: rowHeight))
                start = index
                rowWidth = 0
                rowHeight = 0
            }
            rowWidth += (index > start ? spacing : 0) + size.width
            rowHeight = max(rowHeight, size.height)
        }
        if start < sizes.count {
            rows.append(Row(items: start..<sizes.count, width: rowWidth, height: rowHeight))
        }
        return (rows, sizes)
    }
}
