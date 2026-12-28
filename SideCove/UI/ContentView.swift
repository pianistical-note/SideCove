//
//  ContentView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(ContainerStore.self) private var containerStore

    var body: some View {
        TabView {
            Tab("Today", systemImage: "heart") {
                TodayView()
            }

            Tab("Container", systemImage: "shippingbox") {
                ContainerView()
            }

            Tab("Apps", systemImage: "app.grid") {
                AppsView()
            }

            Tab("JIT", systemImage: "bolt.fill") {
                JITView()
            }

            Tab("Settings", systemImage: "gear") {
                SettingsView()
            }
        }
        .appInstallHost()
        .background {
            ContainerCertificateHostView()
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
}
