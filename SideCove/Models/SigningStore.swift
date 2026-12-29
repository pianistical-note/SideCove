//
//  SigningStore.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import Observation
import Security
import Zsign

struct CertificateImportPreview: Sendable {
    let identity: ParsedPKCS12Identity
    let profile: ParsedMobileProvision
    let matchesProfile: Bool
}

@Observable
final class SigningStore {
    private struct PersistedState: Codable {
        static let schemaVersion = 3

        let schemaVersion: Int
        let appleAccounts: [AppleIDAccount]
        let activeAppleAccountID: UUID?
        let certificates: [SigningCertificate]
        let activeCertificateID: UUID?
        let anisetteConfig: AnisetteConfiguration
        let enableSigningAudit: Bool
        let enableElleKitByDefault: Bool
        let enableAutoRefresh: Bool
        let enableOTAFallback: Bool
        let otaManifestEndpointURL: String?
        let installedApps: [InstalledApp]?
        let hostAppRefreshState: HostAppRefreshState?
        let pendingHostSelfReinstall: HostAppRefreshState?
    }

    private enum KeychainKeys {
        static let service = "com.bertonicsoftwares.SideCove.signing"
        static let legacyAnisetteState = "anisette-provisioning-state-v1"
        static let anisetteStates = "anisette-provisioning-states-v2"

        static func certificatePassword(_ id: UUID) -> String {
            "cert-password-\(id.uuidString)"
        }

        static func appleTokens(_ id: UUID) -> String {
            "apple-tokens-\(id.uuidString)"
        }

        static func appleSigningKeyPEM(_ id: UUID) -> String {
            "apple-signing-key-pem-\(id.uuidString)"
        }

        static func appleSigningKeyPEM(_ id: UUID, serialNumber: String) -> String {
            "apple-signing-key-pem-\(id.uuidString)-\(serialNumber.uppercased())"
        }
    }

    var appleAccounts: [AppleIDAccount] = [] {
        didSet { persistIfNeeded() }
    }

    var activeAppleAccountID: UUID? {
        didSet { persistIfNeeded() }
    }

    var certificates: [SigningCertificate] = [] {
        didSet {
            persistIfNeeded()
            scheduleReminderSync()
        }
    }

    var activeCertificateID: UUID? {
        didSet { persistIfNeeded() }
    }

    var installedApps: [InstalledApp] = [] {
        didSet {
            persistIfNeeded()
            scheduleReminderSync()
        }
    }

    var hostAppRefreshState: HostAppRefreshState? {
        didSet {
            persistIfNeeded()
            scheduleReminderSync()
        }
    }

    /// Pending metadata written just before a full `installation_proxy` self-reinstall of SideCove.
    /// Because iOS terminates SideCove while `installd` replaces the running app bundle, this lets
    /// the next launch reconcile `lastRefreshedAt` and signing identity once `embedded.mobileprovision`
    /// confirms the upgrade succeeded.
    var pendingHostSelfReinstall: HostAppRefreshState? {
        didSet { persistIfNeeded() }
    }

    var anisetteConfig: AnisetteConfiguration = AnisetteConfiguration() {
        didSet { persistIfNeeded() }
    }

    /// Cached Remote Anisette v3 provisioning states isolated per normalized lowercase server URL.
    private var remoteAnisetteStates: [String: AnisetteProvisioningState] = [:]

    /// Live summary of the on-device virtual Mac ADI identity (`apple-auth`).
    var nativeDeviceSummary: NativeDeviceSummary?

    /// Cached set of uppercase portal certificate serial numbers that have a private key stored locally in Keychain.
    var localCertificateKeySerials: [UUID: Set<String>] = [:]

    var enableSigningAudit: Bool = true {
        didSet { persistIfNeeded() }
    }

    var enableElleKitByDefault: Bool = true {
        didSet { persistIfNeeded() }
    }

    var enableAutoRefresh: Bool = true {
        didSet {
            persistIfNeeded()
            scheduleReminderSync(requestAuthorizationIfNeeded: enableAutoRefresh)
        }
    }

    var enableOTAFallback: Bool = false {
        didSet { persistIfNeeded() }
    }

    var otaManifestEndpointURL: String = SemiLocalOTAInstaller.recommendedRelayPreset {
        didSet { persistIfNeeded() }
    }

    /// Live status of local expiration reminder notifications scheduled with `UNUserNotificationCenter`.
    var reminderSyncStatus: RefreshReminderStatus = .disabled

    private let inMemoryOnly: Bool
    private let storageDirectoryURL: URL?
    private var isLoading = false
    private var reminderSyncTask: Task<Void, Never>?

    init(
        inMemory: Bool = false,
        initialAccounts: [AppleIDAccount] = [],
        initialCertificates: [SigningCertificate] = [],
        initialInstalledApps: [InstalledApp] = []
    ) {
        self.inMemoryOnly = inMemory
        self.storageDirectoryURL = Self.defaultStorageDirectoryURL()

        if inMemory {
            self.appleAccounts = initialAccounts
            self.activeAppleAccountID = initialAccounts.first?.id
            self.certificates = initialCertificates
            self.activeCertificateID = initialCertificates.first?.id
            self.installedApps = initialInstalledApps
            return
        }

        isLoading = true
        loadFromDisk()
        // Remove legacy v1 single-slot ADI state that used uppercase deviceID / base64 X-Apple-I-MD-LU.
        deleteKeychainItem(account: KeychainKeys.legacyAnisetteState)
        remoteAnisetteStates = loadAllRemoteAnisetteStates()
        refreshLocalCertificateKeyIndex()
        isLoading = false
        reconcilePendingHostSelfReinstall()

        Task.detached(priority: .utility) {
            IPAPackageManager.cleanupStaleHostRefreshDirectories()
        }

        Task {
            await refreshNativeDeviceSummary()
        }
    }

    // MARK: - Computed Active State & Display Summaries

    var activeAppleAccount: AppleIDAccount? {
        if let id = activeAppleAccountID,
           let match = appleAccounts.first(where: { $0.id == id }) {
            return match
        }
        return appleAccounts.first
    }

    var activeCertificate: SigningCertificate? {
        if let id = activeCertificateID,
           let match = certificates.first(where: { $0.id == id }) {
            return match
        }
        return certificates.first
    }

    var allDisplayedApps: [InstalledApp] {
        var host = InstalledApp.sideCoveHost()
        if let override = hostAppRefreshState,
           override.bundleIdentifier.caseInsensitiveCompare(host.bundleIdentifier) == .orderedSame {
            // Apply the persisted misagent/self-refresh state unless a freshly installed build on disk
            // carries a strictly newer embedded.mobileprovision (newer expiration or newer creation date).
            let embeddedProfile = EmbeddedMobileProvision.loadFromMainBundle()
            let embeddedHasNewerExpiration: Bool = {
                guard let embeddedExp = host.expirationDate else { return false }
                return embeddedExp > override.expirationDate.addingTimeInterval(1)
            }()
            let embeddedHasNewerCreation: Bool = {
                guard let embeddedCreated = embeddedProfile?.creationDate,
                      let recordedCreated = override.embeddedProfileCreationDate else {
                    return false
                }
                if let embeddedUUID = embeddedProfile?.uuid,
                   let recordedUUID = override.embeddedProfileUUID,
                   embeddedUUID.caseInsensitiveCompare(recordedUUID) == .orderedSame {
                    return false
                }
                return embeddedCreated > recordedCreated.addingTimeInterval(1)
            }()
            let shouldUseOverride = !embeddedHasNewerExpiration && !embeddedHasNewerCreation
            if shouldUseOverride {
                host.expirationDate = override.expirationDate
                host.lastRefreshedAt = override.lastRefreshedAt
                if let profileName = override.profileName, !profileName.isEmpty {
                    host.profileName = profileName
                }
                if let teamName = override.teamName, !teamName.isEmpty {
                    host.teamName = teamName
                }
                if let teamID = override.teamID, !teamID.isEmpty {
                    host.teamID = teamID
                }
                if let origin = override.signingOrigin {
                    host.signingOrigin = origin
                }
                if let identityName = override.signingIdentityName, !identityName.isEmpty {
                    host.signingIdentityName = identityName
                }
                if let accountID = override.signedWithAccountID {
                    host.signedWithAccountID = accountID
                }
                if let certID = override.signedWithCertificateID {
                    host.signedWithCertificateID = certID
                }
                if let certSHA = override.signedCertificateSHA256 {
                    host.signedCertificateSHA256 = certSHA
                }
            }
        }
        let nonHostApps = installedApps.filter {
            $0.bundleIdentifier.caseInsensitiveCompare(host.bundleIdentifier) != .orderedSame
        }
        return [host] + nonHostApps
    }

    func recordHostAppRefresh(
        bundleIdentifier: String,
        teamID: String?,
        teamName: String?,
        profileName: String?,
        expirationDate: Date,
        signingOrigin: AppSigningOrigin?,
        signingIdentityName: String?,
        signedWithAccountID: UUID?,
        signedWithCertificateID: UUID?,
        signedCertificateSHA256: String?
    ) {
        let embedded = EmbeddedMobileProvision.loadFromMainBundle()
        pendingHostSelfReinstall = nil
        hostAppRefreshState = HostAppRefreshState(
            bundleIdentifier: bundleIdentifier,
            teamID: teamID,
            teamName: teamName,
            profileName: profileName,
            expirationDate: expirationDate,
            lastRefreshedAt: Date(),
            signingOrigin: signingOrigin,
            signingIdentityName: signingIdentityName,
            signedWithAccountID: signedWithAccountID,
            signedWithCertificateID: signedWithCertificateID,
            signedCertificateSHA256: signedCertificateSHA256,
            embeddedProfileUUID: embedded?.uuid,
            embeddedProfileCreationDate: embedded?.creationDate
        )
    }

