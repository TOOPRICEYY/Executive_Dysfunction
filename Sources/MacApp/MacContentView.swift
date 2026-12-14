import SwiftUI

struct MacContentView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var model: MacAppModel
    @AppStorage(MacInterfaceTheme.storageKey) private var storedTheme = MacInterfaceTheme.light.rawValue
    @AppStorage(MacHighlightColor.storageKey) private var storedHighlight = MacHighlightColor.defaultValue.rawValue
    @State private var editingBlockingGroup: CloudBlockingGroup?
    @State private var editingRetreatID: UUID?
    @State private var endingRetreatID: UUID?
    @State private var isShowingLockdown = false
    @State private var isShowingDiagnostics = false
    @State private var selectedSection: MacWorkspaceSection = .dashboard
    /// True when shown in a sheet over the shared interface. A sheet has no
    /// window toolbar, so the toolbar actions and a Close button move into a
    /// header row, and a safety lock is shown in the open instead of behind
    /// the sidebar popover.
    var embedded = false
    var onClose: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            if embedded { embeddedHeader }
            if model.isUIPreviewMode {
                HStack {
                    Text("UI PREVIEW")
                        .font(.system(.caption, design: .monospaced, weight: .black))
                    Text("ENFORCEMENT AND ICLOUD WRITES ARE DISABLED")
                        .font(.system(.caption2, design: .monospaced, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .frame(height: 42)
                .background(MacBrutalPalette.surface)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(MacBrutalPalette.rule).frame(height: 1)
                }
            }
            HStack(spacing: 0) {
                MacWorkspaceSidebar(selection: $selectedSection) {
                    if model.isUIPreviewMode {
                        MacSidebarPreviewStatus()
                    } else {
                        enforcementStatusMenu
                    }
                }
                workspace
            }
            .id("workspace-\(storedTheme)-\(storedHighlight)")
        }
        .font(.system(.body, design: .default))
        .background(MacBrutalPalette.canvas)
        .tint(MacBrutalPalette.controlAccent)
        .preferredColorScheme(currentTheme.colorScheme)
        .toolbar {
            if !embedded {
                Button("LOCKDOWN") { isShowingLockdown = true }
                Button("DIAGNOSTICS") { isShowingDiagnostics = true }
                Button("REFRESH") { model.refresh() }
            }
        }
        .sheet(item: $editingBlockingGroup) { group in
            MacBlockingGroupEditor(
                initialGroup: group,
                isNew: !model.baseline.blockingGroups.contains(where: { $0.id == group.id }),
                activityGroups: model.activityGroups,
                model: model,
                onSave: model.saveBlockingGroup
            )
        }
        .sheet(isPresented: $isShowingLockdown) {
            MacLockdownSessionSheet(model: model)
        }
        .sheet(isPresented: $isShowingDiagnostics) {
            MacDiagnosticsSheet(model: model)
        }
        .sheet(isPresented: Binding(
            get: { endingRetreatID != nil },
            set: { if !$0 { endingRetreatID = nil } }
        )) {
            if let endingRetreatID {
                MacRetreatEarlyEndSheet(model: model, retreatID: endingRetreatID) {
                    self.endingRetreatID = nil
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification
        )) { _ in
            model.refresh()
        }
        .alert("Action needed", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "Unknown error")
        }
    }

    @ViewBuilder
    private var embeddedHeader: some View {
        HStack(spacing: 10) {
            Text("Advanced controls").font(.headline)
            Spacer()
            Button("Lockdown") { isShowingLockdown = true }
            Button("Diagnostics") { isShowingDiagnostics = true }
            Button("Refresh") { model.refresh() }
            if let onClose {
                Button("Close", action: onClose).keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(MacBrutalPalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MacBrutalPalette.rule).frame(height: 1)
        }
        if model.enforcement.activationSafetyRequiresRestart, !model.isUIPreviewMode {
            // The reset that clears a safety lock must not be hidden in a popover.
            MacEnforcementBanner(
                controller: model.enforcement,
                syncStatus: model.syncStatus,
                enforcementHealth: model.enforcementHealth,
                install: model.installDesktopEnforcement,
                model: model
            )
            .overlay(alignment: .bottom) {
                Rectangle().fill(MacBrutalPalette.rule).frame(height: 1)
            }
        }
    }

    @ViewBuilder
    private var workspace: some View {
        switch selectedSection {
        case .dashboard:
            MacDashboardView(
                activeRules: model.dashboardActiveRules,
                calendarRules: model.dashboardCalendarRules,
                baselineRules: model.baselineRules,
                retreats: model.retreats,
                temporaryAllowances: model.nativeWindowAllowanceExpirations,
                lockdownExpirations: model.lockdownExpirations,
                enforcementGap: MacDashboardEnforcementGap.current(
                    blockingDisabled: model.enforcement.isBlockingDisabled,
                    health: model.enforcementHealth),
                onEdit: editBlockingGroup,
                onAdd: { editingBlockingGroup = CloudBlockingGroup() },
                onAddPreset: { model.installPreset($0) },
                onOpenRetreats: {
                    editingRetreatID = nil
                    selectedSection = .retreats
                },
                onOpenRetreat: { retreat in
                    editingRetreatID = retreat.id
                    selectedSection = .retreats
                },
                bypassPanel: BypassActivityPanel(groups: model.rules.map { .init(id: $0.id, name: $0.name) }, defaults: .standard,
                    coverageNote: model.browserBypassRecordingAvailable ? nil : "Browser history is unavailable from the running filter. Update/relaunch the filter and block-page helper to record browser grants.",
                    onOpen: { id in openWindow(id: "bypass-history", value: id?.uuidString ?? "all") })
            ) {
                dashboardEnforcementStatus
                MacLockdownStatusView(sessions: model.activeLockdownSessions, rules: model.rules, syncStatus: model.lockdownSyncStatus) {
                    isShowingLockdown = true
                }
            }
        case .retreats:
            MacRetreatComposerView(
                baselineGroups: model.baseline.blockingGroups,
                retreats: model.retreats,
                initialRetreat: editingRetreatID.flatMap { id in
                    model.retreats.first(where: { $0.id == id })
                },
                onOpenRetreat: { editingRetreatID = $0 }
            ) { submission in
                model.saveRetreat(
                    id: submission.id,
                    name: submission.name,
                    goal: submission.goal,
                    plannedStart: submission.plannedStart,
                    plannedEnd: submission.plannedEnd,
                    sourceBlockingGroups: submission.blockingGroups,
                    modificationPolicy: submission.modificationPolicy,
                    startImmediately: submission.startImmediately
                )
            }
            .id(editingRetreatID?.uuidString ?? "new-retreat")
        case .history:
            MacRetreatHistoryView(
                retreats: model.retreats,
                onEnd: { id, _ in endingRetreatID = id }
            ) { retreat in
                editingRetreatID = retreat.id
                selectedSection = .retreats
            }
        case .settings:
            MacSettingsView()
        }
    }

    private var currentTheme: MacInterfaceTheme {
        MacInterfaceTheme(rawValue: storedTheme) ?? .light
    }

    private func editBlockingGroup(for rule: CloudRulePreference) {
        guard let group = model.baseline.blockingGroups.first(where: { $0.id == rule.id }) else {
            selectedSection = .retreats
            return
        }
        editingBlockingGroup = group
    }

    private var enforcementStatusMenu: some View {
        MacEnforcementStatusMenu(
            controller: model.enforcement,
            syncStatus: model.syncStatus,
            enforcementHealth: model.enforcementHealth,
            install: model.installDesktopEnforcement,
            model: model
        )
    }

    private var dashboardEnforcementStatus: some View {
        MacDashboardEnforcementStatus(
            controller: model.enforcement,
            syncStatus: model.syncStatus,
            enforcementHealth: model.enforcementHealth,
            install: model.installDesktopEnforcement,
            model: model,
            activeRuleCount: model.dashboardActiveRules.count,
            activeRetreatCount: model.retreats.filter { $0.state == .active }.count
        )
    }

}

