//
//  SideCoveApp.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

struct SideCoveApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let services = SideCoveAppServices.shared

    private var sourceStore: AltSourceStore { services.sourceStore }
    private var signingStore: SigningStore { services.signingStore }
    private var tunnelVPNMonitor: TunnelVPNMonitor { services.tunnelVPNMonitor }
    private var pairingStore: RPPairingStore { services.pairingStore }
    private var installCoordinator: AppInstallCoordinator { services.installCoordinator }
    private var containerStore: ContainerStore { services.containerStore }
    private var jitCoordinator: JITCoordinator { services.jitCoordinator }

    init() {
        ContainerStorage.ensureDirectoryStructure()
        SideCoveAppShortcutsProvider.refreshRegisteredParameters()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(sourceStore)
                .environment(signingStore)
                .environment(tunnelVPNMonitor)
                .environment(pairingStore)
                .environment(installCoordinator)
                .environment(containerStore)
                .environment(jitCoordinator)
                .onOpenURL { url in
                    let handledByJIT = jitCoordinator.handleIncomingURL(
                        url,
                        tunnelVPNMonitor: tunnelVPNMonitor,
                        pairingStore: pairingStore
                    )
                    if !handledByJIT {
                        tunnelVPNMonitor.handleIncomingURL(url)
                    }
                }
                .task {
                    await handlePendingShortcutActionIfNeeded()
                    await sourceStore.recoverPendingSourcesIfNeeded()
                    await sourceStore.refreshHiddenSourcesIfStale()
                    await signingStore.syncRefreshReminders(requestAuthorizationIfNeeded: false)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        ContainerStorage.ensureDirectoryStructure()
                        tunnelVPNMonitor.handleSceneDidBecomeActive()
                        Task {
                            await handlePendingShortcutActionIfNeeded()
                            await sourceStore.recoverPendingSourcesIfNeeded()
                            await sourceStore.refreshHiddenSourcesIfStale()
                            await signingStore.syncRefreshReminders(requestAuthorizationIfNeeded: false)
                        }
                    case .inactive, .background:
                        tunnelVPNMonitor.handleSceneDidLeaveForeground()
                        sourceStore.flushPersistence()
                    @unknown default:
                        break
                    }
                }
        }
    }

    @MainActor
    private func handlePendingShortcutActionIfNeeded() async {
        guard let action = PendingShortcutActionStore.consume() else { return }
        switch action {
        case .launchContainerApp(let appID, let overrideEnableJIT):
            if !containerStore.apps.contains(where: { $0.id == appID }) {
                await containerStore.refreshLibrary()
            }
            await containerStore.launchApp(
                id: appID,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelVPNMonitor: tunnelVPNMonitor,
                jitCoordinator: jitCoordinator,
                overrideEnableJIT: overrideEnableJIT
            )
        }
    }
}
