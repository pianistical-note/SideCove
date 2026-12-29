//
//  JITView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SideCoveJITCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct JITView: View {
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(JITCoordinator.self) private var jitCoordinator

    @State private var isShowingAttachPIDSheet = false
    @State private var isShowingScriptImporter = false
    @State private var isLogsExpanded = false
    @State private var hasPerformedInitialScan = false

    var body: some View {
        NavigationStack {
            List {
                if let session = jitCoordinator.activeSession {
                    activeSessionSection(session)
                }

                if let errorMessage = jitCoordinator.lastErrorMessage {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(errorMessage)
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                            }
                            Spacer(minLength: 4)
                            Button {
                                jitCoordinator.lastErrorMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if let statusMessage = jitCoordinator.lastStatusMessage {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(statusMessage)
                                .font(.footnote)
                            Spacer(minLength: 4)
                            Button {
                                jitCoordinator.lastStatusMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                targetAppsSection

                connectionAndDDISection

                configurationSection
            }
            .navigationTitle("JIT")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isShowingAttachPIDSheet = true
                    } label: {
                        Label("Attach PID", systemImage: "number.square")
                    }
                    .disabled(!pairingStore.isPaired)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await refreshAll()
                        }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(jitCoordinator.isLoadingApps || jitCoordinator.isBusyWithDDI)
                }
            }
            .refreshable {
                await refreshAll()
            }
            .task {
                guard !hasPerformedInitialScan else { return }
                hasPerformedInitialScan = true
                if pairingStore.isPaired && tunnelVPNMonitor.status.hasAnyTunnelInterface {
                    await refreshAll()
                }
            }
            .sheet(isPresented: $isShowingAttachPIDSheet) {
                JITAttachPIDSheet()
            }
            .fileImporter(
                isPresented: $isShowingScriptImporter,
                allowedContentTypes: [
                    UTType(filenameExtension: "js") ?? .javaScript,
                    .plainText
                ],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        let imported = try jitCoordinator.importCustomScript(from: url)
                        jitCoordinator.defaultScriptID = imported
                    } catch {
                        jitCoordinator.lastErrorMessage = error.localizedDescription
                    }
                case .failure(let error):
                    jitCoordinator.lastErrorMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Active Session Section

    @ViewBuilder
    private func activeSessionSection(_ session: JITActiveSession) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if session.isRunning {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "bolt.circle.fill")
                            .foregroundStyle(.green)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.targetName)
                            .font(.headline)
                        Text(session.stage.displayText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if let pid = session.pid {
                        Text("PID \(pid)")
                            .font(.caption.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                    }
                }

                HStack {
                    Label(session.scriptName, systemImage: "doc.text")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if session.isRunning {
                        Button(role: .destructive) {
                            jitCoordinator.stopActiveSession()
                        } label: {
                            Label("Stop & Detach", systemImage: "stop.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button("Dismiss") {
                            jitCoordinator.clearFinishedSession()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if !session.logs.isEmpty {
                    DisclosureGroup("Session Log (\(session.logs.count))", isExpanded: $isLogsExpanded) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(session.logs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.top, 4)
                        }
                        .frame(maxHeight: 160)
                    }
                    .font(.caption)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text(session.isRunning ? "Active Session" : "Last Session")
        }
    }

    // MARK: - Target Apps Section

    private var targetAppsSection: some View {
        Section {
            if jitCoordinator.isLoadingApps && jitCoordinator.debuggableApps.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Scanning installed debuggable apps…")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if jitCoordinator.debuggableApps.isEmpty {
                ContentUnavailableView {
                    Label("No JIT-Eligible Apps", systemImage: "bolt.fill")
                } description: {
                    Text(emptyAppsDescription)
                } actions: {
                    if pairingStore.isPaired {
                        Button("Scan Apps") {
                            Task {
                                await jitCoordinator.refreshDebuggableApps(
                                    tunnelVPNMonitor: tunnelVPNMonitor,
                                    pairingStore: pairingStore
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                ForEach(jitCoordinator.debuggableApps) { app in
                    JITTargetAppRow(
                        app: app,
                        assignedScriptID: jitCoordinator.assignedScriptID(forBundleID: app.bundleIdentifier),
                        isActive: jitCoordinator.activeSession?.isRunning == true
                            && jitCoordinator.activeSession?.bundleID == app.bundleIdentifier
                    ) {
                        jitCoordinator.enableJIT(
                            for: app,
                            tunnelVPNMonitor: tunnelVPNMonitor,
                            pairingStore: pairingStore
                        )
                    }
                    .contextMenu {
                        Button {
                            jitCoordinator.enableJIT(
                                for: app,
                                tunnelVPNMonitor: tunnelVPNMonitor,
                                pairingStore: pairingStore
                            )
                        } label: {
                            Label("Enable JIT", systemImage: "bolt.fill")
                        }

                        Button {
                            Task {
                                await jitCoordinator.launchAppWithoutJIT(
                                    bundleID: app.bundleIdentifier,
                                    tunnelVPNMonitor: tunnelVPNMonitor,
                                    pairingStore: pairingStore
                                )
                            }
                        } label: {
                            Label("Launch Without JIT", systemImage: "play.fill")
                        }

                        Menu {
                            Button {
                                jitCoordinator.setScriptOverride(nil, forBundleID: app.bundleIdentifier)
                            } label: {
                                let isDefault = jitCoordinator.assignedScriptID(forBundleID: app.bundleIdentifier) == nil
                                Label("Use Default (\(jitCoordinator.defaultScriptID))", systemImage: isDefault ? "checkmark" : "")
                            }

                            Divider()

                            ForEach(jitCoordinator.availableScriptIDs, id: \.self) { scriptID in
                                Button {
                                    jitCoordinator.setScriptOverride(scriptID, forBundleID: app.bundleIdentifier)
                                } label: {
                                    let selected = jitCoordinator.assignedScriptID(forBundleID: app.bundleIdentifier) == scriptID
                                    Label(scriptID, systemImage: selected ? "checkmark" : "")
                                }
                            }
                        } label: {
                            Label("Assign Script", systemImage: "doc.text")
                        }
                    }
                }
            }
        } header: {
            Text("Target Apps")
        } footer: {
            if !jitCoordinator.debuggableApps.isEmpty {
                Text("Tap an app to launch and enable JIT. Long-press to assign a per-app TXM script or launch normally.")
            }
        }
    }

    private var emptyAppsDescription: String {
        if !pairingStore.isPaired {
            return "Pair this device in Settings → Remote Pairing and connect your Loopback VPN to list sideloaded apps signed with get-task-allow."
        }
        if !tunnelVPNMonitor.status.hasAnyTunnelInterface {
            return "Connect LocalDevVPN, StosVPN, or a loopback VPN, then pull to refresh to list apps signed with get-task-allow."
        }
        return "Sideloaded apps signed with get-task-allow will appear here for one-tap JIT activation."
    }

    // MARK: - Connection & DDI Section

    private var connectionAndDDISection: some View {
        Section {
            NavigationLink {
                TunnelVPNSettingsView()
            } label: {
                LabeledContent("Loopback VPN") {
                    TunnelVPNStatusBadge(status: tunnelVPNMonitor.status)
                }
            }

            NavigationLink {
                RPPairingSettingsView()
            } label: {
                LabeledContent("RPPairing Tunnel") {
                    RPPairingStatusBadge(status: pairingStore.badgeStatus)
                }
            }

            LabeledContent("Developer Disk Image") {
                HStack(spacing: 6) {
                    if jitCoordinator.isBusyWithDDI || jitCoordinator.ddiStatus == .checking {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(jitCoordinator.ddiStatus.shortLabel)
                        .foregroundStyle(ddiStatusColor)
                }
            }

            LabeledContent("Hardware TXM") {
                Text(jitCoordinator.txmStatus.displayName)
                    .foregroundStyle(jitCoordinator.txmStatus == .present ? .orange : .secondary)
            }

            if !jitCoordinator.ddiStatus.isMounted {
                Button {
                    Task {
                        await jitCoordinator.prepareDDI(
                            tunnelVPNMonitor: tunnelVPNMonitor,
                            pairingStore: pairingStore
                        )
                    }
                } label: {
                    Label("Mount Developer Disk Image", systemImage: "opticaldiscdrive")
                }
                .disabled(!pairingStore.isPaired || jitCoordinator.isBusyWithDDI)
            }

            Button(role: .destructive) {
                jitCoordinator.resetDDICache()
            } label: {
                Label("Clear Cached DDI Files", systemImage: "trash")
            }
            .disabled(jitCoordinator.isBusyWithDDI)
        } header: {
            Text("Connection & Disk Image")
        } footer: {
            Text("Automatically selects Cryptex DDI on iOS 26.4+ or Personalized DDI on iOS 17–26.3 using SideCove's Remote Pairing credentials.")
        }
    }

    private var ddiStatusColor: Color {
        switch jitCoordinator.ddiStatus {
        case .mounted:
            return .green
        case .downloading, .mounting, .checking:
            return .blue
        case .failed, .unreachable:
            return .orange
        case .notMounted, .unknown:
            return .secondary
        }
    }

    // MARK: - Configuration Section

    @ViewBuilder
    private var configurationSection: some View {
        @Bindable var coordinator = jitCoordinator
        Section {
            Picker("Default Script", selection: $coordinator.defaultScriptID) {
                ForEach(jitCoordinator.availableScriptIDs, id: \.self) { scriptID in
                    Text(scriptDisplayLabel(scriptID)).tag(scriptID)
                }
            }

            Picker("TXM Mode", selection: $coordinator.txmOverride) {
                ForEach(TXMOverrideMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Toggle("Confirm External URL Requests", isOn: $coordinator.confirmExternalRequests)

            Toggle("Background Audio Keep-Alive", isOn: $coordinator.keepAliveAudioEnabled)

            Button {
                isShowingScriptImporter = true
            } label: {
                Label("Import Custom Script (.js)", systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("TXM & Signal Configuration")
        } footer: {
            Text("SideCove accepts stikdebug://, stikjit://, and sidecove:// URL requests (enable-jit, launch-app, kill-process) from external apps and emulators.")
        }

        if !jitCoordinator.customScriptNames.isEmpty {
            Section("Imported Scripts") {
                ForEach(jitCoordinator.customScriptNames, id: \.self) { name in
                    HStack {
                        Label(name, systemImage: "doc.text")
                        Spacer()
                        if jitCoordinator.defaultScriptID == name {
                            Text("Default")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    for idx in offsets {
                        let name = jitCoordinator.customScriptNames[idx]
                        jitCoordinator.deleteCustomScript(named: name)
                    }
                }
            }
        }
    }

    private func scriptDisplayLabel(_ id: String) -> String {
        switch id {
        case JITCoordinator.universalScriptID:
            return "universal.js (TXM)"
        case JITCoordinator.legacyScriptID:
            return "legacy.js (Legacy)"
        default:
            return id
        }
    }

    private func refreshAll() async {
        await jitCoordinator.refreshDDIStatus(
            tunnelVPNMonitor: tunnelVPNMonitor,
            pairingStore: pairingStore
        )
        await jitCoordinator.refreshDebuggableApps(
            tunnelVPNMonitor: tunnelVPNMonitor,
            pairingStore: pairingStore
        )
    }
}

// MARK: - Target App Row

private struct JITTargetAppRow: View {
    let app: JITDebuggableApp
    let assignedScriptID: String?
    let isActive: Bool
    let onEnable: () -> Void

    var body: some View {
        Button(action: onEnable) {
            HStack(spacing: 12) {
                appIconView
                    .frame(width: 42, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(app.bundleIdentifier)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let assignedScriptID {
                        Text(assignedScriptID)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.blue)
                    }
                }

                Spacer()

                if isActive {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var appIconView: some View {
        if let data = app.iconPNGData, let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                Color.accentColor.opacity(0.15)
                Image(systemName: "app.fill")
                    .foregroundStyle(Color.accentColor)
            }
        }
    }
}

// MARK: - Attach by PID / Running Process Picker Sheet

private struct JITAttachPIDSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(JITCoordinator.self) private var jitCoordinator

    @State private var manualPIDText = ""
    @State private var searchText = ""

    private var filteredProcesses: [JITRunningProcess] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return jitCoordinator.runningProcesses }
        return jitCoordinator.runningProcesses.filter {
            $0.processName.localizedCaseInsensitiveContains(query)
                || $0.executablePath.localizedCaseInsensitiveContains(query)
                || String($0.pid).contains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Manual PID") {
                    HStack {
                        TextField("Process ID (e.g. 1234)", text: $manualPIDText)
                            .keyboardType(.numberPad)
                        Button("Attach") {
                            if let pid = Int32(manualPIDText.trimmingCharacters(in: .whitespacesAndNewlines)),
                               pid > 0 {
                                jitCoordinator.enableJIT(
                                    pid: pid,
                                    tunnelVPNMonitor: tunnelVPNMonitor,
                                    pairingStore: pairingStore
                                )
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled((Int32(manualPIDText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) <= 0)
                    }
                }

                Section("Running Processes") {
                    if jitCoordinator.isLoadingProcesses && jitCoordinator.runningProcesses.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading processes…")
                                .foregroundStyle(.secondary)
                        }
                    } else if filteredProcesses.isEmpty {
                        Text("No matching processes found.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredProcesses) { proc in
                            Button {
                                jitCoordinator.enableJIT(
                                    pid: proc.pid,
                                    displayName: proc.processName,
                                    tunnelVPNMonitor: tunnelVPNMonitor,
                                    pairingStore: pairingStore
                                )
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(proc.processName)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        Text(proc.executablePath)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    Text("\(proc.pid)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Filter processes")
            .navigationTitle("Attach to Process")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await jitCoordinator.refreshRunningProcesses(
                                tunnelVPNMonitor: tunnelVPNMonitor,
                                pairingStore: pairingStore
                            )
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(jitCoordinator.isLoadingProcesses)
                }
            }
            .task {
                await jitCoordinator.refreshRunningProcesses(
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                )
            }
        }
    }
}

#Preview {
    JITView()
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
        .environment(RPPairingStore(inMemory: true))
        .environment(JITCoordinator(inMemory: true))
}
