import AppKit
import DeskLayouterCore
import DeskLayouterMacOS

/// The pending choice presented when the user selects another Preset while the
/// working copy has unsaved changes to the current one. Drives the protective
/// "Update and Switch" / "Discard and Switch" / "Cancel" prompt.
struct PendingPresetSwitch: Identifiable, Equatable {
    enum Origin {
        case editor
        case menuBar
    }

    let targetID: UUID
    let targetName: String
    let currentPresetName: String
    let origin: Origin

    var id: UUID { targetID }
}

/// The pending confirmation shown before a Preset is deleted. Carries the
/// Preset's name so the confirmation can name exactly what will be deleted.
struct PendingPresetDeletion: Identifiable, Equatable {
    let presetID: UUID
    let presetName: String

    var id: UUID { presetID }
}

/// The pending confirmation shown before the selected Preset is restored over
/// its edited working copy. Carries the stable identity as well as the visible
/// name so confirming always targets the Preset the prompt named.
struct PendingPresetRevert: Identifiable, Equatable {
    let presetID: UUID
    let presetName: String

    var id: UUID { presetID }
}

/// The one-time choice required before legacy Assignments can be attached in an
/// extended multi-Display topology. It remains presented until a choice is
/// successfully persisted; dismissing the sheet is disabled in the view.
struct PendingDisplayMigration: Identifiable, Equatable {
    let displays: [DisplayIdentity]

    var id: String { displays.map(\.colorSyncUUID).joined(separator: "|") }
}

private struct DisplayArrangePass {
    let destination: DesktopAddress
    let applications: [ManagedApplication]
    let report: ArrangeReport
}

@MainActor
final class EditorModel: ObservableObject {
    // Add-flow inputs (the searchable installed-app picker plus the chosen
    // destination Desktop).
    @Published var searchText = ""
    @Published var newAssignmentDesktopNumber = 1
    @Published var newAssignmentDisplayUUID = ""
    @Published private(set) var selectedBundleIdentifier: String?
    @Published private(set) var applications: [InstalledApplication] = []
    @Published private(set) var selectedApplicationName = "No application selected"

    // Board projection + pending state.
    @Published private(set) var displaySections: [DisplayBoardSection] = []
    @Published private(set) var unavailableDisplaySections: [UnavailableDisplaySection] = []
    @Published private(set) var desktopCount = 0
    @Published private(set) var pendingChangeCount = 0
    @Published private(set) var feedback: EditorFeedback = .none
    /// What the last Desktop read showed, so a later successful read can clear it.
    private var lastDesktopReadFeedback: EditorFeedback = .none
    /// The managed apps' bindings currently in macOS, so Apply can restore ones
    /// macOS lost (#136). `nil` when unread; drift is then not detected.
    private var persistedDesktopUUIDs: [String: String]?

    // Presets: the ordered library shown in the header selector, and the working
    // copy's required selected-Preset association.
    @Published private(set) var presets: [Preset] = []
    @Published private(set) var selectedPresetID: UUID
    @Published var pendingPresetSwitch: PendingPresetSwitch?
    @Published var pendingPresetDeletion: PendingPresetDeletion?
    @Published var pendingPresetRevert: PendingPresetRevert?
    @Published private(set) var pendingDisplayMigration: PendingDisplayMigration?
    @Published private(set) var pendingDisplayRecovery: DisplayRecoveryRequest?

    private let assignmentPlanner: AssignmentPlanner
    private let spacesAdapter: any SpacesAdapter
    private let boardStateStore: BoardStateStore
    private let presetLibraryStore: PresetLibraryStore
    private let applicationPickerStore: ApplicationPickerStore
    private let windowArranger: WindowArranger
    private var board: BoardState
    private var presetLibrary: PresetLibrary
    private var selectedApplication: SelectedApplication?
    private var latestDisplayTopology: DisplayTopologySnapshot?

    // Runtime Arrange state (issue #27, ADR-0003; settling policy issue #62). The
    // arming policy and the bounded settling/retry across Desktop transitions live
    // in `ArrangeTransitionCoordinator`; this model owns only the live NSWorkspace
    // observation that drives it, torn down as soon as the last armed Desktop is
    // arranged so the app is never a permanent background observer, and the
    // scheduler the coordinator retries on.
    private let transitionScheduler: any TransitionScheduler
    private var spaceChangeObserver: NSObjectProtocol?
    private var multiDisplayArrangePlan = MultiDisplayArrangePlan()
    private var multiDisplayArrangeGeneration = 0


    init(
        assignmentPlanner: AssignmentPlanner = AssignmentPlanner(),
        spacesAdapter: any SpacesAdapter = MacOSSpacesAdapter(),
        boardStateStore: BoardStateStore = .default,
        presetLibraryStore: PresetLibraryStore = .default,
        applicationsProvider: any InstalledApplicationsProviding = SystemInstalledApplicationsProvider(),
        windowArranger: WindowArranger = WindowArranger(),
        transitionScheduler: any TransitionScheduler = MainQueueTransitionScheduler()
    ) {
        self.assignmentPlanner = assignmentPlanner
        self.spacesAdapter = spacesAdapter
        self.boardStateStore = boardStateStore
        self.presetLibraryStore = presetLibraryStore
        applicationPickerStore = ApplicationPickerStore(provider: applicationsProvider)
        self.windowArranger = windowArranger
        self.transitionScheduler = transitionScheduler
        // Load the board and library as one reconciled session. A missing or
        // legacy association seeds a real Preset from the untouched working board;
        // read/write failures remain best-effort and never block launch.
        let session = PresetStartup.load(
            boardStateStore: boardStateStore,
            presetLibraryStore: presetLibraryStore
        )
        board = session.board
        presetLibrary = session.library
        selectedPresetID = session.selectedPresetID
        refreshPresets()
        refreshProjection()
    }

    /// The applications the picker shows, filtered by the current search text.
    /// Pure filtering lives in
    /// `ApplicationCatalog`; this is just the view-facing projection.
    var visibleApplications: [InstalledApplication] {
        ApplicationCatalog.filtered(
            applications,
            searchText: searchText
        )
    }

    /// True when a Desktop snapshot is available, so the editor can offer Desktop
    /// choices and accept new Assignments.
    var canEditAssignments: Bool {
        latestDisplayTopology?.displaysHaveSeparateSpaces == true
            && !assignmentDestinations.isEmpty
    }

