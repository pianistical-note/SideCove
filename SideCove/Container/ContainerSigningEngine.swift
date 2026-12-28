//
//  ContainerSigningEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import CryptoKit
import Darwin
import Foundation
import MachO
import Zsign
import os

// MARK: - Signing Identity & Result

nonisolated struct ContainerSigningOption: Identifiable, Hashable, Sendable {
    let choice: SigningIdentityChoice
    let title: String
    let detail: String

    var id: String { choice.id }

    var buttonLabel: String {
        "\(title) (\(detail))"
    }
}

nonisolated struct ContainerSigningIdentity: Sendable {
    let choice: SigningIdentityChoice
    let displayName: String
    let teamID: String
    let certificateSHA256: String
    /// Path to either an imported `.p12` file or a materialized PEM RSA private key (both supported by `Zsign`).
    let p12URL: URL
    let provisionURL: URL
    let password: String
    /// Optional temporary directory holding materialized Apple ID signing keys to remove after signing.
    let cleanupDirectoryURL: URL?
    /// True when loaded from the on-disk Apple ID profile cache rather than freshly fetched from Apple.
    let isFromAppleIDCache: Bool

    func cleanupTemporaryAssets() {
        if let cleanupDirectoryURL {
            try? FileManager.default.removeItem(at: cleanupDirectoryURL)
        }
    }
}

nonisolated struct ContainerKernelSignatureCheck: Sendable {
    let isValid: Bool
    let detail: String
}

nonisolated struct ContainerSigningOutcome: Sendable {
    let didResignApp: Bool
    let resignedTweakPaths: [String]
    let stamp: ContainerSigningStamp
}

// MARK: - JIT-Less Container Signing Engine

/// TXM-compatible (iOS 26/27+) incremental JIT-less signer for containerized apps and tweaks.
///
/// Reuses SideCove's existing `SigningStore` certificates and signed-in Apple IDs with `Zsign`,
/// skipping redundant re-signing whenever the certificate fingerprint, patched binary tree hash,
/// and active tweaks hash still match the last `ContainerSigningStamp`.
enum ContainerSigningEngine {
    private nonisolated struct CachedAppleIDProfileMetadata: Codable, Sendable {
        let accountID: UUID
        let teamID: String
        let certificateSHA256: String
        let certificateSerialNumber: String?
        let profileName: String
        let profileExpirationDate: Date
        let cachedAt: Date
    }

    /// Returns all imported certificates in `SigningStore` that are neither expired nor revoked.
    @MainActor
    static func validCertificates(in signingStore: SigningStore) -> [SigningCertificate] {
        signingStore.certificates.filter { !$0.isExpired && !$0.ocspStatus.isRevoked }
    }

    /// Returns all usable Container signing identities (valid `.p12` certificates + signed-in Apple IDs).
    @MainActor
    static func availableSigningOptions(in signingStore: SigningStore) -> [ContainerSigningOption] {
        var options: [ContainerSigningOption] = []

        for cert in validCertificates(in: signingStore) {
            options.append(
                ContainerSigningOption(
                    choice: .certificate(cert.id),
                    title: cert.displayName,
                    detail: cert.expirationSummary
                )
            )
        }

        for account in signingStore.appleAccounts {
            let tierLabel = account.accountTier.shortBadge
            options.append(
                ContainerSigningOption(
                    choice: .appleID(account.id),
                    title: account.appleID,
                    detail: "Apple ID • \(tierLabel)"
                )
            )
        }

        return options
    }

    private nonisolated struct HostAppSigningInfo: Sendable {
        let teamID: String?
        let certificateSHA256s: Set<String>
    }

    private nonisolated enum OCSPCheckResult: Sendable {
        case good
        case revoked
        case unknown(String?)
    }

    private nonisolated static func hostAppSigningInfo() -> HostAppSigningInfo {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let parsed = try? CertificateParser.parseMobileProvision(data: data) else {
            return HostAppSigningInfo(teamID: nil, certificateSHA256s: [])
        }
        let rawTeam = parsed.teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        let teamID: String? = (!rawTeam.isEmpty && rawTeam != "—")
            ? rawTeam
            : parsed.applicationIdentifierPrefix.first(where: { !$0.isEmpty })
        let certHashes = Set(parsed.developerCertificates.map { sha256Hex(of: $0) })
        return HostAppSigningInfo(teamID: teamID, certificateSHA256s: certHashes)
    }

