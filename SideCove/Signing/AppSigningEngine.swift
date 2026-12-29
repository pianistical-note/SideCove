//
//  AppSigningEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import CryptoKit
import Foundation
import Security
import Zsign

// MARK: - Signing Result & Error Models

nonisolated struct SignedAppArtifact: Sendable {
    let signedIPAURL: URL
    let workingDirectory: URL
    let appName: String
    let bundleIdentifier: String
    let version: String
    let iconPNGData: Data?
    let signingOrigin: AppSigningOrigin
    let signingIdentityName: String
    let teamName: String
    let teamID: String
    let profileName: String
    let profileUUID: String?
    let expirationDate: Date?
    let signedWithAccountID: UUID?
    let signedWithCertificateID: UUID?
    let signedCertificateSHA256: String?
    let provisionedExtensionBundleIDs: [String]
    let appliedSpecialEntitlements: [String]
    let extensionHandling: ExtensionHandlingMode
    let extensionHandlingSummary: String?
    let sourceName: String?
    let sourceDownloadURL: String?
}

nonisolated struct RefreshedProvisioningProfiles: Sendable {
    let profiles: [Data]
    let primaryProfileName: String
    let expirationDate: Date
    let teamName: String
    let teamID: String
    let signingOrigin: AppSigningOrigin
    let signingIdentityName: String
    let signedWithAccountID: UUID?
    let signedWithCertificateID: UUID?
    let matchedCertificateSHA256: String?
    let provisionedExtensionBundleIDs: [String]
}

nonisolated enum ProfileRefreshEligibility: Sendable {
    case ready(RefreshedProvisioningProfiles)
    case requiresFullReSign(reason: String)
}

/// Shared Apple Developer Portal cache reused across apps during a single "Refresh All" run
/// so headers, App ID lists, and device checks are not redundantly re-fetched per app.
struct AppleIDRefreshSessionCache {
    var headersByAccount: [UUID: (headers: [String: String], teamID: String)] = [:]
    var appIDsByAccount: [UUID: [RegisteredAppID]] = [:]
    var verifiedDeviceAccounts: Set<UUID> = []
}

nonisolated enum AppSigningError: LocalizedError, Sendable {
    case missingSigningIdentity
    case certificateRevokedOrExpired(String)
    case missingDeviceUDID
    case auditFailed(String)
    case tweakInjectionFailed(String)
    case csrGenerationFailed(String)
    case provisioningFailed(String)
    case signingFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingSigningIdentity:
            return "Select an Apple ID account or imported signing certificate before signing."
        case .certificateRevokedOrExpired(let detail):
            return detail
        case .missingDeviceUDID:
            return "Apple ID signing needs your device UDID to register this device on your team. Complete Remote Pairing in Settings → Remote Pairing first."
        case .auditFailed(let detail):
            return "Signing Audit blocked installation:\n\(detail)"
        case .tweakInjectionFailed(let detail):
            return "Tweak injection failed: \(detail)"
        case .csrGenerationFailed(let detail):
            return "Could not generate Apple Development signing key: \(detail)"
        case .provisioningFailed(let detail):
            return "Apple Developer provisioning failed: \(detail)"
        case .signingFailed(let detail):
            return "Code signing failed: \(detail)"
        }
    }
}

// MARK: - App Signing Engine