    /// Every explicit physical Display/Desktop choice offered by Add and Move To.
    var assignmentDestinations: [DesktopAddress] {
        latestDisplayTopology?.sections.flatMap { section in
            section.orderedDesktopUUIDs.indices.map { index in
                DesktopAddress(display: section.newAssignmentDisplay, desktopNumber: index + 1)
            }
        } ?? []
    }

    var selectedAssignmentDisplay: DisplayIdentity? {
        latestDisplayTopology?.sections.first {
            $0.newAssignmentDisplay.colorSyncUUID.caseInsensitiveCompare(newAssignmentDisplayUUID)
                == .orderedSame
        }?.newAssignmentDisplay
    }

    /// Apply is enabled when at least one pending mutation is resolvable across
    /// the complete topology. Unavailable Displays remain pending and are
    /// preserved rather than blocking resolvable updates or becoming deletions;
    /// an unavailable Desktop on a connected Display blocks the whole Apply.
    var canApply: Bool {
        !currentPendingChanges.isEmpty
            && latestDisplayTopology?.displaysHaveSeparateSpaces == true
            && currentPlanHasResolvablePendingMutation
            && pendingDisplayMigration == nil
    }

    /// Explanatory feedback shown when a system setting or wholly unresolved plan
    /// prevents Apply. Mixed plans remain enabled and preserve unresolved keys.
    var applyBlockedExplanation: String? {
        if latestDisplayTopology?.displaysHaveSeparateSpaces == false {
            return "Turn on Displays have separate Spaces in System Settings to Apply or Arrange. Your board and pending edits are preserved; nothing was changed."
        }
        if let invalid = currentApplyPlan?.invalidDesktopAssignments, !invalid.isEmpty {
            let names = invalid.sorted().compactMap {
                board.configuration.managedApplication(for: $0)?.presentedName
            }
            let subjects = names.isEmpty ? invalid.sorted().joined(separator: ", ") : names.joined(separator: ", ")
            let possessive = invalid.count == 1 ? "its" : "their"
            return "Move or remove \(subjects): \(possessive) connected Display does not currently have the assigned Desktop. Nothing can be Applied until every unavailable Desktop is resolved."
        }
        if !currentPlanHasResolvablePendingMutation,
           !currentPendingChanges.isEmpty {
            return "Nothing resolvable can be Applied right now. Unavailable Display Assignments remain pending and their macOS bindings are preserved."
        }
        return nil
    }

    /// True when at least one managed app carries a valid Layout, so Arrange has
    /// something to enact. Deliberately independent of ``canApply``: setting a
    /// Layout does not dirty the board, so Arrange must not gate on pending
    /// Assignment changes (issue #27).
    var canArrange: Bool {
        guard let topology = latestDisplayTopology,
              topology.displaysHaveSeparateSpaces
        else { return false }
        return board.configuration.managedApplications.contains(where: \.hasValidLayout)
    }

    /// The single status presentation shown above the footer. Latest action
    /// feedback wins; otherwise it explains pending changes or why Apply is off.
    var statusPresentation: EditorStatusPresentation {
        EditorStatusPresentation.resolve(
            feedback: feedback,
            pendingChangeCount: pendingChangeCount,
            applyBlockedExplanation: applyBlockedExplanation,
            desktopCount: desktopCount
        )
    }

    /// The real application icon for a card, resolved in the macOS layer.
    func icon(forBundleIdentifier bundleIdentifier: String) -> NSImage? {
        applicationPickerStore.icon(forBundleIdentifier: bundleIdentifier)
    }

    func menuBarDisplaySection(for display: DisplayIdentity) -> DisplayDesktopSectionSnapshot? {
        latestDisplayTopology?.section(containing: display)
    }

    var hasAssignments: Bool { !board.configuration.managedApplications.isEmpty }

    /// Re-enumerates installed/running applications and re-reads the Desktop
    /// snapshot. Called on launch and whenever the editor is shown, so the
    /// running state and the available Desktops stay current.
    func refresh() {
        refreshApplications()
        refreshDesktops()
    }

    func refreshApplications() {
        applicationPickerStore.refresh()
        applications = applicationPickerStore.applications
    }

    /// Reads every active Display and its ordered Desktops. A read failure leaves
    /// the saved board untouched and disables topology-dependent actions.
    func refreshDesktops() {
        if prepareDisplayMigrationIfNeeded() {
            latestDisplayTopology = nil
            desktopCount = 0
            refreshProjection()
            return
        }
        do {
            let topology = try spacesAdapter.currentDisplayTopology()
            latestDisplayTopology = topology
            let first = topology.sections.first
            if !topology.sections.contains(where: {
                $0.newAssignmentDisplay.colorSyncUUID.caseInsensitiveCompare(newAssignmentDisplayUUID)
                    == .orderedSame
            }) {
                newAssignmentDisplayUUID = first?.newAssignmentDisplay.colorSyncUUID ?? ""
            }
            let selectedCount = topology.sections.first {
                $0.newAssignmentDisplay.colorSyncUUID.caseInsensitiveCompare(newAssignmentDisplayUUID)
                    == .orderedSame
            }?.orderedDesktopUUIDs.count ?? 0
            desktopCount = selectedCount
            newAssignmentDesktopNumber = min(max(newAssignmentDesktopNumber, 1), max(selectedCount, 1))
            feedback = DisplaySettingsPresentation.feedbackAfterSuccessfulRead(
                current: feedback,
                previousReadFeedback: lastDesktopReadFeedback,
                topology: topology
            )
            lastDesktopReadFeedback = DisplaySettingsPresentation.feedback(for: topology)
        } catch {
            latestDisplayTopology = nil
            desktopCount = 0
            feedback = .failure(error.localizedDescription)
            lastDesktopReadFeedback = feedback
        }
        refreshProjection()
    }

    /// Selects an application from the picker to feed into a new Assignment.
    func selectApplication(withBundleIdentifier bundleIdentifier: String?) {
        guard
            let bundleIdentifier,
            let match = applications.first(where: { $0.bundleIdentifier == bundleIdentifier })
        else {
            return
        }
        selectedBundleIdentifier = bundleIdentifier
        selectedApplication = SelectedApplication(
            displayName: match.displayName,
            bundleIdentifier: match.bundleIdentifier
        )
        selectedApplicationName = match.presentedName
    }

