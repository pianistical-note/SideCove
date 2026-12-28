//
//  RPPairingView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Shared Status Badge

struct RPPairingStatusBadge: View {
    let status: RPPairingBadgeStatus

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .paired:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(status.shortLabel)
                    .foregroundStyle(.green)
            case .awaitingPIN:
                Image(systemName: "key.fill")
                    .foregroundStyle(.orange)
                Text(status.shortLabel)
                    .foregroundStyle(.orange)
            case .pairing:
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.blue)
                Text(status.shortLabel)
                    .foregroundStyle(.blue)
            case .unpaired:
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                Text(status.shortLabel)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }
}

// MARK: - On-Device RPPairing Settings & Pairing Flow

struct RPPairingSettingsView: View {
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor

    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument: RPPairingFileDocument?
    @State private var showingUnpairConfirmation = false
    @State private var alertMessage: String?
    @State private var copiedPIN = false
    @State private var copiedIdentifier = false

    private var deviceTypeName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    var body: some View {
        @Bindable var store = pairingStore

        List {
            statusAndSessionSection
            hostConfigurationSection(hostNameBinding: $store.hostName)

            if let record = pairingStore.record {
                pairingDataSection(record: record)
                verificationSection
            }

            fileManagementSection
            howItWorksSection
        }
        .navigationTitle("RPPairing")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await pairingStore.refreshNotificationStatus()
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.propertyList, .xml, .data],
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .propertyList,
            defaultFilename: RPPairingStore.pairingFileName
        ) { result in
            if case .failure(let error) = result {
                alertMessage = "Could not export pairing file: \(error.localizedDescription)"
            }
        }
        .confirmationDialog(
            "Unpair This \(deviceTypeName)?",
            isPresented: $showingUnpairConfirmation,
            titleVisibility: .visible
        ) {
            Button("Unpair", role: .destructive) {
                pairingStore.unpair()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the saved rp_pairing_file.plist from SideCove. You can re-pair on-device or import a pairing file at any time.")
        }
        .alert("Pairing File", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Sections

    private var statusAndSessionSection: some View {
        Section {
            LabeledContent("Status") {
                RPPairingStatusBadge(status: pairingStore.badgeStatus)
            }

            switch pairingStore.sessionState {
            case .idle:
                EmptyView()

            case .starting:
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Starting on-device RemotePairing host...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

            case .advertising(let advertisedName, let port):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ready to Pair")
                                .font(.headline)
                            Text("Advertising \"\(advertisedName)\" on port \(port)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("Open Settings → Privacy & Security → Developer Mode and tap \"Pair with \(advertisedName)\".")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)

            case .awaitingPIN(let pin, _):
                VStack(alignment: .center, spacing: 10) {
                    Text("Enter Pairing Code in Settings")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)

                    Text(RPPairingStore.formattedPIN(pin))
                        .font(.system(size: 38, weight: .bold, design: .monospaced))
                        .kerning(4)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.accentColor.opacity(0.1))
                        )

                    Button {
                        UIPasteboard.general.string = pin
                        copiedPIN = true
                    } label: {
                        Label(copiedPIN ? "Code Copied" : "Copy 6-Digit Code", systemImage: copiedPIN ? "checkmark" : "doc.on.doc")
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 6)

            case .finalizing:
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Completing SRP handshake and saving pairing keys...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

            case .failed(let message):
                Label {
                    Text(message)
                        .font(.subheadline)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            if pairingStore.sessionState.isActive {
                Button(role: .destructive) {
                    pairingStore.cancelPairing()
                } label: {
                    Label("Cancel Pairing", systemImage: "xmark.circle")
                }
            } else {
                Button {
                    copiedPIN = false
                    pairingStore.startOnDevicePairing()
                } label: {
                    Label(
                        pairingStore.isPaired ? "Re-Pair This \(deviceTypeName)" : "Pair This \(deviceTypeName)",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                }
            }
        } header: {
            Text("On-Device Pairing")
        } footer: {
            Text("Creates standard RPPairing credentials directly on your \(deviceTypeName) using iOS Developer Mode — no computer required.")
        }
    }

    private func hostConfigurationSection(hostNameBinding: Binding<String>) -> some View {
        Section {
            LabeledContent("Host Name") {
                TextField(RPPairingStore.defaultHostName, text: hostNameBinding)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .disabled(pairingStore.sessionState.isActive)
            }

            LabeledContent("PIN Notifications") {
                if pairingStore.notificationsAuthorized {
                    HStack(spacing: 4) {
                        Image(systemName: "bell.badge.fill")
                            .foregroundStyle(.green)
                        Text("Enabled")
                            .foregroundStyle(.green)
                    }
                    .font(.subheadline)
                } else {
                    Button("Allow") {
                        Task {
                            await pairingStore.requestNotificationPermission()
                        }
                    }
                    .font(.subheadline)
                }
            }
        } header: {
            Text("Host Identity")
        } footer: {
            Text("Allowing notifications displays the 6-digit setup code as a banner while you are inside Settings → Developer Mode.")
        }
    }

    private func pairingDataSection(record: RPPairingRecord) -> some View {
        Section {
            if let peer = record.peerDevice {
                if !peer.name.isEmpty {
                    LabeledContent("Device Name", value: peer.name)
                }
                if !peer.model.isEmpty {
                    LabeledContent("Model", value: peer.model)
                }
                if !peer.udid.isEmpty {
                    LabeledContent("UDID") {
                        Text(peer.udid)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            LabeledContent("Host Identifier") {
                Button {
                    UIPasteboard.general.string = record.pairingFile.identifier
                    copiedIdentifier = true
                } label: {
                    HStack(spacing: 4) {
                        Text(record.pairingFile.identifier)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: copiedIdentifier ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            LabeledContent("Key Fingerprint") {
                Text(record.pairingFile.publicKeyFingerprint)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Device Identity (alt_irk)") {
                if let irk = record.pairingFile.altIRK {
                    Text("Present (\(irk.count) bytes)")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                } else {
                    Text("Not Included")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Source", value: record.source.displayName)
            LabeledContent(
                "Paired",
                value: record.pairedAt.formatted(date: .abbreviated, time: .shortened)
            )
            LabeledContent("Pairing File", value: RPPairingStore.pairingFileName)
        } header: {
            Text("Pairing Data")
        }
    }

    private var verificationSection: some View {
        Section {
            NavigationLink {
                TunnelVPNSettingsView()
            } label: {
                LabeledContent("Loopback VPN") {
                    TunnelVPNStatusBadge(status: tunnelVPNMonitor.status)
                }
            }

            Button {
                Task {
                    await pairingStore.verifyPairing(
                        host: tunnelVPNMonitor.peerHost,
                        port: tunnelVPNMonitor.peerPort
                    )
                }
            } label: {
                HStack {
                    Label("Verify Pairing Over VPN", systemImage: "checkmark.shield")
                    Spacer()
                    if pairingStore.verifyState == .verifying {
                        ProgressView()
                    }
                }
            }
            .disabled(pairingStore.verifyState == .verifying || pairingStore.sessionState.isActive)

            switch pairingStore.verifyState {
            case .idle, .verifying:
                EmptyView()

            case .verified(let info, let checkedAt):
                VStack(alignment: .leading, spacing: 4) {
                    Label("Pair-Verify Succeeded", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.subheadline.weight(.medium))
                    let details = [
                        info.deviceName,
                        info.deviceModel,
                        info.wireProtocolVersion.map { "Protocol v\($0)" },
                    ]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " • ")

                    Text(details.isEmpty ? "Verified at \(checkedAt.formatted(date: .omitted, time: .standard))" : "\(details) (\(checkedAt.formatted(date: .omitted, time: .standard)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .failed(let message):
                Label {
                    Text(message)
                        .font(.caption)
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Connection Verification")
        } footer: {
            Text("Connects to \(tunnelVPNMonitor.peerHost):\(tunnelVPNMonitor.peerPort) over your loopback VPN and runs a cryptographic Pair-Verify handshake.")
        }
    }

    private var fileManagementSection: some View {
        Section {
            Button {
                showingImporter = true
            } label: {
                Label("Import Pairing File (.plist)", systemImage: "square.and.arrow.down")
            }
            .disabled(pairingStore.sessionState.isActive)

            if pairingStore.isPaired {
                Button {
                    do {
                        exportDocument = try pairingStore.makeExportDocument()
                        showingExporter = true
                    } catch {
                        alertMessage = error.localizedDescription
                    }
                } label: {
                    Label("Export Pairing File (.plist)", systemImage: "doc.badge.arrow.up")
                }

                if let url = pairingStore.pairingFileURL {
                    ShareLink(item: url) {
                        Label("Share Pairing File", systemImage: "square.and.arrow.up")
                    }
                }

                Button(role: .destructive) {
                    showingUnpairConfirmation = true
                } label: {
                    Label("Unpair This \(deviceTypeName)", systemImage: "trash")
                }
            }
        } header: {
            Text("Pairing File")
        } footer: {
            Text("Exports a standard XML rp_pairing_file.plist compatible with idevice, StikJIT, and Zag Store.")
        }
    }

    private var howItWorksSection: some View {
        Section {
            stepRow(number: "1", title: "Enable Developer Mode", detail: "Turn on Developer Mode in Settings → Privacy & Security → Developer Mode.")
            stepRow(number: "2", title: "Start Pairing in SideCove", detail: "Tap \"Pair This \(deviceTypeName)\" above and allow Local Network and Notifications when prompted.")
            stepRow(number: "3", title: "Pair from iOS Settings", detail: "Switch to Settings → Privacy & Security → Developer Mode, tap \"Pair with \(pairingStore.effectiveHostName)\", and enter the 6-digit code.")
            stepRow(number: "4", title: "Verify Over Loopback VPN", detail: "Connect LocalDevVPN (or a compatible loopback VPN) and tap \"Verify Pairing Over VPN\" to confirm.")
        } header: {
            Text("How On-Device Pairing Works")
        }
    }

    private func stepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor))
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Helpers

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try pairingStore.importPairingFile(from: url)
            } catch {
                alertMessage = error.localizedDescription
            }
        case .failure(let error):
            alertMessage = "Could not open pairing file: \(error.localizedDescription)"
        }
    }
}

#Preview {
    NavigationStack {
        RPPairingSettingsView()
    }
    .environment(RPPairingStore(inMemory: true))
    .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
}
