//
//  AppInstallSheet.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - App Install Coordinator (Shared Across Today, AppDetailView & Apps Tabs)

struct PendingSourceInstallRequest: Identifiable, Sendable {
    let id = UUID()
    let app: AltSourceApp
    let version: AltSourceAppVersion?
    let updatingInstalledApp: InstalledApp?

    init(
        app: AltSourceApp,
        version: AltSourceAppVersion?,
        updatingInstalledApp: InstalledApp? = nil
    ) {
        self.app = app
        self.version = version
        self.updatingInstalledApp = updatingInstalledApp
    }

    var isUpdate: Bool {
        updatingInstalledApp != nil
    }

    var effectiveDownloadURL: URL? {
        version?.downloadURL ?? app.latestVersion?.downloadURL ?? app.versions.compactMap(\.downloadURL).first
    }

    var displayVersion: String {
        version?.displayVersion ?? app.latestVersion?.displayVersion ?? app.version
    }

    var sizeDescription: String {
        version?.sizeDescription ?? app.sizeDescription
    }
}

enum SourceAppPrimaryActionState {
    case install
    case refreshSideloaded(InstalledApp)
    case updateSideloaded(InstalledApp)
    case refreshContainer(ContainerAppRecord)
    case updateContainer(ContainerAppRecord)

    var buttonTitle: String {
        switch self {
        case .install:
            "Get"
        case .refreshSideloaded, .refreshContainer:
            "Refresh"
        case .updateSideloaded, .updateContainer:
            "Update"
        }
    }

    var isUpdate: Bool {
        switch self {
        case .updateSideloaded, .updateContainer:
            true
        case .install, .refreshSideloaded, .refreshContainer:
            false
        }
    }

    var isRefresh: Bool {
        switch self {
        case .refreshSideloaded, .refreshContainer:
            true
        case .install, .updateSideloaded, .updateContainer:
            false
        }
    }
}

enum AppInstallSheetPhase {
    case downloading(appName: String, sourceName: String?, progress: Double, bytesWritten: Int64, totalBytes: Int64)
    case inspecting(label: String)
    case configuring(InspectedIPABundle)
    case signing(bundle: InspectedIPABundle, status: String)
    case uploading(bundle: InspectedIPABundle, progress: Double)
    case installing(bundle: InspectedIPABundle, progress: Double)
    case otaInstalling(bundle: InspectedIPABundle, status: String, progress: Double?)
    case completed(InstalledApp, iconPNGData: Data?)
    case failed(title: String, message: String, retryBundle: InspectedIPABundle?)

    var isBusy: Bool {
        switch self {
        case .downloading, .inspecting, .signing, .uploading, .installing, .otaInstalling:
            return true
        case .configuring, .completed, .failed:
            return false
        }
    }
}

struct ActiveSourceDownload: Equatable, Sendable {
    let appID: String
    let appName: String
    let versionID: String?
    var progress: Double
    var isUnpacking: Bool
}

struct DownloadErrorAlert: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let message: String
}

enum AppRefreshStage: Equatable, Sendable {
    case preparing(String)
    case downloading(Double)
    case signing(String)
    case installingProfile(Double)
    case uploading(Double)
    case installing(Double)

    var progress: Double? {
        switch self {
        case .preparing, .signing:
            return nil
        case .downloading(let fraction),
             .installingProfile(let fraction),
             .uploading(let fraction),
             .installing(let fraction):
            return fraction
        }
    }

    var shortStatus: String {
        switch self {
        case .preparing(let label):
            return label
        case .downloading(let fraction):
            return "Downloading IPA (\(Int(fraction * 100))%)…"
        case .signing(let status):
            return status
        case .installingProfile(let fraction):
            if fraction > 0.05 && fraction < 1.0 {
                return "Updating signature (\(Int(fraction * 100))%)…"
            }
            return "Updating signature…"
        case .uploading(let fraction):
            return "Uploading (\(Int(fraction * 100))%)…"
        case .installing(let fraction):
            return "Installing (\(Int(fraction * 100))%)…"
        }
    }
}

struct ActiveAppRefresh: Equatable, Sendable {
    let appID: UUID
    let appName: String
    let bundleIdentifier: String
    let isHostApp: Bool
    var stage: AppRefreshStage
    var batchIndex: Int?
    var batchTotal: Int?
}

struct AppRefreshErrorAlert: Identifiable, Sendable {
    let id = UUID()
    let app: InstalledApp?
    let title: String
    let message: String
    let needsIPAImport: Bool
}

nonisolated struct RefreshAllAppsFailure: Sendable {
    let appName: String
    let message: String
}

nonisolated struct RefreshAllAppsOutcome: Sendable {
    let totalEligible: Int
    let succeededCount: Int
    let failures: [RefreshAllAppsFailure]
    let wasCancelled: Bool
}

nonisolated enum RefreshAllAppsError: LocalizedError, Sendable {
    case alreadyInProgress
    case nothingToRefresh
    case deviceNotPaired
    case vpnNotConnected
    case missingSigningIdentity
    case cancelled
    case allFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyInProgress:
            return "Another app install or refresh is already in progress in SideCove."
        case .nothingToRefresh:
            return "No sideloaded apps are currently eligible for refresh."
        case .deviceNotPaired:
            return AppInstallError.missingPairingFile.localizedDescription
        case .vpnNotConnected:
            return AppInstallError.vpnNotConnected.localizedDescription
        case .missingSigningIdentity:
            return AppSigningError.missingSigningIdentity.localizedDescription
        case .cancelled:
            return "App refresh was cancelled."
        case .allFailed(let detail):
            return detail
        }
    }
}

@Observable
final class AppInstallCoordinator {
    /// Triggers the `"Install (APPNAME)?"` confirmation alert from any source view.
    var pendingConfirmation: PendingSourceInstallRequest?

    /// Tracks an in-progress AltSource IPA download shown inline inside Get / Install buttons.
    var activeDownload: ActiveSourceDownload?

    /// Surfaces download/unpacking errors without opening an empty sheet.
    var downloadError: DownloadErrorAlert?

    /// Tracks an in-progress instant refresh shown inline in the Apps tab.
    var activeRefresh: ActiveAppRefresh? {
        didSet {
            if let activeRefresh {
                shortcutRefreshObserver?(activeRefresh)
            }
        }
    }

    /// Dismissible confirmation banner shown in the Apps tab after instant refresh completes.
    var refreshStatusMessage: String?

    /// Surfaces instant refresh errors (with Retry or Import IPA fallback).
    var refreshError: AppRefreshErrorAlert?

    /// Presents the pre-signing customization / install progress sheet.
    var isSheetPresented: Bool = false

    /// Current phase rendered inside `AppInstallSheet`.
    var phase: AppInstallSheetPhase = .inspecting(label: "Preparing…")

    /// Editable customization options bound to the pre-signing configuration sheet.
    var options: IPACustomizationOptions = IPACustomizationOptions(
        customAppName: "",
        customBundleIdentifier: "",
        customIconPNGData: nil,
        appendTeamID: false,
        extensionHandling: .onlyRegisterMainBundle,
        addGetTaskAllow: true,
        addIncreasedMemoryLimit: false,
        addExtendedVirtualAddressing: false
    )

    /// Selected Apple ID account or imported certificate used for signing.
    var selectedIdentity: SigningIdentityChoice?