    /// Adds the picked application at the chosen destination Desktop as a new
    /// Assignment (or updates it if the app is already managed). Persists the
    /// board so the change survives relaunch; macOS is only touched on Apply.
    func addAssignment() {
        guard let selectedApplication else {
            feedback = .info("Choose an application to add.")
            return
        }
        guard canEditAssignments else {
            feedback = .info("No Display and Desktop destination is available.")
            return
        }
        guard let display = selectedAssignmentDisplay else {
            feedback = .failure("The physical Display could not be identified. No Assignment was added.")
            return
        }
        guard (1...desktopCount).contains(newAssignmentDesktopNumber) else {
            feedback = .info(desktopDoesNotExistMessage(newAssignmentDesktopNumber))
            return
        }

        board.assign(
            ManagedApplication(
                bundleIdentifier: selectedApplication.bundleIdentifier,
                displayName: selectedApplication.displayName,
                display: display,
                desktopNumber: newAssignmentDesktopNumber
            )
        )
        persist(
            info: "Added \(ApplicationDisplayName.presented(selectedApplication.displayName)) → Desktop \(newAssignmentDesktopNumber). Click Apply to enforce it."
        )
    }

    /// Moves a card to a specific Desktop. Both drag-and-drop and the keyboard
    /// arrow controls call here. A move to the same Desktop, or of an unmanaged
    /// bundle identifier, changes nothing.
    func move(bundleIdentifier: String, toDesktop desktopNumber: Int) {
        guard let application = board.configuration.managedApplication(for: bundleIdentifier),
              let display = application.display
        else {
            return
        }
        move(bundleIdentifier: bundleIdentifier, toDisplay: display, desktopNumber: desktopNumber)
    }

    /// The explicit Move To path used by cross-Display drag/drop, menus, keyboard,
    /// and assistive technologies.
    func move(
        bundleIdentifier: String,
        toDisplay display: DisplayIdentity,
        desktopNumber: Int
    ) {
        guard canEditAssignments,
              latestDisplayTopology?.concreteDesktopUUID(
                display: display,
                desktopNumber: desktopNumber
              ) != nil
        else { return }
        mutateAndPersist(info: "Moved to Desktop \(desktopNumber). Click Apply to enforce it.") {
            $0.move(
                bundleIdentifier: bundleIdentifier,
                toDisplay: display,
                desktopNumber: desktopNumber
            )
        }
    }

    /// Moves within the Assignment's physical Display for keyboard-only arrow
    /// controls. Cross-Display movement uses the explicit Move To destination.
    func moveCard(bundleIdentifier: String, by offset: Int) {
        guard desktopCount > 0,
              let application = board.configuration.managedApplication(for: bundleIdentifier)
        else {
            return
        }
        guard let display = application.display,
              let count = latestDisplayTopology?.section(containing: display)?.orderedDesktopUUIDs.count
        else { return }
        let target = min(max(application.desktopNumber + offset, 1), count)
        move(bundleIdentifier: bundleIdentifier, toDisplay: display, desktopNumber: target)
    }

    /// Removes an Assignment from the board. Only this app is affected; the app
    /// returns to opening wherever on the next Apply, which deletes only its owned
    /// key from the macOS bindings.
    func removeAssignment(bundleIdentifier: String) {
        mutateAndPersist(info: "Removed the Assignment. Click Apply to return the app to opening wherever.") {
            $0.remove(bundleIdentifier: bundleIdentifier)
        }
    }

    /// Sets (or with `nil`, clears) a managed application's Layout and persists the
    /// board immediately so it survives relaunch. Layout decides *where* on a
    /// Desktop the window sits; it is enacted by Arrange (issue #27), not Apply, so
    /// this never changes the pending-Assignment count. A no-op change (same
    /// Layout) is not persisted.
    func setLayout(_ layout: Layout?, forBundleIdentifier bundleIdentifier: String) {
        mutateAndPersist(
            info: layout == nil
                ? "Cleared the Layout."
                : "Set the Layout. Use Arrange to move the window into it."
        ) {
            $0.setLayout(layout, forBundleIdentifier: bundleIdentifier)
        }
    }

    /// Applies every managed Assignment to both macOS representations, reusing the
    /// existing delete-aware adapter path (managed bindings plus managed-owned
    /// keys, unmanaged preserved). On success the board's applied baseline is
    /// advanced so it becomes clean; on failure the board stays dirty and can be
    /// retried.
    func apply() {
        guard !currentPendingChanges.isEmpty else {
            feedback = .info("No changes to apply.")
            return
        }
        do {
            let topology = try spacesAdapter.currentDisplayTopology()
            // Refresh the gate from the exact snapshot planning will consume.
            // The active physical Display or Desktop count may have changed since
            // the last UI refresh; using the cached gate could let the planner
            // skip an Assignment while the adapter still treated its key as
            // managed and deleted its existing binding. A later topology change
            // is independently caught by the adapter's expected-snapshot check.
            latestDisplayTopology = topology
            refreshProjection()
            if let explanation = applyBlockedExplanation {
                feedback = .info(explanation)
                return
            }
            let plan = assignmentPlanner.applyPlan(configuration: board.configuration, on: topology)
            guard plan.hasResolvableMutation(
                pendingBundleIdentifiers: Set(currentPendingChanges)
            ) else {
                feedback = .info(applyBlockedExplanation ?? "Nothing resolvable can be Applied.")
                return
            }
            try spacesAdapter.apply(plan: plan, expectedTopology: topology)
            // Capture what changed in this Apply before advancing the baseline, so
            // the summary names only the apps whose Desktop actually changed.
            let changedIdentifiers = Set(currentPendingChanges)
                .intersection(plan.updates.keys)
            board.markApplied(plan)
            var message = appliedSummary(
                changedIdentifiers: changedIdentifiers,
                plan: plan
            )
            do {
                try boardStateStore.save(board)
            } catch {
                // Apply itself succeeded; only the bookkeeping write failed. Say so
                // rather than hiding it — the removed keys are simply re-deleted
                // (idempotently) on the next Apply.
                message += " (Could not store the board: \(error.localizedDescription))"
            }
            feedback = .success(message)
            refreshProjection()
        } catch {
            feedback = .failure("Apply failed: \(error.localizedDescription). Your changes are still pending — fix the issue and try again.")
        }
    }

