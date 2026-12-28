//
//  TunnelVPNView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

// MARK: - Shared Status Badge

struct TunnelVPNStatusBadge: View {
    let status: TunnelVPNStatus

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .connected:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Connected")
                    .foregroundStyle(.green)
            case .otherVPNActive:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Other VPN")
                    .foregroundStyle(.orange)
            case .disconnected:
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                Text("Disconnected")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }
}

// MARK: - Loopback VPN Settings & Diagnostics View

struct TunnelVPNSettingsView: View {
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor

    @State private var hostInput = ""
    @State private var portInput = ""
    @State private var endpointError: String?
    @State private var launchErrorMessage: String?
    @State private var shortcutTestMessage: String?
    @State private var isTestingShortcut = false
    @State private var showShortcutSetupGuide = false

    private var hasUnsavedEndpointChanges: Bool {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedHost != tunnelVPNMonitor.peerHost || trimmedPort != String(tunnelVPNMonitor.peerPort)
    }

    private var isProbing: Bool {
        tunnelVPNMonitor.probeResult == .probing
    }

    var body: some View {
        List {
            statusSection
            cellularDataSection
            companionAppsSection
            endpointProbeSection

            if !tunnelVPNMonitor.activeTunnels.isEmpty {
                detectedInterfacesSection
            }
        }
        .navigationTitle("Loopback VPN")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            tunnelVPNMonitor.refresh()
        }
        .onAppear {
            syncEndpointInputs()
            tunnelVPNMonitor.refresh()
        }
    }

    // MARK: - Sections

    private var statusSection: some View {
        Section {
            LabeledContent("Status") {
                TunnelVPNStatusBadge(status: tunnelVPNMonitor.status)
            }

            if let active = tunnelVPNMonitor.status.activeInterface {
                LabeledContent("Detected Tunnel", value: active.inferredProfileName)
                LabeledContent("Interface", value: active.name)
                LabeledContent("Tunnel IP") {
                    Text(active.cidrDisplay)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }

                if active.usesLegacySlash32LocalDevLayout {
                    Label {
                        Text("LocalDevVPN v1.3+ uses 10.7.1.1/32 by default. If RPPairing times out, set Tunnel IP to 10.7.0.2/30 in LocalDevVPN.")
                            .font(.caption)
                    } icon: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.blue)
                    }
                    .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Network Path", value: tunnelVPNMonitor.networkPathSummary)

            if tunnelVPNMonitor.isCellularOnly {
                Label {
                    Text(
                        tunnelVPNMonitor.allowCellularSideloading
                            ? "On Cellular without Wi-Fi. SideCove finishes all signing and downloads over Cellular first, then briefly uses Airplane Mode for the local loopback install."
                            : "On Cellular without Wi-Fi. Enable Allow Over Cellular Data below to sideload and refresh away from Wi-Fi."
                    )
                    .font(.caption)
                } icon: {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundStyle(tunnelVPNMonitor.allowCellularSideloading ? .blue : .orange)
                }
                .foregroundStyle(.secondary)
            }

            LabeledContent(
                "Last Checked",
                value: tunnelVPNMonitor.lastCheckedAt.formatted(date: .omitted, time: .standard)
            )

            Button {
                tunnelVPNMonitor.refresh()
            } label: {
                Label("Refresh Tunnel Status", systemImage: "arrow.clockwise")
            }
        } header: {
            Text("Tunnel Detection")
        } footer: {
            switch tunnelVPNMonitor.status {
            case .connected:
                Text("An active loopback tunnel interface was detected via BSD utun inspection and updates automatically when network routes change.")
            case .otherVPNActive:
                Text("An IPv4 utun VPN is active outside 10.7.x.x (such as Clash Mi, Surge, or a third-party VPN). Run the loopback test below to confirm traffic to \(tunnelVPNMonitor.peerHost) reflects back to this device.")
            case .disconnected:
                Text("SideCove monitors active IPv4 utun interfaces in real time for LocalDevVPN, StosVPN, WireGuard loopback, and compatible reflectors.")
            }
        }
    }

    private var cellularDataSection: some View {
        @Bindable var monitor = tunnelVPNMonitor

        return Section {
            Toggle(isOn: $monitor.allowCellularSideloading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow Over Cellular Data")
                    Text("Sideload and refresh apps away from Wi-Fi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if tunnelVPNMonitor.allowCellularSideloading {
                Picker("Cellular Handoff", selection: $monitor.cellularHandoffMode) {
                    ForEach(CellularHandoffMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)

                if tunnelVPNMonitor.cellularHandoffMode == .shortcuts {
                    LabeledContent("Airplane On Shortcut") {
                        TextField(
                            TunnelVPNMonitor.defaultTurnOffDataShortcut,
                            text: $monitor.turnOffDataShortcutName
                        )
                        .multilineTextAlignment(.trailing)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }

                    LabeledContent("Airplane Off Shortcut") {
                        TextField(
                            TunnelVPNMonitor.defaultTurnOnDataShortcut,
                            text: $monitor.turnOnDataShortcutName
                        )
                        .multilineTextAlignment(.trailing)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }

                    HStack(spacing: 12) {
                        Button {
                            Task {
                                await runShortcutTest(turnOn: false)
                            }
                        } label: {
                            Label("Test On", systemImage: "airplane")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isTestingShortcut)

                        Button {
                            Task {
                                await runShortcutTest(turnOn: true)
                            }
                        } label: {
                            Label("Test Off", systemImage: "antenna.radiowaves.left.and.right")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isTestingShortcut)

                        Spacer()

                        Button {
                            Task {
                                _ = await tunnelVPNMonitor.openShortcutsApp()
                            }
                        } label: {
                            Label("Shortcuts", systemImage: "square.stack.3d.up")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let shortcutTestMessage {
                        Text(shortcutTestMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if tunnelVPNMonitor.turnOffDataShortcutName != TunnelVPNMonitor.defaultTurnOffDataShortcut
                        || tunnelVPNMonitor.turnOnDataShortcutName != TunnelVPNMonitor.defaultTurnOnDataShortcut {
                        Button("Reset Shortcut Names (AirplaneOn / AirplaneOff)") {
                            tunnelVPNMonitor.resetCellularShortcutDefaults()
                        }
                    }

                    DisclosureGroup("How to Set Up Shortcuts", isExpanded: $showShortcutSetupGuide) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("1. Open Apple Shortcuts and create a shortcut named **\(tunnelVPNMonitor.effectiveTurnOffDataShortcutName)** with one action: **Set Airplane Mode → Turn On**.")
                            Text("2. Create a second shortcut named **\(tunnelVPNMonitor.effectiveTurnOnDataShortcutName)** with one action: **Set Airplane Mode → Turn Off**.")
                            Text("3. Turning off Cellular Data alone is not enough on iOS because VoLTE/IMS radio interfaces remain active and trigger Connection Refused (os error 61). If a shortcut isn't found, SideCove falls back to the Manual Airplane Mode prompt automatically.")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                    }
                }
            }
        } header: {
            Text("Cellular Data Sideloading & Refreshing")
        } footer: {
            Text("iOS's remotepairingdeviced refuses loopback connections (os error 61) whenever cellular radios are active without Wi-Fi (the same iOS limit BariStore works around). SideCove completes all Apple sign-in, downloads, and IPA signing over Cellular first, then briefly uses Airplane Mode while your Loopback VPN (LocalDevVPN, StosVPN, or Clash Mi) carries the local install/refresh.")
        }
    }

    private var companionAppsSection: some View {
        Section {
            Button {
                Task {
                    await openCompanionApp(.localDevVPN)
                }
            } label: {
                Label(
                    tunnelVPNMonitor.status.isLoopbackConnected ? "Open LocalDevVPN" : "Enable LocalDevVPN",
                    systemImage: "bolt.shield.fill"
                )
            }

            Button {
                Task {
                    await openCompanionApp(.stosVPN)
                }
            } label: {
                Label("Open StosVPN", systemImage: "network.badge.shield.half.filled")
            }

            if let launchErrorMessage {
                Text(launchErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("External Tunnel Apps")
        } footer: {
            Text("Enabling LocalDevVPN invokes localdevvpn://enable and returns automatically to SideCove once connected. WireGuard loopback, Clash Mi, and Surge IP Rewrite are also detected automatically.")
        }
    }

    private var endpointProbeSection: some View {
        Section {
            LabeledContent("Device Peer IP") {
                TextField(TunnelVPNMonitor.defaultPeerHost, text: $hostInput)
                    .multilineTextAlignment(.trailing)
                    .font(.subheadline.monospaced())
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            LabeledContent("RemotePairing Port") {
                TextField(String(TunnelVPNMonitor.defaultPeerPort), text: $portInput)
                    .multilineTextAlignment(.trailing)
                    .font(.subheadline.monospaced())
                    .keyboardType(.numberPad)
            }

            if let endpointError {
                Text(endpointError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if hasUnsavedEndpointChanges {
                Button("Save Endpoint Settings") {
                    applyEndpointInputs()
                }
            }

            Button {
                if hasUnsavedEndpointChanges {
                    guard applyEndpointInputs() else { return }
                }
                Task {
                    await tunnelVPNMonitor.probePeerEndpoint()
                }
            } label: {
                HStack {
                    Label("Test Loopback Endpoint", systemImage: "antenna.radiowaves.left.and.right")
                    if isProbing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isProbing)

            probeResultRow

            if tunnelVPNMonitor.peerHost != TunnelVPNMonitor.defaultPeerHost
                || tunnelVPNMonitor.peerPort != TunnelVPNMonitor.defaultPeerPort {
                Button("Reset to Defaults (10.7.0.1:49152)") {
                    tunnelVPNMonitor.resetEndpointDefaults()
                    syncEndpointInputs()
                    endpointError = nil
                }
            }
        } header: {
            Text("Loopback Endpoint Probe")
        } footer: {
            Text("Sends a short TCP check to \(tunnelVPNMonitor.peerHost):\(tunnelVPNMonitor.peerPort) to verify packets reflect back to this device over the tunnel.")
        }
    }

    @ViewBuilder
    private var probeResultRow: some View {
        switch tunnelVPNMonitor.probeResult {
        case .idle:
            EmptyView()
        case .probing:
            LabeledContent("Probe Result", value: "Testing…")
        case .reachable(let host, let port, let latencyMs):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Endpoint Reachable (\(latencyMs) ms)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                    Text("Connected to \(host):\(port) over the loopback tunnel.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        case .tunnelReflectedPortClosed(let host, let port, let latencyMs):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tunnel Reflected — Port Closed (\(latencyMs) ms)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.blue)
                    Text("\(host) reflected packets back to this device, but port \(port) refused the connection. RemotePairing may be listening on another port.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "arrow.trianglehead.2.counterclockwise.rotate.90")
                    .foregroundStyle(.blue)
            }
        case .unreachable(let host, let port, let reason):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Endpoint Unreachable")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.orange)
                    Text("Could not reach \(host):\(port) — \(reason)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private var detectedInterfacesSection: some View {
        Section {
            ForEach(tunnelVPNMonitor.activeTunnels) { tunnel in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(tunnel.name)
                            .font(.subheadline.weight(.semibold).monospaced())
                        Text(tunnel.inferredProfileName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if tunnel.matchesLoopbackRange {
                            Text("Loopback")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.15), in: Capsule())
                                .foregroundStyle(.green)
                        }
                    }

                    Text("IPv4: \(tunnel.cidrDisplay)\(tunnel.isPointToPoint ? " (Point-to-Point)" : "")")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)

                    if !tunnel.ipv6Addresses.isEmpty {
                        Text("IPv6: \(tunnel.ipv6Addresses.joined(separator: ", "))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Active Tunnel Interfaces")
        }
    }

    // MARK: - Helpers

    private func runShortcutTest(turnOn: Bool) async {
        isTestingShortcut = true
        shortcutTestMessage = nil
        let result = await tunnelVPNMonitor.testCellularShortcut(turnOn: turnOn)
        shortcutTestMessage = result
        isTestingShortcut = false
    }

    private func openCompanionApp(_ app: CompanionTunnelApp) async {
        launchErrorMessage = nil
        let opened = await tunnelVPNMonitor.openCompanionApp(app)
        if !opened {
            launchErrorMessage = "\(app.displayName) could not be opened. Make sure it is installed, or enable your loopback VPN manually."
        }
    }

    private func syncEndpointInputs() {
        hostInput = tunnelVPNMonitor.peerHost
        portInput = String(tunnelVPNMonitor.peerPort)
    }

    @discardableResult
    private func applyEndpointInputs() -> Bool {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)

        guard TunnelInterfaceScanner.parseIPv4(trimmedHost) != nil else {
            endpointError = "Enter a valid IPv4 address (for example, 10.7.0.1)."
            return false
        }

        guard let parsedPort = UInt16(trimmedPort), parsedPort > 0 else {
            endpointError = "Enter a valid TCP port between 1 and 65535."
            return false
        }

        endpointError = nil
        tunnelVPNMonitor.peerHost = trimmedHost
        tunnelVPNMonitor.peerPort = parsedPort
        return true
    }
}

#Preview("Connected (LocalDevVPN)") {
    NavigationStack {
        TunnelVPNSettingsView()
    }
    .environment(
        TunnelVPNMonitor(
            autoStart: false,
            inMemory: true,
            initialStatus: .connected(
                TunnelInterfaceInfo(
                    name: "utun4",
                    ipv4Address: "10.7.1.1",
                    netmask: "255.255.255.255",
                    prefixLength: 32,
                    isPointToPoint: true,
                    ipv6Addresses: ["fe80::1"],
                    matchesLoopbackRange: true
                )
            )
        )
    )
}

#Preview("Disconnected") {
    NavigationStack {
        TunnelVPNSettingsView()
    }
    .environment(TunnelVPNMonitor(autoStart: false, inMemory: true, initialStatus: .disconnected))
}