private struct MacRetreatEarlyEndSheet: View {
    @ObservedObject var model: MacAppModel
    let retreatID: UUID
    let onEnded: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passagePurpose: PassagePurpose?
    private let refreshTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private enum PassagePurpose: String, Identifiable {
        case start
        case checkpoint
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("END RETREAT EARLY")
                .font(.system(.title2, design: .monospaced, weight: .black))
            if let retreat, let policy {
                Text(retreat.name.uppercased())
                    .font(.system(.headline, design: .monospaced, weight: .bold))
                Text("ENDING AN ACTIVE RETREAT IS A CHANGE. ITS SAVED CHANGE POLICY MUST COMPLETE FIRST.")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Rectangle().fill(MacBrutalPalette.rule).frame(height: 1)
                phaseContent(policy: policy)
            } else {
                Text("THIS RETREAT IS NO LONGER ACTIVE.")
                    .font(.system(.body, design: .monospaced, weight: .bold))
            }
            HStack {
                Spacer()
                Button("KEEP RETREAT") { dismiss() }
                    .buttonStyle(MacBrutalButtonStyle())
            }
        }
        .padding(24)
        .frame(width: 560)
        .macBrutalSheet()
        .onAppear { model.refreshRetreatLockdowns() }
        .onReceive(refreshTimer) { _ in model.refreshRetreatLockdowns() }
        .sheet(item: $passagePurpose) { purpose in
            MacRetreatPassageSheet(
                title: purpose == .start ? "START CHANGE PROCESS" : "CHANGE POLICY CHECKPOINT",
                explanation: purpose == .start
                    ? "Type the passage to begin the Retreat’s saved change process."
                    : "Type the passage before this checkpoint expires or the process is cancelled.",
                wordCount: policy?.passageWordCount ?? 40
            ) {
                if purpose == .start { model.startRetreatUnlock(retreatID) }
                else { model.confirmRetreatUnlock(retreatID) }
            }
        }
    }

    private var retreat: CloudRetreat? {
        model.retreats.first { $0.id == retreatID && $0.state == .active }
    }

    private var policy: CloudRetreatChangePolicy? {
        model.retreatChangePolicy(for: retreatID)
    }

    @ViewBuilder
    private func phaseContent(policy: CloudRetreatChangePolicy) -> some View {
        if !policy.requiresAuthorization {
            Button("END RETREAT NOW", role: .destructive, action: finish)
                .buttonStyle(MacBrutalButtonStyle(.danger))
        } else {
            switch model.retreatUnlockPhases[retreatID] ?? model.retreatUnlockPhase(for: retreatID) {
            case .idle, .cancelled:
                Button("TYPE PASSAGE TO START…") { passagePurpose = .start }
                    .buttonStyle(MacBrutalButtonStyle(.danger))
                Text(policy.unlockDelayDays == 0
                    ? "The change window opens immediately after the passage."
                    : "The earliest change window opens after \(policy.unlockDelayDays) full day(s).")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            case let .waiting(unlocksAt, nextConfirmationAt):
                Text("EARLIEST END: \(unlocksAt.formatted(date: .abbreviated, time: .shortened))")
                if let nextConfirmationAt {
                    Text("NEXT CHECKPOINT: \(nextConfirmationAt.formatted(date: .abbreviated, time: .shortened))")
                }
                Button("CANCEL CHANGE PROCESS") { model.cancelRetreatUnlock(retreatID) }
                    .buttonStyle(MacBrutalButtonStyle())
            case let .confirmationDue(_, deadline, checkpoint, total):
                Text("CHECKPOINT \(checkpoint) OF \(total) — DUE BEFORE \(deadline.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(Color.orange)
                Button("TYPE CHECKPOINT PASSAGE…") { passagePurpose = .checkpoint }
                    .buttonStyle(MacBrutalButtonStyle(.danger))
            case let .unlocked(editWindowEndsAt):
                Text("CHANGE WINDOW OPEN UNTIL \(editWindowEndsAt.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(Color.green)
                Button("END RETREAT EARLY", role: .destructive, action: finish)
                    .buttonStyle(MacBrutalButtonStyle(.danger))
            }
        }
    }

    private func finish() {
        if model.finishRetreat(retreatID) {
            onEnded()
            dismiss()
        }
    }
}

private struct MacRetreatPassageSheet: View {
    let title: String
    let explanation: String
    let wordCount: Int
    let onComplete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passage = ""
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(.headline, design: .monospaced, weight: .black))
            Text(explanation).font(.caption).foregroundStyle(.secondary)
            MacConfirmationPassageView(passage: passage, height: 180)
            MacPassageInput(text: $typed)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 110)
                .overlay { Rectangle().stroke(MacBrutalPalette.rule, lineWidth: 1) }
            PassageCheckView(typed: typed, passage: passage)
            HStack {
                Button("CANCEL") { dismiss() }.buttonStyle(MacBrutalButtonStyle())
                Spacer()
                Button("CONFIRM") {
                    onComplete()
                    dismiss()
                }
                .buttonStyle(MacBrutalButtonStyle(.danger))
                .disabled(!CommitmentPassage.matches(typed, passage: passage))
            }
        }
        .padding(20)
        .frame(width: 560)
        .macBrutalSheet()
        .onAppear {
            if passage.isEmpty { passage = CommitmentPassage.generate(wordCount: wordCount) }
        }
    }
}

