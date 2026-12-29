//
//  ContainerModels.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import SideCoveJITCore

// MARK: - Container Errors

nonisolated enum ContainerError: LocalizedError, Sendable {
    case workspaceUnavailable
    case appNotFound(UUID)
    case dataProfileNotFound(UUID)
    case invalidAppBundle(String)
    case missingExecutable(String)
    case encryptedBinary(String)
    case unsupportedArchitecture(String)
    case malformedMachO(String)
    case patchFailed(String)
    case signingIdentityRequired
    case signingCertificateInvalid(String)
    case signingFailed(String)
    case runtimeNotPrepared(String)
    case dlopenFailed(path: String, reason: String)
    case entryPointNotFound(String)
    case simulatorDeviceBinaryUnsupported(String)
    case crashLoopDetected(appName: String, consecutiveFailures: Int)
    case tweakImportFailed(String)

    var errorDescription: String? {
        switch self {
        case .workspaceUnavailable:
            return "SideCove's Documents/Container workspace is unavailable."
        case .appNotFound(let id):
            return "Container app (\(id.uuidString)) could not be found."
        case .dataProfileNotFound(let id):
            return "Data container profile (\(id.uuidString)) could not be found."
        case .invalidAppBundle(let detail):
            return "Invalid container app bundle: \(detail)"
        case .missingExecutable(let name):
            return "Main executable '\(name)' was not found inside the app bundle."
        case .encryptedBinary(let binaryName):
            return "'\(binaryName)' is FairPlay-encrypted (cryptid != 0). Only decrypted IPAs can run inside a container."
        case .unsupportedArchitecture(let detail):
            return "Unsupported Mach-O architecture: \(detail)"
        case .malformedMachO(let detail):
            return "Malformed Mach-O binary: \(detail)"
        case .patchFailed(let detail):
            return "Failed to patch guest Mach-O binary: \(detail)"
        case .signingIdentityRequired:
            return "Sign in with an Apple ID or import a signing certificate (.p12 + .mobileprovision) in Settings before signing container apps."
        case .signingCertificateInvalid(let detail):
            return detail
        case .signingFailed(let detail):
            return "Container JIT-less signing failed: \(detail)"
        case .runtimeNotPrepared(let detail):
            return "Container runtime is not ready: \(detail)"
        case .dlopenFailed(let path, let reason):
            return "Failed to load guest binary '\((path as NSString).lastPathComponent)': \(reason)"
        case .entryPointNotFound(let binaryName):
            return "Could not locate LC_MAIN entry point for '\(binaryName)'."
        case .simulatorDeviceBinaryUnsupported(let appName):
            return "'\(appName)' is compiled for real iOS hardware (arm64-ios) and cannot be loaded inside the iOS Simulator. Test Container execution on a real iOS device."
        case .crashLoopDetected(let appName, let count):
            return "'\(appName)' crashed during startup (\(count)x). SideCove paused auto-launch to prevent a boot loop."
        case .tweakImportFailed(let detail):
            return "Could not import tweak: \(detail)"
        }
    }
}

// MARK: - Container Configuration & Policies

nonisolated enum ContainerSigningMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// Re-signs guest Mach-O binaries and tweaks on-device with the host's certificate (required on iOS 26/27 TXM).
    case jitlessZsign = "jitlessZsign"
    /// Skips on-device re-signing and relies on an external debugger/JIT code-signature bypass (pre-iOS 26 / dev).
    case jitBypass = "jitBypass"

    var displayName: String {
        switch self {
        case .jitlessZsign: "JIT-Less (Zsign)"
        case .jitBypass: "JIT Bypass (Legacy)"
        }
    }
}

nonisolated enum ContainerDataIsolationMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// Redirects HOME, Documents, Library, Caches, Preferences, and tmp into `Documents/Data/Application/<UUID>/`.
    case strictContainer = "strictContainer"
    /// Uses the host sandbox directly (legacy compatibility fallback).
    case sharedHostDocuments = "sharedHostDocuments"
}

nonisolated enum ContainerKeychainIsolationMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// Scopes guest Keychain service/account keys under a per-profile deterministic namespace prefix.
    case namespacedPrefix = "namespacedPrefix"
    /// Maps each data profile to a dedicated host keychain-access-group slot (requires multi-group host entitlements).
    case accessGroupSlot = "accessGroupSlot"
    /// Shares the host app's default keychain without scoping.
    case sharedHost = "sharedHost"
}

nonisolated struct ContainerAppConfiguration: Codable, Hashable, Sendable {
    var signingMode: ContainerSigningMode = .jitlessZsign
    var preferredSigningIdentity: SigningIdentityChoice? = nil
    var preferredCertificateID: UUID? = nil
    var dataIsolationMode: ContainerDataIsolationMode = .strictContainer
    var keychainIsolationMode: ContainerKeychainIsolationMode = .namespacedPrefix
    var spoofBundleIdentifier: Bool = true
    var spoofDeviceModel: String? = nil
    var hideHostContainerFromGuest: Bool = true
    var enableTweakInjection: Bool = true
    /// Optional subfolder inside `Documents/Tweaks/` for app-specific tweaks (in addition to `Global/`).
    var tweakFolderName: String? = nil
    var loadGlobalTweaks: Bool = true
    var fixBlackScreen: Bool = false
    var fixFilePicker: Bool = true
    var bypassOrientationLock: Bool = false
    var isHidden: Bool = false
    var isLocked: Bool = false
    var customEnvironment: [String: String] = [:]
    /// When true, SideCove attaches `SideCoveJITHelper.appex` before loading the guest binary.
    var enableJITOnLaunch: Bool = false
    /// Optional TXM script filename override (`universal.js`, `legacy.js`, or custom script name).
    var jitScriptName: String? = nil
    /// Optional TXM override mode for this containerized app.
    var jitTXMOverride: TXMOverrideMode? = nil

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.signingMode = try c.decodeIfPresent(ContainerSigningMode.self, forKey: .signingMode) ?? .jitlessZsign
        self.preferredSigningIdentity = try c.decodeIfPresent(SigningIdentityChoice.self, forKey: .preferredSigningIdentity)
        self.preferredCertificateID = try c.decodeIfPresent(UUID.self, forKey: .preferredCertificateID)
        self.dataIsolationMode = try c.decodeIfPresent(ContainerDataIsolationMode.self, forKey: .dataIsolationMode) ?? .strictContainer
        self.keychainIsolationMode = try c.decodeIfPresent(ContainerKeychainIsolationMode.self, forKey: .keychainIsolationMode) ?? .namespacedPrefix
        self.spoofBundleIdentifier = try c.decodeIfPresent(Bool.self, forKey: .spoofBundleIdentifier) ?? true
        self.spoofDeviceModel = try c.decodeIfPresent(String.self, forKey: .spoofDeviceModel)
        self.hideHostContainerFromGuest = try c.decodeIfPresent(Bool.self, forKey: .hideHostContainerFromGuest) ?? true
        self.enableTweakInjection = try c.decodeIfPresent(Bool.self, forKey: .enableTweakInjection) ?? true
        self.tweakFolderName = try c.decodeIfPresent(String.self, forKey: .tweakFolderName)
        self.loadGlobalTweaks = try c.decodeIfPresent(Bool.self, forKey: .loadGlobalTweaks) ?? true
        self.fixBlackScreen = try c.decodeIfPresent(Bool.self, forKey: .fixBlackScreen) ?? false
        self.fixFilePicker = try c.decodeIfPresent(Bool.self, forKey: .fixFilePicker) ?? true
        self.bypassOrientationLock = try c.decodeIfPresent(Bool.self, forKey: .bypassOrientationLock) ?? false
        self.isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        self.isLocked = try c.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
        self.customEnvironment = try c.decodeIfPresent([String: String].self, forKey: .customEnvironment) ?? [:]
        self.enableJITOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .enableJITOnLaunch) ?? false
        self.jitScriptName = try c.decodeIfPresent(String.self, forKey: .jitScriptName)
        self.jitTXMOverride = try c.decodeIfPresent(TXMOverrideMode.self, forKey: .jitTXMOverride)
    }

    var effectivePreferredSigningIdentity: SigningIdentityChoice? {
        preferredSigningIdentity ?? preferredCertificateID.map { .certificate($0) }
    }

    static let `default` = ContainerAppConfiguration()
}