    /// Tracks staging directories to clean up when the sheet closes.
    private var stagingDirectoriesToClean: [URL] = []
    private var attachedTweaksStagingDir: URL?
    private var activeTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var shortcutRefreshObserver: ((ActiveAppRefresh) -> Void)?
    private var activeOTAInstaller: SemiLocalOTAInstaller?
    private var activeInstallBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var activeRefreshBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private func beginInstallBackgroundTask(name: String) {
        endInstallBackgroundTask()
        activeInstallBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor [weak self] in
                self?.endInstallBackgroundTask()
            }
        }
    }

    private func endInstallBackgroundTask() {
        guard activeInstallBackgroundTaskID != .invalid else { return }
        let id = activeInstallBackgroundTaskID
        activeInstallBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func beginRefreshBackgroundTask(name: String) {
        endRefreshBackgroundTask()
        activeRefreshBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor [weak self] in
                self?.endRefreshBackgroundTask()
            }
        }
    }

    private func endRefreshBackgroundTask() {
        guard activeRefreshBackgroundTaskID != .invalid else { return }
        let id = activeRefreshBackgroundTaskID
        activeRefreshBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Inline Download & Refresh State Queries

    func activeDownload(for app: AltSourceApp, version: AltSourceAppVersion? = nil) -> ActiveSourceDownload? {
        guard let current = activeDownload, current.appID == app.id else {
            return nil
        }
        if let version {
            if let currentVersionID = current.versionID, currentVersionID != version.id {
                return nil
            }
        }
        return current
    }

    func activeRefresh(for app: InstalledApp) -> ActiveAppRefresh? {
        guard let current = activeRefresh else { return nil }
        if app.isHostApp && current.isHostApp {
            return current
        }
        if current.appID == app.id
            || current.bundleIdentifier.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame {
            return current
        }
        return nil
    }

    func cancelInlineDownload() {
        cancelActiveWork()
        activeDownload = nil
        cleanupStagingDirectories()
    }

    func cancelActiveRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        activeRefresh = nil
        endRefreshBackgroundTask()
    }

    // MARK: - Entry Points

    /// Determines whether an AltSource app should present Install/Get, Refresh, or Update.
    func primarySourceActionState(
        for app: AltSourceApp,
        version: AltSourceAppVersion? = nil,
        signingStore: SigningStore,
        containerStore: ContainerStore
    ) -> SourceAppPrimaryActionState {
        let targetVersion = version ?? app.latestVersion
        let targetBundleID = targetVersion?.bundleIdentifier ?? app.bundleIdentifier
        let targetVersionString = targetVersion?.version ?? app.version

        if let installed = signingStore.installedApp(matchingBundleIdentifier: targetBundleID) {
            if SemanticVersion.isNewer(targetVersionString, than: installed.version) {
                return .updateSideloaded(installed)
            }
            return .refreshSideloaded(installed)
        }

        if let containerApp = containerStore.app(forBundleIdentifier: targetBundleID) {
            if SemanticVersion.isNewer(targetVersionString, than: containerApp.version) {
                return .updateContainer(containerApp)
            }
            return .refreshContainer(containerApp)
        }

        return .install
    }

    /// Executes the appropriate Install, Refresh, or Update action for an AltSource app.
    func performPrimarySourceAction(
        for app: AltSourceApp,
        version: AltSourceAppVersion? = nil,
        signingStore: SigningStore,
        containerStore: ContainerStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor
    ) {
        let targetVersion = version ?? app.latestVersion
        let actionState = primarySourceActionState(
            for: app,
            version: targetVersion,
            signingStore: signingStore,
            containerStore: containerStore
        )

        switch actionState {
        case .install:
            requestSourceInstall(app: app, version: targetVersion)

        case .updateSideloaded(let installed):
            requestSourceInstall(app: app, version: targetVersion, updatingInstalledApp: installed)

        case .refreshSideloaded(let installed):
            if signingStore.canInstantRefresh(installed) {
                refreshAppInstantly(
                    installed,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    tunnelMonitor: tunnelMonitor
                )
            } else {
                requestSourceInstall(app: app, version: targetVersion, updatingInstalledApp: installed)
            }

        case .updateContainer:
            containerStore.requestInstallFromSource(
                app: app,
                version: targetVersion,
                signingStore: signingStore,
                pairingStore: pairingStore
            )

        case .refreshContainer(let containerApp):
            containerStore.requestRefreshApp(
                id: containerApp.id,
                signingStore: signingStore,
                pairingStore: pairingStore
            )
        }
    }

    /// Entry Point 1: Tapping Install / Get / Update on an app in an AltSource.
    /// Shows `"Install/Update (APPNAME)?"` confirmation alert first, or cancels if already downloading.
    func requestSourceInstall(
        app: AltSourceApp,
        version: AltSourceAppVersion? = nil,
        updatingInstalledApp: InstalledApp? = nil
    ) {
        if activeDownload(for: app, version: version) != nil {
            cancelInlineDownload()
            return
        }
        pendingConfirmation = PendingSourceInstallRequest(
            app: app,
            version: version ?? app.latestVersion,
            updatingInstalledApp: updatingInstalledApp
        )
    }

    /// Called when the user confirms `"Install/Update (APPNAME)?"` in the alert.
    /// Downloads inline inside the Get/Install/Update button and only presents the sheet once ready to configure.
    func confirmSourceInstall(signingStore: SigningStore) {
        guard let request = pendingConfirmation else { return }
        pendingConfirmation = nil

        guard let downloadURL = request.effectiveDownloadURL else {
            downloadError = DownloadErrorAlert(
                title: "Download Unavailable",
                message: IPAPackageError.missingDownloadURL.localizedDescription
            )
            return
        }

        cancelActiveWork()
        cleanupStagingDirectories()

        let requestAppID = request.app.id
        let updatingApp = request.updatingInstalledApp
        activeDownload = ActiveSourceDownload(
            appID: requestAppID,
            appName: request.app.name,
            versionID: request.version?.id,
            progress: 0,
            isUnpacking: false
        )

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let ipaURL = try await IPADownloader.downloadIPA(from: downloadURL) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeDownload?.appID == requestAppID else { return }
                        self.activeDownload?.progress = progress.fractionCompleted
                    }
                }
                self.stagingDirectoriesToClean.append(ipaURL.deletingLastPathComponent())

                try Task.checkCancellation()
                if self.activeDownload?.appID == requestAppID {
                    self.activeDownload?.progress = 1.0
                    self.activeDownload?.isUnpacking = true
                }

                let inspected = try await IPAPackageManager.unpackAndInspect(
                    ipaURL: ipaURL,
                    sourceName: request.version?.sourceName ?? request.app.sourceName,
                    fallbackIconURL: request.app.iconURL,
                    sourceDownloadURL: downloadURL.absoluteString
                )
                self.stagingDirectoriesToClean.append(inspected.workingDirectory)

                try Task.checkCancellation()
                if self.activeDownload?.appID == requestAppID {
                    self.activeDownload = nil
                }
                self.prepareConfiguration(
                    for: inspected,
                    signingStore: signingStore,
                    updatingInstalledApp: updatingApp
                )
                self.isSheetPresented = true
            } catch is CancellationError {
                if self.activeDownload?.appID == requestAppID {
                    self.activeDownload = nil
                }
            } catch {
                if self.activeDownload?.appID == requestAppID {
                    self.activeDownload = nil
                }
                self.cleanupStagingDirectories()
                self.downloadError = DownloadErrorAlert(
                    title: "Download Failed",
                    message: error.localizedDescription
                )
            }
        }
    }

    /// Entry Point 2: Importing a local `.ipa` from the Files picker.
    func startLocalIPAImport(from securityScopedURL: URL, signingStore: SigningStore) {
        cancelActiveWork()
        activeDownload = nil
        cleanupStagingDirectories()
        isSheetPresented = true
        let fileName = securityScopedURL.lastPathComponent
        phase = .inspecting(label: "Importing \(fileName.isEmpty ? "IPA" : fileName)…")

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let copiedIPAURL = try await Task.detached(priority: .userInitiated) {
                    try IPAPackageManager.copyImportedIPA(from: securityScopedURL)
                }.value
                self.stagingDirectoriesToClean.append(copiedIPAURL.deletingLastPathComponent())

                try Task.checkCancellation()
                self.phase = .inspecting(label: "Inspecting bundle, extensions & entitlements…")

                let inspected = try await IPAPackageManager.unpackAndInspect(
                    ipaURL: copiedIPAURL,
                    sourceName: "Imported IPA",
                    fallbackIconURL: nil
                )
                self.stagingDirectoriesToClean.append(inspected.workingDirectory)

                try Task.checkCancellation()
                self.prepareConfiguration(for: inspected, signingStore: signingStore)
            } catch is CancellationError {
                // Cancelled by user
            } catch {
                self.phase = .failed(
                    title: "Import Failed",
                    message: error.localizedDescription,
                    retryBundle: nil
                )
            }
        }
    }

    // MARK: - Sign & Install Pipeline

    func beginSignAndInstall(
        bundle: InspectedIPABundle,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor
    ) {
        guard let identity = selectedIdentity else {
            phase = .failed(
                title: "No Signing Identity",
                message: AppSigningError.missingSigningIdentity.localizedDescription,
                retryBundle: bundle
            )
            return
        }

        // Pre-flight check for device installation readiness (direct idevice or Semi-Local OTA fallback)
        tunnelMonitor.refresh()
        let directPairingURL = pairingStore.pairingFileURL
        let hasDirectTransport = directPairingURL != nil && tunnelMonitor.status.hasAnyTunnelInterface
        let useOTAFallback = !hasDirectTransport && signingStore.enableOTAFallback

        if !hasDirectTransport && !useOTAFallback {
            if directPairingURL == nil {
                phase = .failed(
                    title: "Device Not Paired",
                    message: AppInstallError.missingPairingFile.localizedDescription,
                    retryBundle: bundle
                )
            } else {
                phase = .failed(
                    title: "Loopback VPN Off",
                    message: AppInstallError.vpnNotConnected.localizedDescription,
                    retryBundle: bundle
                )
            }
            return
        }

        let otaEndpoint = signingStore.otaManifestEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if useOTAFallback {
            if otaEndpoint.isEmpty {
                phase = .failed(
                    title: "OTA Relay Required",
                    message: SemiLocalOTAError.missingManifestEndpoint.localizedDescription,
                    retryBundle: bundle
                )
                return
            }
            if SemiLocalOTAInstaller.validateManifestEndpoint(otaEndpoint) == nil {
                phase = .failed(
                    title: "Invalid OTA Relay URL",
                    message: SemiLocalOTAError.invalidManifestEndpoint(otaEndpoint).localizedDescription,
                    retryBundle: bundle
                )
                return
            }
        }

        let currentOptions = options
        let hostName = pairingStore.effectiveHostName
        let peerHost = tunnelMonitor.peerHost
        let peerPort = tunnelMonitor.peerPort

        activeTask?.cancel()
        activeOTAInstaller?.stop()
        activeOTAInstaller = nil
        phase = .signing(bundle: bundle, status: "Preparing signing pipeline…")

        activeTask = Task { [weak self] in
            guard let self else { return }
            self.beginInstallBackgroundTask(name: "SideCove.SignAndInstall")
            defer { self.endInstallBackgroundTask() }

            var cellularLease = CellularLoopbackLease.none
            do {
                // Phase 1 (Online): Download profiles / authenticate with Apple / Zsign / repack IPA
                let signed = try await AppSigningEngine.signAndPackage(
                    bundle: bundle,
                    options: currentOptions,
                    identityChoice: identity,
                    signingStore: signingStore,
                    pairingStore: pairingStore
                ) { [weak self] status in
                    self?.phase = .signing(bundle: bundle, status: status)
                }

                try Task.checkCancellation()

                let isHostSelfInstall = Bundle.main.bundleIdentifier.map {
                    $0.caseInsensitiveCompare(signed.bundleIdentifier) == .orderedSame
                } ?? false

                if useOTAFallback {
                    let otaInstaller = SemiLocalOTAInstaller()
                    self.activeOTAInstaller = otaInstaller
                    defer { self.activeOTAInstaller = nil }

                    try await otaInstaller.install(
                        ipaURL: signed.signedIPAURL,
                        bundleID: signed.bundleIdentifier,
                        appName: signed.appName,
                        version: signed.version,
                        iconData: signed.iconPNGData,
                        manifestEndpoint: otaEndpoint
                    ) { [weak self] stage in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            switch stage {
                            case .startingServer:
                                self.phase = .otaInstalling(
                                    bundle: bundle,
                                    status: "Starting local 127.0.0.1 OTA server…",
                                    progress: nil
                                )
                            case .awaitingUserPrompt:
                                self.phase = .otaInstalling(
                                    bundle: bundle,
                                    status: "Tap Install on the iOS prompt to begin downloading from SideCove.",
                                    progress: nil
                                )
                            case .servingIPA(let fraction):
                                self.phase = .otaInstalling(
                                    bundle: bundle,
                                    status: "Serving signed IPA to iOS (\(Int(fraction * 100))%)…",
                                    progress: fraction
                                )
                            case .completed:
                                break
                            }
                        }
                    }
                } else if let pairingFileURL = directPairingURL {
                    // Phase 2 (Local Loopback): Pause Cellular Data briefly if on Cellular-only
                    cellularLease = try await tunnelMonitor.prepareLoopbackForLocalTransfer(
                        appName: signed.appName
                    ) { [weak self] status in
                        self?.phase = .signing(bundle: bundle, status: status)
                    }

                    try Task.checkCancellation()
                    self.phase = .uploading(bundle: bundle, progress: 0)

                    // Persist pending self-reinstall metadata BEFORE invoking installation_proxy so that if
                    // installd terminates SideCove mid-upgrade, the next launch reconciles the updated profile.
                    if isHostSelfInstall, let exp = signed.expirationDate {
                        signingStore.recordPendingHostSelfReinstall(
                            bundleIdentifier: signed.bundleIdentifier,
                            teamID: signed.teamID,
                            teamName: signed.teamName,
                            profileName: signed.profileName,
                            expectedProfileUUID: signed.profileUUID,
                            expirationDate: exp,
                            signingOrigin: signed.signingOrigin,
                            signingIdentityName: signed.signingIdentityName,
                            signedWithAccountID: signed.signedWithAccountID,
                            signedWithCertificateID: signed.signedWithCertificateID,
                            signedCertificateSHA256: signed.signedCertificateSHA256
                        )
                    }

                    if isHostSelfInstall && cellularLease.didDisableCellular {
                        tunnelMonitor.markPendingCellularRestore(usedShortcut: cellularLease.usedShortcut)
                    }

                    let hostDirsToCleanAfterUpload: [URL]
                    if isHostSelfInstall {
                        var dirs = self.stagingDirectoriesToClean
                        if !dirs.contains(signed.workingDirectory) {
                            dirs.append(signed.workingDirectory)
                        }
                        hostDirsToCleanAfterUpload = dirs
                    } else {
                        hostDirsToCleanAfterUpload = []
                    }
                    let cleanupAfterUpload: (@Sendable () -> Void)?
                    if hostDirsToCleanAfterUpload.isEmpty {
                        cleanupAfterUpload = nil
                    } else {
                        cleanupAfterUpload = {
                            for dir in hostDirsToCleanAfterUpload {
                                IPAPackageManager.cleanupDirectory(dir)
                            }
                        }
                    }

                    do {
                        try await AppInstallerEngine.installSignedIPA(
                            ipaURL: signed.signedIPAURL,
                            pairingFileURL: pairingFileURL,
                            hostName: hostName,
                            peerHost: peerHost,
                            peerPort: peerPort,
                            useUpgrade: isHostSelfInstall,
                            isHostSelfInstall: isHostSelfInstall,
                            onUploadFinished: cleanupAfterUpload
                        ) { [weak self] stage in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                switch stage {
                                case .connectingTunnel:
                                    self.phase = .signing(bundle: bundle, status: "Opening Remote Pairing RSD tunnel…")
                                case .uploading(let fraction):
                                    self.phase = .uploading(bundle: bundle, progress: fraction)
                                case .installing(let fraction):
                                    self.phase = .installing(bundle: bundle, progress: fraction)
                                case .completed:
                                    break
                                }
                            }
                        }
                    } catch {
                        if isHostSelfInstall {
                            signingStore.clearPendingHostSelfReinstall()
                        }
                        throw error
                    }
                }

                let installedRecord: InstalledApp
                if isHostSelfInstall {
                    self.stagingDirectoriesToClean.removeAll()
                    self.attachedTweaksStagingDir = nil
                    if let exp = signed.expirationDate {
                        signingStore.recordHostAppRefresh(
                            bundleIdentifier: signed.bundleIdentifier,
                            teamID: signed.teamID,
                            teamName: signed.teamName,
                            profileName: signed.profileName,
                            expirationDate: exp,
                            signingOrigin: signed.signingOrigin,
                            signingIdentityName: signed.signingIdentityName,
                            signedWithAccountID: signed.signedWithAccountID,
                            signedWithCertificateID: signed.signedWithCertificateID,
                            signedCertificateSHA256: signed.signedCertificateSHA256
                        )
                    }
                    var updatedHost = signingStore.allDisplayedApps.first(where: { $0.isHostApp })
                        ?? InstalledApp.sideCoveHost()
                    updatedHost.version = signed.version
                    updatedHost.expirationDate = signed.expirationDate
                    updatedHost.teamName = signed.teamName
                    updatedHost.teamID = signed.teamID
                    updatedHost.profileName = signed.profileName
                    updatedHost.signingOrigin = signed.signingOrigin
                    updatedHost.signingIdentityName = signed.signingIdentityName
                    updatedHost.signedWithAccountID = signed.signedWithAccountID
                    updatedHost.signedWithCertificateID = signed.signedWithCertificateID
                    updatedHost.signedCertificateSHA256 = signed.signedCertificateSHA256
                    updatedHost.lastRefreshedAt = Date()
                    installedRecord = updatedHost
                } else {
                    let recordID = signingStore.stableInstalledAppID(forBundleIdentifier: signed.bundleIdentifier)
                    let existingRecord = signingStore.installedApps.first(where: { $0.id == recordID })
                    let cachedIPAFileName = await signingStore.persistCachedIPA(
                        from: signed.signedIPAURL,
                        for: recordID
                    )

                    let record = InstalledApp(
                        id: recordID,
                        name: signed.appName,
                        bundleIdentifier: signed.bundleIdentifier,
                        version: signed.version,
                        signingOrigin: signed.signingOrigin,
                        signingIdentityName: signed.signingIdentityName,
                        teamName: signed.teamName,
                        teamID: signed.teamID,
                        profileName: signed.profileName,
                        expirationDate: signed.expirationDate,
                        systemIcon: "app.fill",
                        isHostApp: false,
                        hasEmbeddedProfile: true,
                        signedWithAccountID: signed.signedWithAccountID,
                        signedWithCertificateID: signed.signedWithCertificateID,
                        appliedSpecialEntitlements: signed.appliedSpecialEntitlements,
                        extensionHandlingSummary: signed.extensionHandlingSummary,
                        sourceName: signed.sourceName,
                        installedAt: existingRecord?.installedAt ?? Date(),
                        cachedIPAFileName: cachedIPAFileName,
                        savedExtensionHandling: signed.extensionHandling,
                        sourceDownloadURL: signed.sourceDownloadURL ?? existingRecord?.sourceDownloadURL,
                        lastRefreshedAt: existingRecord != nil ? Date() : nil,
                        signedCertificateSHA256: signed.signedCertificateSHA256,
                        provisionedExtensionBundleIDs: signed.provisionedExtensionBundleIDs.isEmpty
                            ? nil
                            : signed.provisionedExtensionBundleIDs
                    )

                    signingStore.recordInstalledApp(record, iconPNGData: signed.iconPNGData)
                    installedRecord = record
                }

                // Phase 3: Restore Cellular Data before showing completion
                if cellularLease.didDisableCellular {
                    let leaseToFinish = cellularLease
                    cellularLease = .none
                    await tunnelMonitor.finishLoopbackTransfer(leaseToFinish) { [weak self] status in
                        self?.phase = .signing(bundle: bundle, status: status)
                    }
                }

                self.phase = .completed(installedRecord, iconPNGData: signed.iconPNGData)
            } catch is CancellationError {
                if cellularLease.didDisableCellular {
                    await tunnelMonitor.finishLoopbackTransfer(cellularLease)
                }
            } catch {
                if cellularLease.didDisableCellular {
                    await tunnelMonitor.finishLoopbackTransfer(cellularLease)
                }
                self.phase = .failed(
                    title: "Sign & Install Failed",
                    message: error.localizedDescription,
                    retryBundle: bundle
                )
            }
        }
    }

    // MARK: - Instant Refresh (No IPA Re-Import Required)

    /// Re-signs and re-installs an app in place using its cached `.ipa`, host app bundle, or saved source URL.
    func refreshAppInstantly(
        _ app: InstalledApp,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor
    ) {
        if activeRefresh(for: app) != nil {
            cancelActiveRefresh()
            return
        }
        guard activeRefresh == nil, !(isSheetPresented && phase.isBusy) else { return }

        guard signingStore.canInstantRefresh(app) else {
            refreshError = AppRefreshErrorAlert(
                app: app,
                title: "Cached IPA Not Found",
                message: "No cached IPA is stored yet for \(app.name). Import its IPA once to re-sign—SideCove will save a local copy so all future refreshes are 1-tap instant.",
                needsIPAImport: true
            )
            return
        }

        guard let identity = signingStore.resolveRefreshSigningIdentity(for: app) else {
            refreshError = AppRefreshErrorAlert(
                app: app,
                title: "No Signing Identity",
                message: AppSigningError.missingSigningIdentity.localizedDescription,
                needsIPAImport: false
            )
            return
        }

        guard let pairingFileURL = pairingStore.pairingFileURL else {
            refreshError = AppRefreshErrorAlert(
                app: app,
                title: "Device Not Paired",
                message: AppInstallError.missingPairingFile.localizedDescription,
                needsIPAImport: false
            )
            return
        }

        tunnelMonitor.refresh()
        guard tunnelMonitor.status.hasAnyTunnelInterface else {
            refreshError = AppRefreshErrorAlert(
                app: app,
                title: "Loopback VPN Off",
                message: AppInstallError.vpnNotConnected.localizedDescription,
                needsIPAImport: false
            )
            return
        }

        let hostName = pairingStore.effectiveHostName
        let peerHost = tunnelMonitor.peerHost
        let peerPort = tunnelMonitor.peerPort

        let fastEligible = signingStore.canFastProfileRefresh(app)

        refreshStatusMessage = nil
        refreshError = nil
        activeRefresh = ActiveAppRefresh(
            appID: app.id,
            appName: app.name,
            bundleIdentifier: app.bundleIdentifier,
            isHostApp: app.isHostApp,
            stage: .preparing(
                fastEligible
                    ? "Refreshing signature…"
                    : (app.isHostApp ? "Preparing SideCove bundle…" : "Preparing cached IPA…")
            ),
            batchIndex: nil,
            batchTotal: nil
        )

        refreshTask = Task { [weak self] in
            guard let self else { return }
            self.beginRefreshBackgroundTask(name: app.isHostApp ? "SideCove.SelfRefresh" : "SideCove.AppRefresh")
            defer { self.endRefreshBackgroundTask() }
            do {
                var sessionCache = AppleIDRefreshSessionCache()
                let result = try await self.executeSingleRefresh(
                    app: app,
                    identity: identity,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    tunnelMonitor: tunnelMonitor,
                    pairingFileURL: pairingFileURL,
                    hostName: hostName,
                    peerHost: peerHost,
                    peerPort: peerPort,
                    sessionCache: &sessionCache,
                    batchIndex: nil,
                    batchTotal: nil
                )
                self.activeRefresh = nil
                self.refreshTask = nil
                let expiryNote = result.app.expirationDate.map {
                    " • Valid until \($0.formatted(date: .abbreviated, time: .omitted))"
                } ?? ""
                let modeNote = result.wasSignatureOnly ? " signature" : ""
                self.refreshStatusMessage = "Refreshed \(result.app.name)\(modeNote)\(expiryNote)"
            } catch is CancellationError {
                self.activeRefresh = nil
                self.refreshTask = nil
            } catch let error as FullReSignNeedsIPAError {
                self.activeRefresh = nil
                self.refreshTask = nil
                self.refreshError = AppRefreshErrorAlert(
                    app: app,
                    title: "Full Re-Sign Required",
                    message: error.localizedDescription,
                    needsIPAImport: true
                )
            } catch {
                self.activeRefresh = nil
                self.refreshTask = nil
                self.refreshError = AppRefreshErrorAlert(
                    app: app,
                    title: "Refresh Failed",
                    message: error.localizedDescription,
                    needsIPAImport: false
                )
            }
        }
    }

    /// Refreshes all refreshable apps, performing all online Apple/Anisette/signing work FIRST,
    /// then executing all local loopback transfers (batched `misagent` + any pre-signed full re-signs)
    /// inside a single offline window when on Cellular Data.
    func refreshAllApps(
        _ apps: [InstalledApp],
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor
    ) {
        if activeRefresh != nil {
            cancelActiveRefresh()
            return
        }
        guard !(isSheetPresented && phase.isBusy) else { return }

        let validated: (queue: [InstalledApp], pairingFileURL: URL)
        do {
            validated = try validateRefreshAllAppsPreconditions(
                apps: apps,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelMonitor: tunnelMonitor
            )
        } catch let error as RefreshAllAppsError {
            let title: String
            switch error {
            case .nothingToRefresh: title = "Nothing to Refresh"
            case .deviceNotPaired: title = "Device Not Paired"
            case .vpnNotConnected: title = "Loopback VPN Off"
            case .missingSigningIdentity: title = "No Signing Identity"
            default: title = "Refresh Failed"
            }
            refreshError = AppRefreshErrorAlert(
                app: nil,
                title: title,
                message: error.localizedDescription,
                needsIPAImport: false
            )
            return
        } catch {
            refreshError = AppRefreshErrorAlert(
                app: nil,
                title: "Refresh Failed",
                message: error.localizedDescription,
                needsIPAImport: false
            )
            return
        }

        refreshStatusMessage = nil
        refreshError = nil

        refreshTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.performRefreshAllAppsBatch(
                queue: validated.queue,
                pairingFileURL: validated.pairingFileURL,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelMonitor: tunnelMonitor
            )
        }
    }

    /// Async entry point used by the "Refresh All Apps" App Intent (Apple Shortcuts).
    func refreshAllAppsForShortcut(
        apps: [InstalledApp],
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor,
        onProgress: @escaping @MainActor (ActiveAppRefresh) -> Void
    ) async throws -> RefreshAllAppsOutcome {
        guard activeRefresh == nil, !(isSheetPresented && phase.isBusy) else {
            throw RefreshAllAppsError.alreadyInProgress
        }

        let validated = try validateRefreshAllAppsPreconditions(
            apps: apps,
            signingStore: signingStore,
            pairingStore: pairingStore,
            tunnelMonitor: tunnelMonitor
        )

        refreshStatusMessage = nil
        refreshError = nil
        shortcutRefreshObserver = onProgress
        defer { shortcutRefreshObserver = nil }

        let batchTask = Task { @MainActor in
            await self.performRefreshAllAppsBatch(
                queue: validated.queue,
                pairingFileURL: validated.pairingFileURL,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelMonitor: tunnelMonitor
            )
        }
        refreshTask = Task { @MainActor in
            _ = await batchTask.value
        }

        let outcome = await withTaskCancellationHandler {
            await batchTask.value
        } onCancel: {
            batchTask.cancel()
        }

        if outcome.wasCancelled {
            throw RefreshAllAppsError.cancelled
        }
        if outcome.succeededCount == 0, let firstFailure = outcome.failures.first {
            throw RefreshAllAppsError.allFailed("\(firstFailure.appName): \(firstFailure.message)")
        }
        return outcome
    }

    private func validateRefreshAllAppsPreconditions(
        apps: [InstalledApp],
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor
    ) throws -> (queue: [InstalledApp], pairingFileURL: URL) {
        let sideloaded = apps.filter { !$0.isHostApp && signingStore.canInstantRefresh($0) }
        let host = apps.filter { $0.isHostApp && signingStore.canInstantRefresh($0) }
        // Refresh sideloaded apps first, then SideCove host app last (in case host requires full reinstall).
        let queue = sideloaded + host

        guard !queue.isEmpty else {
            throw RefreshAllAppsError.nothingToRefresh
        }
        guard let pairingFileURL = pairingStore.pairingFileURL else {
            throw RefreshAllAppsError.deviceNotPaired
        }

        tunnelMonitor.refresh()
        guard tunnelMonitor.status.hasAnyTunnelInterface else {
            throw RefreshAllAppsError.vpnNotConnected
        }

        guard signingStore.preferredSigningIdentityChoice != nil
                || queue.contains(where: { signingStore.resolveRefreshSigningIdentity(for: $0) != nil }) else {
            throw RefreshAllAppsError.missingSigningIdentity
        }

        return (queue, pairingFileURL)
    }

    private func performRefreshAllAppsBatch(
        queue: [InstalledApp],
        pairingFileURL: URL,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor
    ) async -> RefreshAllAppsOutcome {
        let hostName = pairingStore.effectiveHostName
        let peerHost = tunnelMonitor.peerHost
        let peerPort = tunnelMonitor.peerPort

        self.beginRefreshBackgroundTask(name: "SideCove.RefreshAllApps")
        defer { self.endRefreshBackgroundTask() }

        var succeeded = 0
        var failures: [(name: String, message: String)] = []
        func makeOutcome(wasCancelled: Bool) -> RefreshAllAppsOutcome {
            RefreshAllAppsOutcome(
                totalEligible: queue.count,
                succeededCount: succeeded,
                failures: failures.map { RefreshAllAppsFailure(appName: $0.name, message: $0.message) },
                wasCancelled: wasCancelled
            )
        }
        var sessionCache = AppleIDRefreshSessionCache()
        var batchCleanupDirs: [URL] = []
        defer {
            let dirs = batchCleanupDirs
            if !dirs.isEmpty {
                Task.detached(priority: .utility) {
                    for dir in dirs {
                        IPAPackageManager.cleanupDirectory(dir)
                    }
                }
            }
        }

            struct PreparedBatchEntry {
                let app: InstalledApp
                let identity: SigningIdentityChoice
                let prepared: RefreshedProvisioningProfiles
                let queueIndex: Int
            }
            struct PreSignedBatchEntry {
                let package: PreparedFullReSignPackage
                let queueIndex: Int
            }
            struct FallbackBatchEntry {
                let app: InstalledApp
                let identity: SigningIdentityChoice
                let reason: String
                let queueIndex: Int
            }

            var fastReadyEntries: [PreparedBatchEntry] = []
            var preSignedEntries: [PreSignedBatchEntry] = []
            var postMisagentFallbacks: [FallbackBatchEntry] = []

            // Phase 1 (100% Online — Cellular Data ON):
            // Prepare ALL fast signature-only profiles AND pre-sign any apps requiring full re-sign
            // BEFORE pausing Cellular Data for the local loopback transfer.
            for (offset, app) in queue.enumerated() {
                if Task.isCancelled { break }
                guard let identity = signingStore.resolveRefreshSigningIdentity(for: app) else {
                    failures.append((app.name, AppSigningError.missingSigningIdentity.localizedDescription))
                    continue
                }

                let index = offset + 1
                self.activeRefresh = ActiveAppRefresh(
                    appID: app.id,
                    appName: app.name,
                    bundleIdentifier: app.bundleIdentifier,
                    isHostApp: app.isHostApp,
                    stage: .preparing("Checking signature…"),
                    batchIndex: index,
                    batchTotal: queue.count
                )

                do {
                    let eligibility = try await AppSigningEngine.prepareFastProfileRefresh(
                        for: app,
                        identityChoice: identity,
                        signingStore: signingStore,
                        pairingStore: pairingStore,
                        sessionCache: &sessionCache
                    ) { [weak self] status in
                        self?.updateActiveRefreshStage(.signing(status))
                    }

                    switch eligibility {
                    case .ready(let prepared):
                        fastReadyEntries.append(
                            PreparedBatchEntry(app: app, identity: identity, prepared: prepared, queueIndex: index)
                        )
                    case .requiresFullReSign(let reason):
                        self.updateActiveRefreshStage(.preparing(reason))
                        let preparedPackage = try await self.prepareFullReSignPackage(
                            app: app,
                            identity: identity,
                            signingStore: signingStore,
                            pairingStore: pairingStore,
                            fallbackReason: reason
                        )
                        batchCleanupDirs.append(contentsOf: preparedPackage.directoriesToCleanup)
                        preSignedEntries.append(
                            PreSignedBatchEntry(package: preparedPackage, queueIndex: index)
                        )
                    }
                } catch is CancellationError {
                    self.activeRefresh = nil
                    self.refreshTask = nil
                    return makeOutcome(wasCancelled: true)
                } catch {
                    failures.append((app.name, error.localizedDescription))
                }
            }

            // Phase 2 (Single Local Loopback Window — ONE Cellular Toggle for the Entire Batch):
            // Push all fast provisioning profiles over ONE RSD + misagent tunnel, then install all
            // pre-signed full re-sign packages (sideloaded first, host app last) before restoring cellular.
            var didDisableCellularInPhase2 = false
            if !Task.isCancelled && (!fastReadyEntries.isEmpty || !preSignedEntries.isEmpty) {
                let leadApp = fastReadyEntries.first?.app ?? preSignedEntries.first?.package.app
                let leadIndex = fastReadyEntries.first?.queueIndex ?? preSignedEntries.first?.queueIndex ?? 1
                if let leadApp {
                    self.activeRefresh = ActiveAppRefresh(
                        appID: leadApp.id,
                        appName: leadApp.name,
                        bundleIdentifier: leadApp.bundleIdentifier,
                        isHostApp: leadApp.isHostApp,
                        stage: .preparing("Preparing local loopback tunnel…"),
                        batchIndex: leadIndex,
                        batchTotal: queue.count
                    )
                }

                var phase2Lease = CellularLoopbackLease.none
                do {
                    phase2Lease = try await tunnelMonitor.prepareLoopbackForLocalTransfer(
                        appName: queue.count == 1 ? leadApp?.name : "\(queue.count) Apps"
                    ) { [weak self] status in
                        self?.updateActiveRefreshStage(.preparing(status))
                    }
                    didDisableCellularInPhase2 = phase2Lease.didDisableCellular

                    // 2A: Batch misagent profile installs
                    if !Task.isCancelled && !fastReadyEntries.isEmpty {
                        let entriesByID = Dictionary(uniqueKeysWithValues: fastReadyEntries.map { ($0.app.id, $0) })
                        let batchItems = fastReadyEntries.map {
                            MisagentProfileBatchItem(
                                appID: $0.app.id,
                                appName: $0.app.name,
                                profiles: $0.prepared.profiles
                            )
                        }

                        if let first = fastReadyEntries.first {
                            self.activeRefresh = ActiveAppRefresh(
                                appID: first.app.id,
                                appName: first.app.name,
                                bundleIdentifier: first.app.bundleIdentifier,
                                isHostApp: first.app.isHostApp,
                                stage: .signing("Opening Remote Pairing tunnel…"),
                                batchIndex: first.queueIndex,
                                batchTotal: queue.count
                            )
                        }

                        do {
                            let outcomes = try await AppInstallerEngine.installProvisioningProfileBatch(
                                batchItems,
                                pairingFileURL: pairingFileURL,
                                hostName: hostName,
                                peerHost: peerHost,
                                peerPort: peerPort
                            ) { [weak self] progress in
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    switch progress {
                                    case .connectingTunnel:
                                        self.updateActiveRefreshStage(.signing("Opening Remote Pairing tunnel…"))
                                    case .installing(let appID, let fraction):
                                        if let entry = entriesByID[appID] {
                                            self.activeRefresh = ActiveAppRefresh(
                                                appID: entry.app.id,
                                                appName: entry.app.name,
                                                bundleIdentifier: entry.app.bundleIdentifier,
                                                isHostApp: entry.app.isHostApp,
                                                stage: .installingProfile(fraction),
                                                batchIndex: entry.queueIndex,
                                                batchTotal: queue.count
                                            )
                                        }
                                    case .completed:
                                        break
                                    }
                                }
                            }

                            for outcome in outcomes {
                                guard let entry = entriesByID[outcome.appID] else { continue }
                                if let errMsg = outcome.errorMessage {
                                    if AppInstallError.isFallbackEligibleMisagentDetail(errMsg) {
                                        postMisagentFallbacks.append(
                                            FallbackBatchEntry(
                                                app: entry.app,
                                                identity: entry.identity,
                                                reason: "Profile-only refresh could not apply — performing full re-sign…",
                                                queueIndex: entry.queueIndex
                                            )
                                        )
                                    } else {
                                        failures.append((entry.app.name, AppInstallError.misagentFailed(errMsg).localizedDescription))
                                    }
                                } else {
                                    _ = self.recordFastProfileRefreshResult(
                                        app: entry.app,
                                        prepared: entry.prepared,
                                        signingStore: signingStore
                                    )
                                    succeeded += 1
                                }
                            }
                        } catch is CancellationError {
                            await tunnelMonitor.finishLoopbackTransfer(phase2Lease)
                            self.activeRefresh = nil
                            self.refreshTask = nil
                            return makeOutcome(wasCancelled: true)
                        } catch let installError as AppInstallError where installError.isFallbackEligibleForFullReSign {
                            for entry in fastReadyEntries {
                                postMisagentFallbacks.append(
                                    FallbackBatchEntry(
                                        app: entry.app,
                                        identity: entry.identity,
                                        reason: "Profile-only refresh could not apply — performing full re-sign…",
                                        queueIndex: entry.queueIndex
                                    )
                                )
                            }
                        } catch {
                            for entry in fastReadyEntries {
                                failures.append((entry.app.name, error.localizedDescription))
                            }
                        }
                    }

                    // 2B: Install all pre-signed full re-signs in the same offline window (host app last)
                    let orderedPreSigned = preSignedEntries.filter { !$0.package.app.isHostApp }
                        + preSignedEntries.filter { $0.package.app.isHostApp }
                    for entry in orderedPreSigned {
                        if Task.isCancelled { break }
                        self.activeRefresh = ActiveAppRefresh(
                            appID: entry.package.app.id,
                            appName: entry.package.app.name,
                            bundleIdentifier: entry.package.app.bundleIdentifier,
                            isHostApp: entry.package.app.isHostApp,
                            stage: .uploading(0),
                            batchIndex: entry.queueIndex,
                            batchTotal: queue.count
                        )
                        do {
                            _ = try await self.installPreparedFullReSignPackage(
                                entry.package,
                                signingStore: signingStore,
                                tunnelMonitor: tunnelMonitor,
                                cellularLease: phase2Lease,
                                pairingFileURL: pairingFileURL,
                                hostName: hostName,
                                peerHost: peerHost,
                                peerPort: peerPort
                            )
                            succeeded += 1
                        } catch is CancellationError {
                            await tunnelMonitor.finishLoopbackTransfer(phase2Lease)
                            self.activeRefresh = nil
                            self.refreshTask = nil
                            return makeOutcome(wasCancelled: true)
                        } catch {
                            failures.append((entry.package.app.name, error.localizedDescription))
                        }
                    }

                    // Restore Cellular Data once Phase 2 completes
                    if phase2Lease.didDisableCellular {
                        await tunnelMonitor.finishLoopbackTransfer(phase2Lease) { [weak self] status in
                            self?.updateActiveRefreshStage(.preparing(status))
                        }
                    }
                } catch is CancellationError {
                    if phase2Lease.didDisableCellular {
                        await tunnelMonitor.finishLoopbackTransfer(phase2Lease)
                    }
                    self.activeRefresh = nil
                    self.refreshTask = nil
                    return makeOutcome(wasCancelled: true)
                } catch {
                    if phase2Lease.didDisableCellular {
                        await tunnelMonitor.finishLoopbackTransfer(phase2Lease)
                    }
                    for entry in fastReadyEntries {
                        failures.append((entry.app.name, error.localizedDescription))
                    }
                    for entry in preSignedEntries {
                        failures.append((entry.package.app.name, error.localizedDescription))
                    }
                }
            }

            // Phase 3 (Rare edge case): Apps whose misagent profile install was rejected in Phase 2
            // now sign online (after Cellular Data is restored), then install in one brief offline pass.
            if !Task.isCancelled && !postMisagentFallbacks.isEmpty {
                let orderedFallbacks = postMisagentFallbacks.filter { !$0.app.isHostApp }
                    + postMisagentFallbacks.filter { $0.app.isHostApp }
                var retrySignedEntries: [PreSignedBatchEntry] = []

                if didDisableCellularInPhase2 {
                    do {
                        try await tunnelMonitor.waitForInternetConnectivity { [weak self] status in
                            self?.updateActiveRefreshStage(.preparing(status))
                        }
                    } catch is CancellationError {
                        self.activeRefresh = nil
                        self.refreshTask = nil
                        return makeOutcome(wasCancelled: true)
                    } catch {
                        for entry in orderedFallbacks {
                            failures.append((entry.app.name, error.localizedDescription))
                        }
                        retrySignedEntries = []
                    }
                }

                for entry in orderedFallbacks {
                    if Task.isCancelled { break }
                    if didDisableCellularInPhase2 && !tunnelMonitor.hasActiveWiFi && !tunnelMonitor.hasActiveCellular {
                        break
                    }
                    self.activeRefresh = ActiveAppRefresh(
                        appID: entry.app.id,
                        appName: entry.app.name,
                        bundleIdentifier: entry.app.bundleIdentifier,
                        isHostApp: entry.app.isHostApp,
                        stage: .preparing(entry.reason),
                        batchIndex: entry.queueIndex,
                        batchTotal: queue.count
                    )
                    do {
                        let preparedPackage = try await self.prepareFullReSignPackage(
                            app: entry.app,
                            identity: entry.identity,
                            signingStore: signingStore,
                            pairingStore: pairingStore,
                            fallbackReason: entry.reason
                        )
                        batchCleanupDirs.append(contentsOf: preparedPackage.directoriesToCleanup)
                        retrySignedEntries.append(
                            PreSignedBatchEntry(package: preparedPackage, queueIndex: entry.queueIndex)
                        )
                    } catch is CancellationError {
                        self.activeRefresh = nil
                        self.refreshTask = nil
                        return makeOutcome(wasCancelled: true)
                    } catch {
                        failures.append((entry.app.name, error.localizedDescription))
                    }
                }

                if !Task.isCancelled && !retrySignedEntries.isEmpty {
                    var phase3Lease = CellularLoopbackLease.none
                    do {
                        phase3Lease = try await tunnelMonitor.prepareLoopbackForLocalTransfer(
                            appName: retrySignedEntries.count == 1
                                ? retrySignedEntries.first?.package.app.name
                                : "\(retrySignedEntries.count) Apps"
                        ) { [weak self] status in
                            self?.updateActiveRefreshStage(.preparing(status))
                        }

                        for entry in retrySignedEntries {
                            if Task.isCancelled { break }
                            self.activeRefresh = ActiveAppRefresh(
                                appID: entry.package.app.id,
                                appName: entry.package.app.name,
                                bundleIdentifier: entry.package.app.bundleIdentifier,
                                isHostApp: entry.package.app.isHostApp,
                                stage: .uploading(0),
                                batchIndex: entry.queueIndex,
                                batchTotal: queue.count
                            )
                            do {
                                _ = try await self.installPreparedFullReSignPackage(
                                    entry.package,
                                    signingStore: signingStore,
                                    tunnelMonitor: tunnelMonitor,
                                    cellularLease: phase3Lease,
                                    pairingFileURL: pairingFileURL,
                                    hostName: hostName,
                                    peerHost: peerHost,
                                    peerPort: peerPort
                                )
                                succeeded += 1
                            } catch is CancellationError {
                                await tunnelMonitor.finishLoopbackTransfer(phase3Lease)
                                self.activeRefresh = nil
                                self.refreshTask = nil
                                return makeOutcome(wasCancelled: true)
                            } catch {
                                failures.append((entry.package.app.name, error.localizedDescription))
                            }
                        }

                        if phase3Lease.didDisableCellular {
                            await tunnelMonitor.finishLoopbackTransfer(phase3Lease) { [weak self] status in
                                self?.updateActiveRefreshStage(.preparing(status))
                            }
                        }
                    } catch is CancellationError {
                        if phase3Lease.didDisableCellular {
                            await tunnelMonitor.finishLoopbackTransfer(phase3Lease)
                        }
                        self.activeRefresh = nil
                        self.refreshTask = nil
                        return makeOutcome(wasCancelled: true)
                    } catch {
                        if phase3Lease.didDisableCellular {
                            await tunnelMonitor.finishLoopbackTransfer(phase3Lease)
                        }
                        for entry in retrySignedEntries {
                            failures.append((entry.package.app.name, error.localizedDescription))
                        }
                    }
                }
            }

            self.activeRefresh = nil
            self.refreshTask = nil

            if failures.isEmpty {
                self.refreshStatusMessage = succeeded == 1
                    ? "Refreshed 1 app signature."
                    : "Refreshed all \(succeeded) app signatures."
            } else if succeeded > 0 {
                let failedSummary = failures.map { "\($0.name): \($0.message)" }.joined(separator: "\n")
                self.refreshStatusMessage = "Refreshed \(succeeded) of \(queue.count) apps."
                self.refreshError = AppRefreshErrorAlert(
                    app: nil,
                    title: "Some Apps Failed to Refresh",
                    message: failedSummary,
                    needsIPAImport: false
                )
            } else {
                let firstFailure = failures.first
                self.refreshError = AppRefreshErrorAlert(
                    app: nil,
                    title: "Refresh Failed",
                    message: firstFailure.map { "\($0.name): \($0.message)" } ?? "Could not refresh apps.",
                    needsIPAImport: false
                )
            }

            return makeOutcome(wasCancelled: Task.isCancelled)
    }

    /// Opens the interactive Configure & Sign sheet directly from an app's cached IPA (no re-import needed).
    func startReSignFromCachedIPA(for app: InstalledApp, signingStore: SigningStore) {
        guard let cachedURL = signingStore.cachedIPAURL(for: app) else {
            refreshError = AppRefreshErrorAlert(
                app: app,
                title: "Cached IPA Not Found",
                message: "No cached IPA is stored yet for \(app.name). Import its IPA once to re-sign with custom options.",
                needsIPAImport: true
            )
            return
        }

        cancelActiveWork()
        activeDownload = nil
        cleanupStagingDirectories()
        isSheetPresented = true
        phase = .inspecting(label: "Loading cached IPA for \(app.name)…")

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let inspected = try await IPAPackageManager.unpackAndInspect(
                    ipaURL: cachedURL,
                    sourceName: app.sourceName,
                    fallbackIconURL: nil,
                    sourceDownloadURL: app.sourceDownloadURL
                )
                self.stagingDirectoriesToClean.append(inspected.workingDirectory)

                try Task.checkCancellation()
                let resolvedIdentity = signingStore.resolveRefreshSigningIdentity(for: app)
                    ?? signingStore.preferredSigningIdentityChoice
                self.selectedIdentity = resolvedIdentity
                var refreshOpts = Self.refreshOptions(
                    for: app,
                    bundle: inspected,
                    identity: resolvedIdentity ?? .appleID(UUID())
                )
                refreshOpts.injectElleKit = signingStore.enableElleKitByDefault
                self.options = refreshOpts
                self.phase = .configuring(inspected)
            } catch is CancellationError {
                // Cancelled by user
            } catch {
                self.phase = .failed(
                    title: "Could Not Open Cached IPA",
                    message: error.localizedDescription,
                    retryBundle: nil
                )
            }
        }
    }

    private struct FullReSignNeedsIPAError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct PreparedFullReSignPackage {
        let app: InstalledApp
        let signed: SignedAppArtifact
        let directoriesToCleanup: [URL]
    }

    private func executeSingleRefresh(
        app: InstalledApp,
        identity: SigningIdentityChoice,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor,
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16,
        sessionCache: inout AppleIDRefreshSessionCache,
        batchIndex: Int?,
        batchTotal: Int?
    ) async throws -> (app: InstalledApp, wasSignatureOnly: Bool) {
        // Fast path (SideStore-style): refresh only the provisioning profile(s) via `misagent`
        // without unpacking, Zsign re-signing, zipping, uploading, or invoking `installation_proxy`.
        let eligibility = try await AppSigningEngine.prepareFastProfileRefresh(
            for: app,
            identityChoice: identity,
            signingStore: signingStore,
            pairingStore: pairingStore,
            sessionCache: &sessionCache
        ) { [weak self] status in
            self?.updateActiveRefreshStage(.signing(status))
        }

        try Task.checkCancellation()

        switch eligibility {
        case .ready(let prepared):
            var cellularLease = CellularLoopbackLease.none
            do {
                cellularLease = try await tunnelMonitor.prepareLoopbackForLocalTransfer(
                    appName: app.name
                ) { [weak self] status in
                    self?.updateActiveRefreshStage(.preparing(status))
                }

                try Task.checkCancellation()
                updateActiveRefreshStage(.signing("Opening Remote Pairing tunnel…"))

                try await AppInstallerEngine.installProvisioningProfiles(
                    prepared.profiles,
                    appID: app.id,
                    appName: app.name,
                    pairingFileURL: pairingFileURL,
                    hostName: hostName,
                    peerHost: peerHost,
                    peerPort: peerPort
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch progress {
                        case .connectingTunnel:
                            self.updateActiveRefreshStage(.signing("Opening Remote Pairing tunnel…"))
                        case .installing(_, let fraction):
                            self.updateActiveRefreshStage(.installingProfile(fraction))
                        case .completed:
                            break
                        }
                    }
                }

                let updated = recordFastProfileRefreshResult(
                    app: app,
                    prepared: prepared,
                    signingStore: signingStore
                )

                if cellularLease.didDisableCellular {
                    let leaseToFinish = cellularLease
                    cellularLease = .none
                    await tunnelMonitor.finishLoopbackTransfer(leaseToFinish) { [weak self] status in
                        self?.updateActiveRefreshStage(.preparing(status))
                    }
                }

                _ = (batchIndex, batchTotal)
                return (updated, true)
            } catch let installError as AppInstallError where installError.isFallbackEligibleForFullReSign {
                let wasCellularDisabled = cellularLease.didDisableCellular
                if wasCellularDisabled {
                    let leaseToFinish = cellularLease
                    cellularLease = .none
                    await tunnelMonitor.finishLoopbackTransfer(leaseToFinish) { [weak self] status in
                        self?.updateActiveRefreshStage(.preparing(status))
                    }
                    try await tunnelMonitor.waitForInternetConnectivity { [weak self] status in
                        self?.updateActiveRefreshStage(.preparing(status))
                    }
                }

                let fallbackReason = "Profile-only refresh could not apply — performing full re-sign…"
                updateActiveRefreshStage(.preparing(fallbackReason))
                let updated = try await executeFullReSignRefresh(
                    app: app,
                    identity: identity,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    tunnelMonitor: tunnelMonitor,
                    pairingFileURL: pairingFileURL,
                    hostName: hostName,
                    peerHost: peerHost,
                    peerPort: peerPort,
                    fallbackReason: fallbackReason
                )
                _ = (batchIndex, batchTotal)
                return (updated, false)
            } catch {
                if cellularLease.didDisableCellular {
                    await tunnelMonitor.finishLoopbackTransfer(cellularLease)
                }
                throw error
            }

        case .requiresFullReSign(let reason):
            updateActiveRefreshStage(.preparing(reason))
            let updated = try await executeFullReSignRefresh(
                app: app,
                identity: identity,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelMonitor: tunnelMonitor,
                pairingFileURL: pairingFileURL,
                hostName: hostName,
                peerHost: peerHost,
                peerPort: peerPort,
                fallbackReason: reason
            )
            _ = (batchIndex, batchTotal)
            return (updated, false)
        }
    }

    @discardableResult
    private func recordFastProfileRefreshResult(
        app: InstalledApp,
        prepared: RefreshedProvisioningProfiles,
        signingStore: SigningStore
    ) -> InstalledApp {
        if app.isHostApp {
            signingStore.recordHostAppRefresh(
                bundleIdentifier: app.bundleIdentifier,
                teamID: prepared.teamID,
                teamName: prepared.teamName,
                profileName: prepared.primaryProfileName,
                expirationDate: prepared.expirationDate,
                signingOrigin: prepared.signingOrigin,
                signingIdentityName: prepared.signingIdentityName,
                signedWithAccountID: prepared.signedWithAccountID,
                signedWithCertificateID: prepared.signedWithCertificateID,
                signedCertificateSHA256: prepared.matchedCertificateSHA256
            )
            var updatedHost = app
            updatedHost.expirationDate = prepared.expirationDate
            updatedHost.teamName = prepared.teamName
            updatedHost.teamID = prepared.teamID
            updatedHost.profileName = prepared.primaryProfileName
            updatedHost.signingOrigin = prepared.signingOrigin
            updatedHost.signingIdentityName = prepared.signingIdentityName
            updatedHost.signedWithAccountID = prepared.signedWithAccountID
            updatedHost.signedWithCertificateID = prepared.signedWithCertificateID
            updatedHost.signedCertificateSHA256 = prepared.matchedCertificateSHA256
            updatedHost.lastRefreshedAt = Date()
            return updatedHost
        }

        let recordID = signingStore.stableInstalledAppID(forBundleIdentifier: app.bundleIdentifier)
        let existingRecord = signingStore.installedApps.first(where: { $0.id == recordID }) ?? app
        let updatedRecord = InstalledApp(
            id: recordID,
            name: existingRecord.name,
            bundleIdentifier: existingRecord.bundleIdentifier,
            version: existingRecord.version,
            signingOrigin: prepared.signingOrigin,
            signingIdentityName: prepared.signingIdentityName,
            teamName: prepared.teamName,
            teamID: prepared.teamID,
            profileName: prepared.primaryProfileName,
            expirationDate: prepared.expirationDate,
            systemIcon: existingRecord.systemIcon,
            iconFileName: existingRecord.iconFileName,
            isHostApp: false,
            hasEmbeddedProfile: true,
            signedWithAccountID: prepared.signedWithAccountID,
            signedWithCertificateID: prepared.signedWithCertificateID,
            appliedSpecialEntitlements: existingRecord.appliedSpecialEntitlements,
            extensionHandlingSummary: existingRecord.extensionHandlingSummary,
            sourceName: existingRecord.sourceName,
            installedAt: existingRecord.installedAt,
            cachedIPAFileName: existingRecord.cachedIPAFileName,
            savedExtensionHandling: existingRecord.savedExtensionHandling,
            sourceDownloadURL: existingRecord.sourceDownloadURL,
            lastRefreshedAt: Date(),
            signedCertificateSHA256: prepared.matchedCertificateSHA256 ?? existingRecord.signedCertificateSHA256,
            provisionedExtensionBundleIDs: prepared.provisionedExtensionBundleIDs.isEmpty
                ? existingRecord.provisionedExtensionBundleIDs
                : prepared.provisionedExtensionBundleIDs
        )
        signingStore.recordInstalledApp(updatedRecord, iconPNGData: nil)
        return updatedRecord
    }

    /// Full unpack -> Zsign -> repack -> AFC -> `installation_proxy` fallback used only when a
    /// fast signature-only `misagent` refresh cannot apply (e.g., certificate revoked/changed or team switched).
    private func executeFullReSignRefresh(
        app: InstalledApp,
        identity: SigningIdentityChoice,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        tunnelMonitor: TunnelVPNMonitor,
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16,
        fallbackReason: String
    ) async throws -> InstalledApp {
        // Phase 1 (Online): Stage/unpack/download + Zsign + repack IPA while Cellular Data is ON
        let prepared = try await prepareFullReSignPackage(
            app: app,
            identity: identity,
            signingStore: signingStore,
            pairingStore: pairingStore,
            fallbackReason: fallbackReason
        )

        var dirsToClean = prepared.directoriesToCleanup
        defer {
            let dirs = dirsToClean
            if !dirs.isEmpty {
                Task.detached(priority: .utility) {
                    for dir in dirs {
                        IPAPackageManager.cleanupDirectory(dir)
                    }
                }
            }
        }

        // Phase 2 (Local Loopback): Pause Cellular Data briefly if on Cellular-only, then install
        var cellularLease = CellularLoopbackLease.none
        do {
            cellularLease = try await tunnelMonitor.prepareLoopbackForLocalTransfer(
                appName: app.name
            ) { [weak self] status in
                self?.updateActiveRefreshStage(.preparing(status))
            }

            try Task.checkCancellation()
            let updated = try await installPreparedFullReSignPackage(
                prepared,
                signingStore: signingStore,
                tunnelMonitor: tunnelMonitor,
                cellularLease: cellularLease,
                pairingFileURL: pairingFileURL,
                hostName: hostName,
                peerHost: peerHost,
                peerPort: peerPort
            )
            if app.isHostApp {
                dirsToClean.removeAll()
            }

            if cellularLease.didDisableCellular {
                let leaseToFinish = cellularLease
                cellularLease = .none
                await tunnelMonitor.finishLoopbackTransfer(leaseToFinish) { [weak self] status in
                    self?.updateActiveRefreshStage(.preparing(status))
                }
            }

            return updated
        } catch {
            if cellularLease.didDisableCellular {
                await tunnelMonitor.finishLoopbackTransfer(cellularLease)
            }
            throw error
        }
    }

    /// Online half of full re-sign: stages host bundle or unpacks/downloads IPA, signs with Zsign,
    /// and repacks into a signed `.ipa` ready for local loopback installation.
    private func prepareFullReSignPackage(
        app: InstalledApp,
        identity: SigningIdentityChoice,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        fallbackReason: String
    ) async throws -> PreparedFullReSignPackage {
        var directoriesToCleanup: [URL] = []

        do {
            let inspected: InspectedIPABundle
            if app.isHostApp {
                updateActiveRefreshStage(.preparing("Staging SideCove app bundle…"))
                inspected = try await IPAPackageManager.stageAndInspectHostApp()
                directoriesToCleanup.append(inspected.workingDirectory)
            } else if let cachedURL = signingStore.cachedIPAURL(for: app) {
                updateActiveRefreshStage(.preparing("Unpacking cached IPA…"))
                inspected = try await IPAPackageManager.unpackAndInspect(
                    ipaURL: cachedURL,
                    sourceName: app.sourceName,
                    fallbackIconURL: nil,
                    sourceDownloadURL: app.sourceDownloadURL
                )
                directoriesToCleanup.append(inspected.workingDirectory)
            } else if let urlString = app.sourceDownloadURL, let downloadURL = URL(string: urlString) {
                updateActiveRefreshStage(.downloading(0))
                let downloadedURL = try await IPADownloader.downloadIPA(from: downloadURL) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.updateActiveRefreshStage(.downloading(progress.fractionCompleted))
                    }
                }
                directoriesToCleanup.append(downloadedURL.deletingLastPathComponent())
                try Task.checkCancellation()

                updateActiveRefreshStage(.preparing("Unpacking downloaded IPA…"))
                inspected = try await IPAPackageManager.unpackAndInspect(
                    ipaURL: downloadedURL,
                    sourceName: app.sourceName,
                    fallbackIconURL: nil,
                    sourceDownloadURL: urlString
                )
                directoriesToCleanup.append(inspected.workingDirectory)
            } else {
                throw FullReSignNeedsIPAError(
                    message: "\(fallbackReason) No cached IPA is stored for \(app.name). Import its IPA once to re-sign it with the current signing identity."
                )
            }

            try Task.checkCancellation()

            let refreshOptions = Self.refreshOptions(for: app, bundle: inspected, identity: identity)
            updateActiveRefreshStage(.signing("Preparing signing pipeline…"))

            let signed = try await AppSigningEngine.signAndPackage(
                bundle: inspected,
                options: refreshOptions,
                identityChoice: identity,
                signingStore: signingStore,
                pairingStore: pairingStore
            ) { [weak self] status in
                self?.updateActiveRefreshStage(.signing(status))
            }

            try Task.checkCancellation()
            return PreparedFullReSignPackage(
                app: app,
                signed: signed,
                directoriesToCleanup: directoriesToCleanup
            )
        } catch {
            let dirs = directoriesToCleanup
            if !dirs.isEmpty {
                Task.detached(priority: .utility) {
                    for dir in dirs {
                        IPAPackageManager.cleanupDirectory(dir)
                    }
                }
            }
            throw error
        }
    }

    /// Local loopback half of full re-sign: uploads the pre-signed `.ipa` over AFC and installs
    /// via `installation_proxy`. Requires no internet connection.
    private func installPreparedFullReSignPackage(
        _ prepared: PreparedFullReSignPackage,
        signingStore: SigningStore,
        tunnelMonitor: TunnelVPNMonitor,
        cellularLease: CellularLoopbackLease,
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16
    ) async throws -> InstalledApp {
        let app = prepared.app
        let signed = prepared.signed
        updateActiveRefreshStage(.uploading(0))

        // Persist pending self-reinstall metadata BEFORE invoking installation_proxy so that if
        // installd terminates SideCove mid-upgrade, the next launch verifies embedded.mobileprovision
        // and promotes this record without losing refresh history.
        if app.isHostApp, let exp = signed.expirationDate {
            signingStore.recordPendingHostSelfReinstall(
                bundleIdentifier: signed.bundleIdentifier,
                teamID: signed.teamID,
                teamName: signed.teamName,
                profileName: signed.profileName,
                expectedProfileUUID: signed.profileUUID,
                expirationDate: exp,
                signingOrigin: signed.signingOrigin,
                signingIdentityName: signed.signingIdentityName,
                signedWithAccountID: signed.signedWithAccountID,
                signedWithCertificateID: signed.signedWithCertificateID,
                signedCertificateSHA256: signed.signedCertificateSHA256
            )
        }

        // If installd terminates SideCove mid-host-upgrade while Cellular Data is paused,
        // persist a flag so the next launch automatically restores Cellular Data!
        if app.isHostApp && cellularLease.didDisableCellular {
            tunnelMonitor.markPendingCellularRestore(usedShortcut: cellularLease.usedShortcut)
        }

        // For host self-upgrade, delete local staging (~100 MB) right after AFC finishes uploading
        // so temp files aren't stranded if installd terminates SideCove during the upgrade.
        let hostDirsToCleanAfterUpload: [URL] = app.isHostApp ? prepared.directoriesToCleanup : []
        let cleanupAfterUpload: (@Sendable () -> Void)?
        if hostDirsToCleanAfterUpload.isEmpty {
            cleanupAfterUpload = nil
        } else {
            cleanupAfterUpload = {
                for dir in hostDirsToCleanAfterUpload {
                    IPAPackageManager.cleanupDirectory(dir)
                }
            }
        }

        do {
            try await AppInstallerEngine.installSignedIPA(
                ipaURL: signed.signedIPAURL,
                pairingFileURL: pairingFileURL,
                hostName: hostName,
                peerHost: peerHost,
                peerPort: peerPort,
                useUpgrade: app.isHostApp,
                isHostSelfInstall: app.isHostApp,
                onUploadFinished: cleanupAfterUpload
            ) { [weak self] stage in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch stage {
                    case .connectingTunnel:
                        self.updateActiveRefreshStage(.signing("Opening Remote Pairing tunnel…"))
                    case .uploading(let fraction):
                        self.updateActiveRefreshStage(.uploading(fraction))
                    case .installing(let fraction):
                        self.updateActiveRefreshStage(.installing(fraction))
                    case .completed:
                        break
                    }
                }
            }
        } catch {
            if app.isHostApp {
                signingStore.clearPendingHostSelfReinstall()
            }
            throw error
        }

        if app.isHostApp {
            if let exp = signed.expirationDate {
                signingStore.recordHostAppRefresh(
                    bundleIdentifier: signed.bundleIdentifier,
                    teamID: signed.teamID,
                    teamName: signed.teamName,
                    profileName: signed.profileName,
                    expirationDate: exp,
                    signingOrigin: signed.signingOrigin,
                    signingIdentityName: signed.signingIdentityName,
                    signedWithAccountID: signed.signedWithAccountID,
                    signedWithCertificateID: signed.signedWithCertificateID,
                    signedCertificateSHA256: signed.signedCertificateSHA256
                )
            }
            var updatedHost = app
            updatedHost.expirationDate = signed.expirationDate
            updatedHost.teamName = signed.teamName
            updatedHost.teamID = signed.teamID
            updatedHost.profileName = signed.profileName
            updatedHost.signingOrigin = signed.signingOrigin
            updatedHost.signingIdentityName = signed.signingIdentityName
            updatedHost.signedWithAccountID = signed.signedWithAccountID
            updatedHost.signedWithCertificateID = signed.signedWithCertificateID
            updatedHost.signedCertificateSHA256 = signed.signedCertificateSHA256
            updatedHost.lastRefreshedAt = Date()
            return updatedHost
        }

        let recordID = signingStore.stableInstalledAppID(forBundleIdentifier: signed.bundleIdentifier)
        let existingRecord = signingStore.installedApps.first(where: { $0.id == recordID })
        let cachedIPAFileName = await signingStore.persistCachedIPA(
            from: signed.signedIPAURL,
            for: recordID
        )

        let updatedRecord = InstalledApp(
            id: recordID,
            name: signed.appName,
            bundleIdentifier: signed.bundleIdentifier,
            version: signed.version,
            signingOrigin: signed.signingOrigin,
            signingIdentityName: signed.signingIdentityName,
            teamName: signed.teamName,
            teamID: signed.teamID,
            profileName: signed.profileName,
            expirationDate: signed.expirationDate,
            systemIcon: app.systemIcon,
            iconFileName: existingRecord?.iconFileName,
            isHostApp: false,
            hasEmbeddedProfile: true,
            signedWithAccountID: signed.signedWithAccountID,
            signedWithCertificateID: signed.signedWithCertificateID,
            appliedSpecialEntitlements: signed.appliedSpecialEntitlements,
            extensionHandlingSummary: signed.extensionHandlingSummary ?? existingRecord?.extensionHandlingSummary,
            sourceName: signed.sourceName ?? existingRecord?.sourceName,
            installedAt: existingRecord?.installedAt ?? app.installedAt,
            cachedIPAFileName: cachedIPAFileName ?? existingRecord?.cachedIPAFileName,
            savedExtensionHandling: signed.extensionHandling,
            sourceDownloadURL: signed.sourceDownloadURL ?? existingRecord?.sourceDownloadURL,
            lastRefreshedAt: Date(),
            signedCertificateSHA256: signed.signedCertificateSHA256,
            provisionedExtensionBundleIDs: signed.provisionedExtensionBundleIDs.isEmpty
                ? existingRecord?.provisionedExtensionBundleIDs
                : signed.provisionedExtensionBundleIDs
        )

        signingStore.recordInstalledApp(updatedRecord, iconPNGData: signed.iconPNGData)
        return updatedRecord
    }

    private func updateActiveRefreshStage(_ stage: AppRefreshStage) {
        guard var current = activeRefresh else { return }
        current.stage = stage
        activeRefresh = current
    }

    private static func refreshOptions(
        for app: InstalledApp,
        bundle: InspectedIPABundle,
        identity: SigningIdentityChoice
    ) -> IPACustomizationOptions {
        let inferredExtensionMode: ExtensionHandlingMode
        if let saved = app.savedExtensionHandling {
            inferredExtensionMode = saved
        } else if let summary = app.extensionHandlingSummary?.lowercased() {
            if summary.contains("removed") {
                inferredExtensionMode = .removeExtensions
            } else if summary.contains("separately") {
                inferredExtensionMode = .keepAppExtensions
            } else {
                inferredExtensionMode = .onlyRegisterMainBundle
            }
        } else {
            inferredExtensionMode = identity.isAppleID ? .onlyRegisterMainBundle : .keepAppExtensions
        }

        let specialSet = Set(app.appliedSpecialEntitlements)
        let addGetTaskAllow: Bool
        if app.isHostApp {
            addGetTaskAllow = bundle.hasGetTaskAllow || identity.isAppleID
        } else {
            addGetTaskAllow = specialSet.contains("get-task-allow") || bundle.hasGetTaskAllow
        }
        let addIncreasedMemory = specialSet.contains("com.apple.developer.kernel.increased-memory-limit")
            || bundle.hasIncreasedMemoryLimit
        let addExtendedVA = specialSet.contains("com.apple.developer.kernel.extended-virtual-addressing")
            || bundle.hasExtendedVirtualAddressing

        // Keep appendTeamID = false so the bundle identifier remains identical to the installed app
        // and iOS updates the app in-place without losing app data.
        return IPACustomizationOptions(
            customAppName: app.isHostApp ? bundle.originalAppName : app.name,
            customBundleIdentifier: app.bundleIdentifier,
            customIconPNGData: nil,
            appendTeamID: false,
            extensionHandling: inferredExtensionMode,
            addGetTaskAllow: addGetTaskAllow,
            addIncreasedMemoryLimit: addIncreasedMemory,
            addExtendedVirtualAddressing: addExtendedVA
        )
    }

    func completeActiveOTAInstall() {
        activeOTAInstaller?.finishNow()
    }

    func returnToConfiguration(_ bundle: InspectedIPABundle) {
        phase = .configuring(bundle)
    }

    /// Stages one or more user-selected `.dylib`, `.deb`, or `.framework` files into a temporary
    /// per-install directory and attaches them to `options.injectedTweakURLs`.
    func attachTweakFiles(from securityScopedURLs: [URL]) -> [String] {
        var errors: [String] = []
        let stagingDir: URL
        if let existing = attachedTweaksStagingDir,
           FileManager.default.fileExists(atPath: existing.path) {
            stagingDir = existing
        } else {
            do {
                let created = try IPAPackageManager.makeStagingDirectory(prefix: "Tweaks")
                attachedTweaksStagingDir = created
                stagingDirectoriesToClean.append(created)
                stagingDir = created
            } catch {
                return [error.localizedDescription]
            }
        }

        for sourceURL in securityScopedURLs {
            do {
                let stagedURL = try TweakInjectionEngine.stageAttachedTweak(
                    from: sourceURL,
                    into: stagingDir
                )
                let stagedCanon = ContainerStorage.canonicalPath(stagedURL.path)
                let stagedName = stagedURL.lastPathComponent.lowercased()
                if let existingIndex = options.injectedTweakURLs.firstIndex(where: {
                    ContainerStorage.canonicalPath($0.path) == stagedCanon
                        || $0.lastPathComponent.lowercased() == stagedName
                }) {
                    options.injectedTweakURLs[existingIndex] = stagedURL
                } else {
                    options.injectedTweakURLs.append(stagedURL)
                }
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        return errors
    }

    func removeAttachedTweak(at url: URL) {
        let targetCanon = ContainerStorage.canonicalPath(url.path)
        options.injectedTweakURLs.removeAll {
            ContainerStorage.canonicalPath($0.path) == targetCanon
        }
        if let stagingDir = attachedTweaksStagingDir {
            let stagingPrefix = ContainerStorage.canonicalPath(stagingDir.path) + "/"
            if targetCanon.hasPrefix(stagingPrefix) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func clearAttachedTweaks() {
        let current = options.injectedTweakURLs
        options.injectedTweakURLs.removeAll()
        if let stagingDir = attachedTweaksStagingDir {
            let stagingPrefix = ContainerStorage.canonicalPath(stagingDir.path) + "/"
            for url in current {
                let canon = ContainerStorage.canonicalPath(url.path)
                if canon.hasPrefix(stagingPrefix) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    func dismissAndCleanup() {
        cancelActiveWork()
        isSheetPresented = false
        cleanupStagingDirectories()
    }

    // MARK: - Private Helpers

    private func cleanupStagingDirectories() {
        let dirs = stagingDirectoriesToClean
        stagingDirectoriesToClean = []
        attachedTweaksStagingDir = nil
        guard !dirs.isEmpty else { return }
        Task.detached(priority: .utility) {
            for dir in dirs {
                IPAPackageManager.cleanupDirectory(dir)
            }
        }
    }

    private func prepareConfiguration(
        for inspected: InspectedIPABundle,
        signingStore: SigningStore,
        updatingInstalledApp: InstalledApp? = nil
    ) {
        if let existing = updatingInstalledApp {
            let resolvedIdentity = signingStore.resolveRefreshSigningIdentity(for: existing)
                ?? signingStore.preferredSigningIdentityChoice
            selectedIdentity = resolvedIdentity
            var refreshOpts = Self.refreshOptions(
                for: existing,
                bundle: inspected,
                identity: resolvedIdentity ?? .appleID(UUID())
            )
            refreshOpts.injectElleKit = signingStore.enableElleKitByDefault
            options = refreshOpts
        } else {
            let defaultChoice = signingStore.preferredSigningIdentityChoice
            selectedIdentity = defaultChoice
            options = IPACustomizationOptions.defaults(
                for: inspected,
                isAppleID: defaultChoice?.isAppleID ?? false,
                injectElleKit: signingStore.enableElleKitByDefault
            )
        }
        phase = .configuring(inspected)
    }

    private func cancelActiveWork() {
        activeOTAInstaller?.stop()
        activeOTAInstaller = nil
        activeTask?.cancel()
        activeTask = nil
        endInstallBackgroundTask()
    }
}

// MARK: - Root Modifier Attaching Confirmation Alert + Install Sheet Globally

struct AppInstallHostModifier: ViewModifier {
    @Environment(AppInstallCoordinator.self) private var coordinator
    @Environment(SigningStore.self) private var signingStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor

    @State private var isShowingRefreshIPAImporter = false

    private static var ipaContentTypes: [UTType] {
        var types: [UTType] = []
        if let ipa = UTType(filenameExtension: "ipa") {
            types.append(ipa)
        }
        types.append(.archive)
        types.append(.data)
        return types
    }

    func body(content: Content) -> some View {
        @Bindable var bindableCoordinator = coordinator

        content
            .alert(
                confirmationTitle,
                isPresented: Binding(
                    get: { coordinator.pendingConfirmation != nil },
                    set: { if !$0 { coordinator.pendingConfirmation = nil } }
                ),
                presenting: coordinator.pendingConfirmation
            ) { request in
                Button("Cancel", role: .cancel) {
                    coordinator.pendingConfirmation = nil
                }
                Button(request.isUpdate ? "Update" : "Install") {
                    coordinator.confirmSourceInstall(signingStore: signingStore)
                }
            } message: { request in
                Text(confirmationMessage(for: request))
            }
            .sheet(
                isPresented: $bindableCoordinator.isSheetPresented,
                onDismiss: {
                    if tunnelMonitor.pendingManualCellularPrompt != nil {
                        tunnelMonitor.cancelManualCellularPrompt()
                    }
                    coordinator.dismissAndCleanup()
                }
            ) {
                AppInstallSheet()
            }
            .fileImporter(
                isPresented: $isShowingRefreshIPAImporter,
                allowedContentTypes: Self.ipaContentTypes,
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    coordinator.startLocalIPAImport(from: url, signingStore: signingStore)
                }
            }
            .background {
                Color.clear
                    .sheet(
                        item: Binding(
                            get: {
                                coordinator.isSheetPresented ? nil : tunnelMonitor.pendingManualCellularPrompt
                            },
                            set: { newValue in
                                if newValue == nil && tunnelMonitor.pendingManualCellularPrompt != nil {
                                    tunnelMonitor.cancelManualCellularPrompt()
                                }
                            }
                        )
                    ) { prompt in
                        NavigationStack {
                            ManualCellularHandoffView(prompt: prompt)
                                .navigationTitle("Turn On Airplane Mode")
                                .navigationBarTitleDisplayMode(.inline)
                        }
                        .presentationDetents([.medium, .large])
                        .interactiveDismissDisabled()
                    }
                    .alert(
                        coordinator.downloadError?.title ?? "Download Failed",
                        isPresented: Binding(
                            get: { coordinator.downloadError != nil },
                            set: { if !$0 { coordinator.downloadError = nil } }
                        ),
                        presenting: coordinator.downloadError
                    ) { _ in
                        Button("OK", role: .cancel) {
                            coordinator.downloadError = nil
                        }
                    } message: { error in
                        Text(error.message)
                    }
                    .background {
                        Color.clear
                            .alert(
                                coordinator.refreshError?.title ?? "Refresh Failed",
                                isPresented: Binding(
                                    get: { coordinator.refreshError != nil },
                                    set: { if !$0 { coordinator.refreshError = nil } }
                                ),
                                presenting: coordinator.refreshError
                            ) { error in
                                if error.needsIPAImport {
                                    Button("Import IPA to Re-Sign") {
                                        isShowingRefreshIPAImporter = true
                                    }
                                    Button("Cancel", role: .cancel) {}
                                } else if let retryApp = error.app {
                                    Button("Retry") {
                                        coordinator.refreshAppInstantly(
                                            retryApp,
                                            signingStore: signingStore,
                                            pairingStore: pairingStore,
                                            tunnelMonitor: tunnelMonitor
                                        )
                                    }
                                    Button("OK", role: .cancel) {}
                                } else {
                                    Button("OK", role: .cancel) {}
                                }
                            } message: { error in
                                Text(error.message)
                            }
                    }
            }
    }

    private var confirmationTitle: String {
        guard let request = coordinator.pendingConfirmation else {
            return "Install App?"
        }
        return request.isUpdate ? "Update \(request.app.name)?" : "Install \(request.app.name)?"
    }

    private func confirmationMessage(for request: PendingSourceInstallRequest) -> String {
        var parts = ["v\(request.displayVersion)"]
        if request.sizeDescription != "—" && !request.sizeDescription.isEmpty {
            parts.append(request.sizeDescription)
        }
        let resolvedSourceName = request.version?.sourceName ?? request.app.sourceName
        if !resolvedSourceName.isEmpty {
            parts.append(resolvedSourceName)
        }
        if let existing = request.updatingInstalledApp {
            let extra = parts.dropFirst()
            let detail = extra.isEmpty
                ? "updating from v\(existing.version)"
                : "updating from v\(existing.version) • \(extra.joined(separator: " • "))"
            return "SideCove will download v\(request.displayVersion) (\(detail)) and let you review options and sign the update in-place."
        }
        return "SideCove will download the IPA (\(parts.joined(separator: " • "))) and let you customize app details, extensions, entitlements, and signing identity before installing."
    }
}

extension View {
    func appInstallHost() -> some View {
        modifier(AppInstallHostModifier())
    }
}

// MARK: - Inline Circular Download Progress & Reusable Get Button

struct CircularDownloadProgressView: View {
    let progress: Double
    let isIndeterminate: Bool
    let tint: Color
    let trackColor: Color
    var size: CGFloat = 18
    var lineWidth: CGFloat = 2.2

    @State private var isSpinning = false

    private var clampedProgress: Double {
        min(max(progress, 0.02), 1.0)
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(trackColor, lineWidth: lineWidth)

            if isIndeterminate {
                Circle()
                    .trim(from: 0, to: 0.30)
                    .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(isSpinning ? 360 : 0))
                    .onAppear {
                        isSpinning = false
                        withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                            isSpinning = true
                        }
                    }
                    .onDisappear {
                        isSpinning = false
                    }
            } else {
                Circle()
                    .trim(from: 0, to: clampedProgress)
                    .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.15), value: clampedProgress)
            }

            RoundedRectangle(cornerRadius: max(1.5, size * 0.1), style: .continuous)
                .fill(tint)
                .frame(width: size * 0.32, height: size * 0.32)
        }
        .frame(width: size, height: size)
    }
}