enum AppSigningEngine {
    static func signAndPackage(
        bundle: InspectedIPABundle,
        options: IPACustomizationOptions,
        identityChoice: SigningIdentityChoice,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> SignedAppArtifact {
        if signingStore.enableSigningAudit {
            onStatus("Running pre-signing audit checks…")
            let report = SigningAuditEngine.audit(
                bundle: bundle,
                options: options,
                identityChoice: identityChoice,
                signingStore: signingStore,
                pairingStore: pairingStore
            )
            if report.hasBlockingErrors {
                throw AppSigningError.auditFailed(report.blockingErrorSummary)
            }
        }

        switch identityChoice {
        case .certificate(let certificateID):
            return try await signWithCertificate(
                bundle: bundle,
                options: options,
                certificateID: certificateID,
                signingStore: signingStore,
                onStatus: onStatus
            )

        case .appleID(let accountID):
            return try await signWithAppleID(
                bundle: bundle,
                options: options,
                accountID: accountID,
                signingStore: signingStore,
                pairingStore: pairingStore,
                onStatus: onStatus
            )
        }
    }

    // MARK: - Certificate Signing (.p12 + .mobileprovision)

    private static func signWithCertificate(
        bundle: InspectedIPABundle,
        options: IPACustomizationOptions,
        certificateID: UUID,
        signingStore: SigningStore,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> SignedAppArtifact {
        guard let cert = signingStore.certificates.first(where: { $0.id == certificateID }) else {
            throw AppSigningError.missingSigningIdentity
        }
        if cert.isExpired {
            throw AppSigningError.certificateRevokedOrExpired(
                "'\(cert.displayName)' has expired. Choose a valid certificate or Apple ID."
            )
        }
        if cert.ocspStatus.isRevoked {
            throw AppSigningError.certificateRevokedOrExpired(
                "'\(cert.displayName)' has been revoked by Apple (OCSP). Choose another signing identity."
            )
        }

        let files = try signingStore.certificateSigningFiles(for: certificateID)
        let provisionData = try Data(contentsOf: files.provisionURL)
        let teamID = cert.teamID != "—" ? cert.teamID : (cert.applicationIdentifierPrefix.first ?? "")

        onStatus("Applying app name, icon, bundle ID & extensions…")
        let customized = try await Task.detached(priority: .userInitiated) {
            try IPAPackageManager.applyCustomizations(
                to: bundle,
                options: options,
                teamID: teamID
            )
        }.value

        if !options.injectedTweakURLs.isEmpty {
            let hasDebPackages = options.injectedTweakURLs.contains {
                $0.pathExtension.lowercased() == "deb"
            }
            let elleKitSuffix = options.injectElleKit ? " & ElleKit" : ""
            let verb = hasDebPackages ? "Unpacking & injecting" : "Injecting"
            onStatus("\(verb) \(options.injectedTweakURLs.count) tweak(s)\(elleKitSuffix)…")
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try TweakInjectionEngine.injectTweaks(
                        into: bundle.appBundleURL,
                        executableName: bundle.executableName,
                        tweakURLs: options.injectedTweakURLs,
                        injectElleKit: options.injectElleKit
                    )
                }.value
            } catch {
                throw AppSigningError.tweakInjectionFailed(error.localizedDescription)
            }
        }

        onStatus("Building custom entitlements…")
        let entitlementsDir = bundle.workingDirectory.appendingPathComponent("Entitlements", isDirectory: true)
        try FileManager.default.createDirectory(at: entitlementsDir, withIntermediateDirectories: true)

        let mainEntURL = entitlementsDir.appendingPathComponent("main.entitlements")
        let mainEntData = try EntitlementsBuilder.buildEntitlementsPlist(
            provisionData: provisionData,
            bundleID: customized.effectiveBundleID,
            teamID: teamID,
            options: options,
            isMainApp: true
        )
        try mainEntData.write(to: mainEntURL, options: .atomic)

        var provisionPaths = [files.provisionURL.path]
        var entitlementPaths = [mainEntURL.path]

        // Under `.keepAppExtensions`, generate per-extension entitlements so each .appex receives its own application-identifier.
        // Under `.onlyRegisterMainBundle`, every .appex shares the single main profile & main bundle application-identifier (like SideStore).
        if options.extensionHandling == .keepAppExtensions {
            for (index, ext) in customized.remainingExtensions.enumerated() {
                let extEntURL = entitlementsDir.appendingPathComponent("ext-\(index).entitlements")
                let extEntData = try EntitlementsBuilder.buildEntitlementsPlist(
                    provisionData: provisionData,
                    bundleID: ext.bundleID,
                    teamID: teamID,
                    options: options,
                    isMainApp: false
                )
                try extEntData.write(to: extEntURL, options: .atomic)
                provisionPaths.append(files.provisionURL.path)
                entitlementPaths.append(extEntURL.path)
            }
        }

        onStatus("Signing binaries with \(cert.displayName)…")
        try await invokeZsign(
            appPath: bundle.appBundleURL.path,
            provisionPaths: provisionPaths,
            entitlementPaths: entitlementPaths,
            keyOrP12Path: files.p12URL.path,
            password: files.password
        )

        onStatus("Packaging signed IPA…")
        let signedIPAURL = try await Task.detached(priority: .userInitiated) {
            try IPAPackageManager.repackSignedIPA(
                workingDirectory: bundle.workingDirectory,
                appName: customized.effectiveAppName
            )
        }.value

        let finalIcon = options.customIconPNGData ?? bundle.iconData
        let extSummary = makeExtensionHandlingSummary(
            originalCount: bundle.extensions.count,
            mode: options.extensionHandling
        )

        let provisionedExtIDs = options.extensionHandling == .keepAppExtensions
            ? customized.remainingExtensions.map(\.bundleID)
            : []

        return SignedAppArtifact(
            signedIPAURL: signedIPAURL,
            workingDirectory: bundle.workingDirectory,
            appName: customized.effectiveAppName,
            bundleIdentifier: customized.effectiveBundleID,
            version: bundle.version,
            iconPNGData: finalIcon,
            signingOrigin: .certificate,
            signingIdentityName: cert.displayName,
            teamName: cert.teamName,
            teamID: teamID,
            profileName: cert.profileName,
            profileUUID: cert.profileUUID,
            expirationDate: cert.effectiveExpirationDate,
            signedWithAccountID: nil,
            signedWithCertificateID: cert.id,
            signedCertificateSHA256: cert.certificateSHA256Fingerprint,
            provisionedExtensionBundleIDs: provisionedExtIDs,
            appliedSpecialEntitlements: options.enabledSpecialEntitlementKeys,
            extensionHandling: options.extensionHandling,
            extensionHandlingSummary: extSummary,
            sourceName: bundle.sourceName,
            sourceDownloadURL: bundle.sourceDownloadURL
        )
    }

    // MARK: - Apple ID Signing (Free or Paid Developer Portal)

    private static func signWithAppleID(
        bundle: InspectedIPABundle,
        options: IPACustomizationOptions,
        accountID: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> SignedAppArtifact {
        guard let account = signingStore.appleAccounts.first(where: { $0.id == accountID }) else {
            throw AppSigningError.missingSigningIdentity
        }

        guard let deviceUDID = pairingStore.record?.peerDevice?.udid
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !deviceUDID.isEmpty else {
            throw AppSigningError.missingDeviceUDID
        }
        let deviceName = pairingStore.record?.peerDevice?.name ?? "SideCove iPhone"

        onStatus("Preparing Apple Developer session for \(account.appleID)…")
        var (headers, teamID) = try await signingStore.freshDeveloperPortalHeaders(for: accountID)

        onStatus("Registering device on team \(teamID)…")
        let devices: [AppleDeveloperPortalClient.PortalDevice]
        do {
            devices = try await AppleDeveloperPortalClient.listDevices(teamID: teamID, headers: headers)
        } catch SideCoveAuthError.sessionExpired {
            onStatus("Renewing Apple Developer session for \(account.appleID)…")
            (headers, teamID) = try await signingStore.freshDeveloperPortalHeaders(
                for: accountID,
                forceRefreshSession: true
            )
            devices = try await AppleDeveloperPortalClient.listDevices(teamID: teamID, headers: headers)
        }
        if !devices.contains(where: { $0.udid.caseInsensitiveCompare(deviceUDID) == .orderedSame }) {
            _ = try await AppleDeveloperPortalClient.addDevice(
                teamID: teamID,
                name: deviceName,
                udid: deviceUDID,
                headers: headers
            )
        }

        onStatus("Preparing Apple Development certificate…")
        let devCert = try await ensureDevelopmentCertificate(
            accountID: accountID,
            teamID: teamID,
            headers: headers,
            signingStore: signingStore
        )
        let privateKeyPEM = devCert.privateKeyPEM

        onStatus("Applying app name, icon, bundle ID & extensions…")
        let customized = try await Task.detached(priority: .userInitiated) {
            try IPAPackageManager.applyCustomizations(
                to: bundle,
                options: options,
                teamID: teamID
            )
        }.value

        if !options.injectedTweakURLs.isEmpty {
            let hasDebPackages = options.injectedTweakURLs.contains {
                $0.pathExtension.lowercased() == "deb"
            }
            let elleKitSuffix = options.injectElleKit ? " & ElleKit" : ""
            let verb = hasDebPackages ? "Unpacking & injecting" : "Injecting"
            onStatus("\(verb) \(options.injectedTweakURLs.count) tweak(s)\(elleKitSuffix)…")
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try TweakInjectionEngine.injectTweaks(
                        into: bundle.appBundleURL,
                        executableName: bundle.executableName,
                        tweakURLs: options.injectedTweakURLs,
                        injectElleKit: options.injectElleKit
                    )
                }.value
            } catch {
                throw AppSigningError.tweakInjectionFailed(error.localizedDescription)
            }
        }

