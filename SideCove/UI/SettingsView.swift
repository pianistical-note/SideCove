//
//  SettingsView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

struct SettingsView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(RPPairingStore.self) private var pairingStore

    @State private var storageManager = StorageManager()

    private var appVersion: String {
        if let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !shortVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return shortVersion
        }
        return "1.0"
    }

    private var refreshRemindersLabel: String {
        if let cert = signingStore.activeCertificate, !cert.isExpired, !cert.ocspStatus.isRevoked {
            return "Certificate Expiration Reminders"
        }
        if let account = signingStore.activeAppleAccount, account.accountTier.maxAppSlots == nil {
            return "Certificate Expiration Reminders"
        }
        return "7-Day Refresh Reminders"
    }

    var body: some View {
        @Bindable var store = signingStore

        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        AppleIDsManagementView()
                    } label: {
                        LabeledContent("Apple IDs", value: signingStore.appleIDsSettingsSummary)
                    }

                    if let activeAccount = signingStore.activeAppleAccount {
                        NavigationLink {
                            AppleIDCertificateManagementView(accountID: activeAccount.id)
                        } label: {
                            LabeledContent(
                                "Apple ID Certificates",
                                value: "\(activeAccount.developmentCertificates.count) Portal"
                            )
                        }
                    }

                    NavigationLink {
                        AnisetteSettingsView()
                    } label: {
                        LabeledContent("Anisette Engine", value: signingStore.anisetteSettingsSummary)
                    }

                    NavigationLink {
                        CertificatesManagementView()
                    } label: {
                        LabeledContent("Certificates (.p12)", value: signingStore.certificatesSettingsSummary)
                    }
                } header: {
                    Text("Accounts & Signing")
                }

                Section {
                    NavigationLink {
                        RPPairingSettingsView()
                    } label: {
                        LabeledContent("RPPairing") {
                            RPPairingStatusBadge(status: pairingStore.badgeStatus)
                        }
                    }
                    NavigationLink {
                        TunnelVPNSettingsView()
                    } label: {
                        LabeledContent("Loopback VPN") {
                            TunnelVPNStatusBadge(status: tunnelVPNMonitor.status)
                        }
                    }
                    Toggle("Semi-Local OTA Fallback", isOn: $store.enableOTAFallback)
                } header: {
                    Text("Device Transport")
                } footer: {
                    Text("Direct idevice + RPPairing installs work over Wi-Fi or Cellular Data via a local loopback VPN without revocable SSL domains.")
                }

                Section {
                    Toggle("Signing Audit Checks", isOn: $store.enableSigningAudit)
                    Toggle("Inject ElleKit for Tweaks", isOn: $store.enableElleKitByDefault)
                    Toggle(refreshRemindersLabel, isOn: $store.enableAutoRefresh)
                } header: {
                    Text("Defaults")
                }

                Section {
                    NavigationLink {
                        StorageManagementView(storageManager: storageManager)
                    } label: {
                        LabeledContent("Storage") {
                            if storageManager.isScanning && !storageManager.hasScannedOnce {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text(storageManager.formattedTotalSize)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text("Data & Storage")
                } footer: {
                    Text("Manage caches, downloaded IPAs, certificates, pairing files, and local app data.")
                }

                Section {
                    LabeledContent("Build Variant", value: "SideCove Standard")
                    LabeledContent("Version", value: appVersion)
                } header: {
                    Text("About")
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                Task {
                    await storageManager.scan(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
        }
    }
}

#Preview {
    SettingsView()
        .environment(SigningStore(inMemory: true))
        .environment(AltSourceStore(inMemory: true))
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
        .environment(RPPairingStore(inMemory: true))
        .environment(AppInstallCoordinator())
}