    func recordPendingHostSelfReinstall(
        bundleIdentifier: String,
        teamID: String?,
        teamName: String?,
        profileName: String?,
        expectedProfileUUID: String?,
        expirationDate: Date,
        signingOrigin: AppSigningOrigin?,
        signingIdentityName: String?,
        signedWithAccountID: UUID?,
        signedWithCertificateID: UUID?,
        signedCertificateSHA256: String?
    ) {
        pendingHostSelfReinstall = HostAppRefreshState(
            bundleIdentifier: bundleIdentifier,
            teamID: teamID,
            teamName: teamName,
            profileName: profileName,
            expirationDate: expirationDate,
            lastRefreshedAt: Date(),
            signingOrigin: signingOrigin,
            signingIdentityName: signingIdentityName,
            signedWithAccountID: signedWithAccountID,
            signedWithCertificateID: signedWithCertificateID,
            signedCertificateSHA256: signedCertificateSHA256,
            embeddedProfileUUID: expectedProfileUUID,
            embeddedProfileCreationDate: nil
        )
    }

    func clearPendingHostSelfReinstall() {
        pendingHostSelfReinstall = nil
    }

    private func reconcilePendingHostSelfReinstall() {
        guard let pending = pendingHostSelfReinstall else { return }
        guard let embedded = EmbeddedMobileProvision.loadFromMainBundle() else {
            if Date().timeIntervalSince(pending.lastRefreshedAt) > 1800 {
                pendingHostSelfReinstall = nil
            }
            return
        }

        let uuidMatches: Bool = {
            guard let expectedUUID = pending.embeddedProfileUUID, !expectedUUID.isEmpty,
                  let actualUUID = embedded.uuid, !actualUUID.isEmpty else {
                return false
            }
            return expectedUUID.caseInsensitiveCompare(actualUUID) == .orderedSame
        }()

        let expirationMatches = abs(embedded.expirationDate.timeIntervalSince(pending.expirationDate)) <= 120

        if uuidMatches || expirationMatches {
            var promoted = pending
            promoted.expirationDate = embedded.expirationDate
            promoted.embeddedProfileUUID = embedded.uuid
            promoted.embeddedProfileCreationDate = embedded.creationDate
            hostAppRefreshState = promoted
            pendingHostSelfReinstall = nil
        } else if Date().timeIntervalSince(pending.lastRefreshedAt) > 1800 {
            pendingHostSelfReinstall = nil
        }
    }

    var preferredSigningIdentityChoice: SigningIdentityChoice? {
        if let cert = activeCertificate, !cert.isExpired, !cert.ocspStatus.isRevoked {
            return .certificate(cert.id)
        }
        if let account = activeAppleAccount {
            return .appleID(account.id)
        }
        if let cert = certificates.first {
            return .certificate(cert.id)
        }
        return nil
    }

    func activeAppsCount(for origin: AppSigningOrigin) -> Int {
        allDisplayedApps.filter { $0.signingOrigin == origin }.count
    }

    func activeAppSlotsCount(for account: AppleIDAccount) -> Int {
        let expectedHostOrigin: AppSigningOrigin = (account.accountTier == .free || account.accountTier == .unknown)
            ? .freeAppleID
            : .paidAppleID
        return allDisplayedApps.filter { app in
            if app.signedWithAccountID == account.id {
                return true
            }
            if let accountTeamID = account.teamID,
               !accountTeamID.isEmpty,
               let appTeamID = app.teamID,
               appTeamID.caseInsensitiveCompare(accountTeamID) == .orderedSame {
                return true
            }
            return app.isHostApp && app.signingOrigin == expectedHostOrigin
        }.count
    }

    func activeAppSlotsSummary(for account: AppleIDAccount) -> String {
        account.appSlotsSummary(activeCount: activeAppSlotsCount(for: account))
    }

    var activeAppSlotsSummary: String {
        if let cert = activeCertificate, !cert.isExpired, !cert.ocspStatus.isRevoked {
            let count = installedApps.filter { $0.signedWithCertificateID == cert.id || $0.signingOrigin == .certificate }.count
            return cert.provisionsAllDevices ? "\(count) / Unlimited" : "\(count) / Unlimited (Cert)"
        }
        if let account = activeAppleAccount {
            return activeAppSlotsSummary(for: account)
        }
        let freeCount = activeAppsCount(for: .freeAppleID)
        return "\(freeCount) / 3"
    }

    // MARK: - Expiration & Refresh Reminder Notifications

    func syncRefreshReminders(requestAuthorizationIfNeeded: Bool = false) async {
        guard !inMemoryOnly else {
            reminderSyncStatus = enableAutoRefresh ? .scheduled(0) : .disabled
            return
        }
        let status = await RefreshReminderScheduler.syncReminders(
            enabled: enableAutoRefresh,
            apps: allDisplayedApps,
            certificates: certificates,
            requestAuthorizationIfNeeded: requestAuthorizationIfNeeded
        )
        reminderSyncStatus = status
    }

    private func scheduleReminderSync(requestAuthorizationIfNeeded: Bool = false) {
        guard !isLoading, !inMemoryOnly else { return }
        reminderSyncTask?.cancel()
        reminderSyncTask = Task { [weak self] in
            guard let self else { return }
            await self.syncRefreshReminders(requestAuthorizationIfNeeded: requestAuthorizationIfNeeded)
        }
    }

    // MARK: - Installed App Persistence, Icons & Cached IPAs