        onStatus("Registering App ID \(customized.effectiveBundleID)…")
        var portalAppIDs = try await AppleDeveloperPortalClient.fetchAppIDs(teamID: teamID, headers: headers)

        let mainAppID: RegisteredAppID
        do {
            mainAppID = try await registerOrReuseAppID(
                identifier: customized.effectiveBundleID,
                displayName: customized.effectiveAppName,
                teamID: teamID,
                headers: headers,
                existing: &portalAppIDs
            )
        } catch {
            let isRefreshingHostBundleID = !options.appendTeamID
                && Bundle.main.bundleIdentifier.map({
                    $0.caseInsensitiveCompare(customized.effectiveBundleID) == .orderedSame
                }) ?? false
            let lowerErr = error.localizedDescription.lowercased()
            if isRefreshingHostBundleID
                && (lowerErr.contains("not available") || lowerErr.contains("already") || lowerErr.contains("registered")) {
                let hostTeam = IPAPackageManager.inspectHostBundleSigningInfo().teamID
                let teamHint = hostTeam.map { " (Team \($0))" } ?? ""
                throw AppSigningError.provisioningFailed(
                    "SideCove's bundle ID '\(customized.effectiveBundleID)' is registered to another Apple Developer team\(teamHint). Sign in with the Apple ID that originally installed SideCove to refresh it in place."
                )
            }
            throw error
        }

