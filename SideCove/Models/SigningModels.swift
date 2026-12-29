//
//  SigningModels.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation

// MARK: - Certificate & Provisioning Models

enum OCSPStatus: Codable, Hashable, Sendable {
    case unknown
    case checking
    case valid
    case revoked(Date?)
    case error(String)

    var displayLabel: String {
        switch self {
        case .unknown:
            "Not Checked"
        case .checking:
            "Checking…"
        case .valid:
            "Valid"
        case .revoked:
            "Revoked"
        case .error:
            "Check Failed"
        }
    }

    var detailDescription: String? {
        switch self {
        case .revoked(let date):
            if let date {
                return "Revoked on \(date.formatted(date: .abbreviated, time: .shortened))"
            }
            return "Certificate has been revoked by Apple."
        case .error(let message):
            return message
        default:
            return nil
        }
    }

    var isRevoked: Bool {
        if case .revoked = self { return true }
        return false
    }

    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
}

struct SigningCertificate: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var displayName: String
    var certificateCommonName: String
    var certificateSerialNumber: String
    var certificateSHA256Fingerprint: String
    var certificateIssuer: String
    var certificateNotBefore: Date?
    var certificateNotAfter: Date?
    var profileName: String
    var profileUUID: String
    var appIDName: String
    var teamName: String
    var teamID: String
    var applicationIdentifierPrefix: [String]
    var creationDate: Date?
    var profileExpirationDate: Date
    var provisionsAllDevices: Bool
    var provisionedDeviceCount: Int
    var getTaskAllow: Bool
    var ppqCheck: Bool
    var certificateMatchesProfile: Bool
    var ocspURL: String?
    var caIssuersURL: String?
    var ocspStatus: OCSPStatus
    var lastOCSPCheck: Date?
    var p12FileName: String
    var provisionFileName: String
    var importedAt: Date

    /// Earliest expiration across both the certificate and its provisioning profile.
    var effectiveExpirationDate: Date {
        if let certExpiry = certificateNotAfter {
            return min(certExpiry, profileExpirationDate)
        }
        return profileExpirationDate
    }

    var isExpired: Bool {
        effectiveExpirationDate < Date()
    }

    var daysUntilExpiration: Int {
        Calendar.current.dateComponents([.day], from: Date(), to: effectiveExpirationDate).day ?? 0
    }

    var distributionTypeLabel: String {
        if provisionsAllDevices {
            return "Enterprise / Universal"
        }
        if getTaskAllow {
            return "Development"
        }
        return "Ad-Hoc / Distribution"
    }

    var expirationSummary: String {
        let formatted = effectiveExpirationDate.formatted(date: .abbreviated, time: .omitted)
        if isExpired {
            return "Expired (\(formatted))"
        }
        let days = daysUntilExpiration
        if days == 0 {
            return "Today (\(formatted))"
        }
        return "\(formatted) (\(days)d left)"
    }
}

struct X509CertificateInfo: Hashable, Sendable {
    let derData: Data
    let commonName: String
    let organization: String?
    let organizationalUnit: String?
    let issuerCommonName: String
    let serialNumberHex: String
    let serialNumberBytes: Data
    let sha256Fingerprint: String
    let notBefore: Date?
    let notAfter: Date?
    let ocspURL: String?
    let caIssuersURL: String?
    let subjectDER: Data
    let subjectPublicKeyBytes: Data
}

struct ParsedMobileProvision: Hashable, Sendable {
    let name: String
    let uuid: String
    let appIDName: String
    let teamName: String
    let teamID: String
    let applicationIdentifierPrefix: [String]
    let creationDate: Date?
    let expirationDate: Date
    let provisionsAllDevices: Bool
    let provisionedDevices: [String]
    let developerCertificates: [Data]
    let getTaskAllow: Bool
    let ppqCheck: Bool
}

struct ParsedPKCS12Identity: Sendable {
    let leafCertificate: X509CertificateInfo
    let certificateChainDER: [Data]
}

// MARK: - Apple ID Account Models

