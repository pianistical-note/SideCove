//
//  ContainerView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContainerView: View {
    private struct ContainerAppUpdate: Identifiable {
        let containerApp: ContainerAppRecord
        let match: SourceAppUpdateMatch

        var id: UUID { containerApp.id }
    }

    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(ContainerStore.self) private var containerStore
    @Environment(SigningStore.self) private var signingStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(JITCoordinator.self) private var jitCoordinator

    @State private var isShowingIPAImporter = false
    @State private var appPendingDelete: ContainerAppRecord?
    @State private var iconExportTarget: ShortcutIconTarget?

    private var availableUpdates: [ContainerAppUpdate] {
        containerStore.apps.compactMap { app in
            guard let match = sourceStore.availableUpdate(
                forBundleIdentifier: app.bundleIdentifier,
                currentVersion: app.version
            ) else {
                return nil
            }
            return ContainerAppUpdate(containerApp: app, match: match)
        }
    }

    private static var ipaContentTypes: [UTType] {
        var types: [UTType] = []
        if let ipa = UTType(filenameExtension: "ipa") {
            types.append(ipa)
        }
        types.append(.archive)
        types.append(.data)
        return types
    }

    var body: some View {
        NavigationStack {
            List {
                if let download = containerStore.activeDownload {
                    activeSourceDownloadSection(download)
                } else if containerStore.isBusy {
                    activeOperationSection
                }

                if !availableUpdates.isEmpty {
                    updatesSection
                }

                Section {
                    if containerStore.apps.isEmpty && !containerStore.isBusy && containerStore.activeDownload == nil {
                        ContentUnavailableView {
                            Label("No Contained Apps", systemImage: "shippingbox")
                        } description: {
                            Text("Import an IPA from Files or tap Container on any app in Today to patch and install it into On My iPhone/SideCove.")
                        } actions: {
                            Button("Import IPA") {
                                requestIPAImport()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(containerStore.apps) { app in
                            ContainerAppRow(
                                app: app,
                                isLaunching: containerStore.launchingAppID == app.id,
                                isDisabled: containerStore.isBusy
                                    || containerStore.launchingAppID != nil
                                    || containerStore.activeDownload != nil
                            ) {
                                containerStore.requestLaunchApp(
                                    id: app.id,
                                    signingStore: signingStore,
                                    pairingStore: pairingStore,
                                    tunnelVPNMonitor: tunnelVPNMonitor,
                                    jitCoordinator: jitCoordinator
                                )
                            }
                            .contextMenu {
                                    Button {
                                        containerStore.requestLaunchApp(
                                            id: app.id,
                                            signingStore: signingStore,
                                            pairingStore: pairingStore,
                                            tunnelVPNMonitor: tunnelVPNMonitor,
                                            jitCoordinator: jitCoordinator,
                                            overrideEnableJIT: true
                                        )
                                    } label: {
                                        Label("Run with JIT", systemImage: "bolt.fill")
                                    }

                                    Button {
                                        containerStore.setJITOnLaunch(
                                            !app.configuration.enableJITOnLaunch,
                                            for: app.id
                                        )
                                    } label: {
                                        Label(
                                            app.configuration.enableJITOnLaunch
                                                ? "Disable JIT on Launch"
                                                : "Enable JIT on Launch",
                                            systemImage: app.configuration.enableJITOnLaunch
                                                ? "bolt.slash"
                                                : "bolt.badge.checkmark"
                                        )
                                    }

                                    Menu {
                                        Button {
                                            containerStore.setJITScript(nil, for: app.id)
                                        } label: {
                                            let isDefault = app.configuration.jitScriptName == nil
                                            Label(
                                                "Use Default (\(jitCoordinator.defaultScriptID))",
                                                systemImage: isDefault ? "checkmark" : ""
                                            )
                                        }

                                        Divider()

                                        ForEach(jitCoordinator.availableScriptIDs, id: \.self) { scriptID in
                                            Button {
                                                containerStore.setJITScript(scriptID, for: app.id)
                                            } label: {
                                                let selected = app.configuration.jitScriptName == scriptID
                                                Label(scriptID, systemImage: selected ? "checkmark" : "")
                                            }
                                        }
                                    } label: {
                                        Label("JIT Script", systemImage: "doc.text")
                                    }

                                    Divider()

                                    Button {
                                        containerStore.resolveSigningIdentity(
                                            targetName: app.displayName,
                                            preferredIdentity: app.configuration.effectivePreferredSigningIdentity,
                                            forcePickerWhenMultiple: true,
                                            signingStore: signingStore
                                        ) { signingIdentity in
                                            Task {
                                                await resignApp(app, signingIdentity: signingIdentity)
                                            }
                                        }
                                    } label: {
                                        Label("Re-sign (JIT-Less)", systemImage: "checkmark.seal")
                                    }

                                    Button {
                                        Task {
                                            await repatchApp(app)
                                        }
                                    } label: {
                                        Label("Re-patch Mach-O", systemImage: "wrench.and.screwdriver")
                                    }

                                    Divider()

                                    if app.configuration.dataIsolationMode == .strictContainer,
                                       app.dataProfiles.count > 1 {
                                        Menu {
                                            ForEach(app.dataProfiles) { profile in
                                                Button {
                                                    openDataFolder(for: app, profileID: profile.id)
                                                } label: {
                                                    let isActive = app.activeDataProfile?.id == profile.id
                                                    Label(profile.name, systemImage: isActive ? "checkmark" : "folder")
                                                }
                                            }
                                        } label: {
                                            Label("Open Data Folder", systemImage: "folder")
                                        }
                                    } else {
                                        Button {
                                            openDataFolder(for: app)
                                        } label: {
                                            Label("Open Data Folder", systemImage: "folder")
                                        }
                                    }

                                    Button {
                                        Task {
                                            await clearCaches(for: app)
                                        }
                                    } label: {
                                        Label("Clear Caches", systemImage: "sparkles")
                                    }

                                    Button {
                                        iconExportTarget = .containerApp(app)
                                    } label: {
                                        Label("Export Shortcut Icon…", systemImage: "square.and.arrow.up")
                                    }

                                    Divider()

                                    Button(role: .destructive) {
                                        appPendingDelete = app
                                    } label: {
                                        Label("Remove from Container", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        appPendingDelete = app
                                    } label: {
                                        Label("Remove", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }
            .navigationTitle("Container")
            .refreshable {
                await containerStore.refreshLibrary()
                await sourceStore.refreshAll()
            }
            .task {
                await containerStore.refreshLibrary()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            iconExportTarget = .sideCoveHost
                        } label: {
                            Label("Export SideCove Icon (Exit Container)…", systemImage: "arrow.uturn.backward.circle")
                        }

                        if !containerStore.apps.isEmpty {
                            Menu {
                                ForEach(containerStore.apps) { app in
                                    Button(app.displayName) {
                                        iconExportTarget = .containerApp(app)
                                    }
                                }
                            } label: {
                                Label("Export App Shortcut Icon", systemImage: "app.badge")
                            }
                        }

                        Divider()

                        Button {
                            if let url = URL(string: "shortcuts://") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("Open Shortcuts App", systemImage: "square.2.layers.3d")
                        }
                    } label: {
                        Image(systemName: "square.2.layers.3d")
                    }
                    .accessibilityLabel("Shortcuts & Icons")

                    Button {
                        requestIPAImport()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(
                        containerStore.isBusy
                            || containerStore.launchingAppID != nil
                            || containerStore.activeDownload != nil
                    )
                    .accessibilityLabel("Import IPA to Container")
                }
            }
            .sheet(item: $iconExportTarget) { target in
                ShortcutIconExportSheet(target: target)
            }
            .fileImporter(
                isPresented: $isShowingIPAImporter,
                allowedContentTypes: Self.ipaContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleIPAImport(result)
            }
            .confirmationDialog(
                "Remove \(appPendingDelete?.displayName ?? "App")?",
                isPresented: Binding(
                    get: { appPendingDelete != nil },
                    set: { if !$0 { appPendingDelete = nil } }
                ),
                titleVisibility: .visible,
                presenting: appPendingDelete
            ) { app in
                Button("Remove App & Data", role: .destructive) {
                    containerStore.uninstallApp(id: app.id, deleteDataProfiles: true)
                    appPendingDelete = nil
                }
                Button("Remove App Only (Keep Data)") {
                    containerStore.uninstallApp(id: app.id, deleteDataProfiles: false)
                    appPendingDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    appPendingDelete = nil
                }
            } message: { app in
                Text("Choose whether to also delete \(app.displayName)'s isolated data profiles and Keychain entries.")
            }
        }
    }

    // MARK: - Updates & Activity Sections

    private var updatesSection: some View {
        Section {
            ForEach(availableUpdates) { update in
                let activeDownload = containerStore.activeDownload(
                    for: update.match.sourceApp,
                    version: update.match.targetVersion
                )
                ContainerAppUpdateRow(
                    containerApp: update.containerApp,
                    match: update.match,
                    activeDownload: activeDownload,
                    isDisabled: activeDownload == nil && (
                        containerStore.isBusy
                            || containerStore.launchingAppID != nil
                            || containerStore.activeDownload != nil
                    )
                ) {
                    containerStore.requestInstallFromSource(
                        app: update.match.sourceApp,
                        version: update.match.targetVersion,
                        signingStore: signingStore,
                        pairingStore: pairingStore
                    )
                }
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)

                Text("Updates")

                Spacer()

                Text("\(availableUpdates.count) Available")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Activity Sections

    private func activeSourceDownloadSection(_ download: ActiveContainerDownload) -> some View {
        Section("Installing from Source") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(download.appName)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        containerStore.cancelSourceInstall()
                    }
                    .font(.caption.weight(.semibold))
                }

                if download.isProcessing {
                    ProgressView(
                        value: containerStore.currentProgress?.fractionCompleted
                    )
                    Text(containerStore.currentProgress?.detail ?? download.statusLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView(value: download.progress)
                    Text("Downloading IPA… \(Int(download.progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var activeOperationSection: some View {
        Section(containerStore.launchingAppID != nil ? "Preparing Launch" : "Importing IPA") {
            VStack(alignment: .leading, spacing: 8) {
                Text(containerStore.currentProgress?.stage ?? "Processing…")
                    .font(.headline)

                if let fraction = containerStore.currentProgress?.fractionCompleted {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }

                if let detail = containerStore.currentProgress?.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Actions

    private func requestIPAImport() {
        let availableOptions = ContainerSigningEngine.availableSigningOptions(in: signingStore)
        if availableOptions.isEmpty {
            containerStore.resolveSigningIdentity(
                targetName: "IPA",
                forcePickerWhenMultiple: true,
                signingStore: signingStore
            ) { _ in
                isShowingIPAImporter = true
            }
        } else {
            isShowingIPAImporter = true
        }
    }

    private func handleIPAImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let targetName = url.deletingPathExtension().lastPathComponent
            containerStore.resolveSigningIdentity(
                targetName: targetName,
                forcePickerWhenMultiple: true,
                signingStore: signingStore
            ) { signingIdentity in
                Task {
                    do {
                        let installed = try await containerStore.installIPA(
                            from: url,
                            sourceName: "Imported IPA",
                            signingStore: signingStore,
                            pairingStore: pairingStore,
                            signingIdentity: signingIdentity
                        )
                        let statusDetail = installed.signingStamp != nil
                            ? "Patched and JIT-less signed in On My iPhone/SideCove/Applications."
                            : "Patched and saved to On My iPhone/SideCove/Applications."
                        containerStore.activeAlert = ContainerAlertMessage(
                            title: "Imported into Container",
                            message: "\(installed.displayName) (v\(installed.version)) is ready. \(statusDetail)"
                        )
                    } catch {
                        containerStore.activeAlert = ContainerAlertMessage(
                            title: "Import Failed",
                            message: error.localizedDescription
                        )
                    }
                }
            }

        case .failure(let error):
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Import Failed",
                message: error.localizedDescription
            )
        }
    }

    private func resignApp(_ app: ContainerAppRecord, signingIdentity: SigningIdentityChoice) async {
        do {
            let outcome = try await containerStore.signApp(
                id: app.id,
                using: signingStore,
                pairingStore: pairingStore,
                signingIdentity: signingIdentity,
                forceResign: true
            )
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Signed for Container",
                message: "\(app.displayName) was JIT-less signed with \(outcome.stamp.identityDisplayName)."
            )
        } catch {
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Signing Failed",
                message: error.localizedDescription
            )
        }
    }

    private func repatchApp(_ app: ContainerAppRecord) async {
        do {
            _ = try await containerStore.patchApp(id: app.id)
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Mach-O Patched",
                message: "\(app.displayName) was re-patched for container execution."
            )
        } catch {
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Patch Failed",
                message: error.localizedDescription
            )
        }
    }

    private func clearCaches(for app: ContainerAppRecord) async {
        do {
            let reclaimed = try await containerStore.clearAppCaches(for: app.id)
            let message = reclaimed > 0
                ? "Freed \(StorageFormatter.format(reclaimed)) of cached files for \(app.displayName). Your logins, preferences, and app data were preserved."
                : "\(app.displayName) caches were cleared. Your logins, preferences, and app data were preserved."
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Caches Cleared",
                message: message
            )
        } catch {
            containerStore.activeAlert = ContainerAlertMessage(
                title: "Failed to Clear Caches",
                message: error.localizedDescription
            )
        }
    }

    private func openDataFolder(for app: ContainerAppRecord, profileID: UUID? = nil) {
        Task {
            do {
                let folderURL = try containerStore.resolveDataFolderURL(for: app.id, profileID: profileID)
                guard let filesURL = ContainerStorage.filesAppURL(for: folderURL) else {
                    containerStore.activeAlert = ContainerAlertMessage(
                        title: "Unable to Open Folder",
                        message: "Could not create a Files app link for \(app.displayName)'s data folder."
                    )
                    return
                }

                let opened = await UIApplication.shared.open(filesURL)
                if !opened {
                    let relativeLocation = app.configuration.dataIsolationMode == .sharedHostDocuments
                        ? "On My iPhone/SideCove"
                        : "On My iPhone/SideCove/Data/Application/\(folderURL.lastPathComponent)"
                    containerStore.activeAlert = ContainerAlertMessage(
                        title: "Files App Unavailable",
                        message: "Could not open the Files app. You can find \(app.displayName)'s data in \(relativeLocation)."
                    )
                }
            } catch {
                containerStore.activeAlert = ContainerAlertMessage(
                    title: "Unable to Open Folder",
                    message: error.localizedDescription
                )
            }
        }
    }
}

// MARK: - Contained App Update Row

private struct ContainerAppUpdateRow: View {
    let containerApp: ContainerAppRecord
    let match: SourceAppUpdateMatch
    let activeDownload: ActiveContainerDownload?
    let isDisabled: Bool
    let onUpdate: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ContainerAppIconView(
                appID: containerApp.id,
                fallbackURL: match.sourceApp.iconURL,
                fallbackTint: match.sourceApp.tintColor
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(containerApp.displayName)
                    .font(.headline)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text("v\(match.currentVersion) → v\(match.availableVersion)")
                    if !match.targetVersion.sourceName.isEmpty {
                        Text("•")
                        Text(match.targetVersion.sourceName)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onUpdate) {
                Group {
                    if let activeDownload {
                        CircularDownloadProgressView(
                            progress: activeDownload.progress,
                            isIndeterminate: activeDownload.isProcessing || activeDownload.progress <= 0.005,
                            tint: .white,
                            trackColor: .white.opacity(0.32),
                            size: 16,
                            lineWidth: 2
                        )
                    } else {
                        Text("Update")
                            .font(.subheadline.weight(.bold))
                    }
                }
                .frame(minWidth: 64, minHeight: 20)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(isDisabled)
            .accessibilityLabel(
                activeDownload != nil
                    ? "Cancel updating \(containerApp.displayName)"
                    : "Update \(containerApp.displayName) to version \(match.availableVersion)"
            )
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Contained App Row

private struct ContainerAppRow: View {
    let app: ContainerAppRecord
    let isLaunching: Bool
    let isDisabled: Bool
    let onRun: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ContainerAppIconView(appID: app.id)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(app.displayName)
                        .font(.headline)
                        .lineLimit(1)

                    if app.configuration.enableJITOnLaunch {
                        Image(systemName: "bolt.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("JIT Enabled")
                    }
                }

                Text(app.bundleIdentifier)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onRun) {
                Group {
                    if isLaunching {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("RUN")
                            .font(.subheadline.weight(.bold))
                    }
                }
                .frame(minWidth: 52, minHeight: 20)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(isDisabled)
        }
        .padding(.vertical, 4)
    }
}

private struct ContainerAppIconView: View {
    let appID: UUID
    var fallbackURL: URL? = nil
    var fallbackTint: Color = .accentColor

    private var iconImage: UIImage? {
        guard let url = ContainerStorage.iconFileURL(for: appID) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    var body: some View {
        if let iconImage {
            Image(uiImage: iconImage)
                .resizable()
                .scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
                }
        } else if let fallbackURL {
            RemoteAppIconView(
                url: fallbackURL,
                tintColor: fallbackTint,
                size: 52,
                cornerRadius: 12
            )
        } else {
            ZStack {
                Color.accentColor.opacity(0.15)
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
            }
        }
    }
}

#Preview {
    ContainerView()
        .environment(AltSourceStore(inMemory: true))
        .environment(ContainerStore(inMemory: true))
        .environment(SigningStore(inMemory: true))
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
        .environment(JITCoordinator(inMemory: true))
}
