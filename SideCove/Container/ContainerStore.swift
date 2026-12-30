//
//  ContainerStore.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Darwin
import Foundation
import Observation
import SideCoveJITCore
import UIKit
import Zsign

nonisolated struct ActiveContainerDownload: Equatable, Sendable {
    let appID: String
    let appName: String
    let versionID: String?
    var progress: Double
    var isProcessing: Bool
    var statusLabel: String
}

nonisolated struct ContainerAlertMessage: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let message: String
}

struct PendingContainerSigningChoice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let options: [ContainerSigningOption]
    let onSelect: (SigningIdentityChoice) -> Void
}

struct PendingMissingSigningIdentityPrompt: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let onIdentityAdded: ((SigningIdentityChoice) -> Void)?
}

/// Observable state coordinator for SideCove's Container runtime.
///
/// Manages containerized apps in `On My iPhone/SideCove/Applications/`, multi-profile data sandboxes
/// in `Documents/Data/Application/`, tweaks in `Documents/Tweaks/`, incremental JIT-less signing,
/// and crash-guarded guest launch handoff.
@Observable
final class ContainerStore {
    private struct PersistedState: Codable {
        static let schemaVersion = 1

        var schemaVersion: Int
        var apps: [ContainerAppRecord]
        var tweaks: [ContainerTweakItem]
        var defaultSigningMode: ContainerSigningMode
    }

    // MARK: - Observable State

    var apps: [ContainerAppRecord] = [] {
        didSet { persistIfNeeded() }
    }

    var tweaks: [ContainerTweakItem] = [] {
        didSet { persistIfNeeded() }
    }

    var defaultSigningMode: ContainerSigningMode = .jitlessZsign {
        didSet { persistIfNeeded() }
    }

    var recentCrashes: [ContainerCrashRecord] = []
    var pendingLaunchTicket: ContainerLaunchTicket?
    var isBusy: Bool = false
    var launchingAppID: UUID?
    var currentProgress: ContainerOperationProgress?
    var lastErrorMessage: String?

    /// Tracks an in-progress AltSource IPA download & container installation for inline progress indicators.
    var activeDownload: ActiveContainerDownload?

    /// Surfaces source-install or file-import alerts cleanly to whichever tab initiated the operation.
    var activeAlert: ContainerAlertMessage?

    /// Presented when 2+ valid signing identities (Apple IDs / `.p12` certificates) exist.
    var pendingSigningChoice: PendingContainerSigningChoice?

    /// Presented when 0 valid signing identities exist in Settings, prompting the user to set one up.
    var pendingMissingIdentityPrompt: PendingMissingSigningIdentityPrompt?

    /// Presents `ImportCertificateSheet` when the user chooses to import a `.p12` certificate.
    var isShowingCertificateSetupSheet: Bool = false

    /// Presents `AppleIDSignInSheet` when the user chooses to sign in with an Apple ID.
    var isShowingAppleIDSignInSheet: Bool = false

    private let inMemoryOnly: Bool
    private var isLoading: Bool = false
    private var sourceInstallTask: Task<Void, Never>?
    private var identitySetupContinuation: (existingIDs: Set<String>, action: (SigningIdentityChoice) -> Void)?

    // MARK: - Lifecycle

    init(inMemory: Bool = false) {
        self.inMemoryOnly = inMemory
        guard !inMemory else { return }

        ContainerStorage.ensureDirectoryStructure()
        isLoading = true
        loadFromDisk()
        refreshCrashGuardState()
        isLoading = false
    }

    // MARK: - Queries

    func app(forBundleIdentifier bundleIdentifier: String) -> ContainerAppRecord? {
        apps.first { $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame }
    }

    func activeDownload(for app: AltSourceApp, version: AltSourceAppVersion? = nil) -> ActiveContainerDownload? {
        guard let current = activeDownload, current.appID == app.id else {
            return nil
        }
        if let version, let currentVersionID = current.versionID, currentVersionID != version.id {
            return nil
        }
        return current
    }

    func cancelSourceInstall() {
        sourceInstallTask?.cancel()
        sourceInstallTask = nil
        activeDownload = nil
    }

    // MARK: - Library Discovery & Sync

    /// Scans `Documents/Applications/` and `Documents/Tweaks/` and reconciles disk contents with store state.
    func refreshLibrary() async {
        guard !inMemoryOnly else { return }
        ContainerStorage.ensureDirectoryStructure()

        let existingApps = apps
        let existingTweaks = tweaks

        let (discoveredApps, discoveredTweaks) = await Task.detached(priority: .userInitiated) {
            let apps = ContainerInstaller.discoverAppsOnDisk(existingRecords: existingApps)
            let tweaks = ContainerInstaller.discoverTweaksOnDisk(existingTweaks: existingTweaks)
            return (apps, tweaks)
        }.value

        apps = discoveredApps
        tweaks = discoveredTweaks
        refreshCrashGuardState()
    }

    // MARK: - Signing Identity Resolution & Setup Prompts