    /// The success message after Apply, naming only the already-running apps whose
    /// Assignment actually changed in this Apply — those are the ones that must be
    /// quit and relaunched before they use their new Desktop. Unchanged apps and
    /// removed apps are not listed.
    private func appliedSummary(
        changedIdentifiers: Set<String>,
        plan: AssignmentApplyPlan
    ) -> String {
        let appliedNoun = plan.updates.count == 1 ? "Assignment" : "Assignments"
        var message = "Applied \(plan.updates.count) available \(appliedNoun)."
        if !plan.deletions.isEmpty {
            let noun = plan.deletions.count == 1 ? "Assignment" : "Assignments"
            message += " Deleted \(plan.deletions.count) removed \(noun)."
        }
        if !plan.preservations.isEmpty {
            let noun = plan.preservations.count == 1 ? "Assignment" : "Assignments"
            message += " Preserved \(plan.preservations.count) unavailable Display \(noun)."
        }

        let managedIdentifiers = Set(board.configuration.managedApplications.map(\.bundleIdentifier))
        let runningNames = applications
            .filter {
                $0.isRunning
                    && changedIdentifiers.contains($0.bundleIdentifier)
                    && managedIdentifiers.contains($0.bundleIdentifier)
            }
            .map(\.presentedName)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if runningNames.isEmpty {
            message += " Newly launched apps open on their assigned Desktop."
        } else {
            message += " Quit and relaunch these already-running apps before they use their new Desktop: \(runningNames.joined(separator: ", "))."
        }
        return message
    }

    // MARK: - Arrange

    /// Enacts persisted Layouts at runtime (issue #27, ADR-0003). Arranges the
    /// currently active Desktop immediately, then arms every OTHER Desktop that
    /// has a Layout so it is arranged once, the first time it becomes active. Once
    /// the last armed Desktop has been visited the Space-change observation is torn
    /// down entirely. Pressing again re-arms from scratch. Windows that resisted
    /// the move are surfaced in the feedback rather than dropped silently.
    func arrange() {
        guard let topology = latestDisplayTopology,
              topology.displaysHaveSeparateSpaces
        else {
            feedback = .info(applyBlockedExplanation ?? "Displays have separate Spaces is required to Arrange.")
            return
        }
        let activeDestinations: Set<DesktopAddress>
        do {
            activeDestinations = try spacesAdapter.activeDesktopDestinations(in: topology)
        } catch {
            feedback = .failure("Could not determine the visible Desktop on every Display, so nothing was arranged: \(error.localizedDescription)")
            return
        }

        let destinationsWithLayouts = layoutDestinations(in: topology)
        var passes: [DisplayArrangePass] = []
        for destination in sortedDestinations(activeDestinations.intersection(destinationsWithLayouts), in: topology) {
            let applications = ArrangeEngine.applications(
                board.configuration.managedApplications,
                assignedTo: destination,
                in: topology
            )
            guard let report = runArrange(applications, on: destination.display) else { return }
            passes.append(
                DisplayArrangePass(
                    destination: destination,
                    applications: applications,
                    report: report
                )
            )
        }

        multiDisplayArrangeGeneration += 1
        let shouldObserve = multiDisplayArrangePlan.press(
            destinationsWithLayouts: destinationsWithLayouts,
            visibleDestinations: activeDestinations
        )
        if shouldObserve {
            startObservingSpaceChanges()
        } else {
            stopObservingSpaceChanges()
        }
        feedback = displayArrangeFeedback(for: passes, topology: topology)
    }

