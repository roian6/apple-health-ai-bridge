import SwiftUI

struct ActivityDiagnosticsView: View {
    @ObservedObject var viewModel: HealthBridgeCompanionViewModel
    @State private var showsAdvanced = false
    @State private var showsLanes = false
    @AppStorage(AutomaticSyncDiagnosticStore.timingPreference) private var recordTimings = false

    var body: some View {
        Form {
            Section("Current status") {
                VStack(alignment: .leading, spacing: 8) {
                    Label(viewModel.syncPresentation.title, systemImage: viewModel.syncPresentation.symbol)
                        .font(.headline)
                    Text(viewModel.activityStatusDetail)
                        .foregroundStyle(.secondary)
                }
                BackgroundRefreshNotice()
                nextAction
            }

            Section("Recent activity") {
                if viewModel.activityLogMessages.isEmpty {
                    Text("No recent activity yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(viewModel.activityLogMessages.suffix(3).reversed().enumerated()), id: \.offset) { _, message in
                        Text(message)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                }
                if viewModel.activityLogMessages.count > 3 {
                    DisclosureGroup("Earlier activity") {
                        ForEach(Array(viewModel.activityLogMessages.dropLast(3).reversed().enumerated()), id: \.offset) { _, message in
                            Text(message)
                                .font(.subheadline)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                    Group {
                        Text("Automatic sync is best-effort. These diagnostics do not confirm receiver delivery or Health read access.")
                            .foregroundStyle(.secondary)
                        Text(viewModel.backgroundSyncEnabled ? "Automatic sync is on." : "Automatic sync is off.")
                        Text(viewModel.automaticSyncCoverageDetail)
                        LabeledContent("Registration", value: viewModel.automaticSyncRegistrationLine)
                        LabeledContent("Background request", value: viewModel.automaticSyncScheduleLine)
                        LabeledContent("Direct processing", value: viewModel.directProcessingScheduleLine)
                        LabeledContent("Last wake", value: viewModel.automaticSyncWakeLine)
                        LabeledContent("Last run", value: viewModel.automaticSyncRunLine)
                        Text(viewModel.automaticSyncLaneDiagnosticLine)
                            .textSelection(.enabled)
                        if !viewModel.automaticSyncLaneDetails.isEmpty {
                            DisclosureGroup("Lane details", isExpanded: $showsLanes) {
                                if showsLanes {
                                    Text(viewModel.automaticSyncLaneDetails)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        Toggle("Record local stage timings", isOn: $recordTimings)
                        if recordTimings {
                            Text(viewModel.automaticSyncTimingSummary)
                                .textSelection(.enabled)
                        }
                        if let mailboxFailure = viewModel.activityMailboxFailureMessage {
                            Text(mailboxFailure)
                                .textSelection(.enabled)
                        }
                        if !viewModel.historicalBackfillState.selectedTypeCodes.isEmpty {
                            Text(viewModel.historicalBackfillSummary)
                            LabeledContent(
                                "History range",
                                value: HealthHistoryDepthPresentation.summary(
                                    selected: viewModel.historicalBackfillState.historyDepth
                                )
                            )
                        }
                        if !viewModel.nutritionNotice.isEmpty {
                            Text(viewModel.nutritionNotice)
                        }
                    }
                    .font(.subheadline)
                }
            }
        }
        .navigationTitle("Activity")
        .onChange(of: [showsAdvanced, recordTimings], initial: true) {
            viewModel.showActivityDiagnostics(advanced: showsAdvanced, timings: recordTimings)
        }
        .onDisappear {
            viewModel.showActivityDiagnostics(advanced: false, timings: false)
        }
    }

    @ViewBuilder
    private var nextAction: some View {
        if viewModel.hasTransientPrivateStorageFailure {
            Button("Retry Private Storage") {
                Task { await viewModel.retryPrivateStorage() }
            }
        } else if viewModel.hasPendingSleepTransition
            || viewModel.hasPendingOutboxDeletion
            || viewModel.mailboxKeyDiagnosticState == .lost {
            NavigationLink("Open Connection") {
                ConnectionSettingsView(viewModel: viewModel)
            }
        } else {
            switch viewModel.syncPresentation.phase {
            case .recoveryRequired, .connectionRequired, .unpaired, .pendingPairing:
                NavigationLink("Open Connection") {
                    ConnectionSettingsView(viewModel: viewModel)
                }
            case .pairing, .syncing:
                Text("Wait for the current action to finish.")
                    .foregroundStyle(.secondary)
            case .needsAttention where viewModel.setupState == .unpaired:
                NavigationLink("Open Connection") {
                    ConnectionSettingsView(viewModel: viewModel)
                }
            case .permissionRequestNeeded,
                 .directQueued where viewModel.setupState == .pairedNeedsHealthPermission,
                 .mailboxQueued where viewModel.setupState == .pairedNeedsHealthPermission,
                 .mailboxConfirmationWaiting where viewModel.setupState == .pairedNeedsHealthPermission,
                 .needsAttention where viewModel.setupState == .pairedNeedsHealthPermission:
                Button("Review Health Access") {
                    Task { await viewModel.performPrimaryAction() }
                }
                .disabled(!viewModel.canRunPrimaryAction || viewModel.isRequestingHealthPermissions)
            case .directQueued, .mailboxQueued, .mailboxConfirmationWaiting, .needsAttention, .ready:
                Button("Sync Now") {
                    Task { await viewModel.performPrimaryAction() }
                }
                .disabled(!viewModel.canRunPrimaryAction || viewModel.syncPresentationIsActive)
            }
        }
    }
}

struct BackgroundRefreshNotice: View {
    @State private var refresh = UIApplication.shared.backgroundRefreshStatus
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    static func messages(refresh: UIBackgroundRefreshStatus, lowPower: Bool) -> [String] {
        var notices: [String] = []
        switch refresh {
        case .denied:
            notices.append("Background App Refresh is off. Check Settings → General → Background App Refresh.")
        case .restricted:
            notices.append("iOS restricts Background App Refresh. Use Sync Now with the app open.")
        case .available:
            break
        @unknown default:
            break
        }
        if lowPower {
            notices.append("Low Power Mode is on. Background updates may be delayed. Tap Sync Now to update manually.")
        }
        return notices
    }

    var body: some View {
        ForEach(Self.messages(refresh: refresh, lowPower: lowPower), id: \.self) { message in
            InlineNotice(message: message, systemImage: "info.circle.fill", tint: .orange)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification)) { _ in
            refresh = UIApplication.shared.backgroundRefreshStatus
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}