private struct MacSidebarPreviewStatus: View {
    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(MacBrutalPalette.rule)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text("WEB ENFORCEMENT")
                    .font(.system(.caption2, design: .monospaced, weight: .bold))
                Text("PREVIEW ONLY")
                    .font(.system(.caption2, design: .monospaced, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(MacBrutalPalette.canvas)
        .overlay { Rectangle().stroke(MacBrutalPalette.rule, lineWidth: 1) }
    }
}

private struct MacDashboardEnforcementStatus: View {
    @ObservedObject var controller: MacEnforcementController
    let syncStatus: String
    let enforcementHealth: FilterEnforcementSummary.Health
    let install: () -> Void
    @ObservedObject var model: MacAppModel
    let activeRuleCount: Int
    let activeRetreatCount: Int
    @State private var isShowingDetails = false

    var body: some View {
        HStack(spacing: 12) {
            Text(statusSummary)
                .font(.system(size: 32, weight: .black, design: .monospaced))
                .tracking(-1.2)

            Spacer(minLength: 18)

            statusBadge(syncStatus.uppercased())
            statusBadge("\(activeRuleCount) GROUPS ON")
            if activeRetreatCount > 0 {
                statusBadge("\(activeRetreatCount) RETREAT\(activeRetreatCount == 1 ? "" : "S") RUNNING")
            }

            Button("FILTER CONTROLS") {
                isShowingDetails.toggle()
            }
            .buttonStyle(MacBrutalButtonStyle())
            .popover(isPresented: $isShowingDetails, arrowEdge: .top) {
                MacEnforcementBanner(
                    controller: controller,
                    syncStatus: syncStatus,
                    enforcementHealth: enforcementHealth,
                    install: install,
                    model: model
                )
                .frame(width: 680)
            }
        }
        .padding(.horizontal, 22)
        .frame(minHeight: 82)
        .foregroundStyle(statusForeground)
        .background(statusColor)
        .overlay { Rectangle().stroke(MacBrutalPalette.rule, lineWidth: 2) }
        .accessibilityElement(children: .contain)
    }