    /// Removes the cached Apple ID provisioning profile and metadata so the next signing attempt fetches fresh assets.
    nonisolated static func invalidateCachedAppleIDIdentity(for accountID: UUID) {
        if let cacheDir = ContainerStorage.appleIDCacheURL(for: accountID) {
            try? FileManager.default.removeItem(at: cacheDir)
        }
    }

    /// Resolves a valid `.p12` certificate or Apple ID signing identity from `SigningStore`.
    /// Callers must call `identity.cleanupTemporaryAssets()` once signing finishes.
    @MainActor
    static func resolveSigningIdentity(
        from signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil,
        preferredChoice: SigningIdentityChoice? = nil,
        bypassAppleIDCache: Bool = false,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)? = nil
    ) async throws -> ContainerSigningIdentity {
        let hostTeamID = hostAppSigningInfo().teamID
        let validCerts = validCertificates(in: signingStore)

        let resolvedChoice: SigningIdentityChoice
        if let preferredChoice {
            resolvedChoice = preferredChoice
        } else if let hostTeamID,
                  let activeCert = signingStore.activeCertificate,
                  !activeCert.isExpired, !activeCert.ocspStatus.isRevoked,
                  activeCert.teamID == hostTeamID {
            resolvedChoice = .certificate(activeCert.id)
        } else if let hostTeamID,
                  let activeAccount = signingStore.activeAppleAccount,
                  activeAccount.teamID == hostTeamID {
            resolvedChoice = .appleID(activeAccount.id)
        } else if let hostTeamID,
                  let matchingCert = validCerts.first(where: { $0.teamID == hostTeamID }) {
            resolvedChoice = .certificate(matchingCert.id)
        } else if let hostTeamID,
                  let matchingAccount = signingStore.appleAccounts.first(where: { $0.teamID == hostTeamID }) {
            resolvedChoice = .appleID(matchingAccount.id)
        } else if let activeCert = signingStore.activeCertificate,
                  !activeCert.isExpired, !activeCert.ocspStatus.isRevoked {
            resolvedChoice = .certificate(activeCert.id)
        } else if let activeAccount = signingStore.activeAppleAccount {
            resolvedChoice = .appleID(activeAccount.id)
        } else if let firstValidCert = validCerts.first {
            resolvedChoice = .certificate(firstValidCert.id)
        } else if let firstAccount = signingStore.appleAccounts.first {
            resolvedChoice = .appleID(firstAccount.id)
        } else if let expiredOrRevoked = signingStore.activeCertificate ?? signingStore.certificates.first {
            resolvedChoice = .certificate(expiredOrRevoked.id)
        } else {
            throw ContainerError.signingIdentityRequired
        }

        switch resolvedChoice {
        case .certificate(let certID):
            return try resolveCertificateIdentity(certificateID: certID, signingStore: signingStore)

        case .appleID(let accountID):
            return try await resolveAppleIDIdentity(
                accountID: accountID,
                signingStore: signingStore,
                pairingStore: pairingStore,
                bypassCache: bypassAppleIDCache,
                onProgress: onProgress
            )
        }
    }

    @MainActor
    private static func resolveCertificateIdentity(
        certificateID: UUID,
        signingStore: SigningStore
    ) throws -> ContainerSigningIdentity {
        guard let cert = signingStore.certificates.first(where: { $0.id == certificateID }) else {
            throw ContainerError.signingIdentityRequired
        }

        if cert.isExpired {
            throw ContainerError.signingCertificateInvalid(
                "Certificate '\(cert.displayName)' has expired. Select a valid certificate or Apple ID in Settings."
            )
        }
        if cert.ocspStatus.isRevoked {
            throw ContainerError.signingCertificateInvalid(
                "Certificate '\(cert.displayName)' has been revoked by Apple (OCSP)."
            )
        }

        let files = try signingStore.certificateSigningFiles(for: cert.id)
        let teamID = cert.teamID != "—" ? cert.teamID : (cert.applicationIdentifierPrefix.first ?? "")

        return ContainerSigningIdentity(
            choice: .certificate(cert.id),
            displayName: cert.displayName,
            teamID: teamID,
            certificateSHA256: cert.certificateSHA256Fingerprint,
            p12URL: files.p12URL,
            provisionURL: files.provisionURL,
            password: files.password,
            cleanupDirectoryURL: nil,
            isFromAppleIDCache: false
        )
    }

    @MainActor
    private static func resolveAppleIDIdentity(
        accountID: UUID,
        signingStore: SigningStore,
        pairingStore: RPPairingStore?,
        bypassCache: Bool = false,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)?
    ) async throws -> ContainerSigningIdentity {
        guard let account = signingStore.appleAccounts.first(where: { $0.id == accountID }) else {
            throw ContainerError.signingIdentityRequired
        }

        // 1. Fast path: reuse cached non-expired Apple ID team provisioning profile
        //    if the matching RSA private key is stored locally AND OCSP confirms it has not been revoked/superseded.
        if !bypassCache,
           let cached = await tryLoadCachedAppleIDIdentity(
               account: account,
               signingStore: signingStore,
               onProgress: onProgress
           ) {
            return cached
        }

        // 2. Online provisioning path: authenticate with Apple Developer Portal, ensure an
        //    Apple Development certificate with local private key exists, and download a single
        //    reusable team provisioning profile (without consuming extra App IDs per guest app).
        onProgress?(ContainerOperationProgress(
            stage: "Authenticating Apple ID",
            detail: "Refreshing Apple Developer session for \(account.appleID)…",
            fractionCompleted: 0.15
        ))
        let (headers, teamID) = try await signingStore.freshDeveloperPortalHeaders(for: accountID)

        if let peer = pairingStore?.record?.peerDevice {
            let trimmedUDID = peer.udid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedUDID.isEmpty {
                let devices = (try? await AppleDeveloperPortalClient.listDevices(teamID: teamID, headers: headers)) ?? []
                if !devices.contains(where: { $0.udid.caseInsensitiveCompare(trimmedUDID) == .orderedSame }) {
                    _ = try? await AppleDeveloperPortalClient.addDevice(
                        teamID: teamID,
                        name: peer.name.isEmpty ? "SideCove iPhone" : peer.name,
                        udid: trimmedUDID,
                        headers: headers
                    )
                }
            }
        }

        onProgress?(ContainerOperationProgress(
            stage: "Preparing Certificate",
            detail: "Ensuring Apple Development certificate for \(account.appleID)…",
            fractionCompleted: 0.25
        ))
        let certMaterial = try await ensureAppleIDDevelopmentCertificate(
            accountID: accountID,
            teamID: teamID,
            headers: headers,
            signingStore: signingStore
        )

        onProgress?(ContainerOperationProgress(
            stage: "Fetching Profile",
            detail: "Downloading reusable team provisioning profile…",
            fractionCompleted: 0.35
        ))
        var portalAppIDs = try await AppleDeveloperPortalClient.fetchAppIDs(teamID: teamID, headers: headers)
        let resolvedAppID = try await selectOrCreateReusableContainerAppID(
            account: account,
            teamID: teamID,
            headers: headers,
            portalAppIDs: &portalAppIDs
        )

        let downloadedProfile: AppleDeveloperPortalClient.DownloadedProvisioningProfile
        do {
            downloadedProfile = try await AppleDeveloperPortalClient.downloadTeamProvisioningProfile(
                teamID: teamID,
                appIdId: resolvedAppID.id,
                headers: headers
            )
        } catch {
            let hasPairedUDID = !(pairingStore?.record?.peerDevice?.udid.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
            if !hasPairedUDID {
                throw ContainerError.signingFailed(
                    "Apple could not generate a provisioning profile (\(error.localizedDescription)). Make sure this device is registered on your Apple ID (or pair it in Settings → RPPairing)."
                )
            }
            throw ContainerError.signingFailed(
                "Could not download Apple ID provisioning profile: \(error.localizedDescription)"
            )
        }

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

        let parsedProfile = try? CertificateParser.parseMobileProvision(data: downloadedProfile.profileData)
        let expirationDate = parsedProfile?.expirationDate
            ?? downloadedProfile.expirationDate
            ?? Date().addingTimeInterval(6 * 24 * 60 * 60)

        let provisionURL = try saveCachedAppleIDProfile(
            accountID: accountID,
            teamID: teamID,
            certificateSHA256: certMaterial.sha256,
            certificateSerialNumber: certMaterial.serialNumber,
            profileName: parsedProfile?.name ?? downloadedProfile.name,
            profileExpirationDate: expirationDate,
            profileData: downloadedProfile.profileData
        )

        return try materializeAppleIDIdentity(
            account: account,
            teamID: teamID,
            certificateSHA256: certMaterial.sha256,
            privateKeyPEM: certMaterial.privateKeyPEM,
            provisionURL: provisionURL,
            isFromCache: false
        )
    }

    @MainActor
    private static func tryLoadCachedAppleIDIdentity(
        account: AppleIDAccount,
        signingStore: SigningStore,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)?
    ) async -> ContainerSigningIdentity? {
        guard let cacheDir = ContainerStorage.appleIDCacheURL(for: account.id) else { return nil }
        let metaURL = cacheDir.appendingPathComponent("metadata.json")
        let provisionURL = cacheDir.appendingPathComponent("profile.mobileprovision")

        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(CachedAppleIDProfileMetadata.self, from: metaData),
              meta.profileExpirationDate > Date().addingTimeInterval(300),
              let provisionData = try? Data(contentsOf: provisionURL),
              let parsedProfile = try? CertificateParser.parseMobileProvision(data: provisionData),
              parsedProfile.expirationDate > Date().addingTimeInterval(300) else {
            return nil
        }

        // Load matching local RSA private key PEM from Keychain and verify it matches a certificate inside the profile
        var candidatePEMs: [Data] = []
        if let serial = meta.certificateSerialNumber,
           let perSerial = signingStore.loadAppleSigningKeyPEM(for: account.id, serialNumber: serial) {
            candidatePEMs.append(perSerial)
        }
        if let defaultPEM = signingStore.loadAppleSigningKeyPEM(for: account.id) {
            candidatePEMs.append(defaultPEM)
        }

        guard let matchingPEM = candidatePEMs.first(where: { pem in
            privateKeyPEM(pem, matchesAnyCertificateDER: parsedProfile.developerCertificates)
        }) else {
            return nil
        }

        guard let identity = try? materializeAppleIDIdentity(
            account: account,
            teamID: meta.teamID,
            certificateSHA256: meta.certificateSHA256,
            privateKeyPEM: matchingPEM,
            provisionURL: provisionURL,
            isFromCache: true
        ) else {
            return nil
        }

        // Verify the cached certificate has not been revoked/superseded on Apple's OCSP responder.
        onProgress?(ContainerOperationProgress(
            stage: "Checking Certificate",
            detail: "Verifying cached signing certificate status with Apple OCSP…",
            fractionCompleted: 0.12
        ))
        let ocsp = await checkCertificateOCSPStatus(
            provisionURL: identity.provisionURL,
            p12URL: identity.p12URL,
            password: identity.password
        )
        if case .revoked = ocsp {
            identity.cleanupTemporaryAssets()
            invalidateCachedAppleIDIdentity(for: account.id)
            return nil
        }

        return identity
    }

    private nonisolated static func checkCertificateOCSPStatus(
        provisionURL: URL,
        p12URL: URL,
        password: String
    ) async -> OCSPCheckResult {
        await withCheckedContinuation { continuation in
            let resumedLock = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (OCSPCheckResult) -> Void = { result in
                let shouldResume = resumedLock.withLock { alreadyResumed -> Bool in
                    guard !alreadyResumed else { return false }
                    alreadyResumed = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(returning: result)
            }

            Zsign.checkRevokage(
                provisionPath: provisionURL.path,
                p12Path: p12URL.path,
                p12Password: password
            ) { status, _, errorMessage in
                switch status {
                case 0:
                    finish(.good)
                case 1:
                    finish(.revoked)
                default:
                    finish(.unknown(errorMessage))
                }
            }
        }
    }

    private nonisolated static func materializeAppleIDIdentity(
        account: AppleIDAccount,
        teamID: String,
        certificateSHA256: String,
        privateKeyPEM: Data,
        provisionURL: URL,
        isFromCache: Bool
    ) throws -> ContainerSigningIdentity {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SideCoveSigning", isDirectory: true)
            .appendingPathComponent("ContainerAppleID-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let keyURL = tempDir.appendingPathComponent("developer-key.pem")
        try privateKeyPEM.write(to: keyURL, options: .atomic)

        return ContainerSigningIdentity(
            choice: .appleID(account.id),
            displayName: account.appleID,
            teamID: teamID,
            certificateSHA256: certificateSHA256,
            p12URL: keyURL,
            provisionURL: provisionURL,
            password: "",
            cleanupDirectoryURL: tempDir,
            isFromAppleIDCache: isFromCache
        )
    }

    private nonisolated static func saveCachedAppleIDProfile(
        accountID: UUID,
        teamID: String,
        certificateSHA256: String,
        certificateSerialNumber: String?,
        profileName: String,
        profileExpirationDate: Date,
        profileData: Data
    ) throws -> URL {
        guard let cacheDir = ContainerStorage.appleIDCacheURL(for: accountID) else {
            throw ContainerError.workspaceUnavailable
        }
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let provisionURL = cacheDir.appendingPathComponent("profile.mobileprovision")
        try profileData.write(to: provisionURL, options: .atomic)

        let metadata = CachedAppleIDProfileMetadata(
            accountID: accountID,
            teamID: teamID,
            certificateSHA256: certificateSHA256,
            certificateSerialNumber: certificateSerialNumber,
            profileName: profileName,
            profileExpirationDate: profileExpirationDate,
            cachedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let metaData = try encoder.encode(metadata)
        try metaData.write(to: cacheDir.appendingPathComponent("metadata.json"), options: .atomic)

        return provisionURL
    }

    @MainActor
    private static func ensureAppleIDDevelopmentCertificate(
        accountID: UUID,
        teamID: String,
        headers: [String: String],
        signingStore: SigningStore
    ) async throws -> (privateKeyPEM: Data, sha256: String, serialNumber: String?) {
        let portalCerts = try await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        )

        let now = Date()

        // 1. Check per-serial Keychain keys first, then the default account key, against active portal certificates
        for item in portalCerts {
            if let exp = item.summary.expirationDate, exp <= now { continue }
            guard let certDER = item.certContent else { continue }

            if let perSerialPEM = signingStore.loadAppleSigningKeyPEM(
                for: accountID,
                serialNumber: item.summary.serialNumber
            ), privateKeyPEM(perSerialPEM, matchesAnyCertificateDER: [certDER]) {
                let sha256 = sha256Hex(of: certDER)
                return (perSerialPEM, sha256, item.summary.serialNumber)
            }
        }

        if let defaultPEM = signingStore.loadAppleSigningKeyPEM(for: accountID) {
            for item in portalCerts {
                if let exp = item.summary.expirationDate, exp <= now { continue }
                guard let certDER = item.certContent else { continue }
                if privateKeyPEM(defaultPEM, matchesAnyCertificateDER: [certDER]) {
                    signingStore.saveAppleSigningKeyPEM(
                        defaultPEM,
                        for: accountID,
                        serialNumber: item.summary.serialNumber
                    )
                    return (defaultPEM, sha256Hex(of: certDER), item.summary.serialNumber)
                }
            }
        }

        // 2. No matching local key found: generate a fresh RSA-2048 key + CSR and submit to Apple
        let generated = try await Task.detached(priority: .userInitiated) {
            try RSACSRGenerator.generateKeyAndCSR(commonName: "SideCove")
        }.value

        do {
            try await AppleDeveloperPortalClient.submitDevelopmentCSR(
                teamID: teamID,
                csrContent: generated.csrPEM,
                machineName: "SideCove",
                headers: headers
            )
        } catch {
            // Free/paid teams can hit the max development certificate limit; revoke an existing SideCove cert
            // without revoking the certificate that signed the running SideCove host app itself.
            let hostCertHashes = hostAppSigningInfo().certificateSHA256s
            let revocable = portalCerts.first(where: { item in
                item.summary.machineName == "SideCove"
                    && !(item.certContent.map { hostCertHashes.contains(sha256Hex(of: $0)) } ?? false)
            })
                ?? portalCerts.first(where: { item in
                    !(item.certContent.map { hostCertHashes.contains(sha256Hex(of: $0)) } ?? false)
                })
                ?? portalCerts.first(where: { $0.summary.machineName == "SideCove" })
                ?? portalCerts.first

            if let revocable {
                try? await AppleDeveloperPortalClient.revokeDevelopmentCertificate(
                    teamID: teamID,
                    serialNumber: revocable.summary.serialNumber,
                    headers: headers
                )
                signingStore.deleteAppleSigningKeyPEM(
                    for: accountID,
                    serialNumber: revocable.summary.serialNumber
                )
                try await AppleDeveloperPortalClient.submitDevelopmentCSR(
                    teamID: teamID,
                    csrContent: generated.csrPEM,
                    machineName: "SideCove",
                    headers: headers
                )
            } else {
                throw ContainerError.signingFailed("Could not create Apple Development certificate: \(error.localizedDescription)")
            }
        }

        var createdSerial: String?
        var certSHA256 = sha256Hex(of: generated.privateKeyPEM)

        if let updatedCerts = try? await AppleDeveloperPortalClient.fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        ),
           let matched = updatedCerts.first(where: { item in
               guard let certDER = item.certContent else { return false }
               return privateKeyPEM(generated.privateKeyPEM, matchesAnyCertificateDER: [certDER])
           }) {
            createdSerial = matched.summary.serialNumber
            if let certDER = matched.certContent {
                certSHA256 = sha256Hex(of: certDER)
            }
        }

        signingStore.saveAppleSigningKeyPEM(
            generated.privateKeyPEM,
            for: accountID,
            serialNumber: createdSerial
        )
        return (generated.privateKeyPEM, certSHA256, createdSerial)
    }

    @MainActor
    private static func selectOrCreateReusableContainerAppID(
        account: AppleIDAccount,
        teamID: String,
        headers: [String: String],
        portalAppIDs: inout [RegisteredAppID]
    ) async throws -> RegisteredAppID {
        let hostBundleID = Bundle.main.bundleIdentifier ?? "com.bertonicsoftwares.SideCove"

        // 1. Prefer SideCove's own registered App ID so zero extra App IDs are consumed
        if let hostMatch = portalAppIDs.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(hostBundleID) == .orderedSame
        }) {
            return hostMatch
        }

        // 2. Next prefer a wildcard App ID (Paid Developer accounts)
        if let wildcard = portalAppIDs.first(where: { $0.bundleIdentifier == "*" }) {
            return wildcard
        }

        // 3. Next prefer an existing SideCove Container App ID
        let containerPrefix = "com.sidecove.container."
        if let containerMatch = portalAppIDs.first(where: {
            $0.bundleIdentifier.lowercased().hasPrefix(containerPrefix)
        }) {
            return containerMatch
        }

        // 4. Reuse any existing App ID already on the team (Container binaries are dlopen'd in-process)
        if let existing = portalAppIDs.first {
            return existing
        }

        // 5. Account has 0 App IDs registered: create one reusable App ID
        let isPaid = account.accountTier.maxAppIDs == nil
        let identifier = isPaid ? "*" : "com.sidecove.container.\(teamID)"
        let name = isPaid ? "SideCove Wildcard" : "SideCove Container"
        let created = try await AppleDeveloperPortalClient.addAppID(
            teamID: teamID,
            name: name,
            identifier: identifier,
            headers: headers
        )
        portalAppIDs.append(created)
        return created
    }

    private nonisolated static func privateKeyPEM(
        _ pemData: Data,
        matchesAnyCertificateDER certDERs: [Data]
    ) -> Bool {
        guard let key = try? RSACSRGenerator.importRSAPrivateKey(fromPEM: pemData),
              let pubDER = try? RSACSRGenerator.publicKeyPKCS1DER(from: key) else {
            return false
        }
        return certDERs.contains { certDER in
            guard let info = try? CertificateParser.parseX509Certificate(der: certDER) else {
                return false
            }
            return info.subjectPublicKeyBytes == pubDER
                || info.subjectPublicKeyBytes.suffix(pubDER.count) == pubDER
        }
    }

    private nonisolated static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a deterministic SHA-256 fingerprint across all enabled tweaks that apply to a launch.
    nonisolated static func computeTweaksSHA256(tweaks: [ContainerTweakItem]) -> String {
        let enabled = tweaks
            .filter(\.isEnabled)
            .sorted { $0.relativePath < $1.relativePath }
        guard !enabled.isEmpty else { return "no-tweaks" }

        var hasher = SHA256()
        for tweak in enabled {
            hasher.update(data: Data(tweak.relativePath.utf8))
            hasher.update(data: Data([0x00]))
            hasher.update(data: Data(tweak.sha256.utf8))
            hasher.update(data: Data([0x00]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies that the iOS kernel (AMFI/TXM) accepts the Mach-O binary's code signature
    /// for loading into the current SideCove host process (`F_ADDFILESIGS_RETURN` + `F_CHECK_LV`).
    nonisolated static func verifyKernelCodeSignature(at binaryURL: URL) -> ContainerKernelSignatureCheck {
        let result = Zsign.checkKernelSignature(at: binaryURL.path)
        return ContainerKernelSignatureCheck(isValid: result.isValid, detail: result.detail)
    }

    private nonisolated static func resolveTweakExecutableURL(
        tweakURL: URL,
        kind: ContainerTweakKind
    ) -> URL? {
        switch kind {
        case .dylib:
            return tweakURL
        case .framework:
            let infoPlistURL = tweakURL.appendingPathComponent("Info.plist")
            if let data = try? Data(contentsOf: infoPlistURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               let execName = plist["CFBundleExecutable"] as? String,
               !execName.isEmpty {
                return tweakURL.appendingPathComponent(execName)
            }
            let fallback = tweakURL.deletingPathExtension().lastPathComponent
            let candidate = tweakURL.appendingPathComponent(fallback)
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
    }

    /// Incrementally signs the containerized `.app` bundle and any unsigned/stale tweaks using `Zsign`.
    nonisolated static func signAppAndTweaksIfNeeded(
        app: ContainerAppRecord,
        tweaks: [ContainerTweakItem],
        identity: ContainerSigningIdentity,
        forceResign: Bool = false,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)? = nil
    ) async throws -> ContainerSigningOutcome {
        guard let appBundleURL = app.bundleURL,
              let executableURL = app.executableURL,
              FileManager.default.fileExists(atPath: executableURL.path) else {
            throw ContainerError.missingExecutable(app.executableName)
        }

        if app.configuration.signingMode == .jitBypass {
            let binaryHash = try ContainerMachOPatcher.computeBinaryTreeSHA256(
                appBundleURL: appBundleURL,
                executableName: app.executableName
            )
            let tweaksHash = computeTweaksSHA256(tweaks: tweaks)
            let stamp = ContainerSigningStamp(
                signedAt: Date(),
                signingMode: .jitBypass,
                certificateSHA256: "jit-bypass",
                teamID: identity.teamID,
                identityDisplayName: "JIT Bypass",
                binaryTreeSHA256: binaryHash,
                tweaksSHA256: tweaksHash,
                signatureFormatVersion: ContainerSigningStamp.currentFormatVersion
            )
            return ContainerSigningOutcome(
                didResignApp: false,
                resignedTweakPaths: [],
                stamp: stamp
            )
        }

        if let hostTeamID = hostAppSigningInfo().teamID,
           !identity.teamID.isEmpty,
           hostTeamID.caseInsensitiveCompare(identity.teamID) != .orderedSame {
            throw ContainerError.signingCertificateInvalid(
                "Signing identity Team ID (\(identity.teamID)) does not match SideCove's host Team ID (\(hostTeamID)). iOS requires containerized binaries to be signed by the same Team ID as SideCove."
            )
        }

        onProgress?(ContainerOperationProgress(
            stage: "Verifying Signatures",
            detail: "Checking binary and tweak hashes for \(app.displayName)…",
            fractionCompleted: 0.1
        ))

        let binaryHash = try ContainerMachOPatcher.computeBinaryTreeSHA256(
            appBundleURL: appBundleURL,
            executableName: app.executableName
        )
        let enabledTweaks = app.configuration.enableTweakInjection
            ? tweaks.filter(\.isEnabled)
            : []
        let tweaksHash = computeTweaksSHA256(tweaks: enabledTweaks)

        let binaryAlreadySigned = Zsign.checkSigned(appExecutable: executableURL.path)
        var needsAppSign = forceResign
            || !binaryAlreadySigned
            || app.needsResigning(
                certificateSHA256: identity.certificateSHA256,
                currentBinaryHash: binaryHash,
                currentTweaksHash: tweaksHash
            )

        if !needsAppSign {
            let existingKernelCheck = verifyKernelCodeSignature(at: executableURL)
            if !existingKernelCheck.isValid {
                needsAppSign = true
            }
        }

        var didResignApp = false
        if needsAppSign {
            onProgress?(ContainerOperationProgress(
                stage: "Signing App",
                detail: "JIT-less signing \(app.displayName) with \(identity.displayName)…",
                fractionCompleted: 0.4
            ))

            try await signBundleWithZsign(
                appBundleURL: appBundleURL,
                bundleIdentifier: app.bundleIdentifier,
                identity: identity
            )
            didResignApp = true
        }

        // Sign any enabled tweaks whose signing cert does not match the current host identity
        // or whose on-disk signature fails kernel Library Validation.
        var resignedTweaks: [String] = []
        let tweaksNeedingSign = enabledTweaks.filter { tweak in
            if forceResign || tweak.signedCertificateSHA256 != identity.certificateSHA256 {
                return true
            }
            if let tweakURL = tweak.fileURL,
               let tweakBinaryURL = resolveTweakExecutableURL(tweakURL: tweakURL, kind: tweak.kind) {
                return !verifyKernelCodeSignature(at: tweakBinaryURL).isValid
            }
            return false
        }

        for (index, tweak) in tweaksNeedingSign.enumerated() {
            guard let tweakURL = tweak.fileURL,
                  FileManager.default.fileExists(atPath: tweakURL.path) else {
                continue
            }

            let progress = 0.65 + (0.25 * Double(index) / Double(max(1, tweaksNeedingSign.count)))
            onProgress?(ContainerOperationProgress(
                stage: "Signing Tweaks",
                detail: "Signing \(tweak.name)…",
                fractionCompleted: progress
            ))

            try await signTweakWithZsign(tweakURL: tweakURL, kind: tweak.kind, identity: identity)
            if let tweakBinaryURL = resolveTweakExecutableURL(tweakURL: tweakURL, kind: tweak.kind) {
                let tweakCheck = verifyKernelCodeSignature(at: tweakBinaryURL)
                if !tweakCheck.isValid {
                    throw ContainerError.signingCertificateInvalid(
                        "iOS rejected the code signature on tweak '\(tweak.name)' (\(tweakCheck.detail))."
                    )
                }
            }
            resignedTweaks.append(tweak.relativePath)
        }

        onProgress?(ContainerOperationProgress(
            stage: "Validating Code Signature",
            detail: "Verifying kernel AMFI/TXM Library Validation for \(app.displayName)…",
            fractionCompleted: 0.94
        ))

        let postSignKernelCheck = verifyKernelCodeSignature(at: executableURL)
        if !postSignKernelCheck.isValid {
            throw ContainerError.signingCertificateInvalid(
                "iOS rejected the code signature on '\(app.displayName)' (\(postSignKernelCheck.detail)). Ensure the signing certificate is valid (not revoked) and belongs to the same Team ID as SideCove."
            )
        }

        // Recompute binary hash after Zsign rewrites Mach-O code signatures so future launches hit cache
        let postSignBinaryHash = try ContainerMachOPatcher.computeBinaryTreeSHA256(
            appBundleURL: appBundleURL,
            executableName: app.executableName
        )
        let refreshedTweaks = enabledTweaks.map { tweak -> ContainerTweakItem in
            var copy = tweak
            if let url = tweak.fileURL,
               let newHash = try? ContainerMachOPatcher.sha256OfFile(at: url) {
                copy.sha256 = newHash
            }
            return copy
        }
        let postSignTweaksHash = computeTweaksSHA256(tweaks: refreshedTweaks)

        onProgress?(ContainerOperationProgress(
            stage: "Signing Complete",
            detail: didResignApp || !resignedTweaks.isEmpty
                ? "Signed with \(identity.displayName)."
                : "Existing signature is up to date.",
            fractionCompleted: 1.0
        ))

        let stamp = ContainerSigningStamp(
            signedAt: Date(),
            signingMode: .jitlessZsign,
            certificateSHA256: identity.certificateSHA256,
            teamID: identity.teamID,
            identityDisplayName: identity.displayName,
            binaryTreeSHA256: postSignBinaryHash,
            tweaksSHA256: postSignTweaksHash,
            signatureFormatVersion: ContainerSigningStamp.currentFormatVersion
        )

        return ContainerSigningOutcome(
            didResignApp: didResignApp,
            resignedTweakPaths: resignedTweaks,
            stamp: stamp
        )
    }

    // MARK: - Native Apple Security.framework Signing Helpers

    private nonisolated static func signBundleWithZsign(
        appBundleURL: URL,
        bundleIdentifier: String,
        identity: ContainerSigningIdentity
    ) async throws {
        // Match the host process's bundle identifier (same approach as LiveContainer's
        // Security.framework signer) so iOS 26/27 TXM/AMFI Library Validation accepts
        // dlopen'd guest binaries signed under explicit free-account provisioning profiles.
        let hostIdentifier = Bundle.main.bundleIdentifier ?? bundleIdentifier

        let result: (success: Bool, error: String?) = await Task.detached(priority: .userInitiated) {
            Zsign.signWithSecurityFramework(
                targetPath: appBundleURL.path,
                provisionPath: identity.provisionURL.path,
                p12Path: identity.p12URL.path,
                p12Password: identity.password,
                signingIdentifier: hostIdentifier
            )
        }.value

        guard result.success else {
            let detail = result.error ?? "Security.framework signer returned failure."
            throw ContainerError.signingFailed(
                "Could not sign '\(appBundleURL.lastPathComponent)': \(detail)"
            )
        }
    }

    private nonisolated static func signTweakWithZsign(
        tweakURL: URL,
        kind: ContainerTweakKind,
        identity: ContainerSigningIdentity
    ) async throws {
        let hostIdentifier = Bundle.main.bundleIdentifier ?? "com.bertonicsoftwares.SideCove"

        let result: (success: Bool, error: String?) = await Task.detached(priority: .userInitiated) {
            Zsign.signWithSecurityFramework(
                targetPath: tweakURL.path,
                provisionPath: identity.provisionURL.path,
                p12Path: identity.p12URL.path,
                p12Password: identity.password,
                signingIdentifier: hostIdentifier
            )
        }.value

        guard result.success else {
            let label = kind == .framework ? "tweak framework" : "tweak dylib"
            let detail = result.error ?? "Security.framework signer returned failure."
            throw ContainerError.signingFailed(
                "Could not sign \(label) '\(tweakURL.lastPathComponent)': \(detail)"
            )
        }
    }
}