        onStatus("Downloading team provisioning profile…")
        let mainProfile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
            teamID: teamID,
            appIdId: mainAppID.id,
            headers: headers
        )

        let signingAssetsDir = bundle.workingDirectory.appendingPathComponent("SigningAssets", isDirectory: true)
        try FileManager.default.createDirectory(at: signingAssetsDir, withIntermediateDirectories: true)

        let keyURL = signingAssetsDir.appendingPathComponent("developer-key.pem")
        try privateKeyPEM.write(to: keyURL, options: .atomic)

        let mainProvURL = signingAssetsDir.appendingPathComponent("main.mobileprovision")
        try mainProfile.profileData.write(to: mainProvURL, options: .atomic)

        let mainEntURL = signingAssetsDir.appendingPathComponent("main.entitlements")
        let mainEntData = try EntitlementsBuilder.buildEntitlementsPlist(
            provisionData: mainProfile.profileData,
            bundleID: customized.effectiveBundleID,
            teamID: teamID,
            options: options,
            isMainApp: true
        )
        try mainEntData.write(to: mainEntURL, options: .atomic)

        var provisionPaths = [mainProvURL.path]
        var entitlementPaths = [mainEntURL.path]

        // Under `.keepAppExtensions`, register an individual App ID & provisioning profile per extension (1 + N App IDs).
        // Under `.onlyRegisterMainBundle` (SideStore architecture), skip registering extension App IDs completely:
        // every kept extension is signed with the main app's single profile & main bundle application-identifier (1 App ID total).
        if options.extensionHandling == .keepAppExtensions {
            for (index, ext) in customized.remainingExtensions.enumerated() {
                onStatus("Provisioning extension \(ext.originalInfo.displayName)…")
                let extAppID = try await registerOrReuseAppID(
                    identifier: ext.bundleID,
                    displayName: "\(customized.effectiveAppName) \(ext.originalInfo.displayName)",
                    teamID: teamID,
                    headers: headers,
                    existing: &portalAppIDs
                )
                let extProfile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
                    teamID: teamID,
                    appIdId: extAppID.id,
                    headers: headers
                )

                let extProvURL = signingAssetsDir.appendingPathComponent("ext-\(index).mobileprovision")
                try extProfile.profileData.write(to: extProvURL, options: .atomic)

                let extEntURL = signingAssetsDir.appendingPathComponent("ext-\(index).entitlements")
                let extEntData = try EntitlementsBuilder.buildEntitlementsPlist(
                    provisionData: extProfile.profileData,
                    bundleID: ext.bundleID,
                    teamID: teamID,
                    options: options,
                    isMainApp: false
                )
                try extEntData.write(to: extEntURL, options: .atomic)

                provisionPaths.append(extProvURL.path)
                entitlementPaths.append(extEntURL.path)
            }
        }

        onStatus("Signing bundle with \(account.appleID)…")
        try await invokeZsign(
            appPath: bundle.appBundleURL.path,
            provisionPaths: provisionPaths,
            entitlementPaths: entitlementPaths,
            keyOrP12Path: keyURL.path,
            password: ""
        )

        // Refresh portal state in SigningStore so App IDs & certs stay accurate
        if let updatedCerts = try? await AppleDeveloperPortalClient.fetchDevelopmentCertificates(
            teamID: teamID,
            headers: headers
        ) {
            signingStore.syncPortalState(
                for: accountID,
                appIDs: portalAppIDs,
                certificates: updatedCerts
            )
        }

        onStatus("Packaging signed IPA…")
        let signedIPAURL = try await Task.detached(priority: .userInitiated) {
            try IPAPackageManager.repackSignedIPA(
                workingDirectory: bundle.workingDirectory,
                appName: customized.effectiveAppName
            )
        }.value

        let parsedMainProfile = try? CertificateParser.parseMobileProvision(data: mainProfile.profileData)
        let origin: AppSigningOrigin = (account.accountTier == .free || account.accountTier == .unknown)
            ? .freeAppleID
            : .paidAppleID
        let finalIcon = options.customIconPNGData ?? bundle.iconData
        let extSummary = makeExtensionHandlingSummary(
            originalCount: bundle.extensions.count,
            mode: options.extensionHandling
        )

        let provisionedExtIDs = options.extensionHandling == .keepAppExtensions
            ? customized.remainingExtensions.map(\.bundleID)
            : []

        return SignedAppArtifact(
            signedIPAURL: signedIPAURL,
            workingDirectory: bundle.workingDirectory,
            appName: customized.effectiveAppName,
            bundleIdentifier: customized.effectiveBundleID,
            version: bundle.version,
            iconPNGData: finalIcon,
            signingOrigin: origin,
            signingIdentityName: account.appleID,
            teamName: account.teamName ?? parsedMainProfile?.teamName ?? "Personal Team",
            teamID: teamID,
            profileName: parsedMainProfile?.name ?? mainProfile.name,
            profileUUID: parsedMainProfile?.uuid ?? mainProfile.uuid,
            expirationDate: parsedMainProfile?.expirationDate ?? mainProfile.expirationDate,
            signedWithAccountID: account.id,
            signedWithCertificateID: nil,
            signedCertificateSHA256: devCert.certificateSHA256,
            provisionedExtensionBundleIDs: provisionedExtIDs,
            appliedSpecialEntitlements: options.enabledSpecialEntitlementKeys,
            extensionHandling: options.extensionHandling,
            extensionHandlingSummary: extSummary,
            sourceName: bundle.sourceName,
            sourceDownloadURL: bundle.sourceDownloadURL
        )
    }

    // MARK: - Fast Signature-Only Refresh (SideStore-Style Profile Renewal)

    /// Prepares fresh `.mobileprovision` file(s) for an already-installed app so iOS can renew its
    /// expiration via `com.apple.misagent` without unpacking, re-signing, or reinstalling the `.ipa`.
    /// Returns `.requiresFullReSign` automatically if the signing certificate or team changed.
    static func prepareFastProfileRefresh(
        for app: InstalledApp,
        identityChoice: SigningIdentityChoice,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        sessionCache: inout AppleIDRefreshSessionCache,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> ProfileRefreshEligibility {
        switch identityChoice {
        case .certificate(let certificateID):
            return try prepareFastCertificateProfileRefresh(
                for: app,
                certificateID: certificateID,
                signingStore: signingStore,
                pairingStore: pairingStore,
                onStatus: onStatus
            )

        case .appleID(let accountID):
            return try await prepareFastAppleIDProfileRefresh(
                for: app,
                accountID: accountID,
                signingStore: signingStore,
                pairingStore: pairingStore,
                sessionCache: &sessionCache,
                onStatus: onStatus
            )
        }
    }

    private static func prepareFastCertificateProfileRefresh(
        for app: InstalledApp,
        certificateID: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        onStatus: @escaping @MainActor (String) -> Void
    ) throws -> ProfileRefreshEligibility {
        guard let cert = signingStore.certificates.first(where: { $0.id == certificateID }) else {
            throw AppSigningError.missingSigningIdentity
        }
        if cert.isExpired {
            throw AppSigningError.certificateRevokedOrExpired(
                "'\(cert.displayName)' has expired. Choose a valid certificate or Apple ID."
            )
        }
        if cert.ocspStatus.isRevoked {
            throw AppSigningError.certificateRevokedOrExpired(
                "'\(cert.displayName)' has been revoked by Apple (OCSP). Choose another signing identity."
            )
        }

        let certTeam = cert.teamID != "—" ? cert.teamID : (cert.applicationIdentifierPrefix.first ?? "")

        if app.isHostApp {
            guard app.hasEmbeddedProfile else {
                return .requiresFullReSign(reason: "Host build has no embedded profile — staging full re-sign…")
            }
            let hostInfo = IPAPackageManager.inspectHostBundleSigningInfo()
            if let hostTeam = hostInfo.teamID, !certTeam.isEmpty,
               hostTeam.caseInsensitiveCompare(certTeam) != .orderedSame {
                return .requiresFullReSign(reason: "Signing team changed — performing full re-sign…")
            }
            let certMatchesHost: Bool
            if let exact = hostInfo.exactSignerSHA256 {
                certMatchesHost = exact.caseInsensitiveCompare(cert.certificateSHA256Fingerprint) == .orderedSame
            } else {
                certMatchesHost = hostInfo.embeddedCertSHA256s.contains(cert.certificateSHA256Fingerprint.uppercased())
            }
            guard certMatchesHost else {
                return .requiresFullReSign(reason: "Signing certificate changed — performing full re-sign…")
            }
        } else {
            guard app.signingOrigin == .certificate else {
                return .requiresFullReSign(reason: "Switching to certificate identity — performing full re-sign…")
            }
            if let appTeam = app.teamID, !appTeam.isEmpty, appTeam != "—", !certTeam.isEmpty,
               appTeam.caseInsensitiveCompare(certTeam) != .orderedSame {
                return .requiresFullReSign(reason: "Signing team changed — performing full re-sign…")
            }
            if let expectedSHA = app.signedCertificateSHA256, !expectedSHA.isEmpty {
                guard expectedSHA.caseInsensitiveCompare(cert.certificateSHA256Fingerprint) == .orderedSame else {
                    return .requiresFullReSign(reason: "Signing certificate changed — performing full re-sign…")
                }
            } else if app.signedWithCertificateID != cert.id {
                return .requiresFullReSign(reason: "Signing certificate changed — performing full re-sign…")
            }
        }

        onStatus("Loading provisioning profile…")
        let files = try signingStore.certificateSigningFiles(for: certificateID)
        let provisionData = try Data(contentsOf: files.provisionURL)
        let parsed = try CertificateParser.parseMobileProvision(data: provisionData)

        if let deviceUDID = pairingStore.record?.peerDevice?.udid
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !deviceUDID.isEmpty,
           !parsed.provisionsAllDevices,
           !parsed.provisionedDevices.contains(where: { $0.caseInsensitiveCompare(deviceUDID) == .orderedSame }) {
            return .requiresFullReSign(reason: "Device UDID not listed in provisioning profile — performing full re-sign…")
        }

        return .ready(
            RefreshedProvisioningProfiles(
                profiles: [provisionData],
                primaryProfileName: parsed.name,
                expirationDate: min(cert.effectiveExpirationDate, parsed.expirationDate),
                teamName: cert.teamName,
                teamID: certTeam,
                signingOrigin: .certificate,
                signingIdentityName: cert.displayName,
                signedWithAccountID: nil,
                signedWithCertificateID: cert.id,
                matchedCertificateSHA256: cert.certificateSHA256Fingerprint,
                provisionedExtensionBundleIDs: app.provisionedExtensionBundleIDs ?? []
            )
        )
    }

    private static func prepareFastAppleIDProfileRefresh(
        for app: InstalledApp,
        accountID: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        sessionCache: inout AppleIDRefreshSessionCache,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> ProfileRefreshEligibility {
        guard let account = signingStore.appleAccounts.first(where: { $0.id == accountID }) else {
            throw AppSigningError.missingSigningIdentity
        }
        guard let deviceUDID = pairingStore.record?.peerDevice?.udid
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !deviceUDID.isEmpty else {
            throw AppSigningError.missingDeviceUDID
        }
        let deviceName = pairingStore.record?.peerDevice?.name ?? "SideCove iPhone"

        if !app.isHostApp && app.signingOrigin == .certificate {
            return .requiresFullReSign(reason: "Switching from certificate to Apple ID — performing full re-sign…")
        }

        let hostInfo: HostBundleSigningInfo? = app.isHostApp
            ? IPAPackageManager.inspectHostBundleSigningInfo()
            : nil
        if app.isHostApp && !app.hasEmbeddedProfile {
            return .requiresFullReSign(reason: "Host build has no embedded profile — staging full re-sign…")
        }

        // 1. Obtain or reuse cached Apple Developer Portal headers (offline local OTP headers!)
        var headers: [String: String]
        var teamID: String
        if let cached = sessionCache.headersByAccount[accountID] {
            headers = cached.headers
            teamID = cached.teamID
        } else {
            onStatus("Preparing Apple Developer session…")
            let fresh = try await signingStore.freshDeveloperPortalHeaders(for: accountID)
            headers = fresh.headers
            teamID = fresh.teamID
            sessionCache.headersByAccount[accountID] = (headers, teamID)
        }

        // Verify Team ID matches the installed app before touching portal App IDs
        let installedTeamID = app.isHostApp ? (hostInfo?.teamID ?? app.teamID) : app.teamID
        if let installedTeamID,
           !installedTeamID.isEmpty,
           installedTeamID != "—",
           installedTeamID.caseInsensitiveCompare(teamID) != .orderedSame {
            return .requiresFullReSign(reason: "Apple ID team changed — performing full re-sign…")
        }

        // 2. Fetch or reuse the team's registered App IDs (with transparent 1-time session renewal on expiry)
        var portalAppIDs: [RegisteredAppID]
        if let cachedAppIDs = sessionCache.appIDsByAccount[accountID] {
            portalAppIDs = cachedAppIDs
        } else {
            onStatus("Fetching provisioning App IDs…")
            do {
                portalAppIDs = try await AppleDeveloperPortalClient.fetchAppIDs(teamID: teamID, headers: headers)
            } catch SideCoveAuthError.sessionExpired {
                onStatus("Renewing Apple Developer session…")
                let renewed = try await signingStore.freshDeveloperPortalHeaders(
                    for: accountID,
                    forceRefreshSession: true
                )
                headers = renewed.headers
                teamID = renewed.teamID
                sessionCache.headersByAccount[accountID] = (headers, teamID)
                portalAppIDs = try await AppleDeveloperPortalClient.fetchAppIDs(teamID: teamID, headers: headers)
            }
            sessionCache.appIDsByAccount[accountID] = portalAppIDs
        }

        // 3. Resolve main bundle App ID + any separately-provisioned extension App IDs
        let mainBundleID = app.isHostApp ? (hostInfo?.bundleID ?? app.bundleIdentifier) : app.bundleIdentifier
        let mainAppID = try await registerOrReuseAppID(
            identifier: mainBundleID,
            displayName: app.name,
            teamID: teamID,
            headers: headers,
            existing: &portalAppIDs
        )

        let separateExtensionBundleIDs: [String]
        if app.isHostApp {
            separateExtensionBundleIDs = hostInfo?.distinctExtensionBundleIDs ?? []
        } else if app.savedExtensionHandling == .keepAppExtensions {
            if let recorded = app.provisionedExtensionBundleIDs {
                separateExtensionBundleIDs = recorded
            } else {
                let prefix = mainBundleID.lowercased() + "."
                separateExtensionBundleIDs = portalAppIDs
                    .map(\.bundleIdentifier)
                    .filter { $0.lowercased().hasPrefix(prefix) }
            }
        } else {
            separateExtensionBundleIDs = []
        }

        var extAppIDs: [RegisteredAppID] = []
        for extBundleID in separateExtensionBundleIDs {
            let extAppID = try await registerOrReuseAppID(
                identifier: extBundleID,
                displayName: "\(app.name) Extension",
                teamID: teamID,
                headers: headers,
                existing: &portalAppIDs
            )
            extAppIDs.append(extAppID)
        }
        sessionCache.appIDsByAccount[accountID] = portalAppIDs

        // 4. Download fresh Team Provisioning Profile(s)
        onStatus("Downloading fresh provisioning profile…")
        var mainProfile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
            teamID: teamID,
            appIdId: mainAppID.id,
            headers: headers
        )
        var parsedMain = try CertificateParser.parseMobileProvision(data: mainProfile.profileData)

        // Ensure this device's UDID is embedded in the profile; only query/register device if missing.
        let deviceProvisioned = parsedMain.provisionsAllDevices
            || parsedMain.provisionedDevices.contains(where: { $0.caseInsensitiveCompare(deviceUDID) == .orderedSame })
        if !deviceProvisioned && !sessionCache.verifiedDeviceAccounts.contains(accountID) {
            onStatus("Registering device on team \(teamID)…")
            let devices = try await AppleDeveloperPortalClient.listDevices(teamID: teamID, headers: headers)
            if !devices.contains(where: { $0.udid.caseInsensitiveCompare(deviceUDID) == .orderedSame }) {
                _ = try await AppleDeveloperPortalClient.addDevice(
                    teamID: teamID,
                    name: deviceName,
                    udid: deviceUDID,
                    headers: headers
                )
            }
            sessionCache.verifiedDeviceAccounts.insert(accountID)
            onStatus("Re-downloading provisioning profile…")
            mainProfile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
                teamID: teamID,
                appIdId: mainAppID.id,
                headers: headers
            )
            parsedMain = try CertificateParser.parseMobileProvision(data: mainProfile.profileData)
        }

        // 5. Verify the freshly downloaded profile authorizes the certificate that signed the installed binary!
        let now = Date()
        guard parsedMain.expirationDate > now else {
            return .requiresFullReSign(reason: "Downloaded provisioning profile is expired — performing full re-sign…")
        }

        let profileCertEntries: [(der: Data, sha256: String)] = parsedMain.developerCertificates.map {
            ($0, CertificateParser.sha256Fingerprint(of: $0))
        }
        let profileCertSHA256Set = Set(profileCertEntries.map(\.sha256))
        var matchedCertSHA256: String?

        if let hostInfo {
            if let exact = hostInfo.exactSignerSHA256 {
                guard profileCertSHA256Set.contains(exact) else {
                    return .requiresFullReSign(reason: "SideCove's signing certificate changed — performing full re-sign…")
                }
                matchedCertSHA256 = exact
            } else if !hostInfo.embeddedCertSHA256s.isEmpty {
                guard let overlap = profileCertSHA256Set.intersection(hostInfo.embeddedCertSHA256s).first else {
                    return .requiresFullReSign(reason: "SideCove's signing certificate changed — performing full re-sign…")
                }
                matchedCertSHA256 = overlap
            } else {
                return .requiresFullReSign(reason: "Could not verify host signing certificate — performing full re-sign…")
            }
        } else if let expectedSHA = app.signedCertificateSHA256, !expectedSHA.isEmpty {
            let normalized = expectedSHA.uppercased()
            guard profileCertSHA256Set.contains(normalized) else {
                return .requiresFullReSign(reason: "Original signing certificate was revoked or replaced — performing full re-sign…")
            }
            matchedCertSHA256 = normalized
        } else {
            // App was installed before `signedCertificateSHA256` was tracked: verify against our stored Keychain RSA key.
            guard let savedPEM = signingStore.loadAppleSigningKeyPEM(for: accountID),
                  let savedKey = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: savedPEM),
                  let savedPubDER = try? RSACSRGenerator.publicKeyPKCS1DER(from: savedKey),
                  let matchedEntry = profileCertEntries.first(where: { entry in
                      guard let info = try? CertificateParser.parseX509Certificate(der: entry.der) else {
                          return false
                      }
                      if let notAfter = info.notAfter, notAfter <= now { return false }
                      return info.subjectPublicKeyBytes == savedPubDER
                          || info.subjectPublicKeyBytes.suffix(savedPubDER.count) == savedPubDER
                  }) else {
                return .requiresFullReSign(reason: "Signing certificate could not be confirmed — performing full re-sign…")
            }
            matchedCertSHA256 = matchedEntry.sha256
        }

        // Download any separately-provisioned extension profiles
        var allProfiles: [Data] = [mainProfile.profileData]
        for extAppID in extAppIDs {
            let extProfile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
                teamID: teamID,
                appIdId: extAppID.id,
                headers: headers
            )
            allProfiles.append(extProfile.profileData)
        }

        signingStore.syncPortalAppIDs(for: accountID, appIDs: portalAppIDs)

        let origin: AppSigningOrigin = (account.accountTier == .free || account.accountTier == .unknown)
            ? .freeAppleID
            : .paidAppleID

        return .ready(
            RefreshedProvisioningProfiles(
                profiles: allProfiles,
                primaryProfileName: parsedMain.name,
                expirationDate: parsedMain.expirationDate,
                teamName: account.teamName ?? parsedMain.teamName,
                teamID: teamID,
                signingOrigin: origin,
                signingIdentityName: account.appleID,
                signedWithAccountID: account.id,
                signedWithCertificateID: nil,
                matchedCertificateSHA256: matchedCertSHA256,
                provisionedExtensionBundleIDs: separateExtensionBundleIDs
            )
        )
    }

    // MARK: - Portal Helpers

    private static func registerOrReuseAppID(
        identifier: String,
        displayName: String,
        teamID: String,
        headers: [String: String],
        existing: inout [RegisteredAppID]
    ) async throws -> RegisteredAppID {
        if let match = existing.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(identifier) == .orderedSame
        }) {
            return match
        }
        let created = try await AppleDeveloperPortalClient.addAppID(
            teamID: teamID,
            name: displayName,
            identifier: identifier,
            headers: headers
        )
        existing.append(created)
        return created
    }

    private static func ensureDevelopmentCertificate(
        accountID: UUID,
        teamID: String,
        headers: [String: String],
        signingStore: SigningStore
    ) async throws -> (privateKeyPEM: Data, certificateSHA256: String?) {
        let portalCerts = try await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )

        // Check if our saved RSA private key matches any non-expired certificate on the portal
        if let savedPEM = signingStore.loadAppleSigningKeyPEM(for: accountID),
           let savedKey = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: savedPEM),
           let savedPubDER = try? RSACSRGenerator.publicKeyPKCS1DER(from: savedKey) {
            let now = Date()
            if let matchedCert = portalCerts.first(where: { item in
                if let exp = item.summary.expirationDate, exp <= now { return false }
                guard let certDER = item.certContent,
                      let info = try? CertificateParser.parseX509Certificate(der: certDER) else {
                    return false
                }
                return info.subjectPublicKeyBytes == savedPubDER
                    || info.subjectPublicKeyBytes.suffix(savedPubDER.count) == savedPubDER
            }) {
                signingStore.saveAppleSigningKeyPEM(
                    savedPEM,
                    for: accountID,
                    serialNumber: matchedCert.summary.serialNumber
                )
                let matchedSHA = matchedCert.certContent.map { CertificateParser.sha256Fingerprint(of: $0) }
                return (savedPEM, matchedSHA)
            }
        }

        // Generate fresh RSA-2048 key + PKCS#10 CSR and submit to Apple
        let generated = try RSACSRGenerator.generateKeyAndCSR(commonName: "SideCove")
        do {
            try await AppleDeveloperPortalClient.submitDevelopmentCSR(
                teamID: teamID,
                csrContent: generated.csrPEM,
                machineName: "SideCove",
                headers: headers
            )
        } catch {
            // Free/paid teams can hit the max development certificate limit (1–2 certs);
            // revoke a revocable cert and retry once while preserving the certificate currently
            // signing SideCove itself whenever another certificate can be revoked instead.
            let hostSignerSHA256 = IPAPackageManager.inspectHostBundleSigningInfo().exactSignerSHA256?.uppercased()
            let now = Date()
            let nonHostCerts = portalCerts.filter { item in
                guard let hostSignerSHA256, let der = item.certContent else { return true }
                return CertificateParser.sha256Fingerprint(of: der).uppercased() != hostSignerSHA256
            }
            let hostCerts = portalCerts.filter { item in
                guard let hostSignerSHA256, let der = item.certContent else { return false }
                return CertificateParser.sha256Fingerprint(of: der).uppercased() == hostSignerSHA256
            }

            let orderedNonHost = nonHostCerts.sorted { lhs, rhs in
                let lhsExpired = (lhs.summary.expirationDate ?? .distantFuture) <= now
                let rhsExpired = (rhs.summary.expirationDate ?? .distantFuture) <= now
                if lhsExpired != rhsExpired { return lhsExpired }
                let lhsSideCove = lhs.summary.machineName == "SideCove"
                let rhsSideCove = rhs.summary.machineName == "SideCove"
                if lhsSideCove != rhsSideCove { return lhsSideCove }
                return (lhs.summary.expirationDate ?? .distantFuture) < (rhs.summary.expirationDate ?? .distantFuture)
            }
            let orderedHost = hostCerts.sorted { lhs, rhs in
                let lhsSideCove = lhs.summary.machineName == "SideCove"
                let rhsSideCove = rhs.summary.machineName == "SideCove"
                if lhsSideCove != rhsSideCove { return lhsSideCove }
                return (lhs.summary.expirationDate ?? .distantFuture) < (rhs.summary.expirationDate ?? .distantFuture)
            }
            let candidates = orderedNonHost + orderedHost

            var revokedCandidate: (summary: PortalCertificateSummary, certContent: Data?)?
            var lastRevokeError: Error?

            for candidate in candidates {
                do {
                    try await AppleDeveloperPortalClient.revokeDevelopmentCertificate(
                        teamID: teamID,
                        serialNumber: candidate.summary.serialNumber,
                        certificateId: candidate.summary.id,
                        headers: headers
                    )
                    revokedCandidate = candidate
                    break
                } catch SideCoveAuthError.sessionExpired(let detail) {
                    throw SideCoveAuthError.sessionExpired(detail)
                } catch {
                    lastRevokeError = error
                }
            }

            if let revokedCandidate {
                signingStore.deleteAppleSigningKeyPEM(
                    for: accountID,
                    serialNumber: revokedCandidate.summary.serialNumber
                )
                try await AppleDeveloperPortalClient.submitDevelopmentCSR(
                    teamID: teamID,
                    csrContent: generated.csrPEM,
                    machineName: "SideCove",
                    headers: headers
                )
            } else if let lastRevokeError {
                throw AppSigningError.provisioningFailed(
                    "\(error.localizedDescription) (Could not revoke existing certificate: \(lastRevokeError.localizedDescription))"
                )
            } else {
                throw AppSigningError.provisioningFailed(error.localizedDescription)
            }
        }

        var createdSerial: String?
        var createdSHA256: String?
        if let updatedCerts = try? await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        ),
           let generatedKey = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: generated.privateKeyPEM),
           let generatedPubDER = try? RSACSRGenerator.publicKeyPKCS1DER(from: generatedKey) {
            if let created = updatedCerts.first(where: { item in
                guard let certDER = item.certContent,
                      let info = try? CertificateParser.parseX509Certificate(der: certDER) else {
                    return false
                }
                return info.subjectPublicKeyBytes == generatedPubDER
                    || info.subjectPublicKeyBytes.suffix(generatedPubDER.count) == generatedPubDER
            }) {
                createdSerial = created.summary.serialNumber
                createdSHA256 = created.certContent.map { CertificateParser.sha256Fingerprint(of: $0) }
            }
        }

        signingStore.saveAppleSigningKeyPEM(
            generated.privateKeyPEM,
            for: accountID,
            serialNumber: createdSerial
        )
        return (generated.privateKeyPEM, createdSHA256)
    }

    private static func invokeZsign(
        appPath: String,
        provisionPaths: [String],
        entitlementPaths: [String],
        keyOrP12Path: String,
        password: String
    ) async throws {
        let success: Bool = await Task.detached(priority: .userInitiated) {
            var callbackResult = false
            let rc: Bool
            if provisionPaths.count <= 1 {
                rc = Zsign.sign(
                    appPath: appPath,
                    provisionPath: provisionPaths.first ?? "",
                    p12Path: keyOrP12Path,
                    p12Password: password,
                    entitlementsPath: entitlementPaths.first ?? "",
                    removeProvision: false
                ) { ok in
                    callbackResult = ok
                }
            } else {
                rc = Zsign.signMulti(
                    appPath: appPath,
                    provisionPaths: provisionPaths,
                    entitlementsPaths: entitlementPaths,
                    p12Path: keyOrP12Path,
                    p12Password: password,
                    removeProvision: false
                ) { ok in
                    callbackResult = ok
                }
            }
            return rc && callbackResult
        }.value

        guard success else {
            throw AppSigningError.signingFailed(
                "Zsign could not sign this app bundle. Verify your certificate password, provisioning profile match, and entitlements."
            )
        }
    }

    private static func makeExtensionHandlingSummary(
        originalCount: Int,
        mode: ExtensionHandlingMode
    ) -> String? {
        guard originalCount > 0 else { return nil }
        switch mode {
        case .onlyRegisterMainBundle:
            return "\(originalCount) kept (Main App ID)"
        case .keepAppExtensions:
            return "\(originalCount) registered separately"
        case .removeExtensions:
            return "\(originalCount) removed"
        }
    }
}