enum AppleAccountTier: String, Codable, Hashable, Sendable {
    case free
    case paidIndividual
    case paidOrganization
    case enterprise
    case unknown

    var displayName: String {
        switch self {
        case .free: "Free Apple Account"
        case .paidIndividual: "Paid Developer (Individual)"
        case .paidOrganization: "Paid Developer (Organization)"
        case .enterprise: "Apple Developer Enterprise"
        case .unknown: "Apple Account"
        }
    }

    var shortBadge: String {
        switch self {
        case .free: "Free"
        case .paidIndividual: "Paid"
        case .paidOrganization: "Org"
        case .enterprise: "Enterprise"
        case .unknown: "Account"
        }
    }

    var maxAppSlots: Int? {
        switch self {
        case .free: 3
        case .paidIndividual, .paidOrganization, .enterprise: nil
        case .unknown: 3
        }
    }

    var maxAppIDs: Int? {
        switch self {
        case .free: 10
        case .paidIndividual, .paidOrganization, .enterprise: nil
        case .unknown: 10
        }
    }

    var refreshScheduleLabel: String {
        switch self {
        case .free, .unknown: "7-Day Schedule"
        case .paidIndividual, .paidOrganization, .enterprise: "1-Year Certificate"
        }
    }
}

struct RegisteredAppID: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let bundleIdentifier: String
    let expirationDate: Date?
}

struct PortalCertificateSummary: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let serialNumber: String
    let machineName: String?
    let expirationDate: Date?
}

struct AppleIDAccount: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var appleID: String
    var adsid: String
    var firstName: String?
    var lastName: String?
    var teamID: String?
    var teamName: String?
    var accountTier: AppleAccountTier
    var registeredAppIDs: [RegisteredAppID]
    var developmentCertificates: [PortalCertificateSummary]
    var lastAuthenticatedAt: Date
    var lastSyncedAt: Date?

    var fullName: String? {
        let components = [firstName, lastName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return components.isEmpty ? nil : components.joined(separator: " ")
    }

    var displayTitle: String {
        fullName ?? appleID
    }

    var registeredAppIDsCount: Int {
        registeredAppIDs.count
    }

    var appIDsSummary: String {
        if let maxIDs = accountTier.maxAppIDs {
            return "\(registeredAppIDsCount) / \(maxIDs)"
        }
        return "\(registeredAppIDsCount) (Unlimited)"
    }

    func appSlotsSummary(activeCount: Int) -> String {
        if let maxSlots = accountTier.maxAppSlots {
            return "\(activeCount) / \(maxSlots)"
        }
        return "\(activeCount) / Unlimited"
    }
}

struct AppleIDSessionTokens: Codable, Sendable {
    let adsid: String
    let idmsToken: String
    let xcodeGSToken: String
    let sessionKey: Data?
    let authenticatedAt: Date
    let authEngine: AnisetteEngineMode?
    let nativeAccountPlist: Data?
    let developerSessionExpiresAtMs: Int64?

    nonisolated init(
        adsid: String,
        idmsToken: String,
        xcodeGSToken: String,
        sessionKey: Data?,
        authenticatedAt: Date,
        authEngine: AnisetteEngineMode? = nil,
        nativeAccountPlist: Data? = nil,
        developerSessionExpiresAtMs: Int64? = nil
    ) {
        self.adsid = adsid
        self.idmsToken = idmsToken
        self.xcodeGSToken = xcodeGSToken
        self.sessionKey = sessionKey
        self.authenticatedAt = authenticatedAt
        self.authEngine = authEngine
        self.nativeAccountPlist = nativeAccountPlist
        self.developerSessionExpiresAtMs = developerSessionExpiresAtMs
    }
}

// MARK: - Anisette Configuration

enum AnisetteEngineMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case nativeOnDevice = "nativeOnDevice"
    case remoteV3 = "remoteV3"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .nativeOnDevice:
            "On-Device Anisette (apple-auth)"
        case .remoteV3:
            "Remote Anisette v3"
        }
    }

    var shortName: String {
        switch self {
        case .nativeOnDevice:
            "On-Device (apple-auth)"
        case .remoteV3:
            "Remote v3"
        }
    }
}