enum SourceGetButtonStyle {
    case standard
    case overlay
    case compactOverlay
}

struct SourceGetButton: View {
    @Environment(AppInstallCoordinator.self) private var installCoordinator
    @Environment(SigningStore.self) private var signingStore
    @Environment(ContainerStore.self) private var containerStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor

    let app: AltSourceApp
    var style: SourceGetButtonStyle = .standard
    var onTapWhenIdle: (() -> Void)? = nil

    private var actionState: SourceAppPrimaryActionState {
        installCoordinator.primarySourceActionState(
            for: app,
            signingStore: signingStore,
            containerStore: containerStore
        )
    }

    private var activeDownload: ActiveSourceDownload? {
        installCoordinator.activeDownload(for: app)
    }

    private var activeContainerDownload: ActiveContainerDownload? {
        containerStore.activeDownload(for: app)
    }

    private var activeRefresh: ActiveAppRefresh? {
        switch actionState {
        case .refreshSideloaded(let installed), .updateSideloaded(let installed):
            return installCoordinator.activeRefresh(for: installed)
        case .install, .refreshContainer, .updateContainer:
            return nil
        }
    }

    private var foregroundTint: Color {
        switch style {
        case .standard:
            Color.accentColor
        case .overlay, .compactOverlay:
            .white
        }
    }