// MARK: - Entitlements Builder

nonisolated enum EntitlementsBuilder {
    static func buildEntitlementsPlist(
        provisionData: Data,
        bundleID: String,
        teamID: String,
        options: IPACustomizationOptions,
        isMainApp: Bool
    ) throws -> Data {
        var entitlements: [String: Any] = [:]

        // Start from provisioning profile's authorized Entitlements dictionary
        if let rawEnts = IPAPackageManager.extractEntitlementsFromProvision(provisionData),
           let profileEnts = try? PropertyListSerialization.propertyList(from: rawEnts, options: [], format: nil) as? [String: Any] {
            entitlements = profileEnts
        }

        let resolvedTeam = !teamID.isEmpty && teamID != "—"
            ? teamID
            : (entitlements["com.apple.developer.team-identifier"] as? String ?? "")

        if !resolvedTeam.isEmpty {
            entitlements["com.apple.developer.team-identifier"] = resolvedTeam
            entitlements["application-identifier"] = "\(resolvedTeam).\(bundleID)"
            entitlements["keychain-access-groups"] = ["\(resolvedTeam).*"]
        }

        // Apply user-selected special entitlements to the main executable
        if isMainApp {
            if options.addGetTaskAllow {
                entitlements["get-task-allow"] = true
            }
            if options.addIncreasedMemoryLimit {
                entitlements["com.apple.developer.kernel.increased-memory-limit"] = true
            }
            if options.addExtendedVirtualAddressing {
                entitlements["com.apple.developer.kernel.extended-virtual-addressing"] = true
            }
        }

        return try PropertyListSerialization.data(
            fromPropertyList: entitlements,
            format: .xml,
            options: 0
        )
    }
}

