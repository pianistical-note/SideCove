//
//  SettingsView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(RPPairingStore.self) private var pairingStore

    @State private var storageManager = StorageManager()
    @State private var locatedElleKitURL: URL? = TweakInjectionEngine.locateElleKit()
    @State private var showElleKitImporter = false
    @State private var elleKitErrorMessage: String?

    private static var tweakImportContentTypes: [UTType] {
        var types: [UTType] = [.framework, .folder, .data]
        if let dylib = UTType(filenameExtension: "dylib") {
            types.insert(dylib, at: 0)
        }
        return types
    }

    private var appVersion: String {
        let shortVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let buildNumber = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (shortVersion?.isEmpty == false ? shortVersion! : "1.0")
        if let buildNumber, !buildNumber.isEmpty {
            return "\(version) (\(buildNumber))"
        }
        return version
    }

    private var buildVariant: String {
        if let custom = (Bundle.main.object(forInfoDictionaryKey: "SideCoveBuildVariant") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }

        var hasPacketTunnel = false
        var hasJITHelper = false
        if let plugInsURL = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(
               at: plugInsURL,
               includingPropertiesForKeys: nil,
               options: [.skipsHiddenFiles]
           ) {
            for item in items where item.pathExtension.lowercased() == "appex" {
                let infoURL = item.appendingPathComponent("Info.plist")
                if let data = try? Data(contentsOf: infoURL),
                   let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                   let ext = plist["NSExtension"] as? [String: Any],
                   let point = ext["NSExtensionPointIdentifier"] as? String,
                   point == "com.apple.networkextension.packet-tunnel" {
                    hasPacketTunnel = true
                }
                if item.lastPathComponent.lowercased().contains("jithelper") {
                    hasJITHelper = true
                }
            }
        }

        var base: String
        if hasPacketTunnel && hasJITHelper {
            base = "SideCove Full (VPN + JIT)"
        } else if hasPacketTunnel {
            base = "SideCove Integrated VPN"
        } else if hasJITHelper {
            base = "SideCove Standard (JIT Helper)"
        } else {
            base = "SideCove Standard"
        }

        #if targetEnvironment(simulator)
        base += " • Simulator"
        #elseif DEBUG
        base += " • Debug"
        #endif
        return base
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

    private var isManagedElleKit: Bool {
        guard let locatedElleKitURL,
              let managedDir = TweakInjectionEngine.elleKitDirectoryURL else {
            return false
        }
        return ContainerStorage.canonicalPath(locatedElleKitURL.path)
            .hasPrefix(ContainerStorage.canonicalPath(managedDir.path))
    }

    private var isOTAEndpointValid: Bool {
        SemiLocalOTAInstaller.validateManifestEndpoint(signingStore.otaManifestEndpointURL) != nil
    }

    private var defaultsFooterText: String {
        var parts: [String] = []
        if signingStore.enableSigningAudit {
            parts.append("Audit verifies encryption, UDID, App ID, and profile entitlements before signing.")
        }
        if signingStore.enableAutoRefresh {
            parts.append("Reminders: \(signingStore.reminderSyncStatus.settingsSummary).")
        } else {
            parts.append("Expiration reminders are turned off.")
        }
        return parts.joined(separator: " ")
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

                    if signingStore.enableOTAFallback {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("HTTPS Manifest Relay")
                                    .font(.subheadline)
                                Spacer()
                                Label(
                                    isOTAEndpointValid ? "Valid HTTPS" : "HTTPS Required",
                                    systemImage: isOTAEndpointValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                                )
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(isOTAEndpointValid ? .green : .orange)
                            }

                            TextField(
                                "https://your-relay.example/genPlist",
                                text: $store.otaManifestEndpointURL
                            )
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.caption.monospaced())

                            if signingStore.otaManifestEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
                                != SemiLocalOTAInstaller.recommendedRelayPreset {
                                Button("Reset to Default Relay") {
                                    signingStore.otaManifestEndpointURL = SemiLocalOTAInstaller.recommendedRelayPreset
                                }
                                .font(.caption.weight(.medium))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Device Transport")
                } footer: {
                    if signingStore.enableOTAFallback {
                        Text("When RPPairing or Loopback VPN is unavailable, SideCove hosts the signed IPA on 127.0.0.1 and triggers iOS itms-services installation via your HTTPS manifest relay.")
                    } else {
                        Text("Direct idevice + RPPairing installs work over Wi-Fi or Cellular Data via a local loopback VPN without revocable SSL domains.")
                    }
                }

                Section {
                    Toggle("Signing Audit Checks", isOn: $store.enableSigningAudit)
                    Toggle("Inject ElleKit for Tweaks", isOn: $store.enableElleKitByDefault)

                    if signingStore.enableElleKitByDefault {
                        HStack(spacing: 10) {
                            if let url = locatedElleKitURL {
                                Label(url.lastPathComponent, systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button("Replace") {
                                    showElleKitImporter = true
                                }
                                .font(.caption.weight(.medium))
                                if isManagedElleKit {
                                    Button("Remove", role: .destructive) {
                                        try? TweakInjectionEngine.removeImportedElleKit()
                                        locatedElleKitURL = TweakInjectionEngine.locateElleKit()
                                    }
                                    .font(.caption.weight(.medium))
                                }
                            } else {
                                Label("ElleKit runtime not imported", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button("Import…") {
                                    showElleKitImporter = true
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }

                        if let elleKitErrorMessage {
                            Text(elleKitErrorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    Toggle(refreshRemindersLabel, isOn: $store.enableAutoRefresh)

                    if signingStore.enableAutoRefresh, signingStore.reminderSyncStatus == .permissionDenied {
                        HStack(spacing: 10) {
                            Label("Notifications are disabled in iOS Settings", systemImage: "bell.slash.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                } header: {
                    Text("Defaults")
                } footer: {
                    Text(defaultsFooterText)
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
                    LabeledContent("Build Variant", value: buildVariant)
                    LabeledContent("Version", value: appVersion)
                } header: {
                    Text("About")
                }
            }
            .navigationTitle("Settings")
            .fileImporter(
                isPresented: $showElleKitImporter,
                allowedContentTypes: Self.tweakImportContentTypes,
                allowsMultipleSelection: false
            ) { result in
                elleKitErrorMessage = nil
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        _ = try TweakInjectionEngine.importElleKit(from: url)
                        locatedElleKitURL = TweakInjectionEngine.locateElleKit()
                    } catch {
                        elleKitErrorMessage = error.localizedDescription
                    }
                case .failure(let error):
                    elleKitErrorMessage = error.localizedDescription
                }
            }
            .onAppear {
                locatedElleKitURL = TweakInjectionEngine.locateElleKit()
                Task {
                    await signingStore.syncRefreshReminders(requestAuthorizationIfNeeded: false)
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