    /// Resolves which signing identity (Apple ID or `.p12` certificate) to use for a Container operation:
    /// - If `forcePickerWhenMultiple == false` and `preferredIdentity` is still valid, uses it directly.
    /// - If 0 valid identities exist in Settings, prompts the user to sign in with an Apple ID or import a certificate.
    /// - If 1 valid identity exists in Settings, uses it directly.
    /// - If 2+ valid identities exist in Settings, presents a chooser popup.
    func resolveSigningIdentity(
        targetName: String,
        preferredIdentity: SigningIdentityChoice? = nil,
        forcePickerWhenMultiple: Bool = true,
        signingStore: SigningStore,
        onResolved: @escaping (SigningIdentityChoice) -> Void
    ) {
        let availableOptions = ContainerSigningEngine.availableSigningOptions(in: signingStore)

        if !forcePickerWhenMultiple,
           let preferredIdentity,
           availableOptions.contains(where: { $0.choice == preferredIdentity }) {
            onResolved(preferredIdentity)
            return
        }

        switch availableOptions.count {
        case 0:
            let message: String
            if signingStore.certificates.isEmpty && signingStore.appleAccounts.isEmpty {
                message = "Container apps need an Apple ID or signing certificate (.p12 + .mobileprovision) for JIT-less execution. Set one up now or configure one in Settings."
            } else {
                message = "No valid signing certificate or Apple ID is currently available. Sign in with an Apple ID or import a valid .p12 certificate to continue."
            }
            pendingMissingIdentityPrompt = PendingMissingSigningIdentityPrompt(
                title: "Signing Identity Required",
                message: message,
                onIdentityAdded: onResolved
            )

        case 1:
            onResolved(availableOptions[0].choice)

        default:
            pendingSigningChoice = PendingContainerSigningChoice(
                title: "Choose Signing Identity",
                message: "Select which Apple ID or certificate to sign \(targetName) for Container.",
                options: availableOptions,
                onSelect: onResolved
            )
        }
    }

    func beginAppleIDSetup(signingStore: SigningStore) {
        prepareIdentitySetupContinuation(signingStore: signingStore)
        isShowingAppleIDSignInSheet = true
    }

    func beginCertificateSetup(signingStore: SigningStore) {
        prepareIdentitySetupContinuation(signingStore: signingStore)
        isShowingCertificateSetupSheet = true
    }

    private func prepareIdentitySetupContinuation(signingStore: SigningStore) {
        let continuationAction = pendingMissingIdentityPrompt?.onIdentityAdded
        pendingMissingIdentityPrompt = nil
        if let continuationAction {
            let existingIDs = Set(ContainerSigningEngine.availableSigningOptions(in: signingStore).map(\.id))
            identitySetupContinuation = (existingIDs: existingIDs, action: continuationAction)
        } else {
            identitySetupContinuation = nil
        }
    }

    func cancelIdentitySetupPrompt() {
        pendingMissingIdentityPrompt = nil
        identitySetupContinuation = nil
    }

    func handleIdentitySetupDismissed(signingStore: SigningStore) {
        guard let continuation = identitySetupContinuation else { return }
        identitySetupContinuation = nil

        let options = ContainerSigningEngine.availableSigningOptions(in: signingStore)
        if let newlyAdded = options.first(where: { !continuation.existingIDs.contains($0.id) }) {
            continuation.action(newlyAdded.choice)
        }
    }

    // MARK: - App Install, Update & Uninstall

    /// Entry point for installing an AltSource app into the Container with automatic
    /// signing identity resolution (0 -> setup prompt, 1 -> direct use, 2+ -> chooser popup).
    func requestInstallFromSource(
        app: AltSourceApp,
        version: AltSourceAppVersion? = nil,
        signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil
    ) {
        if activeDownload(for: app, version: version) != nil {
            cancelSourceInstall()
            return
        }

        let targetVersion = version ?? app.latestVersion
        guard (targetVersion?.downloadURL ?? app.versions.compactMap(\.downloadURL).first) != nil else {
            activeAlert = ContainerAlertMessage(
                title: "Download Unavailable",
                message: IPAPackageError.missingDownloadURL.localizedDescription
            )
            return
        }

        let targetBundleID = targetVersion?.bundleIdentifier ?? app.bundleIdentifier
        let existingApp = self.app(forBundleIdentifier: targetBundleID)
        let preferredIdentity = existingApp?.configuration.effectivePreferredSigningIdentity

        resolveSigningIdentity(
            targetName: app.name,
            preferredIdentity: preferredIdentity,
            forcePickerWhenMultiple: preferredIdentity == nil,
            signingStore: signingStore
        ) { [weak self] signingIdentity in
            self?.installFromSource(
                app: app,
                version: targetVersion,
                signingStore: signingStore,
                pairingStore: pairingStore,
                signingIdentity: signingIdentity
            )
        }
    }