// MARK: - Multi-Profile Data Container Model

nonisolated struct ContainerDataProfile: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    /// Directory name under `Documents/Data/Application/`.
    var folderName: String
    var createdAt: Date
    var lastUsedAt: Date?
    /// Logical namespace used for Keychain and UserDefaults isolation.
    var keychainNamespace: String
    /// Optional 0-based keychain access group index (0..<128) when using `.accessGroupSlot`.
    var keychainGroupSlot: Int?

    var rootURL: URL? {
        ContainerStorage.dataProfileURL(folderName: folderName)
    }

    var documentsURL: URL? {
        rootURL?.appendingPathComponent("Documents", isDirectory: true)
    }

    var libraryURL: URL? {
        rootURL?.appendingPathComponent("Library", isDirectory: true)
    }

    var preferencesURL: URL? {
        libraryURL?.appendingPathComponent("Preferences", isDirectory: true)
    }

    var cachesURL: URL? {
        libraryURL?.appendingPathComponent("Caches", isDirectory: true)
    }

    var temporaryURL: URL? {
        rootURL?.appendingPathComponent("tmp", isDirectory: true)
    }

    static func makeDefault(name: String = "Default", slot: Int? = nil) -> ContainerDataProfile {
        let id = UUID()
        return ContainerDataProfile(
            id: id,
            name: name,
            folderName: id.uuidString,
            createdAt: Date(),
            lastUsedAt: nil,
            keychainNamespace: "sc.profile.\(id.uuidString.prefix(12).lowercased())",
            keychainGroupSlot: slot
        )
    }
}

// MARK: - Mach-O Patching & Incremental Signing Metadata

nonisolated struct ContainerPatchReport: Codable, Hashable, Sendable {
    var patchedAt: Date
    var mainExecutableConvertedToDylib: Bool
    var pageZeroShrunk: Bool
    var rewrittenExecutablePathCount: Int
    var patchedEmbeddedBinaryCount: Int
    var binaryTreeSHA256: String
    var notes: [String]
}

nonisolated struct ContainerSigningStamp: Codable, Hashable, Sendable {
    /// Format version 4 = native Apple Security.framework (SecCodeSigner) signing with host bundle identifier and per-binary atomic inode replacement.
    static let currentFormatVersion = 4

    var signedAt: Date
    var signingMode: ContainerSigningMode
    var certificateSHA256: String
    var teamID: String
    var identityDisplayName: String
    var binaryTreeSHA256: String
    var tweaksSHA256: String
    var signatureFormatVersion: Int? = ContainerSigningStamp.currentFormatVersion
}

// MARK: - Container App Record & On-Disk Manifest

nonisolated struct ContainerAppRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    /// Folder name under `Documents/Applications/`, e.g. `com.example.app.app`.
    var folderName: String
    var displayName: String
    var bundleIdentifier: String
    var version: String
    var buildNumber: String
    var executableName: String
    var minimumOSVersion: String?
    var urlSchemes: [String]
    var appGroupIdentifiers: [String]
    var sourceName: String?
    var iconFileName: String?
    var installedAt: Date
    var updatedAt: Date
    var lastLaunchedAt: Date?
    var activeDataProfileID: UUID?
    var dataProfiles: [ContainerDataProfile]
    var configuration: ContainerAppConfiguration
    var patchReport: ContainerPatchReport?
    var signingStamp: ContainerSigningStamp?

    var bundleURL: URL? {
        ContainerStorage.appBundleURL(folderName: folderName)
    }

    var executableURL: URL? {
        bundleURL?.appendingPathComponent(executableName)
    }

    var activeDataProfile: ContainerDataProfile? {
        if let activeID = activeDataProfileID,
           let match = dataProfiles.first(where: { $0.id == activeID }) {
            return match
        }
        return dataProfiles.first
    }

    var isPatchedForContainer: Bool {
        guard let report = patchReport else { return false }
        return report.mainExecutableConvertedToDylib && report.pageZeroShrunk
    }

    func needsResigning(
        certificateSHA256: String,
        currentBinaryHash: String,
        currentTweaksHash: String
    ) -> Bool {
        if configuration.signingMode == .jitBypass {
            return false
        }
        guard let stamp = signingStamp else { return true }
        return stamp.signingMode != configuration.signingMode
            || (stamp.signatureFormatVersion ?? 1) < ContainerSigningStamp.currentFormatVersion
            || stamp.certificateSHA256 != certificateSHA256
            || stamp.binaryTreeSHA256 != currentBinaryHash
            || stamp.tweaksSHA256 != currentTweaksHash
    }
}

