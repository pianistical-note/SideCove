//
//  SideCoveApp.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

struct SideCoveApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var sourceStore = AltSourceStore()
    @State private var signingStore = SigningStore()
    @State private var tunnelVPNMonitor = TunnelVPNMonitor()
    @State private var pairingStore = RPPairingStore()
    @State private var installCoordinator = AppInstallCoordinator()
    @State private var containerStore = ContainerStore()

    init() {
        ContainerStorage.ensureDirectoryStructure()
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
                .onOpenURL { url in
                    tunnelVPNMonitor.handleIncomingURL(url)
                }
                .task {
                    await sourceStore.recoverPendingSourcesIfNeeded()
                    await sourceStore.refreshHiddenSourcesIfStale()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        ContainerStorage.ensureDirectoryStructure()
                        tunnelVPNMonitor.handleSceneDidBecomeActive()
                        Task {
                            await sourceStore.recoverPendingSourcesIfNeeded()
                            await sourceStore.refreshHiddenSourcesIfStale()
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
}