    /// Re-signs an existing contained app in place with its preferred (or resolved) signing identity.
    func requestRefreshApp(
        id: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil
    ) {
        guard launchingAppID == nil, !isBusy, activeDownload == nil else { return }
        guard let existing = apps.first(where: { $0.id == id }) else { return }

        let preferredIdentity = existing.configuration.effectivePreferredSigningIdentity
        resolveSigningIdentity(
            targetName: existing.displayName,
            preferredIdentity: preferredIdentity,
            forcePickerWhenMultiple: preferredIdentity == nil,
            signingStore: signingStore
        ) { [weak self] signingIdentity in
            guard let self else { return }
            Task { @MainActor in
                do {
                    let outcome = try await self.signApp(
                        id: existing.id,
                        using: signingStore,
                        pairingStore: pairingStore,
                        signingIdentity: signingIdentity,
                        forceResign: true
                    )
                    self.activeAlert = ContainerAlertMessage(
                        title: "Refreshed in Container",
                        message: "\(existing.displayName) was re-signed with \(outcome.stamp.identityDisplayName)."
                    )
                } catch {
                    self.activeAlert = ContainerAlertMessage(
                        title: "Container Refresh Failed",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    /// Downloads an IPA from an AltSource app/version, patches it for container execution,
    /// installs it into `On My iPhone/SideCove/Applications/`, and JIT-less signs it
    /// with the selected Apple ID or certificate.
    func installFromSource(
        app: AltSourceApp,
        version: AltSourceAppVersion? = nil,
        signingStore: SigningStore? = nil,
        pairingStore: RPPairingStore? = nil,
        signingIdentity: SigningIdentityChoice? = nil
    ) {
        if activeDownload(for: app, version: version) != nil {
            cancelSourceInstall()
            return
        }

        let targetVersion = version ?? app.latestVersion
        guard let downloadURL = targetVersion?.downloadURL ?? app.versions.compactMap(\.downloadURL).first else {
            activeAlert = ContainerAlertMessage(
                title: "Download Unavailable",
                message: IPAPackageError.missingDownloadURL.localizedDescription
            )
            return
        }

        sourceInstallTask?.cancel()
        let requestAppID = app.id
        let sourceName = targetVersion?.sourceName ?? app.sourceName
        let iconURL = app.iconURL
        let targetBundleID = targetVersion?.bundleIdentifier ?? app.bundleIdentifier
        let wasAlreadyInstalled = self.app(forBundleIdentifier: targetBundleID) != nil

        activeDownload = ActiveContainerDownload(
            appID: requestAppID,
            appName: app.name,
            versionID: targetVersion?.id,
            progress: 0,
            isProcessing: false,
            statusLabel: "Downloading…"
        )

        let updateDownloadProgress: @MainActor @Sendable (Double) -> Void = { [weak self] fraction in
            guard let self, self.activeDownload?.appID == requestAppID else { return }
            self.activeDownload?.progress = fraction
        }

        sourceInstallTask = Task { [weak self] in
            guard let self else { return }
            var downloadedFolder: URL?
            defer {
                if let downloadedFolder {
                    IPAPackageManager.cleanupDirectory(downloadedFolder)
                }
                if self.activeDownload?.appID == requestAppID {
                    self.activeDownload = nil
                }
                self.sourceInstallTask = nil
            }

            do {
                let ipaURL = try await IPADownloader.downloadIPA(from: downloadURL) { progress in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor in
                        updateDownloadProgress(fraction)
                    }
                }
                downloadedFolder = ipaURL.deletingLastPathComponent()

                try Task.checkCancellation()
                if self.activeDownload?.appID == requestAppID {
                    self.activeDownload?.progress = 1.0
                    self.activeDownload?.isProcessing = true
                    self.activeDownload?.statusLabel = "Patching…"
                }

                let installed = try await self.installIPA(
                    from: ipaURL,
                    sourceName: sourceName.isEmpty ? nil : sourceName,
                    fallbackIconURL: iconURL,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    signingIdentity: signingIdentity
                )

                try Task.checkCancellation()
                let statusDetail = installed.signingStamp != nil
                    ? "Patched and JIT-less signed in On My iPhone/SideCove/Applications."
                    : "Patched and saved to On My iPhone/SideCove/Applications."
                self.activeAlert = ContainerAlertMessage(
                    title: wasAlreadyInstalled ? "Updated in Container" : "Installed in Container",
                    message: "\(installed.displayName) (v\(installed.version)) is ready. \(statusDetail)"
                )
            } catch is CancellationError {
                // Cancelled by user
            } catch {
                self.lastErrorMessage = error.localizedDescription
                self.activeAlert = ContainerAlertMessage(
                    title: "Container Install Failed",
                    message: error.localizedDescription
                )
            }
        }
    }

    @discardableResult
    func installIPA(
        from ipaURL: URL,
        configuration: ContainerAppConfiguration? = nil,
        sourceName: String? = nil,
        fallbackIconURL: URL? = nil,
        signingStore: SigningStore? = nil,
        pairingStore: RPPairingStore? = nil,
        signingIdentity: SigningIdentityChoice? = nil,
        stripPlugIns: Bool = true
    ) async throws -> ContainerAppRecord {
        isBusy = true
        lastErrorMessage = nil
        defer {
            isBusy = false
            currentProgress = nil
        }

        var config = configuration ?? .default
        if configuration == nil {
            config.signingMode = defaultSigningMode
        }
        if let signingIdentity {
            config.preferredSigningIdentity = signingIdentity
            if case .certificate(let certID) = signingIdentity {
                config.preferredCertificateID = certID
            } else {
                config.preferredCertificateID = nil
            }
        }

        let progressHandler = makeProgressHandler()
        let existingApps = apps
        var installed: ContainerAppRecord
        do {
            installed = try await Task.detached(priority: .userInitiated) { [config] in
                try await ContainerInstaller.installIPA(
                    from: ipaURL,
                    configuration: config,
                    existingRecord: nil,
                    existingApps: existingApps,
                    sourceName: sourceName,
                    fallbackIconURL: fallbackIconURL,
                    stripPlugIns: stripPlugIns,
                    onProgress: progressHandler
                )
            }.value
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }

        if let signingIdentity {
            installed.configuration.preferredSigningIdentity = signingIdentity
            if case .certificate(let certID) = signingIdentity {
                installed.configuration.preferredCertificateID = certID
            } else {
                installed.configuration.preferredCertificateID = nil
            }
        }

        if let index = apps.firstIndex(where: { $0.id == installed.id }) {
            apps[index] = installed
        } else {
            apps.insert(installed, at: 0)
        }
        syncManifestToDisk(for: installed)

        // Perform JIT-less signing with the chosen (or resolved) Apple ID or certificate.
        if let signingStore,
           installed.configuration.signingMode == .jitlessZsign {
            let applicable = applicableTweaks(for: installed)
            let signed = try await resolveIdentityAndSignWithCacheRetry(
                app: installed,
                tweaks: applicable,
                using: signingStore,
                pairingStore: pairingStore,
                preferredChoice: signingIdentity ?? installed.configuration.effectivePreferredSigningIdentity,
                forceResign: false,
                onProgress: progressHandler
            )
            if let index = apps.firstIndex(where: { $0.id == installed.id }) {
                apps[index].configuration.preferredSigningIdentity = signed.identityChoice
                if case .certificate(let certID) = signed.identityChoice {
                    apps[index].configuration.preferredCertificateID = certID
                } else {
                    apps[index].configuration.preferredCertificateID = nil
                }
                apps[index].signingStamp = signed.outcome.stamp
                apps[index].updatedAt = Date()
                syncManifestToDisk(for: apps[index])
                markTweaksSigned(paths: signed.outcome.resignedTweakPaths, certificateSHA256: signed.certificateSHA256)
                return apps[index]
            }
        }

        return installed
    }

    func uninstallApp(id: UUID, deleteDataProfiles: Bool = true) {
        guard let index = apps.firstIndex(where: { $0.id == id }) else { return }
        let removed = apps.remove(at: index)

        guard !inMemoryOnly else { return }
        if let bundleURL = removed.bundleURL {
            try? FileManager.default.removeItem(at: bundleURL)
        }
        if let iconURL = ContainerStorage.iconFileURL(for: removed.id) {
            try? FileManager.default.removeItem(at: iconURL)
        }
        if deleteDataProfiles {
            for profile in removed.dataProfiles {
                ContainerInstaller.deleteDataProfile(profile)
            }
            let remainingAppGroups = Set(apps.flatMap(\.appGroupIdentifiers))
            for groupID in removed.appGroupIdentifiers where !remainingAppGroups.contains(groupID) {
                if let groupURL = ContainerStorage.appGroupContainerURL(groupIdentifier: groupID) {
                    try? FileManager.default.removeItem(at: groupURL)
                }
            }
        }
        ContainerCrashGuard.resetFailureCount(for: removed.id)
    }

    // MARK: - Per-App Configuration & Patching

    func updateConfiguration(for appID: UUID, _ mutate: (inout ContainerAppConfiguration) -> Void) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        mutate(&apps[index].configuration)
        apps[index].updatedAt = Date()
        syncManifestToDisk(for: apps[index])
    }

    func setJITOnLaunch(_ enabled: Bool, for appID: UUID) {
        updateConfiguration(for: appID) { config in
            config.enableJITOnLaunch = enabled
        }
    }

    func setJITScript(_ scriptName: String?, for appID: UUID) {
        updateConfiguration(for: appID) { config in
            config.jitScriptName = scriptName
        }
    }

    @discardableResult
    func patchApp(id: UUID) async throws -> ContainerPatchReport {
        guard let index = apps.firstIndex(where: { $0.id == id }) else {
            throw ContainerError.appNotFound(id)
        }
        let app = apps[index]
        guard let bundleURL = app.bundleURL else {
            throw ContainerError.workspaceUnavailable
        }

        isBusy = true
        lastErrorMessage = nil
        defer {
            isBusy = false
            currentProgress = nil
        }

        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try ContainerMachOPatcher.patchAppBundle(
                    at: bundleURL,
                    executableName: app.executableName
                )
            }.value
            apps[index].patchReport = report
            apps[index].signingStamp = nil
            apps[index].updatedAt = Date()
            syncManifestToDisk(for: apps[index])
            return report
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    @discardableResult
    func signApp(
        id: UUID,
        using signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil,
        signingIdentity: SigningIdentityChoice? = nil,
        forceResign: Bool = false
    ) async throws -> ContainerSigningOutcome {
        guard let index = apps.firstIndex(where: { $0.id == id }) else {
            throw ContainerError.appNotFound(id)
        }
        let app = apps[index]
        let applicable = applicableTweaks(for: app)

        isBusy = true
        lastErrorMessage = nil
        defer {
            isBusy = false
            currentProgress = nil
        }

        let progressHandler = makeProgressHandler()
        do {
            let signed = try await resolveIdentityAndSignWithCacheRetry(
                app: app,
                tweaks: applicable,
                using: signingStore,
                pairingStore: pairingStore,
                preferredChoice: signingIdentity ?? app.configuration.effectivePreferredSigningIdentity,
                forceResign: forceResign,
                onProgress: progressHandler
            )
            apps[index].configuration.preferredSigningIdentity = signed.identityChoice
            if case .certificate(let certID) = signed.identityChoice {
                apps[index].configuration.preferredCertificateID = certID
            } else {
                apps[index].configuration.preferredCertificateID = nil
            }
            apps[index].signingStamp = signed.outcome.stamp
            apps[index].updatedAt = Date()
            syncManifestToDisk(for: apps[index])
            markTweaksSigned(paths: signed.outcome.resignedTweakPaths, certificateSHA256: signed.certificateSHA256)
            return signed.outcome
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    private func resolveIdentityAndSignWithCacheRetry(
        app: ContainerAppRecord,
        tweaks: [ContainerTweakItem],
        using signingStore: SigningStore,
        pairingStore: RPPairingStore?,
        preferredChoice: SigningIdentityChoice?,
        forceResign: Bool,
        onProgress: @escaping @Sendable (ContainerOperationProgress) -> Void
    ) async throws -> (identityChoice: SigningIdentityChoice, certificateSHA256: String, outcome: ContainerSigningOutcome) {
        let identity = try await ContainerSigningEngine.resolveSigningIdentity(
            from: signingStore,
            pairingStore: pairingStore,
            preferredChoice: preferredChoice,
            onProgress: onProgress
        )
        defer { identity.cleanupTemporaryAssets() }

        do {
            let outcome = try await ContainerSigningEngine.signAppAndTweaksIfNeeded(
                app: app,
                tweaks: tweaks,
                identity: identity,
                forceResign: forceResign,
                onProgress: onProgress
            )
            return (identity.choice, identity.certificateSHA256, outcome)
        } catch let error as ContainerError {
            if case .signingCertificateInvalid = error,
               identity.isFromAppleIDCache,
               case .appleID(let accountID) = identity.choice {
                ContainerSigningEngine.invalidateCachedAppleIDIdentity(for: accountID)
                let freshIdentity = try await ContainerSigningEngine.resolveSigningIdentity(
                    from: signingStore,
                    pairingStore: pairingStore,
                    preferredChoice: identity.choice,
                    bypassAppleIDCache: true,
                    onProgress: onProgress
                )
                defer { freshIdentity.cleanupTemporaryAssets() }

                let freshOutcome = try await ContainerSigningEngine.signAppAndTweaksIfNeeded(
                    app: app,
                    tweaks: tweaks,
                    identity: freshIdentity,
                    forceResign: true,
                    onProgress: onProgress
                )
                return (freshIdentity.choice, freshIdentity.certificateSHA256, freshOutcome)
            }
            throw error
        }
    }

    // MARK: - Multi-Profile Data Container Management

    /// Resolves (and creates on disk if missing) the data folder URL for an app's
    /// active or specified data profile.
    func resolveDataFolderURL(for appID: UUID, profileID: UUID? = nil) throws -> URL {
        guard let app = apps.first(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }

        if app.configuration.dataIsolationMode == .sharedHostDocuments {
            guard let documentsURL = ContainerStorage.documentsURL else {
                throw ContainerError.workspaceUnavailable
            }
            if !inMemoryOnly {
                ContainerStorage.ensureDirectoryStructure()
            }
            return documentsURL
        }

        let profile: ContainerDataProfile
        if let profileID {
            guard let match = app.dataProfiles.first(where: { $0.id == profileID }) else {
                throw ContainerError.dataProfileNotFound(profileID)
            }
            profile = match
        } else if let active = app.activeDataProfile {
            profile = active
        } else {
            profile = try createDataProfile(for: appID, name: "Default")
        }

        guard let rootURL = profile.rootURL else {
            throw ContainerError.workspaceUnavailable
        }

        if !inMemoryOnly {
            try ContainerStorage.ensureDataProfileSandbox(at: rootURL)
        }
        return rootURL
    }

    @discardableResult
    func createDataProfile(for appID: UUID, name: String) throws -> ContainerDataProfile {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }
        let nextSlot = nextAvailableKeychainSlot(for: apps[index])
        let profile = ContainerDataProfile.makeDefault(name: name, slot: nextSlot)

        if !inMemoryOnly, let root = profile.rootURL {
            try ContainerStorage.ensureDataProfileSandbox(at: root)
        }

        apps[index].dataProfiles.append(profile)
        if apps[index].activeDataProfileID == nil {
            apps[index].activeDataProfileID = profile.id
        }
        syncManifestToDisk(for: apps[index])
        return profile
    }

    func switchActiveDataProfile(for appID: UUID, to profileID: UUID) throws {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }
        guard apps[index].dataProfiles.contains(where: { $0.id == profileID }) else {
            throw ContainerError.dataProfileNotFound(profileID)
        }
        apps[index].activeDataProfileID = profileID
        syncManifestToDisk(for: apps[index])
    }

    @discardableResult
    func cloneDataProfile(
        for appID: UUID,
        sourceProfileID: UUID,
        newName: String
    ) async throws -> ContainerDataProfile {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }
        guard let source = apps[index].dataProfiles.first(where: { $0.id == sourceProfileID }) else {
            throw ContainerError.dataProfileNotFound(sourceProfileID)
        }

        var cloned = try await Task.detached(priority: .userInitiated) {
            try ContainerInstaller.cloneDataProfile(from: source, newName: newName)
        }.value
        cloned.keychainGroupSlot = nextAvailableKeychainSlot(for: apps[index])

        apps[index].dataProfiles.append(cloned)
        syncManifestToDisk(for: apps[index])
        return cloned
    }

    func deleteDataProfile(for appID: UUID, profileID: UUID) throws {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }
        guard let profileIndex = apps[index].dataProfiles.firstIndex(where: { $0.id == profileID }) else {
            throw ContainerError.dataProfileNotFound(profileID)
        }

        let removed = apps[index].dataProfiles.remove(at: profileIndex)
        if !inMemoryOnly {
            ContainerInstaller.deleteDataProfile(removed)
        }

        if apps[index].activeDataProfileID == profileID {
            apps[index].activeDataProfileID = apps[index].dataProfiles.first?.id
        }
        syncManifestToDisk(for: apps[index])
    }

    /// Clears volatile caches (`Library/Caches`, `Library/Saved Application State`, non-symlink `tmp`,
    /// and App Group `Library/Caches`) for `appID` without touching logins, preferences, documents,
    /// databases, cookies, or Keychain entries.
    @discardableResult
    func clearAppCaches(for appID: UUID) async throws -> Int64 {
        guard let app = apps.first(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }
        guard !inMemoryOnly else { return 0 }

        let profileRoots = app.dataProfiles.compactMap(\.rootURL)
        let appGroupIDs = app.appGroupIdentifiers
        let reclaimedBytes: Int64 = await Task.detached(priority: .userInitiated) {
            var total: Int64 = 0
            for rootURL in profileRoots {
                total += ContainerStorage.clearEphemeralCaches(at: rootURL)
                try? ContainerStorage.ensureDataProfileSandbox(at: rootURL)
            }
            for groupID in appGroupIDs {
                total += ContainerStorage.clearAppGroupCaches(groupIdentifier: groupID)
                _ = try? ContainerStorage.ensureAppGroupSandbox(groupIdentifier: groupID)
            }
            return total
        }.value

        ContainerCrashGuard.resetFailureCount(for: appID)
        return reclaimedBytes
    }

    // MARK: - Tweaks Management

    func applicableTweaks(for app: ContainerAppRecord) -> [ContainerTweakItem] {
        guard app.configuration.enableTweakInjection else { return [] }
        return tweaks.filter { tweak in
            if app.configuration.loadGlobalTweaks && tweak.isGlobal {
                return true
            }
            if let folder = app.configuration.tweakFolderName, !folder.isEmpty {
                return tweak.folderName.caseInsensitiveCompare(folder) == .orderedSame
            }
            return tweak.folderName.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame
        }
    }

    @discardableResult
    func importTweak(
        from sourceURL: URL,
        folderName: String = ContainerStorage.globalTweaksFolderName
    ) throws -> ContainerTweakItem {
        let imported = try ContainerInstaller.importTweak(from: sourceURL, folderName: folderName)
        if let index = tweaks.firstIndex(where: { $0.relativePath == imported.relativePath }) {
            tweaks[index] = imported
        } else {
            tweaks.append(imported)
        }
        return imported
    }

    func setTweakEnabled(id: UUID, enabled: Bool) {
        guard let index = tweaks.firstIndex(where: { $0.id == id }) else { return }
        tweaks[index].isEnabled = enabled
    }

    func removeTweak(id: UUID) {
        guard let index = tweaks.firstIndex(where: { $0.id == id }) else { return }
        let removed = tweaks.remove(at: index)
        if !inMemoryOnly, let url = removed.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Launch Preparation & Crash Guard Coordination

    /// Entry point for tapping RUN on a contained app: reuses the app's valid signing identity if set,
    /// directly uses the single identity in Settings, shows a chooser if 2+ exist, or prompts
    /// to sign in with an Apple ID / import a certificate if none are configured.
    func requestLaunchApp(
        id: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil,
        tunnelVPNMonitor: TunnelVPNMonitor? = nil,
        jitCoordinator: JITCoordinator? = nil,
        launchURL: URL? = nil,
        overrideEnableJIT: Bool? = nil
    ) {
        guard launchingAppID == nil, !isBusy, activeDownload == nil else { return }
        guard let app = apps.first(where: { $0.id == id }) else { return }

        let wantsJIT = overrideEnableJIT
            ?? (app.configuration.enableJITOnLaunch || app.configuration.signingMode == .jitBypass)
        if wantsJIT {
            if let pairingStore, !pairingStore.isPaired {
                activeAlert = ContainerAlertMessage(
                    title: "Remote Pairing Required",
                    message: JITError.missingPairingFile.localizedDescription
                )
                return
            }
            #if !targetEnvironment(simulator)
            if !JITProcessSecurity.currentProcessHasGetTaskAllow() {
                activeAlert = ContainerAlertMessage(
                    title: "JIT Unavailable",
                    message: JITError.missingGetTaskAllow.localizedDescription
                )
                return
            }
            #endif
        }

        if app.configuration.signingMode == .jitBypass {
            Task {
                await launchApp(
                    id: id,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    jitCoordinator: jitCoordinator,
                    launchURL: launchURL,
                    overrideEnableJIT: overrideEnableJIT
                )
            }
            return
        }

        resolveSigningIdentity(
            targetName: app.displayName,
            preferredIdentity: app.configuration.effectivePreferredSigningIdentity,
            forcePickerWhenMultiple: false,
            signingStore: signingStore
        ) { [weak self] signingIdentity in
            guard let self else { return }
            Task {
                await self.launchApp(
                    id: id,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    jitCoordinator: jitCoordinator,
                    signingIdentity: signingIdentity,
                    launchURL: launchURL,
                    overrideEnableJIT: overrideEnableJIT
                )
            }
        }
    }

    /// Prepares the guest app (Mach-O patch check + incremental JIT-less signing), arms the
    /// crash-guarded launch ticket, and immediately relaunches SideCove so the fresh process
    /// cold-boots straight into the guest app via `main.swift`.
    func launchApp(
        id: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil,
        tunnelVPNMonitor: TunnelVPNMonitor? = nil,
        jitCoordinator: JITCoordinator? = nil,
        signingIdentity: SigningIdentityChoice? = nil,
        launchURL: URL? = nil,
        overrideEnableJIT: Bool? = nil
    ) async {
        guard launchingAppID == nil, !isBusy, activeDownload == nil else { return }
        launchingAppID = id
        lastErrorMessage = nil

        do {
            let prepared = try await prepareLaunch(
                appID: id,
                launchURL: launchURL,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelVPNMonitor: tunnelVPNMonitor,
                jitCoordinator: jitCoordinator,
                signingIdentity: signingIdentity,
                overrideEnableJIT: overrideEnableJIT
            )
            if !inMemoryOnly {
                ContainerCrashGuard.armNextLaunch(prepared.ticket)
                persistIfNeeded()
            }
            pendingLaunchTicket = prepared.ticket
            UserDefaults.standard.synchronize()

            // Queue a self-relaunch via LaunchServices and hard-terminate once acknowledged
            // so iOS immediately cold-boots SideCove straight into `ContainerBootstrap`.
            Zsign.relaunchSelfForContainerGuest(
                bundleIdentifier: Bundle.main.bundleIdentifier ?? ""
            )
        } catch {
            launchingAppID = nil
            lastErrorMessage = error.localizedDescription
            activeAlert = ContainerAlertMessage(
                title: "Launch Failed",
                message: error.localizedDescription
            )
        }
    }

    func prepareLaunch(
        appID: UUID,
        launchURL: URL? = nil,
        signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil,
        tunnelVPNMonitor: TunnelVPNMonitor? = nil,
        jitCoordinator: JITCoordinator? = nil,
        signingIdentity: SigningIdentityChoice? = nil,
        overrideEnableJIT: Bool? = nil,
        forceResign: Bool = false
    ) async throws -> ContainerPreparedLaunch {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }

        let app = apps[index]
        let profile: ContainerDataProfile
        if let active = app.activeDataProfile {
            profile = active
        } else {
            profile = try createDataProfile(for: appID, name: "Default")
        }

        let resolvedIdentity = signingIdentity ?? app.configuration.effectivePreferredSigningIdentity
        let applicable = applicableTweaks(for: app)
        isBusy = true
        lastErrorMessage = nil
        defer {
            isBusy = false
            currentProgress = nil
        }

        do {
            let prepared = try await ContainerGuestLoader.prepareLaunch(
                app: app,
                profile: profile,
                applicableTweaks: applicable,
                signingStore: signingStore,
                pairingStore: pairingStore,
                tunnelVPNMonitor: tunnelVPNMonitor,
                jitCoordinator: jitCoordinator,
                preferredSigningIdentity: resolvedIdentity,
                launchURL: launchURL,
                overrideEnableJIT: overrideEnableJIT,
                forceResign: forceResign,
                onProgress: makeProgressHandler()
            )

            if let resolvedIdentity {
                apps[index].configuration.preferredSigningIdentity = resolvedIdentity
                if case .certificate(let certID) = resolvedIdentity {
                    apps[index].configuration.preferredCertificateID = certID
                } else {
                    apps[index].configuration.preferredCertificateID = nil
                }
            }
            if let patchReport = prepared.updatedPatchReport {
                apps[index].patchReport = patchReport
            }
            if let stamp = prepared.updatedSigningStamp {
                apps[index].signingStamp = stamp
                markTweaksSigned(paths: prepared.resignedTweakPaths, certificateSHA256: stamp.certificateSHA256)
            }
            apps[index].lastLaunchedAt = Date()
            if let pIdx = apps[index].dataProfiles.firstIndex(where: { $0.id == profile.id }) {
                apps[index].dataProfiles[pIdx].lastUsedAt = Date()
            }
            syncManifestToDisk(for: apps[index])
            return prepared
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    func armNextLaunch(appID: UUID, launchURL: URL? = nil) throws -> ContainerLaunchTicket {
        guard let app = apps.first(where: { $0.id == appID }) else {
            throw ContainerError.appNotFound(appID)
        }
        let profile = try app.activeDataProfile ?? createDataProfile(for: appID, name: "Default")
        let ticket = ContainerLaunchTicket(
            launchID: UUID(),
            appID: app.id,
            appName: app.displayName,
            appFolderName: app.folderName,
            bundleIdentifier: app.bundleIdentifier,
            dataProfileID: profile.id,
            dataProfileFolderName: profile.folderName,
            requestedAt: Date(),
            launchURLString: launchURL?.absoluteString,
            didStartExecution: false,
            didCompleteBootstrap: false
        )
        if !inMemoryOnly {
            ContainerCrashGuard.armNextLaunch(ticket)
        }
        pendingLaunchTicket = ticket
        return ticket
    }

    func consumePendingLaunchIfSafe() -> (ticket: ContainerLaunchTicket?, detectedCrash: ContainerCrashRecord?) {
        guard !inMemoryOnly else { return (pendingLaunchTicket, nil) }
        let outcome = ContainerCrashGuard.consumePendingLaunchIfSafe()
        refreshCrashGuardState()
        return outcome
    }

    func clearPendingLaunch() {
        pendingLaunchTicket = nil
        if !inMemoryOnly {
            ContainerCrashGuard.clearPendingLaunch()
        }
    }

    func clearCrashHistory() {
        recentCrashes = []
        guard !inMemoryOnly else { return }
        var state = ContainerCrashGuard.loadState()
        state.recentCrashes = []
        state.consecutiveFailuresByApp = [:]
        ContainerCrashGuard.saveState(state)
    }

    // MARK: - Private Helpers

    private func makeProgressHandler() -> @Sendable (ContainerOperationProgress) -> Void {
        let updateOnMain: @MainActor @Sendable (ContainerOperationProgress) -> Void = { [weak self] progress in
            self?.currentProgress = progress
        }
        return { progress in
            Task { @MainActor in
                updateOnMain(progress)
            }
        }
    }

    private func markTweaksSigned(paths: [String], certificateSHA256: String) {
        guard !paths.isEmpty else { return }
        let pathSet = Set(paths)
        for index in tweaks.indices where pathSet.contains(tweaks[index].relativePath) {
            tweaks[index].signedCertificateSHA256 = certificateSHA256
            if let url = tweaks[index].fileURL,
               let newHash = try? ContainerMachOPatcher.sha256OfFile(at: url) {
                tweaks[index].sha256 = newHash
            }
        }
    }

    private func nextAvailableKeychainSlot(for app: ContainerAppRecord) -> Int {
        let usedSlots = Set(apps.flatMap(\.dataProfiles).compactMap(\.keychainGroupSlot))
        for slot in 0..<128 where !usedSlots.contains(slot) {
            return slot
        }
        return app.dataProfiles.count % 128
    }

    private func syncManifestToDisk(for app: ContainerAppRecord) {
        guard !inMemoryOnly, let bundleURL = app.bundleURL else { return }
        try? ContainerInstaller.writeManifest(for: app, at: bundleURL)
    }

    private func refreshCrashGuardState() {
        let state = ContainerCrashGuard.loadState()
        pendingLaunchTicket = state.pendingTicket
        recentCrashes = state.recentCrashes
        if activeAlert == nil, let alert = ContainerCrashGuard.consumePendingAlert() {
            activeAlert = ContainerAlertMessage(title: alert.title, message: alert.message)
        }
    }

    private func persistIfNeeded() {
        guard !isLoading, !inMemoryOnly, let url = ContainerStorage.stateFileURL else { return }
        let snapshot = PersistedState(
            schemaVersion: PersistedState.schemaVersion,
            apps: apps,
            tweaks: tweaks,
            defaultSigningMode: defaultSigningMode
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
            SideCoveAppShortcutsProvider.refreshRegisteredParameters()
        } catch {
            // Best-effort persistence; per-app manifests inside Documents/Applications remain authoritative.
        }
    }

    private func loadFromDisk() {
        guard let url = ContainerStorage.stateFileURL,
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        apps = state.apps
        tweaks = state.tweaks
        defaultSigningMode = state.defaultSigningMode
    }
}