struct AnisetteServerPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let urlString: String
    let notes: String

    static let presets: [AnisetteServerPreset] = [
        AnisetteServerPreset(
            id: "sidestore-new",
            name: "SideStore New (Recommended)",
            urlString: "https://new.ani.sidestore.io",
            notes: "Updated SideStore Anisette v3 server"
        ),
        AnisetteServerPreset(
            id: "sidestore-primary",
            name: "SideStore Primary",
            urlString: "https://ani.sidestore.io",
            notes: "SideStore public Anisette v3 server"
        ),
        AnisetteServerPreset(
            id: "mac-ani-jkcoxson",
            name: "Mac ADI (jkcoxson)",
            urlString: "https://mac-ani.jkcoxson.com",
            notes: "Community Mac ADI v3 server"
        ),
        AnisetteServerPreset(
            id: "sidestore-win",
            name: "SideStore Windows ADI",
            urlString: "https://win.ani.sidestore.io",
            notes: "SideStore Windows ADI Anisette v3 server"
        )
    ]
}

struct AnisetteConfiguration: Codable, Hashable, Sendable {
    var mode: AnisetteEngineMode = .nativeOnDevice
    var serverURL: String = AnisetteServerPreset.presets[0].urlString
    var nativeProvisionedAt: Date? = nil

    var displaySummary: String {
        switch mode {
        case .nativeOnDevice:
            return "On-Device (apple-auth)"
        case .remoteV3:
            let host = URL(string: serverURL)?.host ?? serverURL
            return "Remote v3 (\(host))"
        }
    }
}

struct NativeDeviceSummary: Hashable, Sendable {
    let platform: String
    let model: String?
    let osVersion: String?
    let osBuild: String?
    let serialNumber: String?
    let isProvisioned: Bool
    let provisionedAt: Date?

    var modelDescription: String {
        model ?? "Virtual Mac"
    }

    var osDescription: String {
        switch (osVersion, osBuild) {
        case let (version?, build?):
            return "macOS \(version) (\(build))"
        case let (version?, nil):
            return "macOS \(version)"
        default:
            return platform
        }
    }

    var maskedSerial: String {
        guard let serialNumber, serialNumber.count > 4 else { return serialNumber ?? "—" }
        return "\(serialNumber.prefix(4))••••\(serialNumber.suffix(2))"
    }
}

struct AnisetteProvisioningState: Codable, Hashable, Sendable {
    let serverURL: String
    let identifierBase64: String
    let adiPBBase64: String
    let routingInfo: String
    let deviceID: String
    let provisionedAt: Date
    let clientInfo: String?
    let userAgent: String?

    nonisolated init(
        serverURL: String,
        identifierBase64: String,
        adiPBBase64: String,
        routingInfo: String,
        deviceID: String,
        provisionedAt: Date,
        clientInfo: String? = nil,
        userAgent: String? = nil
    ) {
        self.serverURL = serverURL
        self.identifierBase64 = identifierBase64
        self.adiPBBase64 = adiPBBase64
        self.routingInfo = routingInfo
        self.deviceID = deviceID
        self.provisionedAt = provisionedAt
        self.clientInfo = clientInfo
        self.userAgent = userAgent
    }
}

struct AnisetteData: Sendable {
    let machineID: String
    let oneTimePassword: String
    let localUserID: String
    let routingInfo: String
    let deviceUniqueIdentifier: String
    let clientInfo: String
    let userAgent: String
    let timestamp: String
    let timeZone: String
    let locale: String
    let serialNumber: String

    nonisolated init(
        machineID: String,
        oneTimePassword: String,
        localUserID: String,
        routingInfo: String,
        deviceUniqueIdentifier: String,
        clientInfo: String,
        userAgent: String,
        timestamp: String,
        timeZone: String,
        locale: String,
        serialNumber: String = "0"
    ) {
        self.machineID = machineID
        self.oneTimePassword = oneTimePassword
        self.localUserID = localUserID
        self.routingInfo = routingInfo
        self.deviceUniqueIdentifier = deviceUniqueIdentifier
        self.clientInfo = clientInfo
        self.userAgent = userAgent
        self.timestamp = timestamp
        self.timeZone = timeZone
        self.locale = locale
        self.serialNumber = serialNumber
    }
}