// MARK: - RSA-2048 Key & PKCS#10 CSR Generator (Pure Swift + Security)

nonisolated enum RSACSRGenerator {
    struct GeneratedCSR: Sendable {
        let privateKeyPEM: Data
        let csrPEM: String
    }

    static func generateKeyAndCSR(commonName: String) throws -> GeneratedCSR {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &cfError) else {
            let msg = cfError?.takeRetainedValue().localizedDescription ?? "SecKeyCreateRandomKey failed."
            throw AppSigningError.csrGenerationFailed(msg)
        }

        guard let privDER = SecKeyCopyExternalRepresentation(privateKey, &cfError) as Data? else {
            let msg = cfError?.takeRetainedValue().localizedDescription ?? "Could not export RSA private key."
            throw AppSigningError.csrGenerationFailed(msg)
        }

        let pubPKCS1DER = try publicKeyPKCS1DER(from: privateKey)
        let csrDER = try buildPKCS10CSR(
            commonName: commonName,
            publicKeyPKCS1DER: pubPKCS1DER,
            privateKey: privateKey
        )

        let privPEM = encodePEM(der: privDER, label: "RSA PRIVATE KEY")
        let csrPEM = encodePEM(der: csrDER, label: "CERTIFICATE REQUEST")

        return GeneratedCSR(
            privateKeyPEM: Data(privPEM.utf8),
            csrPEM: csrPEM
        )
    }

    static func importRSAPrivateKey(fromPEM pemData: Data) throws -> SecKey {
        guard let pemString = String(data: pemData, encoding: .utf8) else {
            throw AppSigningError.csrGenerationFailed("Invalid private key PEM encoding.")
        }
        let body = pemString
            .components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined()
        guard let der = Data(base64Encoded: body) else {
            throw AppSigningError.csrGenerationFailed("Could not decode private key base64.")
        }

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        var cfError: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &cfError) else {
            let msg = cfError?.takeRetainedValue().localizedDescription ?? "SecKeyCreateWithData failed."
            throw AppSigningError.csrGenerationFailed(msg)
        }
        return key
    }

    static func publicKeyPKCS1DER(from privateKey: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw AppSigningError.csrGenerationFailed("Could not derive public key.")
        }
        var cfError: Unmanaged<CFError>?
        guard let pubDER = SecKeyCopyExternalRepresentation(publicKey, &cfError) as Data? else {
            let msg = cfError?.takeRetainedValue().localizedDescription ?? "Could not export public key."
            throw AppSigningError.csrGenerationFailed(msg)
        }
        return pubDER
    }

    private static func buildPKCS10CSR(
        commonName: String,
        publicKeyPKCS1DER: Data,
        privateKey: SecKey
    ) throws -> Data {
        // Version INTEGER 0
        let version = derTLV(tag: 0x02, content: Data([0x00]))

        // Subject: SEQUENCE { SET { SEQUENCE { OID(CN 2.5.4.3), UTF8String(commonName) } } }
        let oidCN = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let cnValue = derTLV(tag: 0x0C, content: Data(commonName.utf8))
        let atv = derSequence(oidCN + cnValue)
        let rdn = derTLV(tag: 0x31, content: atv)
        let subject = derSequence(rdn)

        // SubjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier(rsaEncryption, NULL), BIT STRING(0x00 || publicKeyPKCS1DER) }
        let oidRSA = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        let derNull = Data([0x05, 0x00])
        let algID = derSequence(oidRSA + derNull)
        let pubBitString = derTLV(tag: 0x03, content: Data([0x00]) + publicKeyPKCS1DER)
        let spki = derSequence(algID + pubBitString)

        // Attributes [0] IMPLICIT empty
        let attributes = Data([0xA0, 0x00])

        let certRequestInfo = derSequence(version + subject + spki + attributes)

        // Sign CertificationRequestInfo with sha256WithRSAEncryption
        var cfError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            certRequestInfo as CFData,
            &cfError
        ) as Data? else {
            let msg = cfError?.takeRetainedValue().localizedDescription ?? "Failed to sign CSR."
            throw AppSigningError.csrGenerationFailed(msg)
        }

        // sha256WithRSAEncryption OID 1.2.840.113549.1.1.11
        let oidSHA256RSA = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
        let sigAlg = derSequence(oidSHA256RSA + derNull)
        let sigBitString = derTLV(tag: 0x03, content: Data([0x00]) + signature)

        return derSequence(certRequestInfo + sigAlg + sigBitString)
    }

    private static func derSequence(_ content: Data) -> Data {
        derTLV(tag: 0x30, content: content)
    }

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len < 0x100 {
            out.append(0x81)
            out.append(UInt8(len))
        } else {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(content)
        return out
    }

    private static func encodePEM(der: Data, label: String) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }
}