    private func statusBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(.caption2, design: .monospaced, weight: .black))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(statusForeground.opacity(0.12))
            .overlay { Rectangle().stroke(statusForeground.opacity(0.6), lineWidth: 1) }
    }

    private var hasWarning: Bool {
        controller.activationSafetyRequiresRestart
            || controller.filterHandoffNotice != nil
            || controller.recoveryWarning != nil
            || controller.deliveryError != nil
            || (!controller.isBlockingDisabled && !FilterEnforcementSummary.isHealthy(enforcementHealth))
    }

    private var statusSummary: String {
        if controller.activationSafetyRequiresRestart { return "SAFETY LOCKED" }
        if controller.recoveryWarning != nil { return "NEEDS ATTENTION" }
        if controller.deliveryError != nil { return "DELIVERY ERROR" }
        if controller.isBlockingDisabled { return "WEB FILTER OFF" }
        switch controller.filterHandoffHold {
        case .replacementUnfinished: return "UPDATE UNFINISHED"
        case .installedFilterKept, .installedFilterCannotBeEnabled: return "APP OUT OF DATE"
        case nil: break
        }
        if controller.status == .active {
            return FilterEnforcementSummary.isHealthy(enforcementHealth) ? "WEB FILTER ON" : "NEEDS ATTENTION"
        }
        return controller.status.description.uppercased()
    }

    private var statusForeground: Color {
        hasWarning ? .white : .black
    }

    private var statusColor: Color {
        if hasWarning { return .red }
        if controller.isBlockingDisabled { return .orange }
        return switch controller.status {
        case .active: MacBrutalPalette.signal
        case .disabled: .orange
        case .failed: .red
        default: MacBrutalPalette.scheduleSignal
        }
    }
}

private struct MacEnforcementStatusMenu: View {
    @ObservedObject var controller: MacEnforcementController
    let syncStatus: String
    let enforcementHealth: FilterEnforcementSummary.Health
    let install: () -> Void
    @ObservedObject var model: MacAppModel
    @State private var isShowingDetails = false