    /// Finds an installed app matching a source bundle identifier (either exact match or with the
    /// app's signing `teamID` suffix appended).
    func installedApp(matchingBundleIdentifier bundleIdentifier: String) -> InstalledApp? {
        let apps = allDisplayedApps
        if let exact = apps.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
        }) {
            return exact
        }
        return apps.first(where: {
            AltSourceApp.bundleIdentifier($0.bundleIdentifier, teamID: $0.teamID, matches: bundleIdentifier)
        })
    }

    /// Returns the existing record ID for a tracked bundle identifier, or a fresh UUID for a new install.
    func stableInstalledAppID(forBundleIdentifier bundleIdentifier: String) -> UUID {
        installedApps.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
        })?.id ?? UUID()
    }

    /// Copies a signed `.ipa` into persistent `Application Support/SideCove/InstalledIPAs/`
    /// so the app can be refreshed instantly without re-importing the `.ipa`.
    func persistCachedIPA(from sourceIPAURL: URL, for appID: UUID) async -> String? {
        guard !inMemoryOnly, let ipasDir = installedIPAsDirectoryURL else {
            return nil
        }
        let fileName = "\(appID.uuidString).ipa"
        let destinationURL = ipasDir.appendingPathComponent(fileName)
        let tempURL = ipasDir.appendingPathComponent("\(appID.uuidString).ipa.tmp-\(UUID().uuidString)")

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: ipasDir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: tempURL.path) {
                    try? fm.removeItem(at: tempURL)
                }
                try fm.copyItem(at: sourceIPAURL, to: tempURL)
                if fm.fileExists(atPath: destinationURL.path) {
                    _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
                } else {
                    try fm.moveItem(at: tempURL, to: destinationURL)
                }
                return fileName
            } catch {
                try? fm.removeItem(at: tempURL)
                return nil
            }
        }.value
    }

    func recordInstalledApp(_ app: InstalledApp, iconPNGData: Data?) {
        if let hostBundleID = Bundle.main.bundleIdentifier,
           app.bundleIdentifier.caseInsensitiveCompare(hostBundleID) == .orderedSame {
            return
        }

        var mutableApp = app
        if let iconPNGData, !inMemoryOnly, let iconsDir = appIconsDirectoryURL {
            do {
                try FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
                let fileName = "\(app.id.uuidString).png"
                try iconPNGData.write(to: iconsDir.appendingPathComponent(fileName), options: .atomic)
                mutableApp.iconFileName = fileName
            } catch {
                // Ignore icon write error; fallback to SF symbol
            }
        }

        if let existingIndex = installedApps.firstIndex(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(mutableApp.bundleIdentifier) == .orderedSame
        }) {
            let existing = installedApps[existingIndex]
            if mutableApp.iconFileName == nil {
                mutableApp.iconFileName = existing.iconFileName
            } else if let oldIcon = existing.iconFileName,
                      oldIcon != mutableApp.iconFileName,
                      let iconsDir = appIconsDirectoryURL {
                try? FileManager.default.removeItem(at: iconsDir.appendingPathComponent(oldIcon))
            }

            if mutableApp.cachedIPAFileName == nil {
                mutableApp.cachedIPAFileName = existing.cachedIPAFileName
            } else if let oldIPA = existing.cachedIPAFileName,
                      oldIPA != mutableApp.cachedIPAFileName,
                      let ipasDir = installedIPAsDirectoryURL {
                try? FileManager.default.removeItem(at: ipasDir.appendingPathComponent(oldIPA))
            }

            if mutableApp.sourceDownloadURL == nil {
                mutableApp.sourceDownloadURL = existing.sourceDownloadURL
            }
            if mutableApp.savedExtensionHandling == nil {
                mutableApp.savedExtensionHandling = existing.savedExtensionHandling
            }
            if mutableApp.signedCertificateSHA256 == nil {
                mutableApp.signedCertificateSHA256 = existing.signedCertificateSHA256
            }
            if mutableApp.provisionedExtensionBundleIDs == nil {
                mutableApp.provisionedExtensionBundleIDs = existing.provisionedExtensionBundleIDs
            }

            installedApps[existingIndex] = mutableApp
        } else {
            installedApps.insert(mutableApp, at: 0)
        }
    }

    func removeInstalledApp(id: UUID) {
        if let existing = installedApps.first(where: { $0.id == id }) {
            if let iconFile = existing.iconFileName,
               let iconsDir = appIconsDirectoryURL {
                try? FileManager.default.removeItem(at: iconsDir.appendingPathComponent(iconFile))
            }
            if let ipaFile = existing.cachedIPAFileName,
               let ipasDir = installedIPAsDirectoryURL {
                try? FileManager.default.removeItem(at: ipasDir.appendingPathComponent(ipaFile))
            }
        }
        installedApps.removeAll { $0.id == id }
    }

    func appIconURL(for app: InstalledApp) -> URL? {
        guard let fileName = app.iconFileName,
              let iconsDir = appIconsDirectoryURL else {
            return nil
        }
        let url = iconsDir.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func cachedIPAURL(for app: InstalledApp) -> URL? {
        guard !app.isHostApp,
              let fileName = app.cachedIPAFileName,
              let ipasDir = installedIPAsDirectoryURL else {
            return nil
        }
        let url = ipasDir.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func cachedIPASizeBytes(for app: InstalledApp) -> Int64? {
        guard let url = cachedIPAURL(for: app),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    func hasCachedIPA(for app: InstalledApp) -> Bool {
        cachedIPAURL(for: app) != nil
    }

    /// Returns true when the app has a compatible signing identity for fast `misagent`
    /// signature/provisioning-profile-only refresh (no IPA unpack, Zsign, or reinstall required).
    func canFastProfileRefresh(_ app: InstalledApp) -> Bool {
        guard let identity = resolveRefreshSigningIdentity(for: app) else {
            return false
        }
        switch identity {
        case .appleID(let accountID):
            guard let account = appleAccounts.first(where: { $0.id == accountID }) else {
                return false
            }
            if app.isHostApp && !app.hasEmbeddedProfile {
                return false
            }
            if !app.isHostApp && app.signingOrigin == .certificate {
                return false
            }
            if let appTeam = app.teamID, !appTeam.isEmpty, appTeam != "—",
               let accountTeam = account.teamID, !accountTeam.isEmpty, accountTeam != "—" {
                return appTeam.caseInsensitiveCompare(accountTeam) == .orderedSame
            }
            return true

        case .certificate(let certID):
            guard let cert = certificates.first(where: { $0.id == certID }),
                  !cert.isExpired,
                  !cert.ocspStatus.isRevoked else {
                return false
            }
            if app.isHostApp {
                guard app.hasEmbeddedProfile else { return false }
                let hostInfo = IPAPackageManager.inspectHostBundleSigningInfo()
                if let exact = hostInfo.exactSignerSHA256 {
                    return exact.caseInsensitiveCompare(cert.certificateSHA256Fingerprint) == .orderedSame
                }
                if !hostInfo.embeddedCertSHA256s.isEmpty {
                    return hostInfo.embeddedCertSHA256s.contains(cert.certificateSHA256Fingerprint.uppercased())
                }
                if let appTeam = app.teamID, !appTeam.isEmpty, appTeam != "—",
                   cert.teamID != "—" {
                    return appTeam.caseInsensitiveCompare(cert.teamID) == .orderedSame
                }
                return false
            }
            guard app.signingOrigin == .certificate else {
                return false
            }
            if let expectedSHA = app.signedCertificateSHA256, !expectedSHA.isEmpty {
                return expectedSHA.caseInsensitiveCompare(cert.certificateSHA256Fingerprint) == .orderedSame
            }
            return app.signedWithCertificateID == cert.id
        }
    }

    func canInstantRefresh(_ app: InstalledApp) -> Bool {
        if app.isHostApp {
            return true
        }
        if canFastProfileRefresh(app) {
            return true
        }
        if hasCachedIPA(for: app) {
            return true
        }
        if let urlString = app.sourceDownloadURL, URL(string: urlString) != nil {
            return true
        }
        return false
    }

    /// Resolves the best signing identity to use when instantly refreshing an installed app.
    func resolveRefreshSigningIdentity(for app: InstalledApp) -> SigningIdentityChoice? {
        // For SideCove itself, check first whether any valid imported .p12 certificate literally
        // signed the running executable (handles Paid Dev .p12 builds cleanly regardless of origin label).
        if app.isHostApp && app.hasEmbeddedProfile {
            let hostInfo = IPAPackageManager.inspectHostBundleSigningInfo()
            if let exactSHA = hostInfo.exactSignerSHA256,
               let exactCert = certificates.first(where: {
                   !$0.isExpired
                       && !$0.ocspStatus.isRevoked
                       && $0.certificateSHA256Fingerprint.caseInsensitiveCompare(exactSHA) == .orderedSame
               }) {
                return .certificate(exactCert.id)
            }
        }
        if let certID = app.signedWithCertificateID,
           let cert = certificates.first(where: { $0.id == certID }),
           !cert.isExpired,
           !cert.ocspStatus.isRevoked {
            return .certificate(cert.id)
        }
        if let accountID = app.signedWithAccountID,
           appleAccounts.contains(where: { $0.id == accountID }) {
            return .appleID(accountID)
        }
        if let teamID = app.teamID, !teamID.isEmpty, teamID != "—" {
            if app.signingOrigin == .certificate,
               let matchingCert = certificates.first(where: {
                   $0.teamID.caseInsensitiveCompare(teamID) == .orderedSame && !$0.isExpired && !$0.ocspStatus.isRevoked
               }) {
                return .certificate(matchingCert.id)
            }
            if app.signingOrigin != .certificate,
               let matchingAccount = appleAccounts.first(where: {
                   $0.teamID?.caseInsensitiveCompare(teamID) == .orderedSame
               }) {
                return .appleID(matchingAccount.id)
            }
        }
        // If SideCove was signed with an Apple ID (e.g. Xcode Personal Team), prefer an Apple ID
        // over an unrelated imported certificate when team metadata hasn't been synced yet.
        if app.isHostApp && app.signingOrigin != .certificate, let account = activeAppleAccount {
            return .appleID(account.id)
        }
        return preferredSigningIdentityChoice
    }

    // MARK: - Signing Asset Accessors

    func certificateSigningFiles(for id: UUID) throws -> (p12URL: URL, provisionURL: URL, password: String) {
        guard let cert = certificates.first(where: { $0.id == id }) else {
            throw SideCoveAuthError.developerPortalError("Selected certificate could not be found.")
        }
        let folderURL = try certificateDirectoryURL(for: id)
        let p12URL = folderURL.appendingPathComponent(cert.p12FileName)
        let provisionURL = folderURL.appendingPathComponent(cert.provisionFileName)
        guard FileManager.default.fileExists(atPath: p12URL.path),
              FileManager.default.fileExists(atPath: provisionURL.path) else {
            throw SideCoveAuthError.developerPortalError("Stored certificate or provisioning profile file is missing. Re-import the certificate.")
        }
        let password = loadKeychainString(account: KeychainKeys.certificatePassword(id)) ?? ""
        return (p12URL, provisionURL, password)
    }

    func freshDeveloperPortalHeaders(
        for accountID: UUID,
        forceRefreshSession: Bool = false
    ) async throws -> (headers: [String: String], teamID: String) {
        guard let account = appleAccounts.first(where: { $0.id == accountID }) else {
            throw SideCoveAuthError.developerPortalError("Selected Apple ID account could not be found.")
        }
        guard let tokens = loadAppleTokens(for: accountID) else {
            throw SideCoveAuthError.sessionExpired("Saved session for \(account.appleID) was not found. Sign in again.")
        }

        var headers: [String: String]
        var usedCachedNativeSession = false
        if let accountPlist = tokens.nativeAccountPlist {
            let refreshed = try await NativeAppleAuthProvider.shared.freshDeveloperHeaders(
                accountPlist: accountPlist,
                cachedAccountID: tokens.adsid,
                cachedDeveloperToken: tokens.xcodeGSToken,
                cachedExpiresAtMs: tokens.developerSessionExpiresAtMs,
                forceRefreshSession: forceRefreshSession
            )
            usedCachedNativeSession = refreshed.usedCachedSession
            if !refreshed.usedCachedSession && !inMemoryOnly {
                let updatedTokens = AppleIDSessionTokens(
                    adsid: tokens.adsid,
                    idmsToken: tokens.idmsToken,
                    xcodeGSToken: refreshed.developerToken,
                    sessionKey: tokens.sessionKey,
                    authenticatedAt: tokens.authenticatedAt,
                    authEngine: .nativeOnDevice,
                    nativeAccountPlist: accountPlist,
                    developerSessionExpiresAtMs: refreshed.expiresAtMs
                )
                saveAppleTokens(updatedTokens, for: accountID)
            }
            headers = refreshed.developerHeaders
        } else {
            let anisette = try await acquireAnisetteData(forceReprovision: false)
            headers = AppleDeveloperPortalClient.makeHeaders(tokens: tokens, anisette: anisette)
        }

        var teamID = account.teamID
        if teamID == nil || teamID == "—" || teamID?.isEmpty == true {
            let summary: AppleDeveloperPortalClient.TeamSummary?
            do {
                summary = try await AppleDeveloperPortalClient.fetchTeamSummary(headers: headers)
            } catch SideCoveAuthError.sessionExpired where usedCachedNativeSession && !forceRefreshSession {
                if let accountPlist = tokens.nativeAccountPlist {
                    let refreshed = try await NativeAppleAuthProvider.shared.freshDeveloperHeaders(
                        accountPlist: accountPlist,
                        cachedAccountID: tokens.adsid,
                        cachedDeveloperToken: tokens.xcodeGSToken,
                        cachedExpiresAtMs: tokens.developerSessionExpiresAtMs,
                        forceRefreshSession: true
                    )
                    if !inMemoryOnly {
                        let updatedTokens = AppleIDSessionTokens(
                            adsid: tokens.adsid,
                            idmsToken: tokens.idmsToken,
                            xcodeGSToken: refreshed.developerToken,
                            sessionKey: tokens.sessionKey,
                            authenticatedAt: tokens.authenticatedAt,
                            authEngine: .nativeOnDevice,
                            nativeAccountPlist: accountPlist,
                            developerSessionExpiresAtMs: refreshed.expiresAtMs
                        )
                        saveAppleTokens(updatedTokens, for: accountID)
                    }
                    headers = refreshed.developerHeaders
                    summary = try await AppleDeveloperPortalClient.fetchTeamSummary(headers: headers)
                } else {
                    throw SideCoveAuthError.sessionExpired("Apple Developer session expired. Sign in again to refresh.")
                }
            }

            if let summary {
                teamID = summary.teamID
                if let idx = appleAccounts.firstIndex(where: { $0.id == accountID }) {
                    appleAccounts[idx].teamID = summary.teamID
                    appleAccounts[idx].teamName = summary.teamName
                    appleAccounts[idx].accountTier = summary.tier
                }
            }
        }

        guard let resolvedTeamID = teamID, !resolvedTeamID.isEmpty, resolvedTeamID != "—" else {
            throw SideCoveAuthError.developerPortalError("Apple did not return a Developer Team ID for \(account.appleID).")
        }

        return (headers, resolvedTeamID)
    }

    func loadAppleSigningKeyPEM(for accountID: UUID) -> Data? {
        loadKeychainData(account: KeychainKeys.appleSigningKeyPEM(accountID))
    }

    func loadAppleSigningKeyPEM(for accountID: UUID, serialNumber: String) -> Data? {
        loadKeychainData(account: KeychainKeys.appleSigningKeyPEM(accountID, serialNumber: serialNumber))
    }

    func saveAppleSigningKeyPEM(_ data: Data, for accountID: UUID, serialNumber: String? = nil) {
        if let serialNumber, !serialNumber.isEmpty {
            let normalized = serialNumber.uppercased()
            var set = localCertificateKeySerials[accountID] ?? []
            set.insert(normalized)
            localCertificateKeySerials[accountID] = set
            if !inMemoryOnly {
                saveKeychainData(data, account: KeychainKeys.appleSigningKeyPEM(accountID, serialNumber: normalized))
            }
        }
        guard !inMemoryOnly else { return }
        saveKeychainData(data, account: KeychainKeys.appleSigningKeyPEM(accountID))
    }

    func deleteAppleSigningKeyPEM(for accountID: UUID, serialNumber: String) {
        let normalized = serialNumber.uppercased()
        if var set = localCertificateKeySerials[accountID] {
            set.remove(normalized)
            localCertificateKeySerials[accountID] = set
        }
        guard !inMemoryOnly else { return }
        deleteKeychainItem(account: KeychainKeys.appleSigningKeyPEM(accountID, serialNumber: normalized))
    }

    func hasLocalPrivateKey(for accountID: UUID, serialNumber: String) -> Bool {
        localCertificateKeySerials[accountID]?.contains(serialNumber.uppercased()) == true
    }

    func syncPortalState(
        for accountID: UUID,
        appIDs: [RegisteredAppID],
        certificates: [PortalCertificateSummary]
    ) {
        guard let index = appleAccounts.firstIndex(where: { $0.id == accountID }) else { return }
        appleAccounts[index].registeredAppIDs = appIDs
        appleAccounts[index].developmentCertificates = certificates
        appleAccounts[index].lastSyncedAt = Date()
        refreshLocalCertificateKeyIndex(for: accountID)
    }

    func syncPortalAppIDs(
        for accountID: UUID,
        appIDs: [RegisteredAppID]
    ) {
        guard let index = appleAccounts.firstIndex(where: { $0.id == accountID }) else { return }
        appleAccounts[index].registeredAppIDs = appIDs
        appleAccounts[index].lastSyncedAt = Date()
    }

    // MARK: - Apple ID Portal Certificate Management & Export

    /// Creates a new Apple Development certificate on the Apple Developer Portal, stores its
    /// private key in the Keychain, and refreshes the account's certificate list.
    @discardableResult
    func createPortalDevelopmentCertificate(
        for accountID: UUID,
        machineName: String = "SideCove"
    ) async throws -> PortalCertificateSummary {
        let trimmedMachine = machineName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMachine = trimmedMachine.isEmpty ? "SideCove" : String(trimmedMachine.prefix(48))

        let (headers, teamID) = try await freshDeveloperPortalHeaders(for: accountID)

        let generated = try await Task.detached(priority: .userInitiated) {
            try RSACSRGenerator.generateKeyAndCSR(commonName: resolvedMachine)
        }.value

        try await AppleDeveloperPortalClient.submitDevelopmentCSR(
            teamID: teamID,
            csrContent: generated.csrPEM,
            machineName: resolvedMachine,
            headers: headers
        )

        let updatedCerts = try await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )

        let generatedKey = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: generated.privateKeyPEM)
        let generatedPubDER = generatedKey.flatMap { try? RSACSRGenerator.publicKeyPKCS1DER(from: $0) }

        let matchedEntry = updatedCerts.first { item in
            guard let generatedPubDER,
                  let certDER = item.certContent,
                  let info = try? CertificateParser.parseX509Certificate(der: certDER) else {
                return false
            }
            return info.subjectPublicKeyBytes == generatedPubDER
                || info.subjectPublicKeyBytes.suffix(generatedPubDER.count) == generatedPubDER
        }

        let createdSummary = matchedEntry?.summary
            ?? updatedCerts.first(where: { $0.summary.machineName == resolvedMachine })?.summary
            ?? updatedCerts.first?.summary

        saveAppleSigningKeyPEM(
            generated.privateKeyPEM,
            for: accountID,
            serialNumber: createdSummary?.serialNumber
        )
        backfillLocalCertificateKeys(for: accountID, portalCerts: updatedCerts)

        if let index = appleAccounts.firstIndex(where: { $0.id == accountID }) {
            appleAccounts[index].developmentCertificates = updatedCerts.map(\.summary)
            appleAccounts[index].lastSyncedAt = Date()
        }

        guard let summary = createdSummary else {
            throw SideCoveAuthError.developerPortalError(
                "Certificate request was accepted by Apple, but the new certificate did not appear yet. Pull to refresh."
            )
        }
        return summary
    }

    /// Revokes a development certificate on Apple Developer Portal, removes any matching local key,
    /// and syncs the updated certificate list.
    func revokePortalDevelopmentCertificate(
        for accountID: UUID,
        serialNumber: String,
        certificateId: String? = nil
    ) async throws {
        var (headers, teamID) = try await freshDeveloperPortalHeaders(for: accountID)

        var preRevokeCerts = try? await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )

        let matchedPreRevoke = preRevokeCerts?.first(where: {
            $0.summary.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
        })
        let effectiveCertificateId: String? = {
            if let passed = certificateId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !passed.isEmpty,
               passed.caseInsensitiveCompare(serialNumber) != .orderedSame {
                return passed
            }
            if let matchedID = matchedPreRevoke?.summary.id,
               matchedID.caseInsensitiveCompare(serialNumber) != .orderedSame {
                return matchedID
            }
            return certificateId
        }()

        do {
            try await AppleDeveloperPortalClient.revokeDevelopmentCertificate(
                teamID: teamID,
                serialNumber: serialNumber,
                certificateId: effectiveCertificateId,
                headers: headers
            )
        } catch SideCoveAuthError.sessionExpired {
            let refreshed = try await freshDeveloperPortalHeaders(
                for: accountID,
                forceRefreshSession: true
            )
            headers = refreshed.headers
            teamID = refreshed.teamID
            if preRevokeCerts == nil {
                preRevokeCerts = try? await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
                    teamID: teamID,
                    headers: headers
                )
            }
            try await AppleDeveloperPortalClient.revokeDevelopmentCertificate(
                teamID: teamID,
                serialNumber: serialNumber,
                certificateId: effectiveCertificateId,
                headers: headers
            )
        }

        // Clear per-serial key and also clear default account key if it corresponded to the revoked certificate
        deleteAppleSigningKeyPEM(for: accountID, serialNumber: serialNumber)
        if !inMemoryOnly,
           let defaultPEM = loadAppleSigningKeyPEM(for: accountID),
           let defaultKey = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: defaultPEM),
           let defaultPubDER = try? RSACSRGenerator.publicKeyPKCS1DER(from: defaultKey),
           let revokedDER = preRevokeCerts?.first(where: {
               $0.summary.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
           })?.certContent,
           let revokedInfo = try? CertificateParser.parseX509Certificate(der: revokedDER),
           revokedInfo.subjectPublicKeyBytes == defaultPubDER
            || revokedInfo.subjectPublicKeyBytes.suffix(defaultPubDER.count) == defaultPubDER {
            deleteKeychainItem(account: KeychainKeys.appleSigningKeyPEM(accountID))
        }

        let remainingCerts = try await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )
        backfillLocalCertificateKeys(for: accountID, portalCerts: remainingCerts)

        if let index = appleAccounts.firstIndex(where: { $0.id == accountID }) {
            appleAccounts[index].developmentCertificates = remainingCerts.map(\.summary)
            appleAccounts[index].lastSyncedAt = Date()
        }
    }

    /// Exports a portal development certificate + its locally stored private key as a `.p12` PKCS#12 archive.
    func exportPortalCertificateP12(
        for accountID: UUID,
        serialNumber: String,
        password: String
    ) async throws -> (data: Data, suggestedFilename: String) {
        let (headers, teamID) = try await freshDeveloperPortalHeaders(for: accountID)
        let portalCerts = try await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )
        backfillLocalCertificateKeys(for: accountID, portalCerts: portalCerts)

        guard let target = portalCerts.first(where: {
            $0.summary.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
        }) else {
            throw SideCoveAuthError.developerPortalError(
                "Certificate \(serialNumber) was not found on Apple Developer Portal. Refresh and try again."
            )
        }

        guard let certDER = target.certContent, !certDER.isEmpty else {
            throw SideCoveAuthError.developerPortalError(
                "Apple Developer Portal did not return raw certificate bytes for \(target.summary.name)."
            )
        }

        // Resolve matching local private key (per-serial Keychain slot first, then default account slot verified by public key)
        let privateKeyPEM: Data
        if let perSerial = loadAppleSigningKeyPEM(for: accountID, serialNumber: target.summary.serialNumber) {
            privateKeyPEM = perSerial
        } else if let defaultPEM = loadAppleSigningKeyPEM(for: accountID),
                  Self.privateKeyPEM(defaultPEM, matchesCertificateDER: certDER) {
            saveAppleSigningKeyPEM(defaultPEM, for: accountID, serialNumber: target.summary.serialNumber)
            privateKeyPEM = defaultPEM
        } else {
            throw SideCoveAuthError.developerPortalError(
                "No private key is stored on this device for this certificate. Apple never stores private keys—create a new certificate in SideCove to export a .p12 file."
            )
        }

        let friendlyName = target.summary.name
        let p12Result = await Task.detached(priority: .userInitiated) {
            Zsign.createPKCS12WithDiagnostics(
                certificateDER: certDER,
                privateKeyPEM: privateKeyPEM,
                password: password,
                friendlyName: friendlyName
            )
        }.value

        guard let p12Data = p12Result.data, !p12Data.isEmpty else {
            let detail = p12Result.error.map { " (\($0))" } ?? ""
            throw SideCoveAuthError.developerPortalError(
                "Could not package the certificate and private key into a .p12 file\(detail)."
            )
        }

        let baseName = Self.sanitizedFilenameComponent(
            "\(target.summary.machineName ?? "AppleDevelopment")_\(target.summary.serialNumber.prefix(8))"
        )
        return (p12Data, "\(baseName).p12")
    }

    /// Downloads a live `.mobileprovision` Team Provisioning Profile from Apple Developer Portal for export.
    func exportPortalMobileProvision(
        for accountID: UUID,
        appID: RegisteredAppID?,
        customBundleID: String? = nil,
        pairingDevice: (name: String, udid: String)? = nil
    ) async throws -> (data: Data, suggestedFilename: String, profileName: String) {
        let (headers, teamID) = try await freshDeveloperPortalHeaders(for: accountID)

        // Ensure at least one device is registered on the team so Apple can generate a team profile
        if let pairingDevice {
            let trimmedUDID = pairingDevice.udid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedUDID.isEmpty {
                let devices = (try? await AppleDeveloperPortalClient.listDevices(teamID: teamID, headers: headers)) ?? []
                if !devices.contains(where: { $0.udid.caseInsensitiveCompare(trimmedUDID) == .orderedSame }) {
                    _ = try? await AppleDeveloperPortalClient.addDevice(
                        teamID: teamID,
                        name: pairingDevice.name.isEmpty ? "SideCove iPhone" : pairingDevice.name,
                        udid: trimmedUDID,
                        headers: headers
                    )
                }
            }
        }

        var portalAppIDs = try await AppleDeveloperPortalClient.fetchAppIDs(teamID: teamID, headers: headers)
        let accountTier = appleAccounts.first(where: { $0.id == accountID })?.accountTier ?? .free

        let resolvedAppID: RegisteredAppID
        if let explicit = appID {
            resolvedAppID = explicit
        } else if let rawCustom = customBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCustom.isEmpty {
            if let existing = portalAppIDs.first(where: {
                $0.bundleIdentifier.caseInsensitiveCompare(rawCustom) == .orderedSame
            }) {
                resolvedAppID = existing
            } else {
                let displayName = rawCustom == "*" ? "SideCove Wildcard" : "SideCove Profile"
                let created = try await AppleDeveloperPortalClient.addAppID(
                    teamID: teamID,
                    name: displayName,
                    identifier: rawCustom,
                    headers: headers
                )
                portalAppIDs.append(created)
                resolvedAppID = created
            }
        } else if let wildcard = portalAppIDs.first(where: { $0.bundleIdentifier == "*" }) {
            resolvedAppID = wildcard
        } else if let firstExisting = portalAppIDs.first {
            resolvedAppID = firstExisting
        } else {
            // No App IDs registered on this account yet: create wildcard for Paid teams, or explicit App ID for Free teams
            let fallbackIdentifier = accountTier.maxAppIDs == nil ? "*" : "com.sidecove.profile.\(teamID)"
            let fallbackName = accountTier.maxAppIDs == nil ? "SideCove Wildcard" : "SideCove Profile"
            let created = try await AppleDeveloperPortalClient.addAppID(
                teamID: teamID,
                name: fallbackName,
                identifier: fallbackIdentifier,
                headers: headers
            )
            portalAppIDs.append(created)
            resolvedAppID = created
        }

        let profile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
            teamID: teamID,
            appIdId: resolvedAppID.id,
            headers: headers
        )

        if let index = appleAccounts.firstIndex(where: { $0.id == accountID }) {
            appleAccounts[index].registeredAppIDs = portalAppIDs
            appleAccounts[index].lastSyncedAt = Date()
        }

        let baseName = Self.sanitizedFilenameComponent(
            resolvedAppID.bundleIdentifier == "*" ? "Wildcard_\(teamID)" : resolvedAppID.bundleIdentifier
        )
        return (profile.profileData, "\(baseName).mobileprovision", profile.name)
    }

    /// Reads the stored `.p12` and `.mobileprovision` files for an imported certificate so they can be exported.
    func exportImportedCertificateFiles(
        for certificateID: UUID
    ) throws -> (p12Data: Data, p12Filename: String, provisionData: Data, provisionFilename: String) {
        guard let cert = certificates.first(where: { $0.id == certificateID }) else {
            throw SideCoveAuthError.developerPortalError("Selected certificate could not be found.")
        }
        let files = try certificateSigningFiles(for: certificateID)
        let p12Data = try Data(contentsOf: files.p12URL)
        let provisionData = try Data(contentsOf: files.provisionURL)
        let safePrefix = Self.sanitizedFilenameComponent(cert.displayName)
        return (
            p12Data: p12Data,
            p12Filename: "\(safePrefix).p12",
            provisionData: provisionData,
            provisionFilename: "\(safePrefix).mobileprovision"
        )
    }

    private func refreshLocalCertificateKeyIndex() {
        for account in appleAccounts {
            refreshLocalCertificateKeyIndex(for: account.id)
        }
    }

    private func refreshLocalCertificateKeyIndex(for accountID: UUID) {
        guard let account = appleAccounts.first(where: { $0.id == accountID }) else {
            localCertificateKeySerials.removeValue(forKey: accountID)
            return
        }
        var found = Set<String>()
        for cert in account.developmentCertificates {
            let normalized = cert.serialNumber.uppercased()
            if loadKeychainData(account: KeychainKeys.appleSigningKeyPEM(accountID, serialNumber: normalized)) != nil {
                found.insert(normalized)
            }
        }
        localCertificateKeySerials[accountID] = found
    }

    private func backfillLocalCertificateKeys(
        for accountID: UUID,
        portalCerts: [(summary: PortalCertificateSummary, certContent: Data?)]
    ) {
        var matchedSerials = Set<String>()
        let defaultPEM = loadAppleSigningKeyPEM(for: accountID)

        for item in portalCerts {
            let normalized = item.summary.serialNumber.uppercased()
            if loadKeychainData(account: KeychainKeys.appleSigningKeyPEM(accountID, serialNumber: normalized)) != nil {
                matchedSerials.insert(normalized)
                continue
            }
            if let defaultPEM,
               let certDER = item.certContent,
               Self.privateKeyPEM(defaultPEM, matchesCertificateDER: certDER) {
                if !inMemoryOnly {
                    saveKeychainData(
                        defaultPEM,
                        account: KeychainKeys.appleSigningKeyPEM(accountID, serialNumber: normalized)
                    )
                }
                matchedSerials.insert(normalized)
            }
        }

        localCertificateKeySerials[accountID] = matchedSerials
    }

    private static func privateKeyPEM(_ pemData: Data, matchesCertificateDER certDER: Data) -> Bool {
        guard let key = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: pemData),
              let pubDER = try? RSACSRGenerator.publicKeyPKCS1DER(from: key),
              let certInfo = try? CertificateParser.parseX509Certificate(der: certDER) else {
            return false
        }
        return certInfo.subjectPublicKeyBytes == pubDER
            || certInfo.subjectPublicKeyBytes.suffix(pubDER.count) == pubDER
    }

    private static func sanitizedFilenameComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).inverted)
            .joined()
        return cleaned.isEmpty ? "SideCove_Certificate" : String(cleaned.prefix(64))
    }

    var registeredAppIDsSummary: String {
        if let account = activeAppleAccount {
            return account.appIDsSummary
        }
        if activeCertificate != nil {
            return "Unlimited (Certificate)"
        }
        return "\(activeAppsCount(for: .freeAppleID)) / 10"
    }

    var autoRefreshSummary: String {
        if let cert = activeCertificate, !cert.isExpired, !cert.ocspStatus.isRevoked {
            return cert.expirationSummary
        }
        if let account = activeAppleAccount {
            if !enableAutoRefresh && account.accountTier == .free {
                return "Manual (Reminders Off)"
            }
            return account.accountTier.refreshScheduleLabel
        }
        return enableAutoRefresh ? "7-Day Schedule" : "Disabled"
    }

    var appleIDsSettingsSummary: String {
        switch appleAccounts.count {
        case 0:
            return "None Signed In"
        case 1:
            return activeAppleAccount?.appleID ?? appleAccounts[0].appleID
        default:
            return "\(appleAccounts.count) Signed In"
        }
    }

    var certificatesSettingsSummary: String {
        switch certificates.count {
        case 0:
            return "0 Imported"
        case 1:
            return activeCertificate?.displayName ?? certificates[0].displayName
        default:
            return "\(certificates.count) Imported"
        }
    }

    var anisetteSettingsSummary: String {
        anisetteConfig.displaySummary
    }

    var anisetteProvisioningState: AnisetteProvisioningState? {
        let key = normalizedServerKey(anisetteConfig.serverURL)
        return remoteAnisetteStates[key]
    }

    var isAnisetteProvisionedForCurrentServer: Bool {
        anisetteProvisioningState != nil
    }

    // MARK: - Certificate Import & Management

    func previewCertificateImport(
        p12URL: URL,
        provisionURL: URL,
        password: String
    ) throws -> CertificateImportPreview {
        let p12Data = try readSecurityScopedData(from: p12URL)
        let provisionData = try readSecurityScopedData(from: provisionURL)
        let identity = try CertificateParser.parsePKCS12(data: p12Data, password: password)
        let profile = try CertificateParser.parseMobileProvision(data: provisionData)
        let matches = CertificateParser.certificateMatchesProfile(
            leafDER: identity.leafCertificate.derData,
            profile: profile
        )
        return CertificateImportPreview(
            identity: identity,
            profile: profile,
            matchesProfile: matches
        )
    }

    @discardableResult
    func importCertificate(
        p12URL: URL,
        provisionURL: URL,
        password: String
    ) async throws -> SigningCertificate {
        let p12Data = try readSecurityScopedData(from: p12URL)
        let provisionData = try readSecurityScopedData(from: provisionURL)

        let identity = try CertificateParser.parsePKCS12(data: p12Data, password: password)
        let profile = try CertificateParser.parseMobileProvision(data: provisionData)
        let matches = CertificateParser.certificateMatchesProfile(
            leafDER: identity.leafCertificate.derData,
            profile: profile
        )

        let certID = UUID()
        let p12Name = "certificate.p12"
        let provisionName = "profile.mobileprovision"

        if !inMemoryOnly {
            let folderURL = try certificateDirectoryURL(for: certID)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            try p12Data.write(to: folderURL.appendingPathComponent(p12Name), options: .atomic)
            try provisionData.write(to: folderURL.appendingPathComponent(provisionName), options: .atomic)
            saveKeychainString(password, account: KeychainKeys.certificatePassword(certID))
        }

        let leaf = identity.leafCertificate
        let resolvedTeamID = profile.teamID != "—"
            ? profile.teamID
            : (leaf.organizationalUnit ?? "—")

        let record = SigningCertificate(
            id: certID,
            displayName: leaf.commonName,
            certificateCommonName: leaf.commonName,
            certificateSerialNumber: leaf.serialNumberHex,
            certificateSHA256Fingerprint: leaf.sha256Fingerprint,
            certificateIssuer: leaf.issuerCommonName,
            certificateNotBefore: leaf.notBefore,
            certificateNotAfter: leaf.notAfter,
            profileName: profile.name,
            profileUUID: profile.uuid,
            appIDName: profile.appIDName,
            teamName: profile.teamName,
            teamID: resolvedTeamID,
            applicationIdentifierPrefix: profile.applicationIdentifierPrefix,
            creationDate: profile.creationDate,
            profileExpirationDate: profile.expirationDate,
            provisionsAllDevices: profile.provisionsAllDevices,
            provisionedDeviceCount: profile.provisionedDevices.count,
            getTaskAllow: profile.getTaskAllow,
            ppqCheck: profile.ppqCheck,
            certificateMatchesProfile: matches,
            ocspURL: leaf.ocspURL,
            caIssuersURL: leaf.caIssuersURL,
            ocspStatus: .checking,
            lastOCSPCheck: nil,
            p12FileName: p12Name,
            provisionFileName: provisionName,
            importedAt: Date()
        )

        certificates.insert(record, at: 0)
        activeCertificateID = record.id

        // Perform live OCSP check against Apple's responder
        let ocspResult = await CertificateParser.checkOCSP(
            leaf: leaf,
            chainDER: identity.certificateChainDER
        )
        updateOCSPStatus(ocspResult, for: certID)

        return certificates.first(where: { $0.id == certID }) ?? record
    }

    func recheckOCSP(for certificateID: UUID) async {
        guard let cert = certificates.first(where: { $0.id == certificateID }) else { return }
        updateOCSPStatus(.checking, for: certificateID)

        guard !inMemoryOnly else {
            updateOCSPStatus(.unknown, for: certificateID)
            return
        }

        do {
            let folderURL = try certificateDirectoryURL(for: certificateID)
            let p12Data = try Data(contentsOf: folderURL.appendingPathComponent(cert.p12FileName))
            let password = loadKeychainString(account: KeychainKeys.certificatePassword(certificateID)) ?? ""
            let identity = try CertificateParser.parsePKCS12(data: p12Data, password: password)
            let status = await CertificateParser.checkOCSP(
                leaf: identity.leafCertificate,
                chainDER: identity.certificateChainDER
            )
            updateOCSPStatus(status, for: certificateID)
        } catch {
            updateOCSPStatus(.error(error.localizedDescription), for: certificateID)
        }
    }

    func setActiveCertificate(id: UUID) {
        guard certificates.contains(where: { $0.id == id }) else { return }
        activeCertificateID = id
    }

    func removeCertificate(id: UUID) {
        certificates.removeAll { $0.id == id }
        if activeCertificateID == id {
            activeCertificateID = certificates.first?.id
        }
        guard !inMemoryOnly else { return }
        if let folderURL = try? certificateDirectoryURL(for: id) {
            try? FileManager.default.removeItem(at: folderURL)
        }
        deleteKeychainItem(account: KeychainKeys.certificatePassword(id))
    }

    private func updateOCSPStatus(_ status: OCSPStatus, for certificateID: UUID) {
        guard let index = certificates.firstIndex(where: { $0.id == certificateID }) else { return }
        certificates[index].ocspStatus = status
        if status != .checking {
            certificates[index].lastOCSPCheck = Date()
        }
    }

    // MARK: - Apple ID Sign-In & Developer Portal Sync

    func signInWithNativeAnisette(
        appleID: String,
        password: String,
        statusHandler: @MainActor (String) -> Void,
        selectPhone: @escaping @Sendable ([TwoFactorPhoneOption]) async throws -> Int64,
        requestCode: @escaping @Sendable () async throws -> String
    ) async throws -> AppleIDAccount {
        let trimmedEmail = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            throw SideCoveAuthError.invalidCredentials("Enter both your Apple ID email and password.")
        }

        statusHandler("Authenticating with On-Device Mac ADI…")
        let result = try await NativeAppleAuthProvider.shared.signIn(
            appleID: trimmedEmail,
            password: password,
            selectPhone: selectPhone,
            requestCode: requestCode
        )

        anisetteConfig.nativeProvisionedAt = Date()
        await refreshNativeDeviceSummary()

        statusHandler("Syncing Apple Developer team & App IDs…")
        let portalData = try? await fetchDeveloperPortalMetadata(headers: result.developerHeaders)

        let tokens = AppleIDSessionTokens(
            adsid: result.adsid,
            idmsToken: result.passwordEquivalentToken,
            xcodeGSToken: result.developerToken,
            sessionKey: nil,
            authenticatedAt: Date(),
            authEngine: .nativeOnDevice,
            nativeAccountPlist: result.accountSessionPlist,
            developerSessionExpiresAtMs: result.developerTokenExpiresAtMs
        )

        return saveSignedInAccount(
            appleID: trimmedEmail,
            tokens: tokens,
            firstName: result.firstName,
            lastName: result.lastName,
            portalData: portalData
        )
    }

    func beginAppleIDSignIn(
        appleID: String,
        password: String,
        statusHandler: @MainActor (String) -> Void
    ) async throws -> AppleIDSignInOutcome {
        let trimmedEmail = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            throw SideCoveAuthError.invalidCredentials("Enter both your Apple ID email and password.")
        }

        statusHandler("Fetching Remote Anisette v3 headers…")
        var anisette = try await acquireAnisetteData(forceReprovision: false)
        let serverURL = anisetteConfig.serverURL

        statusHandler("Authenticating with Apple (GSA SRP-6a)…")
        let authResult: GSAClient.AuthResult
        do {
            let currentState = anisetteProvisioningState
            authResult = try await GSAClient.authenticate(
                appleID: trimmedEmail,
                password: password,
                anisette: anisette,
                refreshAnisette: {
                    let refreshed = try await RemoteAnisetteV3Client.fetchAnisetteData(
                        serverURLString: serverURL,
                        cachedState: currentState
                    )
                    return refreshed.data
                }
            )
        } catch let error as SideCoveAuthError where error.isEnvironmentMismatch && anisetteConfig.mode == .remoteV3 {
            // Automatic single recovery: clear stale ADI state for this server, re-provision fresh identity, retry once.
            statusHandler("Environment mismatch — re-provisioning Anisette…")
            resetAnisetteProvisioning()
            anisette = try await acquireAnisetteData(forceReprovision: true)
            let freshState = anisetteProvisioningState

            statusHandler("Retrying Apple authentication…")
            authResult = try await GSAClient.authenticate(
                appleID: trimmedEmail,
                password: password,
                anisette: anisette,
                refreshAnisette: {
                    let refreshed = try await RemoteAnisetteV3Client.fetchAnisetteData(
                        serverURLString: serverURL,
                        cachedState: freshState
                    )
                    return refreshed.data
                }
            )
        }

        switch authResult {
        case .requiresTwoFactor(let challenge):
            return .requiresTwoFactor(challenge)

        case .authenticated(let session):
            statusHandler("Syncing Apple Developer team & App IDs…")
            let freshAnisette = (try? await acquireAnisetteData(forceReprovision: false)) ?? anisette
            let account = try await finalizeAccountSignIn(
                appleID: trimmedEmail,
                session: session,
                anisette: freshAnisette
            )
            return .signedIn(account)
        }
    }

    func completeTwoFactorSignIn(
        challenge: TwoFactorChallenge,
        code: String,
        statusHandler: @MainActor (String) -> Void
    ) async throws -> AppleIDAccount {
        statusHandler("Fetching fresh Anisette headers…")
        let verifyAnisette = (try? await acquireAnisetteData(forceReprovision: false)) ?? challenge.anisette

        statusHandler("Verifying two-factor code…")
        try await GSAClient.submitTwoFactorCode(
            challenge: challenge,
            code: code,
            freshAnisette: verifyAnisette
        )

        statusHandler("Completing Apple ID authentication…")
        let loginAnisette = try await acquireAnisetteData(forceReprovision: false)
        let serverURL = anisetteConfig.serverURL
        let currentState = anisetteProvisioningState

        let retryResult = try await GSAClient.authenticate(
            appleID: challenge.appleID,
            password: challenge.password,
            anisette: loginAnisette,
            refreshAnisette: {
                let refreshed = try await RemoteAnisetteV3Client.fetchAnisetteData(
                    serverURLString: serverURL,
                    cachedState: currentState
                )
                return refreshed.data
            }
        )

        guard case .authenticated(let session) = retryResult else {
            throw SideCoveAuthError.twoFactorVerificationFailed(
                "Apple requested two-factor verification again. Try switching to On-Device Anisette in Settings."
            )
        }

        statusHandler("Syncing Apple Developer team & App IDs…")
        let portalAnisette = (try? await acquireAnisetteData(forceReprovision: false)) ?? loginAnisette
        return try await finalizeAccountSignIn(
            appleID: challenge.appleID,
            session: session,
            anisette: portalAnisette
        )
    }

    func resendTwoFactorCode(challenge: TwoFactorChallenge) async throws -> TwoFactorChallenge {
        let anisette = try await acquireAnisetteData(forceReprovision: false)
        let triggered = try await GSAClient.triggerTrustedDevice2FA(
            adsid: challenge.adsid,
            idmsToken: challenge.idmsToken,
            anisette: anisette
        )
        return TwoFactorChallenge(
            appleID: challenge.appleID,
            password: challenge.password,
            adsid: challenge.adsid,
            idmsToken: challenge.idmsToken,
            anisette: anisette,
            cookies: triggered.cookies,
            sessionID: triggered.sessionID,
            scnt: triggered.scnt
        )
    }

    func refreshAppleIDAccount(id: UUID) async throws {
        guard let index = appleAccounts.firstIndex(where: { $0.id == id }) else { return }
        guard let tokens = loadAppleTokens(for: id) else {
            throw SideCoveAuthError.developerPortalError("Saved session token not found. Sign in again to refresh.")
        }

        let portalData: PortalMetadata
        if let accountPlist = tokens.nativeAccountPlist {
            let refreshed = try await NativeAppleAuthProvider.shared.freshDeveloperHeaders(
                accountPlist: accountPlist,
                cachedAccountID: tokens.adsid,
                cachedDeveloperToken: tokens.xcodeGSToken,
                cachedExpiresAtMs: tokens.developerSessionExpiresAtMs,
                forceRefreshSession: false
            )
            if !refreshed.usedCachedSession && !inMemoryOnly {
                let updatedTokens = AppleIDSessionTokens(
                    adsid: tokens.adsid,
                    idmsToken: tokens.idmsToken,
                    xcodeGSToken: refreshed.developerToken,
                    sessionKey: tokens.sessionKey,
                    authenticatedAt: tokens.authenticatedAt,
                    authEngine: .nativeOnDevice,
                    nativeAccountPlist: accountPlist,
                    developerSessionExpiresAtMs: refreshed.expiresAtMs
                )
                saveAppleTokens(updatedTokens, for: id)
            }
            do {
                portalData = try await fetchDeveloperPortalMetadata(headers: refreshed.developerHeaders)
            } catch SideCoveAuthError.sessionExpired where refreshed.usedCachedSession {
                let renewed = try await NativeAppleAuthProvider.shared.freshDeveloperHeaders(
                    accountPlist: accountPlist,
                    cachedAccountID: tokens.adsid,
                    cachedDeveloperToken: tokens.xcodeGSToken,
                    cachedExpiresAtMs: tokens.developerSessionExpiresAtMs,
                    forceRefreshSession: true
                )
                if !inMemoryOnly {
                    let updatedTokens = AppleIDSessionTokens(
                        adsid: tokens.adsid,
                        idmsToken: tokens.idmsToken,
                        xcodeGSToken: renewed.developerToken,
                        sessionKey: tokens.sessionKey,
                        authenticatedAt: tokens.authenticatedAt,
                        authEngine: .nativeOnDevice,
                        nativeAccountPlist: accountPlist,
                        developerSessionExpiresAtMs: renewed.expiresAtMs
                    )
                    saveAppleTokens(updatedTokens, for: id)
                }
                portalData = try await fetchDeveloperPortalMetadata(headers: renewed.developerHeaders)
            }
        } else {
            let anisette = try await acquireAnisetteData(forceReprovision: false)
            portalData = try await fetchDeveloperPortalMetadata(tokens: tokens, anisette: anisette)
        }

        appleAccounts[index].teamID = portalData.team?.teamID ?? appleAccounts[index].teamID
        appleAccounts[index].teamName = portalData.team?.teamName ?? appleAccounts[index].teamName
        if let tier = portalData.team?.tier {
            appleAccounts[index].accountTier = tier
        }
        appleAccounts[index].registeredAppIDs = portalData.appIDs
        appleAccounts[index].developmentCertificates = portalData.certificates
        appleAccounts[index].lastSyncedAt = Date()
        backfillLocalCertificateKeys(for: id, portalCerts: portalData.rawCertificates)
    }

    func setActiveAppleID(id: UUID) {
        guard appleAccounts.contains(where: { $0.id == id }) else { return }
        activeAppleAccountID = id
    }

    func signOutAppleID(id: UUID) {
        let removedCerts = appleAccounts.first(where: { $0.id == id })?.developmentCertificates ?? []
        appleAccounts.removeAll { $0.id == id }
        localCertificateKeySerials.removeValue(forKey: id)
        if activeAppleAccountID == id {
            activeAppleAccountID = appleAccounts.first?.id
        }
        guard !inMemoryOnly else { return }
        deleteKeychainItem(account: KeychainKeys.appleTokens(id))
        deleteKeychainItem(account: KeychainKeys.appleSigningKeyPEM(id))
        for cert in removedCerts {
            deleteKeychainItem(account: KeychainKeys.appleSigningKeyPEM(id, serialNumber: cert.serialNumber))
        }
    }

    func updateAnisetteConfiguration(_ config: AnisetteConfiguration) {
        anisetteConfig = config
    }

    func switchToNativeAnisette() {
        anisetteConfig.mode = .nativeOnDevice
        Task {
            await refreshNativeDeviceSummary()
        }
    }

    func refreshNativeDeviceSummary() async {
        nativeDeviceSummary = await NativeAppleAuthProvider.shared.deviceSummary(
            provisionedAt: anisetteConfig.nativeProvisionedAt
        )
    }

    func provisionNativeAnisette() async throws {
        let summary = try await NativeAppleAuthProvider.shared.provision()
        anisetteConfig.nativeProvisionedAt = summary.provisionedAt ?? Date()
        nativeDeviceSummary = summary
    }

    func resetNativeAnisette() async throws {
        try await NativeAppleAuthProvider.shared.resetDevice()
        anisetteConfig.nativeProvisionedAt = nil
        await refreshNativeDeviceSummary()
    }

    func testAndProvisionRemoteServer() async throws {
        let result = try await RemoteAnisetteV3Client.fetchAnisetteData(
            serverURLString: anisetteConfig.serverURL,
            cachedState: nil,
            forceReprovision: true
        )
        if let updatedState = result.updatedState {
            saveRemoteAnisetteState(updatedState)
        }
    }

    func resetAnisetteProvisioning() {
        let key = normalizedServerKey(anisetteConfig.serverURL)
        remoteAnisetteStates.removeValue(forKey: key)
        guard !inMemoryOnly else { return }
        persistRemoteAnisetteStates()
    }

    var remoteAnisetteProvisionedServerCount: Int {
        remoteAnisetteStates.count
    }

    var totalLocalSigningKeyCount: Int {
        localCertificateKeySerials.values.reduce(0) { $0 + $1.count }
    }

    func resetAllRemoteAnisetteProvisioning() {
        remoteAnisetteStates.removeAll()
        guard !inMemoryOnly else { return }
        deleteKeychainItem(account: KeychainKeys.anisetteStates)
    }

    func removeAllCertificates() {
        let ids = certificates.map(\.id)
        for id in ids {
            removeCertificate(id: id)
        }
    }

    func clearSavedAppIcons() {
        if !inMemoryOnly, let iconsDir = appIconsDirectoryURL {
            if let files = try? FileManager.default.contentsOfDirectory(
                at: iconsDir,
                includingPropertiesForKeys: nil
            ) {
                for file in files {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        var updated = installedApps
        var changed = false
        for index in updated.indices where updated[index].iconFileName != nil {
            updated[index].iconFileName = nil
            changed = true
        }
        if changed {
            installedApps = updated
        }
    }

    func clearCachedIPA(for appID: UUID) {
        guard let index = installedApps.firstIndex(where: { $0.id == appID }) else { return }
        if !inMemoryOnly,
           let fileName = installedApps[index].cachedIPAFileName,
           let ipasDir = installedIPAsDirectoryURL {
            try? FileManager.default.removeItem(at: ipasDir.appendingPathComponent(fileName))
        }
        installedApps[index].cachedIPAFileName = nil
    }

    func clearAllCachedIPAs() {
        if !inMemoryOnly, let ipasDir = installedIPAsDirectoryURL {
            if let files = try? FileManager.default.contentsOfDirectory(
                at: ipasDir,
                includingPropertiesForKeys: nil
            ) {
                for file in files {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        var updated = installedApps
        var changed = false
        for index in updated.indices where updated[index].cachedIPAFileName != nil {
            updated[index].cachedIPAFileName = nil
            changed = true
        }
        if changed {
            installedApps = updated
        }
    }

    // MARK: - Private Apple Auth Helpers

    private func normalizedServerKey(_ raw: String) -> String {
        RemoteAnisetteV3Client.normalizeServerURL(raw).lowercased()
    }

    private func acquireAnisetteData(forceReprovision: Bool) async throws -> AnisetteData {
        switch anisetteConfig.mode {
        case .nativeOnDevice:
            let data = try await NativeAppleAuthProvider.shared.fetchAnisetteData()
            if anisetteConfig.nativeProvisionedAt == nil {
                anisetteConfig.nativeProvisionedAt = Date()
            }
            await refreshNativeDeviceSummary()
            return data

        case .remoteV3:
            let cached = forceReprovision ? nil : anisetteProvisioningState
            let result = try await RemoteAnisetteV3Client.fetchAnisetteData(
                serverURLString: anisetteConfig.serverURL,
                cachedState: cached,
                forceReprovision: forceReprovision
            )
            if let updatedState = result.updatedState {
                saveRemoteAnisetteState(updatedState)
            }
            return result.data
        }
    }

    private func finalizeAccountSignIn(
        appleID: String,
        session: GSAClient.AuthenticatedSession,
        anisette: AnisetteData
    ) async throws -> AppleIDAccount {
        let portalData = try? await fetchDeveloperPortalMetadata(
            tokens: session.tokens,
            anisette: anisette
        )

        return saveSignedInAccount(
            appleID: appleID,
            tokens: session.tokens,
            firstName: session.firstName,
            lastName: session.lastName,
            portalData: portalData
        )
    }

    private func saveSignedInAccount(
        appleID: String,
        tokens: AppleIDSessionTokens,
        firstName: String?,
        lastName: String?,
        portalData: PortalMetadata?
    ) -> AppleIDAccount {
        let existingIndex = appleAccounts.firstIndex {
            $0.adsid == tokens.adsid || $0.appleID.caseInsensitiveCompare(appleID) == .orderedSame
        }

        let accountID = existingIndex.map { appleAccounts[$0].id } ?? UUID()
        let account = AppleIDAccount(
            id: accountID,
            appleID: appleID.lowercased(),
            adsid: tokens.adsid,
            firstName: firstName,
            lastName: lastName,
            teamID: portalData?.team?.teamID,
            teamName: portalData?.team?.teamName,
            accountTier: portalData?.team?.tier ?? .free,
            registeredAppIDs: portalData?.appIDs ?? [],
            developmentCertificates: portalData?.certificates ?? [],
            lastAuthenticatedAt: Date(),
            lastSyncedAt: portalData != nil ? Date() : nil
        )

        if !inMemoryOnly {
            saveAppleTokens(tokens, for: accountID)
        }

        if let existingIndex {
            appleAccounts[existingIndex] = account
        } else {
            appleAccounts.insert(account, at: 0)
        }
        activeAppleAccountID = account.id
        if let rawCerts = portalData?.rawCertificates {
            backfillLocalCertificateKeys(for: accountID, portalCerts: rawCerts)
        }
        return account
    }

    private struct PortalMetadata {
        let team: AppleDeveloperPortalClient.TeamSummary?
        let appIDs: [RegisteredAppID]
        let certificates: [PortalCertificateSummary]
        let rawCertificates: [(summary: PortalCertificateSummary, certContent: Data?)]
    }

    private func fetchDeveloperPortalMetadata(headers: [String: String]) async throws -> PortalMetadata {
        let team = try await AppleDeveloperPortalClient.fetchTeamSummary(headers: headers)

        guard let teamID = team?.teamID, teamID != "—" else {
            return PortalMetadata(team: team, appIDs: [], certificates: [], rawCertificates: [])
        }

        async let appIDsTask = (try? await AppleDeveloperPortalClient.fetchAppIDs(
            teamID: teamID,
            headers: headers
        )) ?? []

        async let rawCertsTask = (try? await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )) ?? []

        let rawCerts = await rawCertsTask
        return await PortalMetadata(
            team: team,
            appIDs: appIDsTask,
            certificates: rawCerts.map(\.summary),
            rawCertificates: rawCerts
        )
    }

    private func fetchDeveloperPortalMetadata(
        tokens: AppleIDSessionTokens,
        anisette: AnisetteData
    ) async throws -> PortalMetadata {
        let headers = AppleDeveloperPortalClient.makeHeaders(tokens: tokens, anisette: anisette)
        return try await fetchDeveloperPortalMetadata(headers: headers)
    }

    // MARK: - File & Disk Persistence

    private func readSecurityScopedData(from url: URL) throws -> Data {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try Data(contentsOf: url)
    }

    private static func defaultStorageDirectoryURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("SideCove", isDirectory: true)
    }

    private var stateFileURL: URL? {
        storageDirectoryURL?.appendingPathComponent("signing-state.json")
    }

    private var appIconsDirectoryURL: URL? {
        storageDirectoryURL?.appendingPathComponent("AppIcons", isDirectory: true)
    }

    private var installedIPAsDirectoryURL: URL? {
        storageDirectoryURL?.appendingPathComponent("InstalledIPAs", isDirectory: true)
    }

    private func certificateDirectoryURL(for id: UUID) throws -> URL {
        guard let base = storageDirectoryURL else {
            throw CocoaError(.fileWriteUnknown)
        }
        return base
            .appendingPathComponent("Certificates", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func persistIfNeeded() {
        guard !isLoading, !inMemoryOnly, let fileURL = stateFileURL else { return }
        let snapshot = PersistedState(
            schemaVersion: PersistedState.schemaVersion,
            appleAccounts: appleAccounts,
            activeAppleAccountID: activeAppleAccountID,
            certificates: certificates,
            activeCertificateID: activeCertificateID,
            anisetteConfig: anisetteConfig,
            enableSigningAudit: enableSigningAudit,
            enableElleKitByDefault: enableElleKitByDefault,
            enableAutoRefresh: enableAutoRefresh,
            enableOTAFallback: enableOTAFallback,
            otaManifestEndpointURL: otaManifestEndpointURL,
            installedApps: installedApps,
            hostAppRefreshState: hostAppRefreshState,
            pendingHostSelfReinstall: pendingHostSelfReinstall
        )

        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Silently ignore disk persistence failure to keep UI responsive
        }
    }

    private func loadFromDisk() {
        guard let fileURL = stateFileURL,
              let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data)
        else {
            return
        }

        appleAccounts = state.appleAccounts
        activeAppleAccountID = state.activeAppleAccountID ?? state.appleAccounts.first?.id
        certificates = state.certificates
        activeCertificateID = state.activeCertificateID ?? state.certificates.first?.id
        installedApps = state.installedApps ?? []
        hostAppRefreshState = state.hostAppRefreshState
        pendingHostSelfReinstall = state.pendingHostSelfReinstall
        var loadedAnisette = state.anisetteConfig
        // Migrate v1 installs that defaulted to the old remote server before On-Device Anisette was linked.
        if state.schemaVersion < 2 {
            if loadedAnisette.serverURL.caseInsensitiveCompare("https://mac-ani.jkcoxson.com") == .orderedSame {
                loadedAnisette.serverURL = AnisetteServerPreset.presets[0].urlString
            }
            if state.appleAccounts.isEmpty && loadedAnisette.mode == .remoteV3 {
                loadedAnisette.mode = .nativeOnDevice
            }
        }
        anisetteConfig = loadedAnisette
        enableSigningAudit = state.enableSigningAudit
        enableElleKitByDefault = state.enableElleKitByDefault
        enableAutoRefresh = state.enableAutoRefresh
        enableOTAFallback = state.enableOTAFallback
        otaManifestEndpointURL = state.otaManifestEndpointURL ?? SemiLocalOTAInstaller.recommendedRelayPreset
    }

    // MARK: - Keychain Persistence

    private func saveRemoteAnisetteState(_ state: AnisetteProvisioningState) {
        let key = normalizedServerKey(state.serverURL)
        remoteAnisetteStates[key] = state
        guard !inMemoryOnly else { return }
        persistRemoteAnisetteStates()
    }

    private func persistRemoteAnisetteStates() {
        guard let data = try? JSONEncoder().encode(remoteAnisetteStates) else { return }
        saveKeychainData(data, account: KeychainKeys.anisetteStates)
    }

    private func loadAllRemoteAnisetteStates() -> [String: AnisetteProvisioningState] {
        guard let data = loadKeychainData(account: KeychainKeys.anisetteStates),
              let decoded = try? JSONDecoder().decode([String: AnisetteProvisioningState].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private func saveAppleTokens(_ tokens: AppleIDSessionTokens, for id: UUID) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        saveKeychainData(data, account: KeychainKeys.appleTokens(id))
    }

    private func loadAppleTokens(for id: UUID) -> AppleIDSessionTokens? {
        guard let data = loadKeychainData(account: KeychainKeys.appleTokens(id)) else { return nil }
        return try? JSONDecoder().decode(AppleIDSessionTokens.self, from: data)
    }

    private func saveKeychainString(_ value: String, account: String) {
        saveKeychainData(Data(value.utf8), account: account)
    }

    private func loadKeychainString(account: String) -> String? {
        guard let data = loadKeychainData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func saveKeychainData(_ data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainKeys.service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func loadKeychainData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainKeys.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteKeychainItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainKeys.service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