// MARK: - Signing Auth Flow Types

struct TwoFactorPhoneOption: Identifiable, Hashable, Sendable {
    let id: Int64
    let displayNumber: String
    let allowsTrustedDevice: Bool
}

struct TwoFactorChallenge: Sendable {
    let appleID: String
    let password: String
    let adsid: String
    let idmsToken: String
    let anisette: AnisetteData
    let cookies: [HTTPCookie]
    let sessionID: String?
    let scnt: String?

    nonisolated init(
        appleID: String,
        password: String,
        adsid: String,
        idmsToken: String,
        anisette: AnisetteData,
        cookies: [HTTPCookie],
        sessionID: String? = nil,
        scnt: String? = nil
    ) {
        self.appleID = appleID
        self.password = password
        self.adsid = adsid
        self.idmsToken = idmsToken
        self.anisette = anisette
        self.cookies = cookies
        self.sessionID = sessionID
        self.scnt = scnt
    }
}

enum AppleIDSignInOutcome: Sendable {
    case signedIn(AppleIDAccount)
    case requiresTwoFactor(TwoFactorChallenge)
}

// MARK: - Signing Identity Selection & Installed App Models

nonisolated enum SigningIdentityChoice: Identifiable, Hashable, Codable, Sendable {
    case appleID(UUID)
    case certificate(UUID)

    var id: String {
        switch self {
        case .appleID(let uuid):
            return "appleID:\(uuid.uuidString)"
        case .certificate(let uuid):
            return "certificate:\(uuid.uuidString)"
        }
    }

    var isAppleID: Bool {
        if case .appleID = self { return true }
        return false
    }
}

nonisolated enum AppSigningOrigin: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case freeAppleID = "Free Apple ID"
    case paidAppleID = "Paid Apple ID"
    case certificate = "Certificates"

    var id: String { rawValue }

    var sectionTitle: String { rawValue }

    var shortBadgeTitle: String {
        switch self {
        case .freeAppleID: "Free Apple ID"
        case .paidAppleID: "Paid Apple ID"
        case .certificate: "Certificate"
        }
    }

    var systemImage: String {
        switch self {
        case .freeAppleID: "person.crop.circle"
        case .paidAppleID: "person.crop.circle.badge.checkmark"
        case .certificate: "checkmark.seal.fill"
        }
    }

    var identityFieldLabel: String {
        switch self {
        case .freeAppleID, .paidAppleID: "Apple ID"
        case .certificate: "Certificate"
        }
    }

    var refreshNote: String {
        switch self {
        case .freeAppleID: "Expires every 7 days • 3 active app limit"
        case .paidAppleID: "Valid up to 1 year • Unlimited active apps"
        case .certificate: "Signed with imported P12 & MobileProvision"
        }
    }
}

