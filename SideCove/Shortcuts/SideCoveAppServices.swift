//
//  SideCoveAppServices.swift
//  SideCove
//

import Darwin
import Foundation
import SideCoveJITCore
import Zsign

/// Shared singleton owning SideCove's primary observable stores so SwiftUI views and
/// App Intents always operate on the same live state.
///
/// IMPORTANT: Do NOT access `SideCoveAppServices.shared` while `ContainerRuntimeHooks.isActive`
/// is true. When a containerized guest app is running, `Bundle.main`, `FileManager`,
/// `UserDefaults`, and Keychain are redirected to the guest sandbox; intents running in guest
/// mode must use the host-safe helpers in `ContainerShortcutCatalog` and `PendingShortcutActionStore`.
@MainActor
final class SideCoveAppServices {
    static let shared = SideCoveAppServices()

    let sourceStore: AltSourceStore
    let signingStore: SigningStore
    let tunnelVPNMonitor: TunnelVPNMonitor
    let pairingStore: RPPairingStore
    let installCoordinator: AppInstallCoordinator
    let containerStore: ContainerStore
    let jitCoordinator: JITCoordinator

    private init() {
        ContainerStorage.ensureDirectoryStructure()
        self.sourceStore = AltSourceStore()
        self.signingStore = SigningStore()
        self.tunnelVPNMonitor = TunnelVPNMonitor()
        self.pairingStore = RPPairingStore()
        self.installCoordinator = AppInstallCoordinator()
        self.containerStore = ContainerStore()
        self.jitCoordinator = JITCoordinator()
    }
}

// MARK: - Pending Shortcut Handoff (Guest Mode -> Clean Host App)

/// Describes an action handed off from a running container guest process to a fresh boot
/// of the main SideCove app when full host services (signing, patching, Keychain) are required.
nonisolated enum PendingShortcutAction: Codable, Hashable, Sendable {
    case launchContainerApp(appID: UUID, overrideEnableJIT: Bool?)
}

/// Host-safe persistence for `PendingShortcutAction` inside SideCove's internal container directory.
nonisolated enum PendingShortcutActionStore {
    private static let fileName = "pending-shortcut-action.json"

    private static var fileURL: URL? {
        ContainerStorage.internalRootURL?.appendingPathComponent(fileName, isDirectory: false)
    }

    static func save(_ action: PendingShortcutAction) {
        guard let url = fileURL else { return }
        do {
            let parentDir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(action)
            let tempURL = parentDir.appendingPathComponent(".shortcut-tmp-\(UUID().uuidString)")
            try data.write(to: tempURL, options: [])
            if rename(tempURL.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: tempURL)
                try data.write(to: url, options: [])
            }
        } catch {
            // Best-effort handoff persistence
        }
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func consume() -> PendingShortcutAction? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        try? FileManager.default.removeItem(at: url)
        return try? JSONDecoder().decode(PendingShortcutAction.self, from: data)
    }
}

// MARK: - Host-Safe Container Catalog & Relaunch Helpers