    private func runArrange(
        _ applications: [ManagedApplication],
        on display: DisplayIdentity
    ) -> ArrangeReport? {
        do {
            return try windowArranger.arrange(managedApplications: applications, on: display)
        } catch WindowArrangeError.accessibilityNotGranted {
            feedback = .failure("Grant Desk Layouter Accessibility access in System Settings > Privacy & Security > Accessibility, then press Arrange again. Nothing was moved.")
            return nil
        } catch WindowArrangeError.noActiveScreen {
            feedback = .failure("The destination Display could not be resolved for Arrange. Nothing else was moved.")
            return nil
        } catch {
            feedback = .failure("Arrange failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func layoutDestinations(
        in topology: DisplayTopologySnapshot
    ) -> Set<DesktopAddress> {
        Set(board.configuration.managedApplications.compactMap { application in
            guard application.hasValidLayout,
                  let display = application.display,
                  let section = topology.section(containing: display),
                  section.concreteDesktopUUID(at: application.desktopNumber) != nil
            else { return nil }
            return DesktopAddress(
                display: section.primaryDisplay,
                desktopNumber: application.desktopNumber
            )
        })
    }

    private func sortedDestinations(
        _ destinations: Set<DesktopAddress>,
        in topology: DisplayTopologySnapshot
    ) -> [DesktopAddress] {
        let order = Dictionary(
            uniqueKeysWithValues: topology.sections.enumerated().map {
                ($0.element.primaryDisplay.colorSyncUUID.lowercased(), $0.offset)
            }
        )
        return destinations.sorted { lhs, rhs in
            let left = order[lhs.display.colorSyncUUID.lowercased()] ?? .max
            let right = order[rhs.display.colorSyncUUID.lowercased()] ?? .max
            return left == right ? lhs.desktopNumber < rhs.desktopNumber : left < right
        }
    }

    private func displayArrangeFeedback(
        for passes: [DisplayArrangePass],
        topology: DisplayTopologySnapshot
    ) -> EditorFeedback {
        let names = Dictionary(
            board.configuration.managedApplications.map { ($0.bundleIdentifier, $0.displayName) },
            uniquingKeysWith: { first, _ in first }
        )
        let announcements = passes.flatMap { pass in
            ArrangeEngine.reportsByAssignedDisplay(
                pass.report,
                applications: pass.applications
            ).map { physical -> ArrangeReportPresenter.Announcement in
                let report = physical.report
                return ArrangeReportPresenter.announce(
                    displayName: physical.display.lastKnownName,
                    desktopNumber: pass.destination.desktopNumber,
                    arranged: report.arranged.map { names[$0] ?? $0 },
                    skipped: report.skipped.map { names[$0] ?? $0 },
                    resisted: report.resisted.map(\.displayName)
                )
            }
        }
        var message = announcements.map(\.message).joined(separator: " ")
        let armed = sortedDestinations(multiDisplayArrangePlan.armedDestinations, in: topology)
        if !armed.isEmpty {
            let destinations = armed.map { destination in
                let displayName = topology.section(containing: destination.display)
                    .map { topology.displayName(for: $0) }
                    ?? destination.display.lastKnownName
                return "\(displayName) Desktop \(destination.desktopNumber)"
            }.joined(separator: ", ")
            message += " Waiting to arrange \(destinations) on first visit."
        }
        let unavailable = unavailableDisplaySections.compactMap { section in
            section.cards.contains(where: { $0.layout?.isValid == true })
                ? section.displayName
                : nil
        }
        let unavailableMessage = ArrangeReportPresenter.unavailableDisplaysMessage(unavailable)
        if !unavailableMessage.isEmpty {
            if !message.isEmpty { message += " " }
            message += unavailableMessage
        }
        if message.isEmpty { message = "No valid Layouts are visible to arrange." }
        return announcements.contains(where: { $0.tone == .failure })
            ? .failure(message)
            : .success(message)
    }

    private func settleMultiDisplayArrange(generation: Int, attemptsRemaining: Int) {
        guard generation == multiDisplayArrangeGeneration,
              multiDisplayArrangePlan.isObserving,
              let topology = latestDisplayTopology
        else { return }

        let active: Set<DesktopAddress>
        do {
            active = try spacesAdapter.activeDesktopDestinations(in: topology)
        } catch {
            if attemptsRemaining > 0 {
                transitionScheduler.schedule(after: 0.1) { [weak self] in
                    self?.settleMultiDisplayArrange(
                        generation: generation,
                        attemptsRemaining: attemptsRemaining - 1
                    )
                }
            }
            return
        }

        let candidates = multiDisplayArrangePlan.armedDestinations.intersection(active)
        guard !candidates.isEmpty else {
            if attemptsRemaining > 0 {
                transitionScheduler.schedule(after: 0.1) { [weak self] in
                    self?.settleMultiDisplayArrange(generation: generation, attemptsRemaining: attemptsRemaining - 1)
                }
            }
            return
        }

        var completed: Set<DesktopAddress> = []
        var passes: [DisplayArrangePass] = []
        var needsRetry = false
        for destination in sortedDestinations(candidates, in: topology) {
            let applications = ArrangeEngine.applications(
                board.configuration.managedApplications,
                assignedTo: destination,
                in: topology
            )
            guard let report = runArrange(applications, on: destination.display) else { return }
            let foundWindow = !report.arranged.isEmpty || !report.resisted.isEmpty
            if foundWindow || attemptsRemaining == 0 {
                completed.insert(destination)
                passes.append(
                    DisplayArrangePass(
                        destination: destination,
                        applications: applications,
                        report: report
                    )
                )
            } else {
                needsRetry = true
            }
        }
        _ = multiDisplayArrangePlan.completeVisible(completed)
        if !passes.isEmpty { feedback = displayArrangeFeedback(for: passes, topology: topology) }
        if !multiDisplayArrangePlan.isObserving {
            stopObservingSpaceChanges()
        } else if needsRetry, attemptsRemaining > 0 {
            transitionScheduler.schedule(after: 0.1) { [weak self] in
                self?.settleMultiDisplayArrange(generation: generation, attemptsRemaining: attemptsRemaining - 1)
            }
        }
    }

    /// Starts observing Space changes so an armed Desktop is arranged the first
    /// time it becomes active. Idempotent — a second Arrange while already
    /// observing does not stack observers.
    private func startObservingSpaceChanges() {
        guard spaceChangeObserver == nil else { return }
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Hand the notification to the coordinator, which starts a bounded
                // settling cycle instead of acting synchronously on a transition
                // that has not settled yet (issue #62).
                guard let self else { return }
                let generation = self.multiDisplayArrangeGeneration
                self.transitionScheduler.schedule(after: 0.1) { [weak self] in
                    self?.settleMultiDisplayArrange(generation: generation, attemptsRemaining: 25)
                }
            }
        }
    }