nonisolated struct InstalledApp: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var bundleIdentifier: String
    var version: String
    var signingOrigin: AppSigningOrigin
    var signingIdentityName: String
    var teamName: String
    var teamID: String?
    var profileName: String
    var expirationDate: Date?
    var systemIcon: String
    var iconFileName: String?
    var isHostApp: Bool
    var hasEmbeddedProfile: Bool
    var signedWithAccountID: UUID?
    var signedWithCertificateID: UUID?
    var appliedSpecialEntitlements: [String]
    var extensionHandlingSummary: String?
    var sourceName: String?
    var installedAt: Date
    /// Filename of the cached `.ipa` stored in `Application Support/SideCove/InstalledIPAs/` for instant refreshing.
    var cachedIPAFileName: String?
    /// Remembered extension handling mode used when signing this app, reused during instant refresh.
    var savedExtensionHandling: ExtensionHandlingMode?
    /// Optional AltSource download URL fallback when a cached IPA is not present on disk.
    var sourceDownloadURL: String?
    /// Timestamp of the most recent successful in-place refresh.
    var lastRefreshedAt: Date?
    /// Colon-separated uppercase SHA-256 fingerprint of the leaf signing certificate used for this app.
    /// Used to verify eligibility for fast `misagent` provisioning-profile-only refreshes.
    var signedCertificateSHA256: String?
    /// Bundle identifiers of any `.appex` extensions provisioned with separate App IDs (`.keepAppExtensions`).
    var provisionedExtensionBundleIDs: [String]?

    init(
        id: UUID = UUID(),
        name: String,
        bundleIdentifier: String,
        version: String,
        signingOrigin: AppSigningOrigin,
        signingIdentityName: String,
        teamName: String,
        teamID: String? = nil,
        profileName: String,
        expirationDate: Date?,
        systemIcon: String = "app.fill",
        iconFileName: String? = nil,
        isHostApp: Bool = false,
        hasEmbeddedProfile: Bool = true,
        signedWithAccountID: UUID? = nil,
        signedWithCertificateID: UUID? = nil,
        appliedSpecialEntitlements: [String] = [],
        extensionHandlingSummary: String? = nil,
        sourceName: String? = nil,
        installedAt: Date = Date(),
        cachedIPAFileName: String? = nil,
        savedExtensionHandling: ExtensionHandlingMode? = nil,
        sourceDownloadURL: String? = nil,
        lastRefreshedAt: Date? = nil,
        signedCertificateSHA256: String? = nil,
        provisionedExtensionBundleIDs: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.signingOrigin = signingOrigin
        self.signingIdentityName = signingIdentityName
        self.teamName = teamName
        self.teamID = teamID
        self.profileName = profileName
        self.expirationDate = expirationDate
        self.systemIcon = systemIcon
        self.iconFileName = iconFileName
        self.isHostApp = isHostApp
        self.hasEmbeddedProfile = hasEmbeddedProfile
        self.signedWithAccountID = signedWithAccountID
        self.signedWithCertificateID = signedWithCertificateID
        self.appliedSpecialEntitlements = appliedSpecialEntitlements
        self.extensionHandlingSummary = extensionHandlingSummary
        self.sourceName = sourceName
        self.installedAt = installedAt
        self.cachedIPAFileName = cachedIPAFileName
        self.savedExtensionHandling = savedExtensionHandling
        self.sourceDownloadURL = sourceDownloadURL
        self.lastRefreshedAt = lastRefreshedAt
        self.signedCertificateSHA256 = signedCertificateSHA256
        self.provisionedExtensionBundleIDs = provisionedExtensionBundleIDs
    }

    var daysRemaining: Int? {
        guard let expirationDate else { return nil }
        let components = Calendar.current.dateComponents([.day], from: Date(), to: expirationDate)
        return max(components.day ?? 0, 0)
    }

    var expirationSummary: String {
        guard let expirationDate else {
            return hasEmbeddedProfile ? "Unknown" : "Simulator / Xcode Build"
        }
        let days = daysRemaining ?? 0
        if expirationDate < Date() {
            return "Expired"
        }
        if days == 0 {
            return "Expires today"
        }
        return "\(days)d left"
    }

    /// Stable deterministic identifier for SideCove's own host app row so SwiftUI list identity,
    /// sheets, and refresh progress tracking never flicker or reset between renders.
    static let hostAppID = UUID(uuidString: "00000000-0000-4000-8000-51DEC0DE0001")!

    /// Reads SideCove's own `embedded.mobileprovision` at runtime to surface the real signing origin and expiration.
    static func sideCoveHost() -> InstalledApp {
        let bundle = Bundle.main
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "SideCove"
        let bundleID = bundle.bundleIdentifier ?? "com.bertonicsoftwares.SideCove"
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"

        if let profile = EmbeddedMobileProvision.loadFromMainBundle() {
            let origin: AppSigningOrigin
            if profile.provisionsAllDevices {
                origin = .certificate
            } else if let creation = profile.creationDate,
                      let days = Calendar.current.dateComponents([.day], from: creation, to: profile.expirationDate).day,
                      days <= 14 {
                origin = .freeAppleID
            } else if profile.isEnterpriseOrAdHocDistribution {
                origin = .certificate
            } else {
                origin = .paidAppleID
            }

            let identity: String
            switch origin {
            case .freeAppleID, .paidAppleID:
                identity = profile.teamName
            case .certificate:
                identity = profile.name
            }

            return InstalledApp(
                id: Self.hostAppID,
                name: name,
                bundleIdentifier: bundleID,
                version: version,
                signingOrigin: origin,
                signingIdentityName: identity,
                teamName: profile.teamName,
                teamID: profile.teamID,
                profileName: profile.name,
                expirationDate: profile.expirationDate,
                systemIcon: "shippingbox.fill",
                isHostApp: true,
                hasEmbeddedProfile: true
            )
        }

        // Running in iOS Simulator or unsigned local Xcode debug build (no embedded.mobileprovision)
        return InstalledApp(
            id: Self.hostAppID,
            name: name,
            bundleIdentifier: bundleID,
            version: version,
            signingOrigin: .freeAppleID,
            signingIdentityName: "Local Xcode Development",
            teamName: "Local Build",
            teamID: nil,
            profileName: "None (Simulator / Debug)",
            expirationDate: nil,
            systemIcon: "shippingbox.fill",
            isHostApp: true,
            hasEmbeddedProfile: false
        )
    }
}