/// Compact per-app manifest written to `Documents/Applications/<App>.app/SideCoveContainerInfo.plist`
/// so apps remain self-describing even if `container-state.json` is rebuilt or moved between devices.
nonisolated struct ContainerAppDiskManifest: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var appID: UUID
    var bundleIdentifier: String
    var displayName: String
    var activeDataProfileID: UUID?
    var dataProfiles: [ContainerDataProfile]
    var configuration: ContainerAppConfiguration
    var patchReport: ContainerPatchReport?
    var signingStamp: ContainerSigningStamp?

    static func write(_ manifest: ContainerAppDiskManifest, toAppBundle appBundleURL: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(manifest)
        let manifestURL = ContainerStorage.appManifestURL(forAppBundle: appBundleURL)
        try data.write(to: manifestURL, options: .atomic)
    }

    static func read(fromAppBundle appBundleURL: URL) -> ContainerAppDiskManifest? {
        let manifestURL = ContainerStorage.appManifestURL(forAppBundle: appBundleURL)
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? PropertyListDecoder().decode(ContainerAppDiskManifest.self, from: data)
    }
}

// MARK: - Tweaks

nonisolated enum ContainerTweakKind: String, Codable, Hashable, Sendable {
    case dylib
    case framework
}

nonisolated struct ContainerTweakItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    /// Relative path under `Documents/Tweaks/`, e.g. `Global/MyTweak.dylib` or `com.example.app/Hook.dylib`.
    var relativePath: String
    var folderName: String
    var kind: ContainerTweakKind
    var isEnabled: Bool
    var sha256: String
    var signedCertificateSHA256: String?
    var addedAt: Date

    var fileURL: URL? {
        ContainerStorage.tweaksURL?.appendingPathComponent(relativePath)
    }

    var isGlobal: Bool {
        folderName.caseInsensitiveCompare(ContainerStorage.globalTweaksFolderName) == .orderedSame
    }
}

// MARK: - Launch Ticket & Crash-Loop Guard

nonisolated struct ContainerLaunchTicket: Codable, Hashable, Sendable {
    let launchID: UUID
    let appID: UUID
    let appName: String
    let appFolderName: String
    let bundleIdentifier: String
    let dataProfileID: UUID
    let dataProfileFolderName: String
    let requestedAt: Date
    var launchURLString: String?
    var didStartExecution: Bool
    var didCompleteBootstrap: Bool
    /// Optional Mode 2 JIT launch parameters snapshotted before cold-boot handoff.
    var enableJIT: Bool? = nil
    var jitScriptName: String? = nil
    var jitScriptSource: String? = nil
    var jitTXMOverride: TXMOverrideMode? = nil
    var jitDeviceAddress: String? = nil
    var jitRSDPort: UInt16? = nil
    var jitHostName: String? = nil
    /// Guest Mach-O SDK and minimum OS versions snapshotted for cold-boot SDK compatibility hooks.
    var guestSDKVersion: UInt32? = nil
    var guestMinOSVersion: UInt32? = nil
}

nonisolated struct ContainerCrashRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let appID: UUID
    let appName: String
    let bundleIdentifier: String
    let occurredAt: Date
    let reason: String
    let consecutiveFailures: Int
}

// MARK: - Async Operation Progress

nonisolated struct ContainerOperationProgress: Sendable {
    let stage: String
    let detail: String
    let fractionCompleted: Double?
}