/// Host-safe helpers for discovering containerized apps, validating cold-boot readiness,
/// building direct launch tickets, and relaunching SideCove safely from both host mode
/// and active container guest mode.
nonisolated enum ContainerShortcutCatalog {
    private struct PersistedContainerStateSnapshot: Decodable {
        var apps: [ContainerAppRecord]
    }

    static var hostBundleIdentifier: String {
        if let snapshot = ContainerRuntimeHooks.activeContext?.hostSnapshot,
           !snapshot.hostBundleIdentifier.isEmpty {
            return snapshot.hostBundleIdentifier
        }
        return Bundle.main.bundleIdentifier ?? "com.bertonicsoftwares.SideCove"
    }

    static var hostBundleURL: URL? {
        if let snapshot = ContainerRuntimeHooks.activeContext?.hostSnapshot {
            return snapshot.hostBundleURL
        }
        return Bundle.main.bundleURL
    }

    /// Host-safe `Library/Application Support/SideCove` directory that bypasses guest hooks.
    static var hostApplicationSupportURL: URL? {
        guard let hostHome = ContainerStorage.hostHomeURL else { return nil }
        return hostHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("SideCove", isDirectory: true)
    }

    /// Loads all installed container apps directly from host storage without relying on
    /// `SideCoveAppServices` (safe while a guest app is running).
    static func loadContainerApps() -> [ContainerAppRecord] {
        var persistedApps: [ContainerAppRecord] = []
        if let stateURL = ContainerStorage.stateFileURL,
           let data = try? Data(contentsOf: stateURL),
           let decoded = try? JSONDecoder().decode(PersistedContainerStateSnapshot.self, from: data) {
            persistedApps = decoded.apps
        }
        return ContainerInstaller.discoverAppsOnDisk(existingRecords: persistedApps)
    }

    /// Returns `true` if `app` is already patched and signed on disk so it can cold-boot
    /// directly in a single relaunch hop without first booting the main SideCove UI.
    static func isReadyForDirectColdBoot(_ app: ContainerAppRecord) -> Bool {
        guard let executableURL = app.executableURL,
              FileManager.default.fileExists(atPath: executableURL.path) else {
            return false
        }

        guard let inspection = try? ContainerMachOPatcher.inspect(binaryURL: executableURL),
              !inspection.isEncrypted,
              inspection.isAlreadyContainerPatched,
              inspection.hasIdDylib else {
            return false
        }

        if app.configuration.signingMode == .jitBypass {
            return true
        }

        guard let stamp = app.signingStamp else {
            return false
        }
        return (stamp.signatureFormatVersion ?? 1) >= ContainerSigningStamp.currentFormatVersion
    }

    /// Constructs a `ContainerLaunchTicket` directly from on-disk metadata for 1-hop switching
    /// while a different guest app is already occupying the SideCove process.
    static func makeDirectLaunchTicket(
        for app: ContainerAppRecord,
        overrideEnableJIT: Bool? = nil
    ) throws -> ContainerLaunchTicket {
        let profile = app.activeDataProfile ?? ContainerDataProfile.makeDefault()
        guard let profileRoot = profile.rootURL else {
            throw ContainerError.workspaceUnavailable
        }
        try ContainerStorage.ensureDataProfileSandbox(at: profileRoot)
        for groupID in app.appGroupIdentifiers {
            _ = try ContainerStorage.ensureAppGroupSandbox(groupIdentifier: groupID)
        }

        let shouldEnableJIT = overrideEnableJIT
            ?? (app.configuration.enableJITOnLaunch || app.configuration.signingMode == .jitBypass)

        var jitScriptName: String?
        var jitScriptSource: String?
        if shouldEnableJIT {
            let requestedName = app.configuration.jitScriptName ?? "universal.js"
            if let bundled = JITScriptSelection.fromBundledName(requestedName) {
                jitScriptName = bundled.displayName
            } else if let scriptsDir = hostApplicationSupportURL?.appendingPathComponent("JITScripts", isDirectory: true) {
                let candidate = scriptsDir.appendingPathComponent(requestedName, isDirectory: false)
                if let text = try? String(contentsOf: candidate, encoding: .utf8),
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    jitScriptName = candidate.lastPathComponent
                    jitScriptSource = text
                } else {
                    jitScriptName = JITScriptSelection.universal.displayName
                }
            } else {
                jitScriptName = JITScriptSelection.universal.displayName
            }
        }

        return ContainerLaunchTicket(
            launchID: UUID(),
            appID: app.id,
            appName: app.displayName,
            appFolderName: app.folderName,
            bundleIdentifier: app.bundleIdentifier,
            dataProfileID: profile.id,
            dataProfileFolderName: profile.folderName,
            requestedAt: Date(),
            launchURLString: nil,
            didStartExecution: false,
            didCompleteBootstrap: false,
            enableJIT: shouldEnableJIT ? true : nil,
            jitScriptName: shouldEnableJIT ? jitScriptName : nil,
            jitScriptSource: shouldEnableJIT ? jitScriptSource : nil,
            jitTXMOverride: shouldEnableJIT ? app.configuration.jitTXMOverride : nil,
            jitDeviceAddress: nil,
            jitRSDPort: nil,
            jitHostName: nil
        )
    }

    /// Schedules a LaunchServices self-relaunch + process termination slightly after returning
    /// from an `AppIntent.perform()` call so AppIntents finishes delivering its XPC response
    /// cleanly to Apple Shortcuts before the process restarts.
    static func scheduleHostRelaunch(delay: TimeInterval = 0.18) {
        let bundleID = hostBundleIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            Zsign.relaunchSelfForContainerGuest(bundleIdentifier: bundleID)
        }
    }
}

// MARK: - Persisted JIT App Cache for Shortcuts Dropdown

nonisolated struct CachedJITAppRecord: Codable, Hashable, Sendable {
    let bundleIdentifier: String
    let displayName: String
    let version: String?
    let iconFileName: String?
}

/// Persists recently discovered debuggable apps and their icons in host Application Support
/// so the "Enable JIT" Shortcuts dropdown stays populated even when the loopback VPN is off.
nonisolated enum JITAppShortcutCache {
    private static let cacheFileName = "jit-apps-cache.json"
    private static let iconsFolderName = "JITAppIcons"

    private static var cacheFileURL: URL? {
        ContainerShortcutCatalog.hostApplicationSupportURL?
            .appendingPathComponent(cacheFileName, isDirectory: false)
    }

    private static var iconsDirectoryURL: URL? {
        ContainerShortcutCatalog.hostApplicationSupportURL?
            .appendingPathComponent(iconsFolderName, isDirectory: true)
    }

    static func save(apps: [JITDebuggableApp]) {
        guard let cacheURL = cacheFileURL,
              let iconsDir = iconsDirectoryURL else { return }

        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: iconsDir,
                withIntermediateDirectories: true
            )

            var records: [CachedJITAppRecord] = []
            records.reserveCapacity(apps.count)

            for app in apps {
                var savedIconName: String?
                let safeName = sanitizedFilename(for: app.bundleIdentifier) + ".png"
                let iconURL = iconsDir.appendingPathComponent(safeName, isDirectory: false)

                if let iconData = app.iconPNGData, !iconData.isEmpty {
                    try? iconData.write(to: iconURL, options: .atomic)
                    savedIconName = safeName
                } else if FileManager.default.fileExists(atPath: iconURL.path) {
                    savedIconName = safeName
                }

                records.append(
                    CachedJITAppRecord(
                        bundleIdentifier: app.bundleIdentifier,
                        displayName: app.displayName,
                        version: app.version,
                        iconFileName: savedIconName
                    )
                )
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(records)
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            // Best-effort cache write
        }
    }

    static func load() -> [CachedJITAppRecord] {
        guard let cacheURL = cacheFileURL,
              let data = try? Data(contentsOf: cacheURL),
              let records = try? JSONDecoder().decode([CachedJITAppRecord].self, from: data) else {
            return []
        }
        return records
    }

    static func iconData(for bundleIdentifier: String) -> Data? {
        guard let iconsDir = iconsDirectoryURL else { return nil }
        let safeName = sanitizedFilename(for: bundleIdentifier) + ".png"
        let iconURL = iconsDir.appendingPathComponent(safeName, isDirectory: false)
        return try? Data(contentsOf: iconURL)
    }

    private static func sanitizedFilename(for bundleID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return bundleID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.reduce(into: "") { $0.append($1) }
    }
}