    var body: some View {
        Button {
            isShowingDetails.toggle()
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("WEB ENFORCEMENT")
                        .font(.system(.caption2, design: .monospaced, weight: .bold))
                    Text(statusSummary)
                        .font(.system(.caption2, design: .monospaced, weight: .medium))
                        .foregroundStyle(hasWarning ? Color.red : Color.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up")
                    .font(.system(.caption2, design: .monospaced, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(MacBrutalPalette.canvas)
            .overlay { Rectangle().stroke(statusColor, lineWidth: hasWarning ? 2 : 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Web enforcement status: \(statusSummary)")
        .popover(isPresented: $isShowingDetails, arrowEdge: .leading) {
            MacEnforcementBanner(
                controller: controller,
                syncStatus: syncStatus,
                enforcementHealth: enforcementHealth,
                install: install,
                model: model
            )
            .frame(width: 680)
        }
    }

    private var hasWarning: Bool {
        controller.activationSafetyRequiresRestart
            || controller.filterHandoffNotice != nil
            || controller.recoveryWarning != nil
            || controller.deliveryError != nil
            || (!controller.isBlockingDisabled && !FilterEnforcementSummary.isHealthy(enforcementHealth))
    }

    private var statusSummary: String {
        if controller.activationSafetyRequiresRestart { return "SAFETY LOCKED" }
        if controller.recoveryWarning != nil { return "NEEDS ATTENTION" }
        if controller.deliveryError != nil { return "DELIVERY ERROR" }
        if controller.isBlockingDisabled { return "WEB FILTER OFF" }
        switch controller.filterHandoffHold {
        case .replacementUnfinished: return "UPDATE UNFINISHED"
        case .installedFilterKept, .installedFilterCannotBeEnabled: return "APP OUT OF DATE"
        case nil: break
        }
        if controller.status == .active {
            return FilterEnforcementSummary.isHealthy(enforcementHealth) ? "WEB FILTER ON" : "NEEDS ATTENTION"
        }
        return controller.status.description.uppercased()
    }

    private var statusColor: Color {
        if hasWarning { return .red }
        return switch controller.status {
        case .active: MacBrutalPalette.signal
        case .disabled: .orange
        case .failed: .red
        default: MacBrutalPalette.scheduleSignal
        }
    }
}

private struct MacEnforcementBanner: View {
    @ObservedObject var controller: MacEnforcementController
    let syncStatus: String
    let enforcementHealth: FilterEnforcementSummary.Health
    let install: () -> Void
    @ObservedObject var model: MacAppModel
    /// Which removal passage the sheet asks for: the immediate path's, or a
    /// delayed request's once its wait has run.
    @State private var removalSheet: MacRemovalSheet.Kind?
    @State private var blockingDisableChallenge: DesktopBlockingDisableChallenge?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label(controller.status.description, systemImage: statusIcon)
                        .font(.system(.headline, design: .monospaced, weight: .black))
                    Spacer()
                    Text(syncStatus.uppercased())
                        .font(.system(.caption2, design: .monospaced, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                Text("iPhone rules sync through iCloud. On this Mac, an approval-free Network Extension enforces domains, DNS queries, and common web-filter bypass paths. Local app-launch enforcement is not included.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // What the filter reports it is actually enforcing. A rejected
                // or stale policy is otherwise invisible: the rules simply do
                // nothing, which looks the same as a filter that is fine.
                Label(
                    controller.isBlockingDisabled
                        ? "Web blocking is paused; internet traffic is not being filtered."
                        : (controller.enforcementPreparationMessage ?? FilterEnforcementSummary.description(for: enforcementHealth)),
                    systemImage: controller.isBlockingDisabled
                        ? "pause.circle"
                        : (FilterEnforcementSummary.isHealthy(enforcementHealth)
                        ? "checkmark.seal"
                        : "exclamationmark.triangle.fill")
                )
                .font(.caption)
                .foregroundStyle(
                    controller.isBlockingDisabled || FilterEnforcementSummary.isHealthy(enforcementHealth)
                        ? Color.secondary
                        : Color.red
                )
                .textSelection(.enabled)
                if let notice = controller.filterHandoffNotice, !controller.isBlockingDisabled {
                    Label(notice, systemImage: "arrow.triangle.2.circlepath.circle")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .textSelection(.enabled)
                }
                if let warning = controller.recoveryWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .textSelection(.enabled)
                }
                if let problem = model.policyPublishProblem, !controller.isBlockingDisabled {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .textSelection(.enabled)
                }
                ForEach(model.heldWeakenings) { held in
                    Label(
                        "\(held.name): a looser version arrived without this Mac's unlock. The current rules stay in force until \(held.appliesAt.formatted(date: .abbreviated, time: .shortened)), or unlock the group here to apply it now.",
                        systemImage: "hourglass"
                    )
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .textSelection(.enabled)
                }
                if let deliveryError = controller.deliveryError {
                    Label("Policy delivery: \(deliveryError)", systemImage: "exclamationmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .textSelection(.enabled)
                }
                if controller.activationSafetyRequiresRestart {
                    Label(
                        "Web enforcement is safety-locked off after a Network Extension failure. Resetting removes and verifies its preference, tests ordinary connectivity, and keeps blocking disabled until you explicitly enable it.",
                        systemImage: "arrow.counterclockwise.circle.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.red)
                    .textSelection(.enabled)
                    if let reason = controller.activationSafetyReason {
                        Text("Recorded cause: \(reason)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if let resetStatus = controller.enforcementResetStatus {
                    Label(
                        resetStatus,
                        systemImage: controller.isResettingEnforcement
                            ? "network.badge.shield.half.filled"
                            : "checkmark.shield"
                    )
                    .font(.caption)
                    .foregroundStyle(
                        controller.activationSafetyRequiresRestart
                            ? Color.orange
                            : Color.secondary
                    )
                    .textSelection(.enabled)
                }
                if let smokeTestStatus = model.smokeTestStatus {
                    Label(smokeTestStatus, systemImage: "network.badge.shield.half.filled")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .textSelection(.enabled)
                }
            }

            Rectangle().fill(MacBrutalPalette.rule).frame(height: 1)

            HStack(spacing: 8) {
                if controller.isRemoving {
                    if controller.status == .rebootRequired {
                        Label("Restart this Mac to finish removal", systemImage: "restart")
                            .font(.callout.weight(.medium))
                    } else {
                        ProgressView("Removing Network Extension…")
                            .controlSize(.small)
                    }
                } else {
                    if controller.isBlockingDisabled {
                        if controller.activationSafetyRequiresRestart {
                            if controller.isResettingEnforcement {
                                ProgressView("Resetting enforcement safely…")
                                    .controlSize(.small)
                            } else {
                                Button("Reset Enforcement Without Restart") {
                                    model.resetDesktopEnforcementWithoutRestart()
                                }
                                .buttonStyle(.borderedProminent)
                                .help("Keeps blocking off, removes and verifies the filter preference, and tests connectivity before clearing the safety interlock")
                            }
                            if controller.deliveryError != nil {
                                Button("Retry Disable") {
                                    model.retryDesktopDisable()
                                }
                            }
                        } else if controller.deliveryError != nil {
                            Button("Retry Disable") {
                                model.retryDesktopDisable()
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button("Enable Web Enforcement", action: install)
                                .buttonStyle(.borderedProminent)
                        }
                    } else if controller.recoveryWarning != nil || controller.deliveryError != nil {
                        if controller.status == .awaitingApproval {
                            Button("Open System Settings") {
                                model.openNetworkExtensionSettings()
                            }
                        }
                        if case .failed = controller.status {
                            Button("Retry Web Enforcement", action: install)
                        }
                        Button("Disable All Web Blocks With Passage…", role: .destructive) {
                            blockingDisableChallenge = model.makeDesktopBlockingDisableChallenge()
                        }
                        .help("Type the confirmation passage to pause every web block immediately")
                    } else if controller.status == .active || controller.status == .rebootRequired {
                        Button("Disable Blocking With Passage", role: .destructive) {
                            blockingDisableChallenge = model.makeDesktopBlockingDisableChallenge()
                        }
                        .help("Requires a confirmation passage before disabling the Network Extension")
                    } else if controller.status == .awaitingApproval {
                        ProgressView("Waiting for Network Extension approval…")
                            .controlSize(.small)
                        Button("Open System Settings") {
                            model.openNetworkExtensionSettings()
                        }
                        cancelEnableButton
                    } else if controller.status == .activating {
                        ProgressView("Enabling web enforcement safely…")
                            .controlSize(.small)
                        cancelEnableButton
                    } else {
                        Button("Install Web Enforcement", action: install)
                            .buttonStyle(.borderedProminent)
                    }

                    // The same gate the shared screens use: immediate removal
                    // only with nothing locked or a filter that is unhealthy;
                    // otherwise the delayed request.
                    let gate = model.enforcementActionState
                    if DesktopEnforcementActionGate.offers(.removeNetworkExtension, in: gate) {
                        Button("Remove Network Extension…", role: .destructive) {
                            removalSheet = .immediate(model.makeNetworkExtensionRemovalChallenge())
                        }
                    }
                    if DesktopEnforcementActionGate.offers(.requestRemoval, in: gate) {
                        Button("Request Network Extension Removal…", role: .destructive) {
                            model.beginDesktopEnforcementRemoval()
                        }
                        .help("Something is locked, so removal waits. Filtering continues during the wait.")
                    }
                    if DesktopEnforcementActionGate.offers(.completeRemoval, in: gate),
                       case let .ready(_, passage) = controller.removalState {
                        Button("Complete Removal…", role: .destructive) {
                            removalSheet = .delayed(passage)
                        }
                    }
                    if DesktopEnforcementActionGate.offers(.cancelRemovalRequest, in: gate) {
                        Button("Cancel Removal Request") { model.cancelDesktopEnforcementRemoval() }
                    }
                }
            }
            .buttonStyle(MacBrutalButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(MacBrutalPalette.surface)
        .overlay { Rectangle().stroke(MacBrutalPalette.rule, lineWidth: 1) }
        .overlay(alignment: .top) { Rectangle().fill(statusColor).frame(height: 7) }
        .sheet(item: $removalSheet) { kind in
            MacRemovalSheet(model: model, kind: kind)
        }
        .sheet(item: $blockingDisableChallenge) { challenge in
            MacBlockingDisableSheet(challenge: challenge, model: model)
        }
    }

    /// Free only while a first activation has never run; a re-activation of a
    /// filter that already enforced here opens the disable passage instead.
    private var cancelEnableButton: some View {
        let needsPassage = DesktopEnforcementActionGate.cancelEnable(in: controller.actionGateState) == .requiresPassage
        return Button(needsPassage ? "Cancel Enable With Passage…" : "Cancel Enable", role: .destructive) {
            if case let .needsPassage(challenge) = model.cancelDesktopEnable() {
                blockingDisableChallenge = challenge
            }
        }
        .help(needsPassage
            ? "The web filter has been on before, so turning it off needs the confirmation passage"
            : "Backs out of the first enable; nothing is being blocked yet")
    }

    private var statusIcon: String {
        switch controller.status {
        case .active: "lock.shield.fill"
        case .disabled: "lock.open.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .awaitingApproval, .rebootRequired: "person.badge.key.fill"
        default: "lock.shield"
        }
    }

    private var statusColor: Color {
        switch controller.status {
        case .active: MacBrutalPalette.signal
        case .disabled: .orange
        case .failed: .red
        default: MacBrutalPalette.scheduleSignal
        }
    }
}

/// The ordinary pause control is deliberately gated. This is separate from
/// watchdog and repair controls, which must remain immediately available if the
/// Network Extension itself causes an outage.
private struct MacBlockingDisableSheet: View {
    @Environment(\.dismiss) private var dismiss
    let challenge: DesktopBlockingDisableChallenge
    @ObservedObject var model: MacAppModel
    @State private var typedPassage = ""
    @State private var validationError: DesktopBlockingDisableGate.Validation?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let text = DesktopBlockingDisableGate.explanation(for: challenge.mode, hold: model.commitmentHold(), at: challenge.issuedAt)
            Text(text.title)
                .font(.title3.weight(.semibold))
            Text(text.detail)
                .font(.callout)
            Text("Type this passage exactly. You have 30 minutes; it becomes invalid if filter settings change.")
                .font(.caption)
                .foregroundStyle(.secondary)

            MacConfirmationPassageView(passage: challenge.requiredPassage)

            MacPassageInput(text: $typedPassage)
                .frame(height: 110)
                .macBrutalTextField()
                .lineLimit(3...8)

            PassageCheckView(typed: typedPassage, passage: challenge.requiredPassage)

            if let validationError {
                Label(validationMessage(for: validationError), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.red)
            }

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(MacBrutalButtonStyle())
                Button("Disable Blocking", role: .destructive) {
                    confirm()
                }
                .buttonStyle(MacBrutalButtonStyle(.danger))
                .disabled(typedPassage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 540)
        .macBrutalSheet()
    }

    private func confirm() {
        let validation = model.disableDesktopBlocking(
            challenge: challenge,
            passage: typedPassage
        )
        if validation == .authorized {
            dismiss()
        } else {
            validationError = validation
        }
    }

    private func validationMessage(for validation: DesktopBlockingDisableGate.Validation) -> String {
        switch validation {
        case .authorized:
            "Blocking was disabled."
        case .passageMismatch:
            "That does not match the passage."
        case .expired:
            "This passage expired. Close this window and request a new one."
        case .policyChanged:
            "Filter settings changed. Close this window and request a new passage."
        case .notYetValid:
            "This passage is not valid yet. Close this window and request a new one."
        }
    }
}

/// Starts and ends a lockdown session: hold chosen block lists on for a set
/// period, ignoring their schedules, under the same lock settings a normal
/// locked rule uses.
struct MacLockdownSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: MacAppModel
    @State private var selectedRuleIDs: Set<UUID> = []
    @State private var durationIndex = 4
    @State private var severity = "passageOnly"
    @State private var passageWordCount = 80
    @State private var unlockDelayDays = 0
    @State private var typedPassage = ""
    @State private var endingSessionID: UUID?
    /// Local rather than the model's shared `errorMessage`, which carries
    /// unrelated failures such as an iCloud sync error and would show them here
    /// as though the passage were wrong.
    @State private var passageFailure: String?
    @State private var checkedEntry: String?

    private static let severities = ["passageOnly", "delayed", "repeatedConfirmations"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Lockdown session").font(.title3.weight(.semibold))
            Text(model.lockdownSyncStatus).font(.caption).foregroundStyle(.secondary)

            // The passage box and the diff make this content taller than the
            // screen once a session is running, and the Close button has to stay
            // reachable rather than being pushed off the bottom.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !model.activeLockdownSessions.isEmpty {
                        activeSection
                        Divider()
                    }
                    startSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 620)

            Divider()
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(MacBrutalButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 560)
        .macBrutalSheet()
    }

    private var activeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Running now").font(.headline)
            ForEach(model.activeLockdownSessions) { session in
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        "\(names(for: session)) — \(DesktopLockdownSessionGate.remainingDescription(session.remaining(at: Date()))) left",
                        systemImage: "lock.fill"
                    )
                    .font(.callout.weight(.medium))
                    Text("Ends \(session.endsAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)

                    if endingSessionID == session.id {
                        Text("Type this passage to end early. \(CommitmentPassage.normalizedWords(in: session.earlyExitPassage).count) words.")
                            .font(.caption).foregroundStyle(.secondary)
                        // A plain Text truncates an eighty-word passage to the
                        // two lines that fit, which makes the exit impossible to
                        // complete. This is the component built for that.
                        MacConfirmationPassageView(passage: session.earlyExitPassage, height: 150)
                        MacPassageInput(text: $typedPassage)
                            .frame(height: 100)
                            .macBrutalTextField()
                            .lineLimit(2...4)
                            .onChange(of: typedPassage) { _, _ in passageFailure = nil }

                        HStack(spacing: 10) {
                            Button(checkedEntry == nil ? "Check passage" : "Check again") {
                                checkedEntry = typedPassage
                            }
                            .buttonStyle(MacBrutalButtonStyle())
                            .disabled(CommitmentPassage.normalizedWords(in: typedPassage).isEmpty)
                            Spacer()
                        }
                        if let checkedEntry {
                            PassageDiffView(typed: checkedEntry, passage: session.earlyExitPassage)
                            Text("A snapshot from the last check. It does not update while you type.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }

                        if let passageFailure {
                            Label(passageFailure, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(Color.red)
                        }
                        HStack(spacing: 10) {
                            Button("End session", role: .destructive) {
                                if model.endLockdownSession(id: session.id, passage: typedPassage) {
                                    resetEarlyExit()
                                } else {
                                    passageFailure = "That does not match the passage. Use Check passage to see which words differ."
                                }
                            }
                            .buttonStyle(MacBrutalButtonStyle(.danger))
                            Button("Keep session") { resetEarlyExit() }
                                .buttonStyle(MacBrutalButtonStyle())
                        }
                    } else {
                        Button("End early…") {
                            resetEarlyExit()
                            endingSessionID = session.id
                        }
                        .buttonStyle(MacBrutalButtonStyle())
                    }
                }
                .padding(8)
                .background(MacBrutalPalette.raisedSurface)
                .overlay { Rectangle().stroke(MacBrutalPalette.rule, lineWidth: 1) }
            }
        }
    }

    private var startSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Start a new session").font(.headline)
            Text("The selected groups are held on across all your devices for the whole period, whatever their schedules say and whether or not they are enabled. An authorized early exit ends the session on all devices.")
                .font(.caption).foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.rules) { rule in
                        Toggle(isOn: Binding(
                            get: { selectedRuleIDs.contains(rule.id) },
                            set: { if $0 { selectedRuleIDs.insert(rule.id) } else { selectedRuleIDs.remove(rule.id) } }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.name)
                                HStack(spacing: 6) {
                                    Text(targetSummary(for: rule))
                                        .font(.caption2).foregroundStyle(.secondary)
                                    if !enforceableOnThisMac(rule) {
                                        Label("not enforced on this Mac", systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                        .toggleStyle(MacBrutalCheckboxStyle())
                    }
                }
            }
            .frame(maxHeight: 130)

            Picker("Duration", selection: $durationIndex) {
                ForEach(Array(DesktopLockdownSessionGate.offeredDurations.enumerated()), id: \.offset) { index, option in
                    Text(option.label).tag(index)
                }
            }
            Picker("Lock mode", selection: $severity) {
                ForEach(Self.severities, id: \.self) { Text(label(for: $0)).tag($0) }
            }
            Stepper("Passage length: \(passageWordCount) words", value: $passageWordCount, in: 20...300)
            if severity != "passageOnly" {
                Stepper("Extra delay before early exit: \(unlockDelayDays)d", value: $unlockDelayDays, in: 0...30)
            }

            Button("Start lockdown", role: .destructive) {
                model.startLockdownSession(
                    ruleIDs: selectedRuleIDs,
                    duration: DesktopLockdownSessionGate.offeredDurations[durationIndex].seconds,
                    lockdown: DesktopLockdownPolicy(
                        severity: severity,
                        unlockDelayDays: unlockDelayDays,
                        passageWordCount: passageWordCount,
                        confirmationWindowHours: 24,
                        editWindowHours: 1,
                        allowsTimeExtensions: false,
                        maximumTimeExtensionHours: 0
                    )
                )
                selectedRuleIDs = []
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedRuleIDs.isEmpty)
        }
    }

    private func resetEarlyExit() {
        endingSessionID = nil
        typedPassage = ""
        checkedEntry = nil
        passageFailure = nil
    }

    /// What this group actually restrains, rather than its domain count alone.
    /// A group that blocks apps reads as "0 domain(s)" otherwise, which looks
    /// broken even though it enforces correctly on the iPhone.
    private func targetSummary(for rule: CloudRulePreference) -> String {
        var parts: [String] = []
        if !rule.domains.isEmpty { parts.append("\(rule.domains.count) domain\(rule.domains.count == 1 ? "" : "s")") }
        if !rule.websiteCategories.isEmpty { parts.append("\(rule.websiteCategories.count) web categor\(rule.websiteCategories.count == 1 ? "y" : "ies")") }
        if !rule.macApplicationIdentifiers.isEmpty { parts.append("\(rule.macApplicationIdentifiers.count) Mac app\(rule.macApplicationIdentifiers.count == 1 ? "" : "s")") }
        if rule.deviceLocalSelectionCount > 0 { parts.append("\(rule.deviceLocalSelectionCount) iPhone selection\(rule.deviceLocalSelectionCount == 1 ? "" : "s")") }
        return parts.isEmpty ? "nothing selected" : parts.joined(separator: " · ")
    }

    /// A group with no domains and no Mac applications cannot be enforced by
    /// this Mac's filter, however well it works on the iPhone.
    private func enforceableOnThisMac(_ rule: CloudRulePreference) -> Bool {
        !rule.domains.isEmpty || !rule.websiteCategories.isEmpty || !rule.macApplicationIdentifiers.isEmpty
    }

    private func label(for severity: String) -> String {
        switch severity {
        case "passageOnly": "Passage only"
        case "repeatedConfirmations": "Repeated confirmations"
        default: "Delayed"
        }
    }

    private func names(for session: DesktopLockdownSession) -> String {
        session.ruleIDs.map { id in
            model.rules.first { $0.id == id }?.name ?? session.ruleSnapshots?.first { $0.id == id }?.name ?? "Unavailable group"
        }.sorted().joined(separator: ", ")
    }
}

/// Removal's passage sheet. `.immediate` is offered only with nothing locked
/// or an unhealthy filter (a broken filter must never trap the machine);
/// `.delayed` finishes a request whose wait has run.
private struct MacRemovalSheet: View {
    enum Kind: Identifiable {
        case immediate(DesktopNetworkExtensionRemovalChallenge)
        case delayed(String)
        var id: String {
            switch self {
            case let .immediate(challenge): challenge.id.uuidString
            case let .delayed(passage): "delayed-\(passage.hashValue)"
            }
        }
        var passage: String {
            switch self {
            case let .immediate(challenge): challenge.requiredPassage
            case let .delayed(passage): passage
            }
        }
    }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: MacAppModel
    let kind: Kind
    @State private var typedPassage = ""
    @State private var didFailPassage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove Network Extension")
                .font(.title3.weight(.semibold))

            Label(
                "Removing the extension disables all website filtering on this Mac.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.callout.weight(.semibold))
            .foregroundStyle(Color.red)

            Text("Your rules will remain in the app, but they cannot block network traffic until the extension is installed and approved again.")
                .font(.callout)

            Text("macOS may ask for an administrator password or approval. Removal may require restarting this Mac before it finishes.")
                .font(.callout)

            Text("Type this \(kind.passage.split(separator: " ").count)-word passage:")
                .font(.caption)
                .foregroundStyle(.secondary)

            MacConfirmationPassageView(passage: kind.passage, height: 190)

            MacPassageInput(text: $typedPassage)
                .frame(height: 140)
                .macBrutalTextField()
                .lineLimit(4...10)
                .onChange(of: typedPassage) { _, _ in
                    didFailPassage = false
                }

            PassageCheckView(typed: typedPassage, passage: kind.passage)

            if didFailPassage {
                Label(
                    "That does not match the displayed passage, or it is no longer accepted. The extension was not removed.",
                    systemImage: "xmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(Color.red)
            }

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(MacBrutalButtonStyle())
                Button("Remove Network Extension", role: .destructive) {
                    let removed: Bool
                    switch kind {
                    case let .immediate(challenge):
                        removed = model.removeDesktopNetworkExtension(challenge: challenge, passage: typedPassage) == .authorized
                    case .delayed:
                        removed = model.completeDesktopEnforcementRemoval(passage: typedPassage)
                    }
                    didFailPassage = !removed
                    if removed { dismiss() }
                }
                .buttonStyle(MacBrutalButtonStyle(.danger))
                .disabled(typedPassage.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
        .macBrutalSheet()
    }
}
