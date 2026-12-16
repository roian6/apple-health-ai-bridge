import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
final class HealthBridgeCompanionApplicationRuntime {
    static let shared = HealthBridgeCompanionApplicationRuntime()

    let viewModel: HealthBridgeCompanionViewModel
    let automaticSyncRuntime: AutomaticSyncRuntime
    private let backgroundLaunchPreparation: @MainActor () -> Void

    init(
        viewModel: HealthBridgeCompanionViewModel = HealthBridgeCompanionViewModel(),
        backgroundLaunchPreparation: (@MainActor () -> Void)? = nil,
        automaticSyncPlatform: AutomaticSyncRuntime.Platform? = nil
    ) {
        self.viewModel = viewModel
        let automaticSyncRuntime = AutomaticSyncRuntime(viewModel: viewModel, platform: automaticSyncPlatform)
        self.automaticSyncRuntime = automaticSyncRuntime
        viewModel.installAutomaticSyncRuntime(automaticSyncRuntime)
        self.backgroundLaunchPreparation = backgroundLaunchPreparation ?? {
            automaticSyncRuntime.prepareForBackgroundLaunch()
        }
    }

    func prepareForBackgroundLaunch() {
        backgroundLaunchPreparation()
    }

    func bootstrap() async {
        await viewModel.bootstrap()
    }

    func runForegroundCatchUpIfNeeded() {
        automaticSyncRuntime.runForegroundCatchUpIfNeeded()
    }

    func noteSceneLeftActive() {
        automaticSyncRuntime.noteSceneLeftActive()
    }

    func handleBackgroundRefresh() async {
        await automaticSyncRuntime.handleBackgroundRefresh()
    }
}

#if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
@main
@MainActor
struct HealthBridgeIsolatedTestHost: App {
    var body: some Scene {
        WindowGroup { EmptyView() }
    }
}
#else
@main
@MainActor
struct HealthBridgeCompanionApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let applicationRuntime = HealthBridgeCompanionApplicationRuntime.shared
    @StateObject private var viewModel = HealthBridgeCompanionApplicationRuntime.shared.viewModel
    #if os(iOS)
    @UIApplicationDelegateAdaptor(HealthBridgeBackgroundURLSessionAppDelegate.self) private var backgroundURLSessionAppDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .onOpenURL { url in
                    Task { await viewModel.importPairingURL(url) }
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    Task { await viewModel.importPairingURL(url) }
                }
                .task {
                    await applicationRuntime.bootstrap()
                    guard !Task.isCancelled, scenePhase == .active else { return }
                    applicationRuntime.runForegroundCatchUpIfNeeded()
                }
                .onChange(of: scenePhase) { previousPhase, newPhase in
                    if newPhase == .active {
                        Task { @MainActor in
                            await applicationRuntime.bootstrap()
                            guard !Task.isCancelled, scenePhase == .active else { return }
                            applicationRuntime.runForegroundCatchUpIfNeeded()
                        }
                    } else {
                        // Unlock can start a catch-up before background → inactive.
                        // Only leaving an active scene opens a new foreground turn.
                        if previousPhase == .active { applicationRuntime.noteSceneLeftActive() }
                        if newPhase == .background {
                            viewModel.schedulePendingBackgroundOutboxUploadsIfAllowed()
                        }
                    }
                }
        }
        .backgroundTask(.appRefresh(HealthBridgeBackgroundSync.appRefreshIdentifier)) {
            await applicationRuntime.handleBackgroundRefresh()
        }
    }
}
#endif
