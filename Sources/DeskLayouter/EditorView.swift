import AppKit
import DeskLayouterCore
import DeskLayouterMacOS
import SwiftUI
import UniformTypeIdentifiers

struct EditorView: View {
    @ObservedObject var model: EditorModel

    /// Quits Desk Layouter. Injected so the editor header's Quit button routes
    /// through the same lifecycle seam the menu bar uses (issue #40).
    let quit: () -> Void

    /// Triggers Sparkle's "Check for Updates" flow. Injected so the editor's
    /// version control routes through the same updater the menu bar uses (issue
    /// #70); the view stays free of any Sparkle dependency.
    let checkForUpdates: () -> Void

    /// Swaps the window to the full-window Settings screen (issue #71). Injected so
    /// the board owns none of the navigation state — the root wrapper drives it.
    let openSettings: () -> Void

    /// Re-opens the Welcome guided tour (issue #72). Injected so the header's Help
    /// (`?`) button routes through the root model that owns the tour state; the
    /// board itself owns none of it.
    let openHelp: () -> Void

    @State private var dropTarget: DesktopAddress?
    @State private var collapsedDisplayIDs: Set<String> = []
    @State private var searchFieldWidth: CGFloat = 0
    @State private var footerActionButtonWidth: CGFloat = 0
    @State private var hoveredBundleIdentifier: String?
    @State private var editingLayoutCard: BoardCard?
    @State private var showingSavePresetSheet = false
    @State private var newPresetName = ""
    @State private var savePresetError: String?
    @State private var showingRenamePresetSheet = false
    @State private var renamePresetName = ""
    @State private var renamePresetError: String?

    private static let boardPadding: CGFloat = 20