/// Persisted signature/profile refresh metadata for SideCove's own host app.
/// Because SideStore-style `misagent` refreshes update iOS's system provisioning profile store
/// without rewriting `Bundle.main/embedded.mobileprovision`, this keeps SideCove's displayed
/// expiration date accurate across app launches while automatically deferring to a newer
/// `embedded.mobileprovision` if a fresh build is installed.
nonisolated struct HostAppRefreshState: Codable, Hashable, Sendable {
    var bundleIdentifier: String
    var teamID: String?
    var teamName: String?
    var profileName: String?
    var expirationDate: Date
    var lastRefreshedAt: Date
    var signingOrigin: AppSigningOrigin?
    var signingIdentityName: String?
    var signedWithAccountID: UUID?
    var signedWithCertificateID: UUID?
    var signedCertificateSHA256: String?
    var embeddedProfileUUID: String?
    var embeddedProfileCreationDate: Date?
}

/// Lightweight parser for SideCove's own CMS-wrapped `embedded.mobileprovision` plist.
nonisolated struct EmbeddedMobileProvision: Sendable {
    let uuid: String?
    let name: String
    let teamName: String
    let teamID: String?
    let creationDate: Date?
    let expirationDate: Date
    let provisionsAllDevices: Bool
    let isEnterpriseOrAdHocDistribution: Bool

    static func loadFromMainBundle() -> EmbeddedMobileProvision? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }

        let startMarker = Data("<?xml".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }

        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any] else {
            return nil
        }

        guard let expirationDate = plist["ExpirationDate"] as? Date else {
            return nil
        }

        let uuid = (plist["UUID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (plist["Name"] as? String) ?? "Provisioning Profile"
        let teamName = (plist["TeamName"] as? String) ?? "Personal Team"
        let teamID = (plist["TeamIdentifier"] as? [String])?.first
        let creationDate = plist["CreationDate"] as? Date
        let provisionsAllDevices = (plist["ProvisionsAllDevices"] as? Bool) ?? false

        let entitlements = plist["Entitlements"] as? [String: Any]
        let getTaskAllow = (entitlements?["get-task-allow"] as? Bool) ?? true
        let isEnterpriseOrAdHoc = provisionsAllDevices || !getTaskAllow

        return EmbeddedMobileProvision(
            uuid: (uuid?.isEmpty == false) ? uuid : nil,
            name: name,
            teamName: teamName,
            teamID: teamID,
            creationDate: creationDate,
            expirationDate: expirationDate,
            provisionsAllDevices: provisionsAllDevices,
            isEnterpriseOrAdHocDistribution: isEnterpriseOrAdHoc
        )
    }
}