    private var trackColor: Color {
        switch style {
        case .standard:
            Color.accentColor.opacity(0.22)
        case .overlay, .compactOverlay:
            Color.white.opacity(0.32)
        }
    }

    private var pillBackground: Color {
        switch style {
        case .standard:
            Color(.tertiarySystemFill)
        case .overlay, .compactOverlay:
            Color.white.opacity(0.24)
        }
    }

    private var ringSize: CGFloat {
        style == .compactOverlay ? 16 : 18
    }

    private var minPillWidth: CGFloat {
        style == .compactOverlay ? 56 : 68
    }

    private var minPillHeight: CGFloat {
        style == .compactOverlay ? 26 : 30
    }

    var body: some View {
        Button {
            if activeDownload != nil {
                installCoordinator.cancelInlineDownload()
            } else if activeRefresh != nil {
                installCoordinator.cancelActiveRefresh()
            } else if activeContainerDownload != nil {
                containerStore.cancelSourceInstall()
            } else if let onTapWhenIdle {
                onTapWhenIdle()
            } else {
                installCoordinator.performPrimarySourceAction(
                    for: app,
                    signingStore: signingStore,
                    containerStore: containerStore,
                    pairingStore: pairingStore,
                    tunnelMonitor: tunnelMonitor
                )
            }
        } label: {
            Group {
                if let download = activeDownload {
                    CircularDownloadProgressView(
                        progress: download.progress,
                        isIndeterminate: download.isUnpacking || download.progress <= 0.005,
                        tint: foregroundTint,
                        trackColor: trackColor,
                        size: ringSize
                    )
                } else if let refresh = activeRefresh {
                    CircularDownloadProgressView(
                        progress: refresh.stage.progress ?? 0,
                        isIndeterminate: refresh.stage.progress == nil || (refresh.stage.progress ?? 0) <= 0.005,
                        tint: foregroundTint,
                        trackColor: trackColor,
                        size: ringSize
                    )
                } else if let containerDownload = activeContainerDownload {
                    CircularDownloadProgressView(
                        progress: containerDownload.progress,
                        isIndeterminate: containerDownload.isProcessing || containerDownload.progress <= 0.005,
                        tint: foregroundTint,
                        trackColor: trackColor,
                        size: ringSize
                    )
                } else {
                    Text(actionState.buttonTitle)
                        .font(style == .compactOverlay ? .caption.weight(.bold) : .subheadline.weight(.bold))
                        .foregroundStyle(foregroundTint)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(minWidth: minPillWidth, minHeight: minPillHeight)
            .padding(.horizontal, style == .compactOverlay ? 9 : 12)
            .background(pillBackground, in: Capsule())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if let download = activeDownload {
            if download.isUnpacking {
                return "Unpacking \(app.name). Tap to cancel."
            }
            return "Downloading \(app.name), \(Int(download.progress * 100)) percent. Tap to cancel."
        }
        if activeRefresh != nil {
            return "Cancel refreshing \(app.name)"
        }
        if let containerDownload = activeContainerDownload {
            if containerDownload.isProcessing {
                return "\(containerDownload.statusLabel) \(app.name). Tap to cancel."
            }
            return "Downloading \(app.name), \(Int(containerDownload.progress * 100)) percent. Tap to cancel."
        }
        switch actionState {
        case .install:
            return "Install \(app.name)"
        case .refreshSideloaded, .refreshContainer:
            return "Refresh \(app.name)"
        case .updateSideloaded, .updateContainer:
            return "Update \(app.name)"
        }
    }
}

// MARK: - Pre-Signing Customization & Install Sheet

struct AppInstallSheet: View {
    @Environment(AppInstallCoordinator.self) private var coordinator
    @Environment(SigningStore.self) private var signingStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor

    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showIconFileImporter = false
    @State private var showTweakFileImporter = false
    @State private var showElleKitFileImporter = false
    @State private var showEntitlementsExpanded = false
    @State private var showLibraryTweaksExpanded = false
    @State private var showAppleIDSignInSheet = false
    @State private var showCertificateImportSheet = false
    @State private var availableTweaks: [AvailableTweakFile] = []
    @State private var locatedElleKitURL: URL? = TweakInjectionEngine.locateElleKit()
    @State private var tweakImportError: String?

    private static var tweakImportContentTypes: [UTType] {
        var types: [UTType] = [.archive, .framework, .folder, .data]
        if let deb = UTType(filenameExtension: "deb") {
            types.insert(deb, at: 0)
        }
        if let dylib = UTType(filenameExtension: "dylib") {
            types.insert(dylib, at: 0)
        }
        return types
    }

    var body: some View {
        NavigationStack {
            Group {
                if let cellularPrompt = tunnelMonitor.pendingManualCellularPrompt {
                    ManualCellularHandoffView(prompt: cellularPrompt)
                } else {
                    switch coordinator.phase {
                    case .downloading(let appName, let sourceName, let progress, let bytesWritten, let totalBytes):
                        downloadingView(
                            appName: appName,
                            sourceName: sourceName,
                            progress: progress,
                            bytesWritten: bytesWritten,
                            totalBytes: totalBytes
                        )

                    case .inspecting(let label):
                        inspectingView(label: label)

                    case .configuring(let bundle):
                        configurationForm(for: bundle)

                    case .signing(let bundle, let status):
                        pipelineProgressView(
                            bundle: bundle,
                            stageTitle: "Signing App",
                            detail: status,
                            progress: nil,
                            symbol: "signature"
                        )

                    case .uploading(let bundle, let progress):
                        pipelineProgressView(
                            bundle: bundle,
                            stageTitle: "Uploading to Device",
                            detail: "Transferring signed IPA via AFC staging (\(Int(progress * 100))%)…",
                            progress: progress,
                            symbol: "arrow.up.doc.fill"
                        )

                    case .installing(let bundle, let progress):
                        pipelineProgressView(
                            bundle: bundle,
                            stageTitle: "Installing on Device",
                            detail: "Installing via Remote Pairing InstallationProxy (\(Int(progress * 100))%)…",
                            progress: progress,
                            symbol: "arrow.down.app.fill"
                        )

                    case .otaInstalling(let bundle, let status, let progress):
                        otaInstallingView(bundle: bundle, status: status, progress: progress)

                    case .completed(let installedApp, let iconData):
                        completedView(app: installedApp, iconData: iconData)

                    case .failed(let title, let message, let retryBundle):
                        failedView(title: title, message: message, retryBundle: retryBundle)
                    }
                }
            }
            .navigationTitle(tunnelMonitor.pendingManualCellularPrompt != nil ? "Turn On Airplane Mode" : navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if tunnelMonitor.pendingManualCellularPrompt != nil {
                        EmptyView()
                    } else if case .completed = coordinator.phase {
                        EmptyView()
                    } else {
                        Button("Cancel") {
                            coordinator.dismissAndCleanup()
                        }
                    }
                }
                if tunnelMonitor.pendingManualCellularPrompt == nil,
                   case .configuring(let bundle) = coordinator.phase {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Sign & Install") {
                            coordinator.beginSignAndInstall(
                                bundle: bundle,
                                signingStore: signingStore,
                                pairingStore: pairingStore,
                                tunnelMonitor: tunnelMonitor
                            )
                        }
                        .fontWeight(.semibold)
                        .disabled(!canStartSigning)
                    }
                }
            }
            .interactiveDismissDisabled(coordinator.phase.isBusy || tunnelMonitor.pendingManualCellularPrompt != nil)
        }
        .sheet(isPresented: $showAppleIDSignInSheet) {
            AppleIDSignInSheet()
                .onDisappear {
                    if coordinator.selectedIdentity == nil, let latest = signingStore.appleAccounts.first {
                        coordinator.selectedIdentity = .appleID(latest.id)
                    }
                }
        }
        .sheet(isPresented: $showCertificateImportSheet) {
            ImportCertificateSheet()
                .onDisappear {
                    if coordinator.selectedIdentity == nil, let latest = signingStore.certificates.first {
                        coordinator.selectedIdentity = .certificate(latest.id)
                    }
                }
        }
        .fileImporter(
            isPresented: $showIconFileImporter,
            allowedContentTypes: [.png, .jpeg, .image],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                loadCustomIcon(from: url)
            }
        }
        .background {
            Color.clear
                .fileImporter(
                    isPresented: $showTweakFileImporter,
                    allowedContentTypes: Self.tweakImportContentTypes,
                    allowsMultipleSelection: true
                ) { result in
                    tweakImportError = nil
                    switch result {
                    case .success(let urls):
                        let errors = coordinator.attachTweakFiles(from: urls)
                        if !errors.isEmpty {
                            tweakImportError = errors.joined(separator: "\n")
                        }
                        locatedElleKitURL = TweakInjectionEngine.locateElleKit()
                    case .failure(let error):
                        tweakImportError = error.localizedDescription
                    }
                }
                .background {
                    Color.clear
                        .fileImporter(
                            isPresented: $showElleKitFileImporter,
                            allowedContentTypes: Self.tweakImportContentTypes,
                            allowsMultipleSelection: false
                        ) { result in
                            tweakImportError = nil
                            switch result {
                            case .success(let urls):
                                guard let url = urls.first else { return }
                                do {
                                    _ = try TweakInjectionEngine.importElleKit(from: url)
                                    locatedElleKitURL = TweakInjectionEngine.locateElleKit()
                                } catch {
                                    tweakImportError = error.localizedDescription
                                }
                            case .failure(let error):
                                tweakImportError = error.localizedDescription
                            }
                        }
                }
        }
        .onAppear {
            availableTweaks = TweakInjectionEngine.discoverAvailableTweaks()
            locatedElleKitURL = TweakInjectionEngine.locateElleKit()
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data),
                   let png = image.pngData() {
                    coordinator.options.customIconPNGData = png
                }
                selectedPhotoItem = nil
            }
        }
    }

    private var navigationTitle: String {
        switch coordinator.phase {
        case .downloading: "Downloading IPA"
        case .inspecting: "Preparing IPA"
        case .configuring: "Configure & Sign"
        case .signing: "Signing"
        case .uploading: "Uploading"
        case .installing: "Installing"
        case .otaInstalling: "OTA Install"
        case .completed: "Installed"
        case .failed: "Install Error"
        }
    }

    private var canStartSigning: Bool {
        guard coordinator.selectedIdentity != nil else { return false }
        let trimmedID = coordinator.options.customBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedID.isEmpty
    }

    private var selectedTeamID: String? {
        switch coordinator.selectedIdentity {
        case .appleID(let id):
            return signingStore.appleAccounts.first(where: { $0.id == id })?.teamID
        case .certificate(let id):
            return signingStore.certificates.first(where: { $0.id == id })?.teamID
        case nil:
            return nil
        }
    }

    private var selectedCertificate: SigningCertificate? {
        guard case .certificate(let id) = coordinator.selectedIdentity else { return nil }
        return signingStore.certificates.first(where: { $0.id == id })
    }

    private var selectedAppleAccount: AppleIDAccount? {
        guard case .appleID(let id) = coordinator.selectedIdentity else { return nil }
        return signingStore.appleAccounts.first(where: { $0.id == id })
    }

    // MARK: - Stage 1: Downloading View

    private func downloadingView(
        appName: String,
        sourceName: String?,
        progress: Double,
        bytesWritten: Int64,
        totalBytes: Int64
    ) -> some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.pulse)

            VStack(spacing: 6) {
                Text("Downloading \(appName)")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                if let sourceName, !sourceName.isEmpty {
                    Text(sourceName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 8) {
                if totalBytes > 0 {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                    HStack {
                        Text(ByteCountFormatter.string(fromByteCount: bytesWritten, countStyle: .file))
                        Spacer()
                        Text("\(Int(progress * 100))% • \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                    if bytesWritten > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: bytesWritten, countStyle: .file))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 28)

            Spacer()
        }
        .padding()
    }

    // MARK: - Stage 2: Inspecting View

    private func inspectingView(label: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text(label)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("Reading Info.plist, App Icon, PlugIns extensions, and Mach-O entitlements…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
        .padding()
    }

    // MARK: - Stage 3: Pre-Signing Configuration Form

    @ViewBuilder
    private func configurationForm(for bundle: InspectedIPABundle) -> some View {
        @Bindable var bindableCoordinator = coordinator

        let effectiveBundleID = coordinator.options.effectiveBundleIdentifier(teamID: selectedTeamID)
        let activeIconData = coordinator.options.customIconPNGData ?? bundle.iconData

        Form {
            // MARK: App Identity (Icon, Name, Bundle ID, Append Team ID)
            Section {
                HStack(spacing: 14) {
                    appIconPreview(iconData: activeIconData, size: 68)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("App Icon")
                            .font(.subheadline.weight(.semibold))

                        HStack(spacing: 8) {
                            PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                                Label("Photos", systemImage: "photo")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                showIconFileImporter = true
                            } label: {
                                Label("Files", systemImage: "folder")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if coordinator.options.customIconPNGData != nil {
                                Button("Reset", role: .destructive) {
                                    coordinator.options.customIconPNGData = nil
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }

                        Text("v\(bundle.version)\(bundle.minimumOSVersion.map { " • iOS \($0)+" } ?? "")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                HStack {
                    Text("App Name")
                        .foregroundStyle(.secondary)
                    TextField("App Name", text: $bindableCoordinator.options.customAppName)
                        .multilineTextAlignment(.trailing)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("App ID")
                            .foregroundStyle(.secondary)
                        TextField("com.example.app", text: $bindableCoordinator.options.customBundleIdentifier)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                            .multilineTextAlignment(.trailing)
                    }

                    if effectiveBundleID != coordinator.options.customBundleIdentifier {
                        HStack(spacing: 4) {
                            Text("Effective ID:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(effectiveBundleID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Toggle(isOn: $bindableCoordinator.options.appendTeamID) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Append Team ID")
                        if let teamID = selectedTeamID, !teamID.isEmpty, teamID != "—" {
                            Text("Appends .\(teamID) to prevent App ID collisions")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Appends your selected signing team ID to the Bundle ID")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("App Details")
            }

            // MARK: Signing Identity Picker (Apple ID Accounts & Imported Certificates)
            Section {
                if signingStore.appleAccounts.isEmpty && signingStore.certificates.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("No signing account or certificate imported", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)

                        Text("Sign in with an Apple ID or import a .p12 + .mobileprovision certificate to sign this app.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                showAppleIDSignInSheet = true
                            } label: {
                                Label("Sign In Apple ID", systemImage: "person.badge.plus")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button {
                                showCertificateImportSheet = true
                            } label: {
                                Label("Import Cert", systemImage: "doc.badge.plus")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(signingStore.appleAccounts) { account in
                        signingIdentityRow(
                            choice: .appleID(account.id),
                            title: account.appleID,
                            subtitle: "\(account.accountTier.displayName) • Team \(account.teamID ?? "—") • \(account.appIDsSummary) App IDs",
                            badgeText: account.accountTier == .free ? "Free Apple ID" : "Paid Apple ID",
                            badgeColor: account.accountTier == .free ? .blue : .indigo,
                            systemImage: account.accountTier == .free ? "person.crop.circle" : "person.crop.circle.badge.checkmark",
                            warningText: nil
                        )
                    }

                    ForEach(signingStore.certificates) { cert in
                        let warning: String? = cert.isExpired
                            ? "Expired"
                            : (cert.ocspStatus.isRevoked ? "Revoked" : nil)
                        signingIdentityRow(
                            choice: .certificate(cert.id),
                            title: cert.displayName,
                            subtitle: "\(cert.distributionTypeLabel) • \(cert.profileName) • \(cert.expirationSummary)",
                            badgeText: "Certificate",
                            badgeColor: .purple,
                            systemImage: "checkmark.seal.fill",
                            warningText: warning
                        )
                    }

                    HStack(spacing: 12) {
                        Button {
                            showAppleIDSignInSheet = true
                        } label: {
                            Label("Add Apple ID", systemImage: "person.badge.plus")
                                .font(.caption.weight(.medium))
                        }
                        Spacer()
                        Button {
                            showCertificateImportSheet = true
                        } label: {
                            Label("Import Certificate", systemImage: "doc.badge.plus")
                                .font(.caption.weight(.medium))
                        }
                    }
                }
            } header: {
                Text("Signing Account or Certificate")
            } footer: {
                if let labelSummary = selectedIdentityLabelSummary {
                    Text("Installed app will be labeled in Apps under \(labelSummary).")
                } else {
                    Text("Choose which imported Apple ID account or certificate to sign with.")
                }
            }

            // MARK: App Extensions (PlugIns/*.appex & Extensions/*.appex)
            Section {
                if bundle.extensions.isEmpty {
                    Label("No App Extensions (PlugIns / Extensions) found in this IPA", systemImage: "puzzlepiece.extension")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Extensions", selection: $bindableCoordinator.options.extensionHandling) {
                        ForEach(ExtensionHandlingMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)

                    Text(coordinator.options.extensionHandling.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    let effectiveMainID = coordinator.options.effectiveBundleIdentifier(teamID: selectedTeamID)

                    ForEach(bundle.extensions) { ext in
                        let rewrittenID = coordinator.options.rewrittenExtensionBundleID(
                            for: ext,
                            originalMainBundleID: bundle.originalBundleIdentifier,
                            teamID: selectedTeamID
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: "puzzlepiece.extension.fill")
                                    .foregroundStyle(coordinator.options.extensionHandling == .removeExtensions ? Color.secondary : Color.orange)
                                Text(ext.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .strikethrough(coordinator.options.extensionHandling == .removeExtensions)
                                Spacer()
                                Text(ext.friendlyExtensionKind)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            switch coordinator.options.extensionHandling {
                            case .removeExtensions:
                                Text("Will be removed before signing")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            case .onlyRegisterMainBundle:
                                Text(rewrittenID)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("Uses main App ID (\(effectiveMainID))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            case .keepAppExtensions:
                                Text(rewrittenID)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("Registers separate App ID")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("App Extensions (\(bundle.extensions.count))")
            } footer: {
                if !bundle.extensions.isEmpty, let account = selectedAppleAccount, account.accountTier == .free {
                    switch coordinator.options.extensionHandling {
                    case .onlyRegisterMainBundle:
                        Text("Uses only 1 of your 10 weekly Free Apple ID App IDs while keeping all \(bundle.extensions.count) extension(s) via the main provisioning profile.")
                    case .keepAppExtensions:
                        Text("Registers \(bundle.extensions.count + 1) of your 10 weekly Free Apple ID App IDs (1 main app + \(bundle.extensions.count) extension(s)).")
                    case .removeExtensions:
                        Text("Uses 1 of your 10 weekly Free Apple ID App IDs; extensions will be removed before signing.")
                    }
                }
            }

            // MARK: Special Entitlements & Discovered Entitlements
            Section {
                Toggle(isOn: $bindableCoordinator.options.addGetTaskAllow) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("get-task-allow")
                            .font(.subheadline.monospaced())
                        Text("Enables JIT compilation and debugger attachment")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: $bindableCoordinator.options.addIncreasedMemoryLimit) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Increased Memory Limit")
                            .font(.subheadline)
                        Text("com.apple.developer.kernel.increased-memory-limit")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: $bindableCoordinator.options.addExtendedVirtualAddressing) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Extended Virtual Addressing")
                            .font(.subheadline)
                        Text("com.apple.developer.kernel.extended-virtual-addressing")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                if let warning = specialEntitlementProfileWarning {
                    Label(warning, systemImage: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                DisclosureGroup(
                    "Discovered Entitlements (\(bundle.allEntitlements.count))",
                    isExpanded: $showEntitlementsExpanded
                ) {
                    if bundle.allEntitlements.isEmpty {
                        Text("No embedded Mach-O entitlements were found in this IPA.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bundle.allEntitlements) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(entry.key)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(entry.isSpecialEntitlement ? Color.accentColor : .primary)
                                    Spacer()
                                    if entry.sourceLabel != "Main App" {
                                        Text(entry.sourceLabel)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(entry.valueSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } header: {
                Text("Entitlements & Capabilities")
            }

            // MARK: Tweaks (.dylib & .deb Injection)
            Section {
                if !coordinator.options.injectedTweakURLs.isEmpty {
                    ForEach(coordinator.options.injectedTweakURLs, id: \.self) { tweakURL in
                        attachedTweakRow(for: tweakURL)
                    }
                    .onDelete { offsets in
                        let urlsToRemove = offsets.map { coordinator.options.injectedTweakURLs[$0] }
                        for url in urlsToRemove {
                            coordinator.removeAttachedTweak(at: url)
                        }
                    }
                }

                Button {
                    showTweakFileImporter = true
                } label: {
                    Label(
                        coordinator.options.injectedTweakURLs.isEmpty
                            ? "Attach Tweaks (.dylib / .deb)"
                            : "Attach More Tweaks (.dylib / .deb)",
                        systemImage: "plus.circle.fill"
                    )
                    .font(.subheadline.weight(.medium))
                }

                if coordinator.options.injectedTweakURLs.count > 1 {
                    Button(role: .destructive) {
                        coordinator.clearAttachedTweaks()
                    } label: {
                        Label("Clear All Tweaks", systemImage: "trash")
                            .font(.subheadline)
                    }
                }

                if let tweakImportError {
                    Text(tweakImportError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Toggle(isOn: $bindableCoordinator.options.injectElleKit) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Inject ElleKit")
                        Text("Auto-embeds ElleKit & rewrites Substrate paths when tweaks are attached")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if coordinator.options.injectElleKit {
                    HStack(spacing: 8) {
                        if let elleKitURL = locatedElleKitURL {
                            Label("ElleKit Ready (\(elleKitURL.lastPathComponent))", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Label("ElleKit runtime not imported", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Import…") {
                                showElleKitFileImporter = true
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                if !availableTweaks.isEmpty {
                    DisclosureGroup(
                        "Tweaks Library (\(availableTweaks.count))",
                        isExpanded: $showLibraryTweaksExpanded
                    ) {
                        ForEach(availableTweaks) { tweak in
                            let isSelected = coordinator.options.injectedTweakURLs.contains {
                                ContainerStorage.canonicalPath($0.path) == ContainerStorage.canonicalPath(tweak.url.path)
                            }
                            Button {
                                toggleTweakSelection(tweak.url)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.45))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tweak.name)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text(tweak.kind.badgeLabel)
                                            if let folder = tweak.folderName {
                                                Text("• \(folder)")
                                            }
                                            if tweak.isElleKit {
                                                Text("• Runtime")
                                            }
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Tweaks")
                    if !coordinator.options.injectedTweakURLs.isEmpty {
                        Spacer()
                        Text("\(coordinator.options.injectedTweakURLs.count) Attached")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Attach any number of .dylib files or .deb packages. .deb packages are automatically unpacked (including dylibs, frameworks, and resource bundles) and injected before signing.")
            }

            // MARK: Pre-Signing Audit Checks
            if signingStore.enableSigningAudit {
                let auditReport = SigningAuditEngine.audit(
                    bundle: bundle,
                    options: coordinator.options,
                    identityChoice: coordinator.selectedIdentity,
                    signingStore: signingStore,
                    pairingStore: pairingStore
                )

                Section {
                    ForEach(auditReport.checks) { check in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: auditIconName(for: check.severity))
                                .foregroundStyle(auditColor(for: check.severity))
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(check.title)
                                    .font(.subheadline.weight(.medium))
                                Text(check.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                } header: {
                    HStack {
                        Text("Signing Audit")
                        Spacer()
                        Text(auditReport.summaryText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(
                                auditReport.hasBlockingErrors
                                    ? .red
                                    : (auditReport.warnings.isEmpty ? .green : .orange)
                            )
                    }
                }
            }

            // MARK: Device Transport Readiness & Sign Button
            Section {
                let directReady = pairingStore.isPaired && tunnelMonitor.status.hasAnyTunnelInterface
                let willUseOTA = !directReady && signingStore.enableOTAFallback

                HStack {
                    Label(
                        "Loopback VPN",
                        systemImage: tunnelMonitor.status.isLoopbackConnected
                            ? "checkmark.circle.fill"
                            : (tunnelMonitor.status.hasAnyTunnelInterface ? "network.badge.shield.half.filled" : "exclamationmark.triangle.fill")
                    )
                    .foregroundStyle(
                        tunnelMonitor.status.isLoopbackConnected
                            ? .green
                            : (tunnelMonitor.status.hasAnyTunnelInterface ? .blue : .orange)
                    )
                    Spacer()
                    Text(tunnelMonitor.status.shortLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                if tunnelMonitor.isCellularOnly {
                    HStack {
                        Label(
                            "Cellular Sideloading",
                            systemImage: tunnelMonitor.allowCellularSideloading
                                ? "antenna.radiowaves.left.and.right"
                                : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(tunnelMonitor.allowCellularSideloading ? .blue : .orange)
                        Spacer()
                        Text(
                            tunnelMonitor.allowCellularSideloading
                                ? "Ready (\(tunnelMonitor.cellularHandoffMode.shortLabel))"
                                : "Disabled"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Label("Remote Pairing", systemImage: pairingStore.isPaired ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(pairingStore.isPaired ? .green : .orange)
                    Spacer()
                    Text(pairingStore.isPaired ? (pairingStore.record?.peerDevice?.name ?? "Paired") : "Not Paired")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                if signingStore.enableOTAFallback {
                    let otaValid = SemiLocalOTAInstaller.validateManifestEndpoint(signingStore.otaManifestEndpointURL) != nil
                    HStack {
                        Label(
                            "Semi-Local OTA Fallback",
                            systemImage: otaValid ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(otaValid ? (willUseOTA ? .blue : .green) : .orange)
                        Spacer()
                        Text(
                            !otaValid
                                ? "Invalid Relay URL"
                                : (willUseOTA ? "Active Fallback" : "Standby")
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                }

                Button {
                    coordinator.beginSignAndInstall(
                        bundle: bundle,
                        signingStore: signingStore,
                        pairingStore: pairingStore,
                        tunnelMonitor: tunnelMonitor
                    )
                } label: {
                    HStack {
                        Spacer()
                        Label(
                            willUseOTA
                                ? "Sign & Install via OTA"
                                : "Sign & Install \(coordinator.options.customAppName.isEmpty ? bundle.originalAppName : coordinator.options.customAppName)",
                            systemImage: willUseOTA ? "arrow.down.circle.fill" : "signature"
                        )
                        .font(.headline)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .disabled(!canStartSigning)
            } header: {
                Text("Installation Transport")
            } footer: {
                let directReady = pairingStore.isPaired && tunnelMonitor.status.hasAnyTunnelInterface
                if !directReady && signingStore.enableOTAFallback {
                    Text("Direct RPPairing / Loopback VPN is unavailable. SideCove will host the signed IPA locally on 127.0.0.1 and hand off installation to iOS via itms-services.")
                } else if tunnelMonitor.isCellularOnly {
                    if tunnelMonitor.allowCellularSideloading {
                        Text("SideCove will finish signing over Cellular Data first, then briefly use Airplane Mode for the local loopback install so iOS accepts the connection.")
                    } else {
                        Text("Wi-Fi is disconnected. Enable Allow Over Cellular Data in Settings → Loopback VPN to install without Wi-Fi.")
                    }
                }
            }
        }
    }

    private func signingIdentityRow(
        choice: SigningIdentityChoice,
        title: String,
        subtitle: String,
        badgeText: String,
        badgeColor: Color,
        systemImage: String,
        warningText: String?
    ) -> some View {
        let isSelected = coordinator.selectedIdentity == choice
        return Button {
            coordinator.selectedIdentity = choice
            if choice.isAppleID {
                coordinator.options.appendTeamID = true
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(badgeColor)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.14), in: Capsule())

                        if let warningText {
                            Text(warningText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.red)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.red.opacity(0.14), in: Capsule())
                        }
                    }

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.4))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var selectedIdentityLabelSummary: String? {
        if let account = selectedAppleAccount {
            let tier = account.accountTier == .free ? "Free Apple ID" : "Paid Apple ID"
            return "\(tier) (\(account.appleID))"
        }
        if let cert = selectedCertificate {
            return "Certificates (\(cert.displayName))"
        }
        return nil
    }

    private var specialEntitlementProfileWarning: String? {
        if let cert = selectedCertificate, coordinator.options.addGetTaskAllow && !cert.getTaskAllow {
            return "Selected certificate profile has get-task-allow disabled (Distribution / Ad-Hoc). iOS may reject get-task-allow on non-development profiles."
        }
        if let account = selectedAppleAccount,
           account.accountTier == .free,
           (coordinator.options.addIncreasedMemoryLimit || coordinator.options.addExtendedVirtualAddressing) {
            return "Increased Memory Limit and Extended Virtual Addressing require a Paid Apple Developer entitlement or a provisioning profile that explicitly grants them."
        }
        return nil
    }

    // MARK: - Stage 4–6: Signing / Uploading / Installing Progress View

    private func pipelineProgressView(
        bundle: InspectedIPABundle,
        stageTitle: String,
        detail: String,
        progress: Double?,
        symbol: String
    ) -> some View {
        VStack(spacing: 22) {
            Spacer()

            appIconPreview(
                iconData: coordinator.options.customIconPNGData ?? bundle.iconData,
                size: 84
            )
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(Color.accentColor, in: Circle())
                    .offset(x: 6, y: 6)
            }

            VStack(spacing: 6) {
                Text(stageTitle)
                    .font(.title3.bold())
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 36)
            } else {
                ProgressView()
                    .controlSize(.regular)
            }

            Spacer()
        }
        .padding()
    }

    private func otaInstallingView(
        bundle: InspectedIPABundle,
        status: String,
        progress: Double?
    ) -> some View {
        VStack(spacing: 22) {
            Spacer()

            appIconPreview(
                iconData: coordinator.options.customIconPNGData ?? bundle.iconData,
                size: 84
            )
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(Color.accentColor, in: Circle())
                    .offset(x: 6, y: 6)
            }

            VStack(spacing: 6) {
                Text("Installing via Semi-Local OTA")
                    .font(.title3.bold())
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 36)
            } else {
                ProgressView()
                    .controlSize(.regular)
            }

            Text("Keep SideCove open while iOS downloads the signed IPA from 127.0.0.1.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button {
                coordinator.completeActiveOTAInstall()
            } label: {
                Text("Done — Installing on Home Screen")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 28)

            Spacer()
        }
        .padding()
    }

    @ViewBuilder
    private func attachedTweakRow(for tweakURL: URL) -> some View {
        let kind = TweakFileKind.from(url: tweakURL) ?? .dylib
        let fileName = tweakURL.lastPathComponent
        let baseName = tweakURL.deletingPathExtension().lastPathComponent
        let displayName = baseName.isEmpty ? fileName : baseName
        let isElleKit = kind != .deb && TweakInjectionEngine.isElleKitFileName(fileName)
        let sizeText = formattedFileSize(for: tweakURL)

        HStack(spacing: 10) {
            Image(systemName: kind.systemImage)
                .font(.body)
                .foregroundStyle(tweakBadgeColor(for: kind))
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text(kind.badgeLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tweakBadgeColor(for: kind))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(tweakBadgeColor(for: kind).opacity(0.12), in: Capsule())

                    if kind == .deb {
                        Text("Auto-unpacked")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else if isElleKit {
                        Text("Runtime")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if let sizeText {
                        Text("• \(sizeText)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 8)

            Button {
                coordinator.removeAttachedTweak(at: tweakURL)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(fileName)")
        }
        .padding(.vertical, 2)
    }

    private func tweakBadgeColor(for kind: TweakFileKind) -> Color {
        switch kind {
        case .dylib:
            return .accentColor
        case .deb:
            return .purple
        case .framework:
            return .indigo
        }
    }

    private func formattedFileSize(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
              values.isDirectory != true,
              let size = values.fileSize,
              size > 0 else {
            return nil
        }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    private func toggleTweakSelection(_ url: URL) {
        let targetCanon = ContainerStorage.canonicalPath(url.path)
        if coordinator.options.injectedTweakURLs.contains(where: {
            ContainerStorage.canonicalPath($0.path) == targetCanon
        }) {
            coordinator.removeAttachedTweak(at: url)
        } else {
            coordinator.options.injectedTweakURLs.append(url)
        }
    }

    private func auditIconName(for severity: SigningAuditSeverity) -> String {
        switch severity {
        case .pass:
            return "checkmark.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "xmark.octagon.fill"
        }
    }

    private func auditColor(for severity: SigningAuditSeverity) -> Color {
        switch severity {
        case .pass:
            return .green
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }

    // MARK: - Stage 7: Completed View

    private func completedView(app: InstalledApp, iconData: Data?) -> some View {
        VStack(spacing: 20) {
            Spacer()

            appIconPreview(iconData: iconData, size: 88)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                        .background(Color(.systemBackground), in: Circle())
                        .offset(x: 6, y: 6)
                }

            VStack(spacing: 6) {
                Text("\(app.name) Installed")
                    .font(.title2.bold())
                Text(app.bundleIdentifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                HStack {
                    Text("Signed With")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Label(app.signingOrigin.shortBadgeTitle, systemImage: app.signingOrigin.systemImage)
                        .font(.subheadline.weight(.semibold))
                }
                HStack {
                    Text(app.signingOrigin.identityFieldLabel)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(app.signingIdentityName)
                        .font(.subheadline)
                        .lineLimit(1)
                }
                if !app.appliedSpecialEntitlements.isEmpty {
                    HStack {
                        Text("Special Entitlements")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(app.appliedSpecialEntitlements.count) added")
                            .font(.subheadline)
                    }
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 20)

            if tunnelMonitor.cellularRestoreReminderActive {
                HStack(spacing: 10) {
                    Image(systemName: "airplane")
                        .foregroundStyle(.blue)
                    Text("You can turn off Airplane Mode in Control Center now.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(12)
                .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 20)
            }

            Button {
                coordinator.dismissAndCleanup()
            } label: {
                Text("Done")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, 20)

            Spacer()
        }
        .padding()
    }

    // MARK: - Stage 8: Failed View

    private func failedView(title: String, message: String, retryBundle: InspectedIPABundle?) -> some View {
        VStack(spacing: 18) {
            Spacer()

            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 52))
                .foregroundStyle(.red)

            Text(title)
                .font(.title3.bold())

            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if let retryBundle {
                Button {
                    coordinator.returnToConfiguration(retryBundle)
                } label: {
                    Label("Back to Signing Options", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal, 28)
            }

            Button("Close", role: .cancel) {
                coordinator.dismissAndCleanup()
            }

            Spacer()
        }
        .padding()
    }

    // MARK: - Helpers

    @ViewBuilder
    private func appIconPreview(iconData: Data?, size: CGFloat) -> some View {
        if let iconData, let uiImage = UIImage(data: iconData) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
                }
        } else {
            Image(systemName: "app.fill")
                .font(.system(size: size * 0.45))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        }
    }

    private func loadCustomIcon(from securityScopedURL: URL) {
        let didAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }
        if let data = try? Data(contentsOf: securityScopedURL),
           let image = UIImage(data: data),
           let png = image.pngData() {
            coordinator.options.customIconPNGData = png
        }
    }
}
// MARK: - Manual Airplane Mode Handoff Prompt View

struct ManualCellularHandoffView: View {
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor
    let prompt: ManualCellularPrompt

    private var isAirplaneModeActive: Bool {
        !tunnelMonitor.hasActiveCellular && !tunnelMonitor.hasActiveWiFi
    }

    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 8)

            Image(systemName: "airplane.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(.orange)
                .symbolEffect(.pulse)

            VStack(spacing: 8) {
                Text("Turn On Airplane Mode Briefly")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)

                Text(instructionText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }

            VStack(spacing: 10) {
                HStack {
                    Label(
                        "Airplane Mode",
                        systemImage: isAirplaneModeActive
                            ? "checkmark.circle.fill"
                            : "airplane"
                    )
                    .foregroundStyle(isAirplaneModeActive ? .green : .orange)
                    Spacer()
                    Text(isAirplaneModeActive ? "On" : (tunnelMonitor.hasActiveWiFi ? "Wi-Fi Connected" : "Off — Turn On"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAirplaneModeActive || tunnelMonitor.hasActiveWiFi ? .green : .orange)
                }

                Divider()

                HStack {
                    Label(
                        "Loopback VPN",
                        systemImage: tunnelMonitor.status.hasAnyTunnelInterface
                            ? "checkmark.circle.fill"
                            : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(tunnelMonitor.status.hasAnyTunnelInterface ? .green : .orange)
                    Spacer()
                    Text(tunnelMonitor.status.hasAnyTunnelInterface ? tunnelMonitor.status.shortLabel : "Reconnecting…")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)

            if let fallbackNote = prompt.fallbackNote {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text(fallbackNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .padding(12)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
            }

            VStack(spacing: 10) {
                Button {
                    tunnelMonitor.confirmManualCellularPrompt()
                } label: {
                    Text(primaryButtonTitle)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)

                Button("Cancel", role: .cancel) {
                    tunnelMonitor.cancelManualCellularPrompt()
                }
            }
            .padding(.horizontal, 20)

            Spacer(minLength: 8)
        }
        .padding()
    }

    private var primaryButtonTitle: String {
        if prompt.fallbackNote != nil {
            return "Check Again"
        }
        return tunnelMonitor.hasActiveCellular ? "I Turned On Airplane Mode — Check" : "Continue"
    }

    private var instructionText: String {
        let target = prompt.appName.map { "installing \($0)" } ?? "completing the local transfer"
        return "Signing is done! Swipe down from the top-right corner to open Control Center and turn Airplane Mode ON (turning off Cellular Data alone isn't enough on iOS; keep your Loopback VPN enabled). SideCove will automatically continue \(target) as soon as Airplane Mode is active."
    }
}