    var body: some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 16) {
                // Fixed header — always visible, never clipped by a scroll.
                header

                // Preset bar: switching stays in the selector, management stays in
                // the adjacent menu, and working-copy actions appear only while the
                // selected Preset is edited. None of these Applies or Arranges.
                presetBar

                // Search-to-add control row: type to filter installed apps; the
                // results panel floats over the board just below (see the ZStack).
                quickAdd

                // The Desktops board is the primary canvas and takes the rest of
                // the height. The search results float over it as a ZStack layer,
                // so showing results never pushes the board down. Apply sits below.
                ZStack(alignment: .topLeading) {
                    ScrollView(.vertical, showsIndicators: true) {
                        board(availableWidth: proxy.size.width - Self.boardPadding * 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !model.searchText.isEmpty {
                        resultsDropdown
                            .frame(width: searchFieldWidth > 0 ? searchFieldWidth : 380, alignment: .leading)
                            .padding(.top, 4)
                            .zIndex(1)
                    }
                }
                .frame(maxHeight: .infinity)

                statusArea
                footer
            }
            .padding(Self.boardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(minWidth: AppWindowConfiguration.minWidth, minHeight: AppWindowConfiguration.minHeight)
        .sheet(item: Binding(
            get: { model.pendingDisplayMigration },
            set: { _ in }
        )) { migration in
            DisplayMigrationView(
                migration: migration,
                choose: { model.chooseDisplayForMigration($0) }
            )
        }
        .sheet(item: $editingLayoutCard) { card in
            LayoutEditorView(model: model, card: currentCard(for: card) ?? card)
        }
        .sheet(isPresented: $showingSavePresetSheet) {
            savePresetSheet
        }
        .sheet(isPresented: $showingRenamePresetSheet) {
            renamePresetSheet
        }
        .confirmationDialog(
            displayRecoveryTitle,
            isPresented: Binding(
                get: { model.pendingDisplayRecovery != nil },
                set: { presenting in if !presenting { model.cancelDisplayRecovery() } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingDisplayRecovery
        ) { pending in
            Button("Use \(pending.candidate.lastKnownName)") {
                model.confirmDisplayRecovery()
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {
                model.cancelDisplayRecovery()
            }
            .keyboardShortcut(.cancelAction)
        } message: { pending in
            Text("The connected Display has the same nonzero hardware identity as \(pending.savedDisplay.lastKnownName). Confirm to replace the saved identity. Nothing will be Applied or Arranged.")
        }
        .confirmationDialog(
            presetRevertTitle,
            isPresented: Binding(
                get: { model.pendingPresetRevert != nil },
                set: { presenting in if !presenting { model.cancelRevertSelectedPreset() } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingPresetRevert
        ) { pending in
            Button("Revert Changes", role: .destructive) {
                model.confirmRevertSelectedPreset()
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel("Revert changes to Preset \(pending.presetName)")

            Button("Cancel", role: .cancel) {
                model.cancelRevertSelectedPreset()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Cancel reverting changes to Preset \(pending.presetName)")
        } message: { pending in
            Text("This replaces the current board with the stored Preset \"\(pending.presetName)\". Nothing is Applied or Arranged, and no windows move.")
        }
        .confirmationDialog(
            presetDeletionTitle,
            isPresented: Binding(
                get: { model.pendingPresetDeletion != nil },
                set: { presenting in if !presenting { model.cancelPresetDeletion() } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingPresetDeletion
        ) { pending in
            Button("Delete Preset", role: .destructive) {
                model.confirmDeletePreset()
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel("Delete Preset \(pending.presetName)")

            Button("Cancel", role: .cancel) {
                model.cancelPresetDeletion()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Cancel deleting Preset \(pending.presetName)")
        } message: { pending in
            Text(presetDeletionMessage(for: pending))
        }
        .confirmationDialog(
            presetSwitchTitle,
            isPresented: Binding(
                get: { model.pendingPresetSwitch?.origin == .editor },
                set: { presenting in
                    if !presenting, model.pendingPresetSwitch?.origin == .editor { model.cancelPresetSwitch() }
                }
            ),
            titleVisibility: .visible,
            presenting: model.pendingPresetSwitch
        ) { pending in
            Button("Update and Switch") {
                model.confirmUpdateAndSwitch()
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel("Update Preset \(pending.currentPresetName) and switch to \(pending.targetName)")

            Button("Discard and Switch", role: .destructive) {
                model.confirmDiscardAndSwitch()
            }
            .accessibilityLabel("Discard changes to Preset \(pending.currentPresetName) and switch to \(pending.targetName)")

            Button("Cancel", role: .cancel) {
                model.cancelPresetSwitch()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Cancel switching Presets and keep the current working copy")
        } message: { pending in
            Text("The board has unsaved changes to the Preset \"\(pending.currentPresetName)\". Choose whether to store them in \"\(pending.currentPresetName)\" before switching to \"\(pending.targetName)\". This never Applies or Arranges.")
        }
        .onPreferenceChange(SearchFieldWidthKey.self) { searchFieldWidth = $0 }
        .onAppear { model.refresh() }
        // The Desktop list is a point-in-time snapshot; re-read it when the
        // active Space changes (e.g. the user just added or removed a Desktop in
        // Mission Control) so the board reflects Desktops added while it's open.
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.activeSpaceDidChangeNotification
            )
        ) { _ in
            model.refreshDesktops()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Desk Layouter")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text("Organize your applications across Desktops. Editing this board changes only Desk Layouter — macOS opens apps on their new Desktop only after you Apply.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            // Icon-only top controls use the shared app-owned 200 ms tooltip.
            Button {
                openHelp()
            } label: {
                Label("Help", systemImage: "questionmark.circle")
            }
            .labelStyle(.iconOnly)
            .hoverTooltip("Welcome tour")
            .accessibilityLabel("Welcome tour")
            Button {
                openSettings()
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .labelStyle(.iconOnly)
            .hoverTooltip("Settings")
            .accessibilityLabel("Settings")
            Button {
                model.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            .hoverTooltip("Refresh Desktops and apps")
            .accessibilityLabel("Refresh Desktops and apps")
            // Quit sits beside Refresh now that the menu-bar icon opens the editor
            // directly instead of presenting a menu (issue #40). Command-Q triggers
            // it while the editor is active. Quitting is immediate and unconfirmed;
            // pending edits are already stored, so nothing is lost.
            Button(role: .destructive) {
                quit()
            } label: {
                Label("Quit", systemImage: "power")
            }
            .labelStyle(.iconOnly)
            .keyboardShortcut("q", modifiers: .command)
            .hoverTooltip("Quit Desk Layouter")
            .accessibilityLabel("Quit Desk Layouter")
        }
    }

    // MARK: - Presets

    private var presetBar: some View {
        let selectorMetrics = EditorChromeLayout.presetMetrics(for: .selector)
        let managementMetrics = EditorChromeLayout.presetMetrics(for: .management)
        let updateMetrics = EditorChromeLayout.presetMetrics(for: .update)
        let revertMetrics = EditorChromeLayout.presetMetrics(for: .revert)

        return HStack(spacing: 10) {
            Text("Preset")
                .foregroundStyle(.secondary)
            Menu {
                if model.presets.isEmpty {
                    Text("No Presets yet")
                } else {
                    ForEach(model.presets) { preset in
                        Button {
                            model.selectPreset(id: preset.id)
                        } label: {
                            if preset.id == model.selectedPresetID {
                                Label(preset.name, systemImage: "checkmark")
                            } else {
                                Text(preset.name)
                            }
                        }
                    }
                }
            } label: {
                Text(model.presetSelectionLabel)
                    .frame(
                        minWidth: selectorMetrics.width,
                        alignment: .leading
                    )
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(height: selectorMetrics.height)
            .help("Load a saved Preset as a working copy. Loading never Applies or Arranges.")
            .accessibilityLabel("Preset selector, currently \(model.presetSelectionLabel)")

            Menu {
                Button {
                    newPresetName = ""
                    savePresetError = nil
                    showingSavePresetSheet = true
                } label: {
                    Label("Save as New Preset…", systemImage: "square.and.arrow.down")
                }

                Divider()

                Button {
                    renamePresetName = model.selectedPresetName
                    renamePresetError = nil
                    showingRenamePresetSheet = true
                } label: {
                    Label("Rename \"\(model.selectedPresetName)\"…", systemImage: "pencil")
                }
                .disabled(!model.canRenameSelectedPreset)

                Button(role: .destructive) {
                    model.requestDeleteSelectedPreset()
                } label: {
                    Label("Delete \"\(model.selectedPresetName)\"…", systemImage: "trash")
                }
                .disabled(!model.canDeleteSelectedPreset)
            } label: {
                // A Menu sizes its trigger to the label's height, and only a
                // vertically-flexible text label grows to the frame — a plain SF
                // Symbol image is rigid, so on its own the pill renders shorter than
                // the text-labelled selector beside it. Embedding the symbol *in a
                // Text* lays it out with text metrics, so the pill grows to the full
                // control height and the icon centers, matching the selector.
                Text(Image(systemName: "ellipsis"))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .menuIndicator(managementMetrics.hidesMenuIndicator ? .hidden : .automatic)
            .frame(
                width: managementMetrics.width,
                height: managementMetrics.height
            )
            .help("Manage the selected Preset")
            .accessibilityLabel("Manage Preset \(model.selectedPresetName)")

            if model.isSelectedPresetModified {
                Button("Update") {
                    model.updateSelectedPreset()
                }
                .frame(minWidth: updateMetrics.width)
                .frame(height: updateMetrics.height)
                .help("Update Preset \"\(model.selectedPresetName)\" to match the current board")
                .accessibilityLabel("Update Preset \(model.selectedPresetName)")

                Button("Revert", role: .destructive) {
                    model.requestRevertSelectedPreset()
                }
                .frame(minWidth: revertMetrics.width)
                .frame(height: revertMetrics.height)
                .help("Restore Preset \"\(model.selectedPresetName)\" over the current board after confirmation")
                .accessibilityLabel("Revert changes to Preset \(model.selectedPresetName)")
            }

            Spacer(minLength: 0)
        }
    }

    private var presetRevertTitle: String {
        if let pending = model.pendingPresetRevert {
            return "Revert changes to \"\(pending.presetName)\"?"
        }
        return "Revert changes to this Preset?"
    }

    private var presetDeletionTitle: String {
        if let pending = model.pendingPresetDeletion {
            return "Delete the Preset \"\(pending.presetName)\"?"
        }
        return "Delete this Preset?"
    }

    private func presetDeletionMessage(for pending: PendingPresetDeletion) -> String {
        "This removes the saved Preset \"\(pending.presetName)\". Your current board is kept and associated with another Preset — nothing is Applied or Arranged, and no windows move."
    }

    private var presetSwitchTitle: String {
        if let pending = model.pendingPresetSwitch {
            return "Save changes to \"\(pending.currentPresetName)\" before switching?"
        }
        return "Save changes before switching?"
    }

    private var savePresetSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save as Preset")
                .font(.headline)
            Text("Captures every application on the board with its Assignment and Layout. It does not Apply or Arrange.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Preset name", text: $newPresetName)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Preset name")
                .onSubmit(commitSavePreset)
                .onChange(of: newPresetName) { _ in savePresetError = nil }
            if let savePresetError {
                Text(savePresetError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Error: \(savePresetError)")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    showingSavePresetSheet = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    commitSavePreset()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    /// Saves the board as a Preset. On success the sheet dismisses; on a rejected
    /// name (empty or a case-insensitive duplicate) the error is shown inline and
    /// the sheet stays open with the typed name intact, so a rejected name never
    /// silently replaces another Preset.
    private func commitSavePreset() {
        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            savePresetError = "Enter a name for the Preset."
            return
        }
        if let error = model.saveCurrentBoardAsPreset(named: name) {
            savePresetError = error
        } else {
            showingSavePresetSheet = false
        }
    }

    private var renamePresetSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Preset")
                .font(.headline)
            Text("Changes only the Preset's name and keeps everything it captured. It does not Apply or Arrange.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Preset name", text: $renamePresetName)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("New Preset name")
                .onSubmit(commitRenamePreset)
                .onChange(of: renamePresetName) { _ in renamePresetError = nil }
            if let renamePresetError {
                Text(renamePresetError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Error: \(renamePresetError)")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    showingRenamePresetSheet = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Rename") {
                    commitRenamePreset()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(renamePresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    /// Renames the selected Preset. On success the sheet dismisses; on a rejected
    /// name (empty or a case-insensitive duplicate) the error is shown inline and
    /// the sheet stays open with the typed name intact, so a rejected name never
    /// silently replaces another Preset or loses this one.
    private func commitRenamePreset() {
        let name = renamePresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            renamePresetError = "Enter a name for the Preset."
            return
        }
        if let error = model.renameSelectedPreset(to: name) {
            renamePresetError = error
        } else {
            showingRenamePresetSheet = false
        }
    }

    // MARK: - Board

    @ViewBuilder
    private func board(availableWidth: CGFloat) -> some View {
        if model.displaySections.isEmpty && model.unavailableDisplaySections.isEmpty {
            Text("No active Displays and Desktops were found.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 160)
        } else {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(model.displaySections) { section in
                    displaySection(section, availableWidth: availableWidth)
                }
                if !model.unavailableDisplaySections.isEmpty {
                    unavailableDisplaysRegion(model.unavailableDisplaySections)
                }
            }
        }
    }

    private func unavailableDisplaysRegion(
        _ sections: [UnavailableDisplaySection]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Unavailable Displays").font(.headline)
            }
            Text("These physical Displays are disconnected or cannot be identified uniquely. Their Assignments and Layouts are preserved. Reassign an app to an available Display, reconnect the exact Display, or confirm a recovery match.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(section.displayName).font(.headline)
                        Spacer()
                        Text("\(section.assignmentCount)")
                            .font(.caption.monospacedDigit())
                            .accessibilityLabel("\(section.assignmentCount) Assignments")
                    }
                    if let candidate = section.recoveryCandidate {
                        Button("Recover as \(candidate.lastKnownName)…") {
                            model.requestDisplayRecovery(
                                savedDisplay: section.display,
                                candidate: candidate
                            )
                        }
                        .help("Confirm this unique nonzero hardware-identity match")
                    }
                    ForEach(section.cards) { card in
                        appCard(card)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.4)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Unavailable Displays. Assignments and Layouts are preserved.")
    }

    private func displaySection(
        _ section: DisplayBoardSection,
        availableWidth: CGFloat
    ) -> some View {
        DisclosureGroup(
            isExpanded: Binding(
                get: { !collapsedDisplayIDs.contains(section.id) },
                set: { expanded in
                    if expanded { collapsedDisplayIDs.remove(section.id) }
                    else { collapsedDisplayIDs.insert(section.id) }
                }
            )
        ) {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(
                    columns: gridColumns(
                        availableWidth: availableWidth,
                        itemCount: section.availableColumns.count
                    ),
                    alignment: .leading,
                    spacing: 14
                ) {
                    ForEach(section.availableColumns) { column in
                        desktopColumn(column, display: section.display)
                    }
                }
                .padding(.vertical, 2)

                if !section.unavailableDesktops.isEmpty {
                    unavailableDesktopsRegion(
                        section.unavailableDesktops,
                        availableWidth: availableWidth
                    )
                }
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                Text(section.displayName).font(.headline)
                if section.isMain {
                    Text("Main")
                        .font(.caption)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
                if section.isMirrored {
                    Image(systemName: "rectangle.on.rectangle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.16)))
        .accessibilityLabel("Display \(section.displayName)\(section.isMain ? ", Main" : "")")
    }

    @ViewBuilder
    private func unavailableDesktopsRegion(
        _ unavailableDesktops: [UnavailableDesktopSection],
        availableWidth: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Unavailable Desktops")
                    .font(.headline)
            }
            Text("These Assignments target Desktops that don't exist right now. Nothing was dropped — move each app to a Desktop that exists to enable Apply. They reappear on their Desktop if it returns.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(
                columns: gridColumns(
                    availableWidth: availableWidth,
                    itemCount: unavailableDesktops.count
                ),
                alignment: .leading,
                spacing: 14
            ) {
                ForEach(unavailableDesktops) { section in
                    unavailableDesktopSection(section)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.4)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Unavailable Desktops. These Assignments target Desktops that do not currently exist.")
    }

    private func unavailableDesktopSection(_ section: UnavailableDesktopSection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(section.title)
                    .font(.headline)
                Spacer()
                Text("\(section.assignmentCount)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.25)))
                    .accessibilityLabel("\(section.assignmentCount) Assignments")
            }
            ForEach(section.cards) { card in
                appCard(card)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(section.title), \(section.assignmentCount) Assignments")
    }

    /// Flexible columns that stretch to fill the available width, but never more
    /// columns than there are Desktops — so e.g. three Desktops fill the row
    /// evenly instead of leaving a gap that reads as a reserved fourth slot. When
    /// the window is too narrow to fit every Desktop at a comfortable width, the
    /// extra Desktops wrap onto additional rows.
    private func gridColumns(availableWidth: CGFloat, itemCount: Int) -> [GridItem] {
        let minColumnWidth: CGFloat = 210
        let spacing: CGFloat = 14
        let usableWidth = max(availableWidth, minColumnWidth)
        let columnsThatFit = max(1, Int((usableWidth + spacing) / (minColumnWidth + spacing)))
        let columnCount = min(columnsThatFit, max(itemCount, 1))
        return Array(
            repeating: GridItem(.flexible(minimum: minColumnWidth), spacing: spacing),
            count: columnCount
        )
    }

    private func desktopColumn(_ column: DesktopColumn, display: DisplayIdentity) -> some View {
        let address = DesktopAddress(display: display, desktopNumber: column.number)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Desktop \(column.number)")
                    .font(.headline)
                Spacer()
                Text("\(column.assignmentCount)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.18)))
                    .accessibilityLabel("\(column.assignmentCount) Assignments")
            }

            if column.cards.isEmpty {
                Text("No apps")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                ForEach(column.cards) { card in
                    appCard(card)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(dropTarget == address ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    dropTarget == address ? Color.accentColor : Color.clear,
                    lineWidth: 2
                )
        )
        .onDrop(
            of: [.plainText],
            isTargeted: Binding(
                get: { dropTarget == address },
                set: { targeted in dropTarget = targeted ? address : nil }
            )
        ) { providers in
            handleDrop(providers, onto: address)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Desktop \(column.number), \(column.assignmentCount) Assignments")
    }

    private func appCard(_ card: BoardCard) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .imageScale(.small)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            icon(for: card)
            Text(card.presentedName)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(card.isApplicationAvailable ? Color.primary : Color.secondary)
            if !card.isApplicationAvailable {
                unavailableAppBadge
            }
            Spacer(minLength: 4)
            layoutButton(card)
            cardControls(card)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        // Cards with a Layout carry a faint accent border so apps that have a
        // Layout are distinguishable at a glance from those that do not (which get
        // the neutral border).
        .overlay(
            RoundedRectangle(cornerRadius: 8).strokeBorder(
                card.hasLayout ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2),
                lineWidth: card.hasLayout ? 1.5 : 1
            )
        )
        .onDrag {
            NSItemProvider(object: card.bundleIdentifier as NSString)
        }
        .contextMenu {
            Button(card.hasLayout ? "Edit Layout…" : "Set Layout…") {
                editingLayoutCard = card
            }
            Divider()
            moveButtons(for: card)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(cardAccessibilityLabel(card))
        .accessibilityActions {
            Button(card.hasLayout ? "Edit Layout" : "Set Layout") { editingLayoutCard = card }
            moveButtons(for: card)
        }
    }

    /// A small badge marking a managed application that is not currently installed
    /// (issue #52). Its Assignment stays stored and visible; the badge tells the
    /// user why the app has no icon and won't be arranged until it is reinstalled.
    private var unavailableAppBadge: some View {
        Text("Not installed")
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(0.22)))
            .foregroundStyle(.orange)
            .help("This app isn't installed right now. Its Assignment is kept and will take effect again if you reinstall the app.")
            .accessibilityHidden(true)
    }

    private func cardAccessibilityLabel(_ card: BoardCard) -> String {
        let availability = card.isApplicationAvailable ? "" : ", not installed"
        let display = card.display?.lastKnownName ?? "unknown Display"
        return "\(card.presentedName), \(display), Desktop \(card.desktopNumber)\(availability), \(card.hasLayout ? "has a Layout" : "no Layout"). Draggable"
    }

    /// The Layout affordance on a card: a live mini-grid preview when the app has a
    /// Layout, or a dashed grid glyph when it does not. Either way it opens the
    /// Layout editor, so the Layout is both shown and editable in one place.
    private func layoutButton(_ card: BoardCard) -> some View {
        Button {
            editingLayoutCard = card
        } label: {
            if let layout = card.layout {
                LayoutGridPreview(layout: layout, cellSize: 5, spacing: 1)
            } else {
                Image(systemName: "square.grid.2x2")
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
        .help(card.hasLayout ? "Edit this app's Layout" : "Set a Layout for this app")
        .accessibilityLabel(card.hasLayout ? "Edit Layout for \(card.presentedName)" : "Set Layout for \(card.presentedName)")
    }

    /// The freshest projection of a card by bundle identifier, so a sheet opened
    /// from a card always seeds from the current stored Layout rather than a stale
    /// capture.
    private func currentCard(for card: BoardCard) -> BoardCard? {
        let available = model.displaySections.flatMap(\.availableColumns).flatMap(\.cards)
        let unavailable = model.displaySections.flatMap(\.unavailableDesktops).flatMap(\.cards)
        let unavailableDisplays = model.unavailableDisplaySections.flatMap(\.cards)
        return (available + unavailable + unavailableDisplays)
            .first { $0.bundleIdentifier == card.bundleIdentifier }
    }

    /// A pointer-free move path that mirrors the drag-and-drop affordance, shared by
    /// the card's context menu and its accessibility actions so the card can be moved
    /// between Desktops from the keyboard or assistive technology. The current Desktop
    /// is skipped since moving there is a no-op.
    @ViewBuilder
    private func moveButtons(for card: BoardCard) -> some View {
        ForEach(model.assignmentDestinations, id: \.self) { destination in
            let isCurrent = card.display?.identifiesSameDisplay(as: destination.display) == true
                && card.desktopNumber == destination.desktopNumber
            if !isCurrent {
                Button("Move to \(destination.display.lastKnownName), Desktop \(destination.desktopNumber)") {
                    model.move(
                        bundleIdentifier: card.bundleIdentifier,
                        toDisplay: destination.display,
                        desktopNumber: destination.desktopNumber
                    )
                }
            }
        }
    }

    /// The Desktops the user can target, clamped to at least one so the UI never
    /// presents an empty range while the live Desktop count is still resolving.
    private var desktopNumbers: ClosedRange<Int> {
        1...max(model.desktopCount, 1)
    }

    private func cardControls(_ card: BoardCard) -> some View {
        HStack(spacing: 2) {
            Button(role: .destructive) {
                model.removeAssignment(bundleIdentifier: card.bundleIdentifier)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove this Assignment")
            .accessibilityLabel("Remove \(card.presentedName)")
        }
    }

    private func icon(for card: BoardCard) -> some View {
        iconView(forBundleIdentifier: card.bundleIdentifier)
    }

    private func handleDrop(_ providers: [NSItemProvider], onto destination: DesktopAddress) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            return false
        }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let bundleIdentifier = object as? String else { return }
            Task { @MainActor in
                model.move(
                    bundleIdentifier: bundleIdentifier,
                    toDisplay: destination.display,
                    desktopNumber: destination.desktopNumber
                )
            }
        }
        return true
    }

    // MARK: - Add flow

    // MARK: - Search-to-add

    private var quickAdd: some View {
        HStack(spacing: 10) {
            searchField
                .welcomeAnchor(.searchField)
            Text("Add to")
                .foregroundStyle(.secondary)
            displayPicker
            destinationPicker
                .welcomeAnchor(.destinationPicker)
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search applications to add", text: $model.searchText)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search applications to add")
            if !model.searchText.isEmpty {
                Button {
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.25)))
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: SearchFieldWidthKey.self, value: proxy.size.width)
            }
        )
        .onExitCommand { model.searchText = "" }
    }

    /// Floating, scrollable results panel shown while searching. Clicking a row
    /// adds that app to the chosen Desktop and clears the search.
    private var resultsDropdown: some View {
        let matches = model.visibleApplications
        return VStack(spacing: 0) {
            if matches.isEmpty {
                Text("No matching applications")
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element.bundleIdentifier) { index, application in
                            resultRow(application)
                            if index < matches.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxHeight: 200) // ~5 rows tall, then scrolls
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func resultRow(_ application: InstalledApplication) -> some View {
        Button {
            model.selectApplication(withBundleIdentifier: application.bundleIdentifier)
            model.addAssignment()
            model.searchText = ""
        } label: {
            HStack(spacing: 8) {
                iconView(forBundleIdentifier: application.bundleIdentifier)
                Text(application.presentedName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if application.isRunning {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("Running")
                }
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                hoveredBundleIdentifier == application.bundleIdentifier
                    ? Color.primary.opacity(0.06) : Color.clear
            )
        }
        .buttonStyle(.plain)
        .disabled(!model.canEditAssignments)
        .onHover { isHovering in
            if isHovering {
                hoveredBundleIdentifier = application.bundleIdentifier
            } else if hoveredBundleIdentifier == application.bundleIdentifier {
                hoveredBundleIdentifier = nil
            }
        }
        .accessibilityLabel(
            "Add \(application.presentedName) to \(model.selectedAssignmentDisplay?.lastKnownName ?? "the selected Display"), Desktop \(model.newAssignmentDesktopNumber)"
        )
    }

    @ViewBuilder
    private func iconView(forBundleIdentifier bundleIdentifier: String, size: CGFloat = 20) -> some View {
        if let nsImage = model.icon(forBundleIdentifier: bundleIdentifier) {
            Image(nsImage: nsImage)
                .resizable()
                .frame(width: size, height: size)
        } else {
            Image(systemName: "app.dashed")
                .frame(width: size, height: size)
                .foregroundStyle(.secondary)
        }
    }

    /// A destination-Desktop chooser constrained to Desktops that currently exist,
    /// so the user can never add an Assignment to a Desktop that isn't real.
    private var destinationPicker: some View {
        Picker("Destination Desktop", selection: $model.newAssignmentDesktopNumber) {
            ForEach(desktopNumbers, id: \.self) { number in
                Text("Desktop \(number)").tag(number)
            }
        }
        .labelsHidden()
        .frame(width: 130)
        .disabled(!model.canEditAssignments)
        .accessibilityLabel("Destination Desktop for the new application")
    }

    private var displayPicker: some View {
        Picker(
            "Destination Display",
            selection: Binding(
                get: { model.newAssignmentDisplayUUID },
                set: { model.selectNewAssignmentDisplay(uuid: $0) }
            )
        ) {
            ForEach(model.displaySections) { section in
                Text(section.displayName).tag(section.display.colorSyncUUID)
            }
        }
        .labelsHidden()
        .frame(minWidth: 150)
        .disabled(!model.canEditAssignments)
        .accessibilityLabel("Destination physical Display for the new application")
    }

    // MARK: - Status + footer actions

    private var applyTitle: String {
        model.pendingChangeCount > 0 ? "Apply (\(model.pendingChangeCount))" : "Apply"
    }

    private var displayRecoveryTitle: String {
        guard let pending = model.pendingDisplayRecovery else { return "Recover Display?" }
        return "Recover \(pending.savedDisplay.lastKnownName)?"
    }

    private var statusArea: some View {
        let status = model.statusPresentation
        return Text(status.message)
            .font(.callout)
            .foregroundStyle(status.isFailure ? Color.red : Color.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
            .accessibilityLabel("Status: \(status.message)")
    }

    /// The action group sits at the far left, flexible space separates it from
    /// the version group, and version remains the rightmost footer element.
    private var footer: some View {
        let version = AppVersion.current()
        return HStack(spacing: 12) {
            ForEach(Array(EditorChromeLayout.footerRegions.enumerated()), id: \.offset) { _, region in
                footerRegion(region, version: version)
            }
        }
    }

    @ViewBuilder
    private func footerRegion(_ region: EditorChromeLayout.FooterRegion, version: String) -> some View {
        switch region {
        case let .actions(actions):
            let widths = EditorChromeLayout.footerActionWidths(buttonWidth: footerActionButtonWidth)
            HStack(spacing: EditorChromeLayout.footerActionSpacing) {
                ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                    // Before the widest label has been measured, `width` is nil and
                    // the buttons fall back to intrinsic sizing so they never collapse.
                    footerAction(action, width: widths[index] > 0 ? widths[index] : nil)
                }
            }
            .background(footerActionWidthProbe)
            .onPreferenceChange(FooterActionWidthKey.self) { footerActionButtonWidth = $0 }
        case .flexibleSpace:
            Spacer(minLength: 0)
        case let .version(elements):
            HStack(spacing: 6) {
                ForEach(elements, id: \.self) { element in
                    footerVersionElement(element, version: version)
                }
            }
        }
    }

    /// Renders one footer action button. When `width` is set (the measured widest
    /// label), the button's label fills that width so the *rendered* button — not
    /// just its layout slot — is the equal, count-stable size the design calls for.
    @ViewBuilder
    private func footerAction(_ action: EditorChromeLayout.FooterAction, width: CGFloat?) -> some View {
        switch action {
        case .apply:
            Button {
                model.apply()
            } label: {
                Text(applyTitle).frame(maxWidth: width == nil ? nil : .infinity)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canApply)
            .frame(width: width)
            .welcomeAnchor(.applyButton)
        case .arrange:
            // Arrange enacts Layouts on live windows and stays independent of
            // Apply's pending-Assignment gate.
            Button {
                model.arrange()
            } label: {
                Text("Arrange").frame(maxWidth: width == nil ? nil : .infinity)
            }
            .disabled(!model.canArrange)
            .frame(width: width)
            .help("Arranges this Desktop now, and your other Desktops the first time you visit each.")
            .accessibilityHint("Arranges this Desktop now, and your other Desktops the first time you visit each.")
            .welcomeAnchor(.arrangeButton)
        }
    }

    /// Measures the rendered width of the widest possible Apply label so both
    /// footer buttons can reserve it. Kept hidden and non-interactive; a
    /// background probe never affects the visible group's own layout.
    private var footerActionWidthProbe: some View {
        Button(EditorChromeLayout.footerWidestActionLabel) {}
            .fixedSize()
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: FooterActionWidthKey.self, value: proxy.size.width)
                }
            )
            .hidden()
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func footerVersionElement(
        _ element: EditorChromeLayout.FooterVersionElement,
        version: String
    ) -> some View {
        switch element {
        case .checkForUpdates:
            Button {
                checkForUpdates()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .hoverTooltip("Check for updates", edge: .above)
            .accessibilityLabel("Check for updates")
        case .version:
            Text(version)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Version \(version)")
        }
    }
}

/// A non-dismissible, keyboard- and VoiceOver-accessible one-time migration
/// choice. Each physical Display is one explicit button; no option is preselected
/// and there is no default action that could silently choose the Main role.
private struct DisplayMigrationView: View {
    let migration: PendingDisplayMigration
    let choose: (DisplayIdentity) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose a Display")
                .font(.title2)
                .fontWeight(.semibold)
            Text("Existing Assignments need one physical Display. Your choice updates the board, applied state, and every Preset consistently. It does not Apply Assignments, Arrange windows, or move anything.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(migration.displays, id: \.colorSyncUUID) { display in
                Button {
                    choose(display)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(display.lastKnownName)
                        Text(display.colorSyncUUID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Use Display \(display.lastKnownName), identifier \(display.colorSyncUUID)")
                .accessibilityHint("Attaches every legacy Assignment to this physical Display without Applying or Arranging")
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
    }
}

/// Reports the search field's rendered width so the floating results dropdown can
/// be sized to match it.
private struct SearchFieldWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Reports the measured width of the widest footer action label so Apply and
/// Arrange can both reserve it, keeping Arrange count-stable.
private struct FooterActionWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