    /// Tears the Space-change observation down entirely, so the app is not a
    /// permanent background observer once every armed Desktop has been arranged.
    private func stopObservingSpaceChanges() {
        if let spaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceChangeObserver)
            self.spaceChangeObserver = nil
        }
    }

    // MARK: - Presets

    /// The real, undecorated name of the selected Preset. Prompts and rename
    /// editing use this value so the Preset-dirty marker remains presentation,
    /// never part of the stored name.
    var selectedPresetName: String {
        presetLibrary.preset(for: selectedPresetID)?.name ?? ""
    }

    /// Whether the working board differs from the selected Preset's stored
    /// snapshot. `PresetLibrary.isModified` delegates to the existing
    /// `Preset.matches` comparison, which includes Assignments and Layouts but
    /// ignores Apply bookkeeping such as pending removals.
    var isSelectedPresetModified: Bool {
        presetLibrary.isModified(board.configuration, from: selectedPresetID)
    }

    /// The selector's visible value. A dirty working copy stays attached to its
    /// selected Preset and is decorated rather than replaced by a custom state.
    var presetSelectionLabel: String {
        guard isSelectedPresetModified else { return selectedPresetName }
        return "● \(selectedPresetName) — Edited"
    }

    /// True only while the working board differs from its selected Preset, so an
    /// explicit update cannot be offered for an already matching snapshot.
    var canUpdateSelectedPreset: Bool {
        isSelectedPresetModified
    }

    /// Revert abandons edits to the working copy, so it shares the same
    /// Preset-dirty gate as Update and is independent of Apply-dirty.
    var canRevertSelectedPreset: Bool { isSelectedPresetModified }

    /// True when a resolvable Preset is selected, so the header's Rename action has
    /// a target.
    var canRenameSelectedPreset: Bool {
        presetLibrary.preset(for: selectedPresetID) != nil
    }

    /// True when the selected Preset can be deleted without emptying the library.
    var canDeleteSelectedPreset: Bool {
        canRenameSelectedPreset && presetLibrary.presets.count > 1
    }

    /// Saves the current working board as a new Preset under the given name,
    /// capturing every managed application, its Assignment, and its optional
    /// Layout — including an empty board. The name is validated (non-empty and
    /// unique ignoring capitalization); an invalid name replaces nothing.
    ///
    /// Returns `nil` on success (the caller dismisses its save prompt), or a
    /// clear error message to show inline so the user can correct the name in
    /// place without losing what they typed. On success the working copy is
    /// associated with the new Preset and both files are persisted. This never
    /// Applies or Arranges.
    @discardableResult
    func saveCurrentBoardAsPreset(named name: String) -> String? {
        do {
            // Validate and add against a copy so a disk-write failure cannot leave
            // the in-memory library ahead of what is stored.
            var updatedLibrary = presetLibrary
            let created = try updatedLibrary.add(
                name: name,
                managedApplications: board.configuration.managedApplications
            )
            try presetLibraryStore.save(updatedLibrary)
            presetLibrary = updatedLibrary
            board.associateSelectedPreset(created.id)
            selectedPresetID = created.id
            refreshPresets()
            do {
                try boardStateStore.save(board)
            } catch {
                // The Preset itself was saved; only the board-association write
                // failed. Report it in the status line but treat the save as done.
                feedback = .failure("Saved the Preset, but could not store the board: \(error.localizedDescription)")
                return nil
            }
            feedback = .success("Saved Preset \"\(created.name)\".")
            return nil
        } catch let error as PresetNameError {
            return presetNameErrorMessage(error)
        } catch {
            return "Could not save the Preset: \(error.localizedDescription)"
        }
    }

    /// Entry point for choosing a Preset from the selector. When the working copy
    /// still matches the selected Preset (or none is selected) it loads the target
    /// immediately; when the working copy has been modified it opens the protective
    /// three-way prompt instead of silently overwriting or discarding work.
    /// Re-selecting the already-selected Preset is a no-op, so a checkmarked row
    /// can never silently discard the working copy.
    func selectPreset(id: UUID, origin: PendingPresetSwitch.Origin = .editor) {
        guard pendingPresetSwitch == nil, id != selectedPresetID,
              let preset = presetLibrary.preset(for: id) else { return }
        switch PresetSwitch.decide(
            target: id,
            currentSelection: selectedPresetID,
            configuration: board.configuration,
            library: presetLibrary
        ) {
        case .switchImmediately:
            loadPreset(id: id)
        case let .confirm(currentPresetName):
            pendingPresetSwitch = PendingPresetSwitch(
                targetID: id,
                targetName: preset.name,
                currentPresetName: currentPresetName,
                origin: origin
            )
        }
    }

    /// "Update and Switch": stores the working board in the current Preset, then
    /// loads the requested one. A persistence failure prevents the switch and
    /// reports the error, leaving both the working copy and the stored Preset intact.
    func confirmUpdateAndSwitch() {
        guard
            let pending = pendingPresetSwitch,
            let current = presetLibrary.preset(for: selectedPresetID)
        else {
            pendingPresetSwitch = nil
            return
        }
        do {
            let result = try PresetSwitch.updateAndSwitch(
                target: pending.targetID,
                currentSelection: selectedPresetID,
                library: presetLibrary,
                board: board,
                persist: { try presetLibraryStore.save($0) }
            )
            presetLibrary = result.library
            board = result.board
            selectedPresetID = board.selectedPresetID ?? selectedPresetID
            refreshPresets()
            pendingPresetSwitch = nil
            do {
                try boardStateStore.save(board)
                refreshProjection()
                feedback = .success("Updated Preset \"\(current.name)\" and switched to \"\(pending.targetName)\".")
            } catch {
                refreshProjection()
                feedback = .failure("Updated Preset \"\(current.name)\" and switched, but could not store the board: \(error.localizedDescription)")
            }
        } catch {
            pendingPresetSwitch = nil
            feedback = .failure("Could not update Preset \"\(current.name)\": \(error.localizedDescription). Nothing was switched.")
        }
    }

    /// "Discard and Switch": loads the requested Preset over the working copy,
    /// leaving the stored current Preset unchanged.
    func confirmDiscardAndSwitch() {
        guard let pending = pendingPresetSwitch else { return }
        pendingPresetSwitch = nil
        loadPreset(id: pending.targetID)
    }

    /// "Cancel": dismisses the prompt, preserving the working copy and selection.
    func cancelPresetSwitch() {
        pendingPresetSwitch = nil
    }

    /// Loads the Preset with the given identity as the working copy: it swaps in
    /// the Preset's complete board while preserving the true last-applied baseline,
    /// and records the selected-Preset association. Loading changes only the
    /// working board — it never Applies to macOS or Arranges windows. The board is
    /// persisted so the working copy and its association survive relaunch.
    func loadPreset(id: UUID) {
        guard let preset = presetLibrary.preset(for: id) else { return }
        board.load(configuration: preset.configuration, selectedPresetID: preset.id)
        selectedPresetID = preset.id
        do {
            try boardStateStore.save(board)
            refreshProjection()
            feedback = .info("Loaded Preset \"\(preset.name)\". Apply or Arrange when you're ready — loading changed only this board.")
        } catch {
            feedback = .failure("Could not store the board: \(error.localizedDescription)")
        }
    }

    /// Updates the selected Preset to match the current working board, capturing
    /// its managed applications, Assignments, and Layouts. This is the only action
    /// that changes a stored Preset — editing a loaded working copy leaves the
    /// Preset untouched until the user asks for this. With no Preset selected there
    /// is nothing to update.
    func updateSelectedPreset() {
        guard let existing = presetLibrary.preset(for: selectedPresetID) else {
            feedback = .info("Select a Preset to update, or save the board as a new Preset.")
            return
        }
        guard isSelectedPresetModified else {
            feedback = .info("Preset \"\(existing.name)\" already matches the current board.")
            return
        }
        var updatedLibrary = presetLibrary
        updatedLibrary.update(id: selectedPresetID, managedApplications: board.configuration.managedApplications)
        do {
            try presetLibraryStore.save(updatedLibrary)
            presetLibrary = updatedLibrary
            refreshPresets()
            feedback = .success("Updated Preset \"\(existing.name)\".")
        } catch {
            feedback = .failure("Could not update the Preset: \(error.localizedDescription)")
        }
    }

    /// Opens the Revert confirmation for the selected Preset. A matching board
    /// has nothing to abandon, so the action remains disabled and this guard keeps
    /// programmatic calls harmless as well.
    func requestRevertSelectedPreset() {
        guard
            canRevertSelectedPreset,
            let preset = presetLibrary.preset(for: selectedPresetID)
        else {
            return
        }
        pendingPresetRevert = PendingPresetRevert(
            presetID: preset.id,
            presetName: preset.name
        )
    }

    /// Restores the confirmed Preset snapshot over the working copy. The pure
    /// transformation preserves the applied baseline, so this can change the
    /// existing Apply-dirty count but can never Apply or Arrange. Persisting the
    /// resulting board only makes the reverted working copy survive relaunch.
    func confirmRevertSelectedPreset() {
        guard
            let pending = pendingPresetRevert,
            pending.presetID == selectedPresetID,
            presetLibrary.preset(for: pending.presetID) != nil
        else {
            pendingPresetRevert = nil
            return
        }
        board = PresetEditing.revert(
            to: pending.presetID,
            library: presetLibrary,
            board: board
        )
        pendingPresetRevert = nil
        do {
            try boardStateStore.save(board)
            refreshProjection()
            feedback = .success("Reverted to Preset \"\(pending.presetName)\". Nothing was Applied or Arranged.")
        } catch {
            refreshProjection()
            feedback = .failure("Reverted to Preset \"\(pending.presetName)\", but could not store the board: \(error.localizedDescription)")
        }
    }

    /// Dismisses the Revert confirmation with the working copy untouched.
    func cancelRevertSelectedPreset() {
        pendingPresetRevert = nil
    }

    /// Renames the selected Preset, reusing the same validation as Preset creation
    /// (non-empty, case-insensitive uniqueness) and preserving its complete stored
    /// snapshot. Returns `nil` on success (the caller dismisses its rename prompt),
    /// or a clear error message to show inline so the user can correct the name in
    /// place. The rename is persisted before it is committed in memory, so a disk
    /// failure never loses the Preset. This never Applies or Arranges and never
    /// touches the working board — the association is by identity.
    @discardableResult
    func renameSelectedPreset(to name: String) -> String? {
        guard presetLibrary.preset(for: selectedPresetID) != nil else {
            return "Select a Preset to rename."
        }
        do {
            presetLibrary = try PresetEditing.rename(
                id: selectedPresetID,
                to: name,
                library: presetLibrary,
                persist: { try presetLibraryStore.save($0) }
            )
            refreshPresets()
            let newName = presetLibrary.preset(for: selectedPresetID)?.name ?? name
            feedback = .success("Renamed the Preset to \"\(newName)\".")
            return nil
        } catch let error as PresetNameError {
            return presetNameErrorMessage(error)
        } catch {
            return "Could not rename the Preset: \(error.localizedDescription)"
        }
    }

    /// Opens the delete confirmation for the selected Preset, naming exactly what
    /// will be deleted. Deleting is never immediate — it always routes through this
    /// explicit confirmation. With no Preset selected there is nothing to delete.
    func requestDeleteSelectedPreset() {
        guard canDeleteSelectedPreset else {
            feedback = .info("Keep at least one Preset.")
            return
        }
        guard let preset = presetLibrary.preset(for: selectedPresetID) else {
            feedback = .info("Select a Preset to delete.")
            return
        }
        pendingPresetDeletion = PendingPresetDeletion(
            presetID: selectedPresetID,
            presetName: preset.name
        )
    }

    /// Performs the confirmed deletion. The stored library is written with the
    /// Preset removed before the change is committed in memory, so a disk failure
    /// prevents the delete and reports it, losing neither the Preset nor the
    /// working board. Deleting the selected Preset preserves its loaded working
    /// board and associates it with a remaining Preset. This never Applies or
    /// Arranges and never alters the applied baseline.
    func confirmDeletePreset() {
        guard let pending = pendingPresetDeletion, let existing = presetLibrary.preset(for: pending.presetID) else {
            pendingPresetDeletion = nil
            return
        }
        let wasSelected = selectedPresetID == pending.presetID
        do {
            let result = try PresetEditing.delete(
                id: pending.presetID,
                currentSelection: selectedPresetID,
                library: presetLibrary,
                board: board,
                persist: { try presetLibraryStore.save($0) }
            )
            presetLibrary = result.library
            board = result.board
            selectedPresetID = board.selectedPresetID ?? selectedPresetID
            refreshPresets()
            pendingPresetDeletion = nil
            guard wasSelected else {
                feedback = .success("Deleted Preset \"\(existing.name)\".")
                return
            }
            // Persist the replacement association so it survives relaunch. The
            // delete itself already succeeded, so a board-write failure is
            // reported but does not undo it; the next launch repairs any dangling
            // on-disk identity from the preserved working board.
            do {
                try boardStateStore.save(board)
                refreshProjection()
                feedback = .success("Deleted Preset \"\(existing.name)\". This board is now associated with \"\(selectedPresetName)\".")
            } catch {
                refreshProjection()
                feedback = .failure("Deleted Preset \"\(existing.name)\", but could not store the board: \(error.localizedDescription)")
            }
        } catch {
            pendingPresetDeletion = nil
            feedback = .failure("Could not delete Preset \"\(existing.name)\": \(error.localizedDescription). Nothing was deleted.")
        }
    }

    /// Dismisses the delete confirmation without deleting anything.
    func cancelPresetDeletion() {
        pendingPresetDeletion = nil
    }

    private func presetNameErrorMessage(_ error: PresetNameError) -> String {
        switch error {
        case .empty:
            "Enter a name for the Preset."
        case let .duplicate(existingName):
            "A Preset named \"\(existingName)\" already exists. Choose a different name."
        }
    }

    private func refreshPresets() {
        presets = presetLibrary.orderedPresets
    }

    /// Applies a transition to the board and persists it, but only when it
    /// actually changed something. This is the shared spine for the move and
    /// remove intents so each need not repeat the change-detection and persistence.
    private func mutateAndPersist(info: String, _ transition: (inout BoardState) -> Void) {
        let before = board
        transition(&board)
        guard board != before else { return }
        persist(info: info)
    }

    /// Stores the board and refreshes the projection, reporting a write failure
    /// rather than silently losing the edit.
    private func persist(info: String) {
        do {
            try boardStateStore.save(board)
            refreshProjection()
            feedback = .info(info)
        } catch {
            feedback = .failure("Could not store the board: \(error.localizedDescription)")
        }
    }

    private func desktopDoesNotExistMessage(_ desktopNumber: Int) -> String {
        "Desktop \(desktopNumber) does not exist on the selected Display."
    }

    private func refreshProjection() {
        if let topology = latestDisplayTopology {
            let projection = board.projection(
                on: topology,
                installedBundleIdentifiers: Set(applications.map(\.bundleIdentifier))
            )
            displaySections = projection.sections
            unavailableDisplaySections = projection.unavailableDisplays
            persistedDesktopUUIDs = try? spacesAdapter.persistedDesktopUUIDs(
                for: Set(board.configuration.managedApplications.map(\.bundleIdentifier))
            )
        } else {
            displaySections = []
            unavailableDisplaySections = []
        }
        pendingChangeCount = currentPendingChanges.count
    }

    private var currentPendingChanges: [String] {
        if let topology = latestDisplayTopology {
            return board.pendingChanges(
                on: topology,
                persistedDesktopUUIDs: persistedDesktopUUIDs
            )
        }
        return board.pendingChanges
    }

    private var currentApplyPlan: AssignmentApplyPlan? {
        guard let topology = latestDisplayTopology else { return nil }
        return assignmentPlanner.applyPlan(configuration: board.configuration, on: topology)
    }

    private var currentPlanHasResolvablePendingMutation: Bool {
        currentApplyPlan?.hasResolvableMutation(
            pendingBundleIdentifiers: Set(currentPendingChanges)
        ) == true
    }

    /// Opens the explicit recovery confirmation for the exact suggestion shown
    /// in an unavailable Display section. Revalidating membership prevents stale
    /// UI state from substituting a different live identity.
    func requestDisplayRecovery(
        savedDisplay: DisplayIdentity,
        candidate: DisplayIdentity
    ) {
        guard let topology = latestDisplayTopology,
              unavailableDisplaySections.contains(where: {
            $0.display.identifiesSameDisplay(as: savedDisplay)
                && $0.recoveryCandidate == candidate
        }),
              let request = DisplayRecoveryRequest(
            savedDisplay: savedDisplay,
            candidate: candidate,
            on: topology
        ) else { return }
        pendingDisplayRecovery = request
    }

    func cancelDisplayRecovery() {
        pendingDisplayRecovery = nil
    }

    /// Confirmation changes only the persisted working board. The applied
    /// baseline and selected Preset remain intact, so Apply-dirty and
    /// Preset-dirty state accurately reflect the explicit recovery edit.
    func confirmDisplayRecovery() {
        guard let pending = pendingDisplayRecovery,
              let topology = latestDisplayTopology,
              pending.isValid(on: topology)
        else {
            pendingDisplayRecovery = nil
            return
        }
        pendingDisplayRecovery = nil
        mutateAndPersist(
            info: "Recovered Assignments to \(pending.candidate.lastKnownName). Click Apply to enforce them."
        ) {
            _ = pending.confirm(board: &$0, on: topology)
        }
    }

    /// Keeps the Desktop picker valid when the user explicitly chooses another
    /// physical Display in the Add flow.
    func selectNewAssignmentDisplay(uuid: String) {
        newAssignmentDisplayUUID = uuid
        let count = latestDisplayTopology?.sections.first {
            $0.newAssignmentDisplay.colorSyncUUID.caseInsensitiveCompare(uuid) == .orderedSame
        }?.orderedDesktopUUIDs.count ?? 0
        desktopCount = count
        newAssignmentDesktopNumber = min(max(newAssignmentDesktopNumber, 1), max(count, 1))
    }

    /// Resolves legacy Assignments before the editor exposes any mutating action.
    /// One logical Display migrates automatically; multiple Displays produce a
    /// persistent, explicit choice. This path only reads topology and writes the
    /// app's JSON models — it never calls Apply or Arrange.
    private func prepareDisplayMigrationIfNeeded() -> Bool {
        guard AssignmentMigration.needsMigration(board: board, library: presetLibrary) else {
            pendingDisplayMigration = nil
            return false
        }
        do {
            let displays = try spacesAdapter.availableDisplays()
            guard !displays.isEmpty else {
                feedback = .failure("No active display was found for migrating saved Assignments.")
                return true
            }
            switch AssignmentMigration.plan(
                board: board,
                library: presetLibrary,
                availableDisplays: displays
            ) {
            case .notNeeded:
                pendingDisplayMigration = nil
                return false
            case let .requiresChoice(choices):
                pendingDisplayMigration = PendingDisplayMigration(displays: choices)
                feedback = .info("Choose the physical Display for your existing Assignments. Nothing will be Applied or Arranged.")
                return true
            case let .automatic(display):
                let snapshot = try spacesAdapter.desktopSnapshot(for: display)
                return !commitDisplayMigration(to: snapshot, automatic: true)
            }
        } catch {
            feedback = .failure("Could not migrate saved Assignments: \(error.localizedDescription)")
            return true
        }
    }

    /// Applies the user's accessible migration choice consistently to the working
    /// board, applied baseline, and every Preset, then permanently stores it.
    func chooseDisplayForMigration(_ display: DisplayIdentity) {
        guard pendingDisplayMigration?.displays.contains(where: {
            $0.identifiesSameDisplay(as: display)
        }) == true else {
            return
        }
        do {
            let snapshot = try spacesAdapter.desktopSnapshot(for: display)
            if commitDisplayMigration(to: snapshot, automatic: false) {
                pendingDisplayMigration = nil
                refreshDesktops()
            }
        } catch {
            feedback = .failure("Could not migrate saved Assignments: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func commitDisplayMigration(
        to snapshot: DesktopSnapshot,
        automatic: Bool
    ) -> Bool {
        do {
            let appliedDesktopUUIDs = try spacesAdapter.persistedDesktopUUIDs(
                for: Set(board.appliedAssignments.keys)
            )
            let migrated = AssignmentMigration.migrate(
                board: board,
                library: presetLibrary,
                to: snapshot,
                appliedDesktopUUIDs: appliedDesktopUUIDs
            )

            // Persist both complete values before exposing the migrated session.
            // If the second write fails, restore the original first document so
            // a later launch cannot observe a split migration choice.
            try presetLibraryStore.save(migrated.library)
            do {
                try boardStateStore.save(migrated.board)
            } catch {
                try? presetLibraryStore.save(presetLibrary)
                throw error
            }
            board = migrated.board
            presetLibrary = migrated.library
            pendingDisplayMigration = nil
            refreshPresets()
            feedback = .success(
                automatic
                    ? "Attached existing Assignments to \(snapshot.display?.lastKnownName ?? "the active Display"). Nothing was Applied or Arranged."
                    : "Attached existing Assignments to \(snapshot.display?.lastKnownName ?? "the chosen Display"). Nothing was Applied or Arranged."
            )
            return true
        } catch {
            feedback = .failure("Could not store migrated Assignments: \(error.localizedDescription)")
            return false
        }
    }
}

private struct SelectedApplication {
    let displayName: String
    let bundleIdentifier: String
}
