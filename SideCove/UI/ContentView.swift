//
//  ContentView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SideCoveJITCore
import SwiftUI
import UIKit

struct ContentView: View {
    private enum AppTab: Hashable {
        case today
        case container
        case apps
        case jit
        case settings
    }

    @Environment(ContainerStore.self) private var containerStore
    @Environment(JITCoordinator.self) private var jitCoordinator
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(RPPairingStore.self) private var pairingStore
    @State private var selectedTab: AppTab = .today

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Today", systemImage: "heart", value: AppTab.today) {
                TodayView()
            }

            Tab("Container", systemImage: "shippingbox", value: AppTab.container) {
                ContainerView()
            }

            Tab("Apps", systemImage: "app.grid", value: AppTab.apps) {
                AppsView()
            }

            Tab("JIT", systemImage: "bolt.fill", value: AppTab.jit) {
                JITView()
            }

            Tab("Settings", systemImage: "gear", value: AppTab.settings) {
                SettingsView()
            }
        }
        .appInstallHost()
        .background {
            ContainerCertificateHostView()
        }
        .onChange(of: jitCoordinator.shouldSwitchToJITTab) { _, shouldSwitch in
            if shouldSwitch {
                selectedTab = .jit
                jitCoordinator.shouldSwitchToJITTab = false
            }
        }
        .alert(
            externalSignalAlertTitle,
            isPresented: Binding(
                get: { jitCoordinator.pendingExternalSignal != nil },
                set: { isPresented in
                    if !isPresented {
                        jitCoordinator.dismissPendingExternalSignal()
                    }
                }
            ),
            presenting: jitCoordinator.pendingExternalSignal
        ) { signal in
            Button(externalSignalConfirmTitle(for: signal)) {
                jitCoordinator.approvePendingExternalSignal(
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                )
            }
            Button("Cancel", role: .cancel) {
                jitCoordinator.dismissPendingExternalSignal()
            }
        } message: { signal in
            Text(externalSignalMessage(for: signal))
        }
        .alert(
            containerStore.activeAlert?.title ?? "Container",
            isPresented: Binding(
                get: { containerStore.activeAlert != nil },
                set: { isPresented in
                    if !isPresented {
                        containerStore.activeAlert = nil
                    }
                }
            ),
            presenting: containerStore.activeAlert
        ) { alert in
            if alert.title.contains("Crash Guard") || alert.title.contains("Failed") {
                Button("Copy Details") {
                    UIPasteboard.general.string = "\(alert.title)\n\(alert.message)"
                    containerStore.activeAlert = nil
                }
            }
            Button("OK", role: .cancel) {
                containerStore.activeAlert = nil
            }
        } message: { alert in
            Text(alert.message)
        }
    }

    private var externalSignalAlertTitle: String {
        guard let signal = jitCoordinator.pendingExternalSignal else { return "JIT Request" }
        switch signal {
        case .enableJIT:
            return "Enable JIT?"
        case .launchApp:
            return "Launch App?"
        case .killProcess:
            return "Terminate Process?"
        }
    }

    private func externalSignalConfirmTitle(for signal: JITRequestSignal) -> String {
        switch signal {
        case .enableJIT:
            return "Enable JIT"
        case .launchApp:
            return "Launch"
        case .killProcess:
            return "Terminate"
        }
    }

    private func externalSignalMessage(for signal: JITRequestSignal) -> String {
        switch signal {
        case .enableJIT(let payload):
            var parts = ["An external app sent a \(payload.scheme):// request to enable JIT for \(payload.targetDescription)."]
            if payload.hasCustomScriptData {
                parts.append("Warning: this request includes custom inline JavaScript (\(payload.scriptName ?? "script-data")) that will run in the debugger.")
            } else if let scriptName = payload.scriptName {
                parts.append("Requested script: \(scriptName).")
            }
            return parts.joined(separator: "\n\n")

        case .launchApp(let scheme, let bundleID, _):
            return "An external app sent a \(scheme):// request to launch \(bundleID)."

        case .killProcess(let scheme, let target, _):
            return "An external app sent a \(scheme):// request to terminate \(target.description)."
        }
    }
}

private struct ContainerCertificateHostView: View {
    @Environment(ContainerStore.self) private var containerStore
    @Environment(SigningStore.self) private var signingStore

    var body: some View {
        @Bindable var store = containerStore

        Color.clear
            .allowsHitTesting(false)
            .confirmationDialog(
                containerStore.pendingSigningChoice?.title ?? "Choose Signing Identity",
                isPresented: Binding(
                    get: { containerStore.pendingSigningChoice != nil },
                    set: { isPresented in
                        if !isPresented {
                            containerStore.pendingSigningChoice = nil
                        }
                    }
                ),
                titleVisibility: .visible,
                presenting: containerStore.pendingSigningChoice
            ) { choice in
                ForEach(choice.options) { option in
                    Button(option.buttonLabel) {
                        let select = choice.onSelect
                        containerStore.pendingSigningChoice = nil
                        select(option.choice)
                    }
                }
                Button("Cancel", role: .cancel) {
                    containerStore.pendingSigningChoice = nil
                }
            } message: { choice in
                Text(choice.message)
            }
            .alert(
                containerStore.pendingMissingIdentityPrompt?.title ?? "Signing Identity Required",
                isPresented: Binding(
                    get: { containerStore.pendingMissingIdentityPrompt != nil },
                    set: { isPresented in
                        if !isPresented {
                            containerStore.pendingMissingIdentityPrompt = nil
                        }
                    }
                ),
                presenting: containerStore.pendingMissingIdentityPrompt
            ) { _ in
                Button("Sign In with Apple ID") {
                    containerStore.beginAppleIDSetup(signingStore: signingStore)
                }
                Button("Import Certificate (.p12)") {
                    containerStore.beginCertificateSetup(signingStore: signingStore)
                }
                Button("Cancel", role: .cancel) {
                    containerStore.cancelIdentitySetupPrompt()
                }
            } message: { prompt in
                Text(prompt.message)
            }
            .sheet(
                isPresented: $store.isShowingCertificateSetupSheet,
                onDismiss: {
                    containerStore.handleIdentitySetupDismissed(signingStore: signingStore)
                }
            ) {
                ImportCertificateSheet()
            }
            .background {
                Color.clear
                    .allowsHitTesting(false)
                    .sheet(
                        isPresented: $store.isShowingAppleIDSignInSheet,
                        onDismiss: {
                            containerStore.handleIdentitySetupDismissed(signingStore: signingStore)
                        }
                    ) {
                        AppleIDSignInSheet()
                    }
            }
    }
}

#Preview {
    ContentView()
        .environment(AltSourceStore(inMemory: true))
        .environment(SigningStore(inMemory: true))
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
        .environment(RPPairingStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(ContainerStore(inMemory: true))
        .environment(JITCoordinator(inMemory: true))
}
