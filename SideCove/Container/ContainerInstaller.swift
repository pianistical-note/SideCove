//
//  ContainerInstaller.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import UIKit
import ZIPFoundation

// MARK: - Container App & Tweak Installer / Disk Scanner

/// Unpacks `.ipa` archives into `On My iPhone/SideCove/Applications/`, patches Mach-O binaries,
/// initializes isolated data profiles, and discovers user-dropped `.app` bundles and tweaks.
nonisolated enum ContainerInstaller {
    /// Installs a new containerized app from an `.ipa`, or updates an existing app in-place while
    /// preserving all of its `ContainerDataProfile` sandboxes and user configuration.
    static func installIPA(
        from ipaURL: URL,
        configuration: ContainerAppConfiguration = .default,
        existingRecord: ContainerAppRecord? = nil,
        existingApps: [ContainerAppRecord] = [],
        sourceName: String? = nil,
        fallbackIconURL: URL? = nil,
        stripPlugIns: Bool = true,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)? = nil
    ) async throws -> ContainerAppRecord {
        guard ContainerStorage.ensureDirectoryStructure(),
              let applicationsDir = ContainerStorage.applicationsURL else {
            throw ContainerError.workspaceUnavailable
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SideCoveSigning", isDirectory: true)
            .appendingPathComponent("ContainerInstall-\(UUID().uuidString)", isDirectory: true)
        let extractDir = stagingDir.appendingPathComponent("Extracted", isDirectory: true)

        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        // 1. Unzip IPA in staging workspace (atomic on failure)
        onProgress?(ContainerOperationProgress(
            stage: "Extracting IPA",
            detail: "Unpacking \(ipaURL.lastPathComponent)…",
            fractionCompleted: 0.15
        ))

        let didAccess = ipaURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { ipaURL.stopAccessingSecurityScopedResource() }
        }

        do {
            try FileManager.default.unzipItem(at: ipaURL, to: extractDir)
        } catch {
            throw ContainerError.invalidAppBundle("Could not extract archive: \(error.localizedDescription)")
        }

        let payloadDir = extractDir.appendingPathComponent("Payload", isDirectory: true)
        let payloadItems = (try? FileManager.default.contentsOfDirectory(
            at: payloadDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        guard let stagedAppURL = payloadItems.first(where: { $0.pathExtension.lowercased() == "app" }) else {
            throw ContainerError.invalidAppBundle("No .app bundle found inside Payload/.")
        }

        // 2. Parse Info.plist & entitlements before mutating binary
        onProgress?(ContainerOperationProgress(
            stage: "Inspecting Bundle",
            detail: "Reading metadata and entitlements…",
            fractionCompleted: 0.35
        ))

        let metadata = try parseBundleMetadata(at: stagedAppURL)
        let stagedExecURL = stagedAppURL.appendingPathComponent(metadata.executableName)
        guard FileManager.default.fileExists(atPath: stagedExecURL.path) else {
            throw ContainerError.missingExecutable(metadata.executableName)
        }

        let inspection = try ContainerMachOPatcher.inspect(binaryURL: stagedExecURL)
        if inspection.isEncrypted {
            throw ContainerError.encryptedBinary(metadata.executableName)
        }

        // 3. Remove incompatible extensions / Watch apps / stale signatures
        if stripPlugIns {
            for removable in ["PlugIns", "Watch", "WatchKit"] {
                let target = stagedAppURL.appendingPathComponent(removable, isDirectory: true)
                if FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.removeItem(at: target)
                }
            }
        }
        let staleCodeSig = stagedAppURL.appendingPathComponent("_CodeSignature", isDirectory: true)
        if FileManager.default.fileExists(atPath: staleCodeSig.path) {
            try? FileManager.default.removeItem(at: staleCodeSig)
        }

        // 4. Patch guest Mach-O executable and embedded frameworks
        onProgress?(ContainerOperationProgress(
            stage: "Patching Mach-O",
            detail: "Converting \(metadata.executableName) for container execution…",
            fractionCompleted: 0.55
        ))

        let patchReport = try ContainerMachOPatcher.patchAppBundle(
            at: stagedAppURL,
            executableName: metadata.executableName
        )

        // 5. Determine target folder under Documents/Applications/
        let resolvedExisting = existingRecord
            ?? existingApps.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(metadata.bundleIdentifier) == .orderedSame })
        let appID = resolvedExisting?.id ?? UUID()
        let folderName = resolvedExisting?.folderName ?? makeUniqueAppFolderName(
            bundleIdentifier: metadata.bundleIdentifier,
            applicationsDir: applicationsDir
        )
        let destinationURL = applicationsDir.appendingPathComponent(folderName, isDirectory: true)

        onProgress?(ContainerOperationProgress(
            stage: "Installing to Container",
            detail: "Moving \(metadata.displayName) into On My iPhone/SideCove/Applications…",
            fractionCompleted: 0.78
        ))

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: stagedAppURL, to: destinationURL)

        // 6. Initialize or preserve Data Profiles & App Group containers.
        //    When updating an existing app in-place, clear volatile version-dependent caches
        //    (`Library/Caches`, `Library/Saved Application State`, non-symlink `tmp`, and App Group
        //    `Library/Caches`) while preserving all user data, logins, preferences, cookies, and Keychain.
        let isUpdatingExistingApp = (resolvedExisting != nil)
        var profiles = resolvedExisting?.dataProfiles ?? []
        if profiles.isEmpty {
            profiles = [ContainerDataProfile.makeDefault()]
        }
        let activeProfileID = resolvedExisting?.activeDataProfileID ?? profiles.first?.id

        for profile in profiles {
            if let rootURL = profile.rootURL {
                if isUpdatingExistingApp {
                    ContainerStorage.clearEphemeralCaches(at: rootURL)
                }
                try ContainerStorage.ensureDataProfileSandbox(at: rootURL)
            }
        }
        let allAppGroups = Set((resolvedExisting?.appGroupIdentifiers ?? []) + metadata.appGroupIdentifiers)
        for groupID in allAppGroups {
            if isUpdatingExistingApp {
                ContainerStorage.clearAppGroupCaches(groupIdentifier: groupID)
            }
            if metadata.appGroupIdentifiers.contains(groupID) {
                _ = try ContainerStorage.ensureAppGroupSandbox(groupIdentifier: groupID)
            }
        }

        // 7. Extract and cache app icon in Application Support/SideCove/ContainerIcons/
        var iconFileName = cacheIconIfAvailable(from: destinationURL, appID: appID, infoPlist: metadata.rawInfoPlist)
        if iconFileName == nil, let fallbackIconURL {
            iconFileName = await cacheRemoteIconIfAvailable(from: fallbackIconURL, appID: appID)
        }
        if iconFileName == nil {
            iconFileName = resolvedExisting?.iconFileName
        }

        let now = Date()
        let effectiveConfig = resolvedExisting?.configuration ?? configuration
        let record = ContainerAppRecord(
            id: appID,
            folderName: folderName,
            displayName: metadata.displayName,
            bundleIdentifier: metadata.bundleIdentifier,
            version: metadata.version,
            buildNumber: metadata.buildNumber,
            executableName: metadata.executableName,
            minimumOSVersion: metadata.minimumOSVersion,
            urlSchemes: metadata.urlSchemes,
            appGroupIdentifiers: metadata.appGroupIdentifiers,
            sourceName: sourceName ?? resolvedExisting?.sourceName,
            iconFileName: iconFileName,
            installedAt: resolvedExisting?.installedAt ?? now,
            updatedAt: now,
            lastLaunchedAt: resolvedExisting?.lastLaunchedAt,
            activeDataProfileID: activeProfileID,
            dataProfiles: profiles,
            configuration: effectiveConfig,
            patchReport: patchReport,
            signingStamp: nil
        )

        // 8. Persist per-app self-describing manifest inside the `.app` bundle
        try writeManifest(for: record, at: destinationURL)

        onProgress?(ContainerOperationProgress(
            stage: "Installed",
            detail: "\(record.displayName) is ready in Container.",
            fractionCompleted: 1.0
        ))

        return record
    }

    // MARK: - Disk Discovery (Files App Interop)

    /// Scans `Documents/Applications/*.app` and reconciles against existing records, automatically
    /// picking up `.app` bundles placed manually by the user via the Files app.
    static func discoverAppsOnDisk(existingRecords: [ContainerAppRecord]) -> [ContainerAppRecord] {
        guard let applicationsDir = ContainerStorage.applicationsURL else { return existingRecords }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: applicationsDir,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let existingByFolder = Dictionary(uniqueKeysWithValues: existingRecords.map { ($0.folderName, $0) })
        var discovered: [ContainerAppRecord] = []

        for url in entries where url.pathExtension.lowercased() == "app" {
            let folderName = url.lastPathComponent
            let existing = existingByFolder[folderName]
            if let record = buildRecordFromAppBundle(at: url, existing: existing) {
                discovered.append(record)
            }
        }

        return discovered.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Scans `Documents/Tweaks/` (both `Global/` and per-app subfolders) for `.dylib` and `.framework` tweaks.
    static func discoverTweaksOnDisk(existingTweaks: [ContainerTweakItem]) -> [ContainerTweakItem] {
        guard let tweaksRoot = ContainerStorage.tweaksURL else { return existingTweaks }
        let fm = FileManager.default
        guard let topLevel = try? fm.contentsOfDirectory(
            at: tweaksRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let existingByPath = Dictionary(uniqueKeysWithValues: existingTweaks.map { ($0.relativePath, $0) })
        var found: [ContainerTweakItem] = []

        func inspectItem(_ url: URL, folderName: String) {
            let ext = url.pathExtension.lowercased()
            let kind: ContainerTweakKind
            if ext == "dylib" {
                kind = .dylib
            } else if ext == "framework" {
                kind = .framework
            } else {
                return
            }

            let relativePath = folderName.isEmpty
                ? url.lastPathComponent
                : "\(folderName)/\(url.lastPathComponent)"
            let binaryForHash: URL = {
                if kind == .framework {
                    let candidate = url.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
                    if fm.fileExists(atPath: candidate.path) { return candidate }
                }
                return url
            }()

            let sha256 = (try? ContainerMachOPatcher.sha256OfFile(at: binaryForHash)) ?? ""
            let existing = existingByPath[relativePath]
            let signedCert = (existing?.sha256 == sha256) ? existing?.signedCertificateSHA256 : nil

            found.append(
                ContainerTweakItem(
                    id: existing?.id ?? UUID(),
                    name: url.deletingPathExtension().lastPathComponent,
                    relativePath: relativePath,
                    folderName: folderName.isEmpty ? ContainerStorage.globalTweaksFolderName : folderName,
                    kind: kind,
                    isEnabled: existing?.isEnabled ?? true,
                    sha256: sha256,
                    signedCertificateSHA256: signedCert,
                    addedAt: existing?.addedAt ?? Date()
                )
            )
        }

        for entry in topLevel {
            let ext = entry.pathExtension.lowercased()
            if ext == "dylib" || ext == "framework" {
                inspectItem(entry, folderName: "")
            } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let folderName = entry.lastPathComponent
                let children = (try? fm.contentsOfDirectory(
                    at: entry,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                for child in children {
                    inspectItem(child, folderName: folderName)
                }
            }
        }

        return found.sorted { $0.relativePath.localizedCaseInsensitiveCompare($1.relativePath) == .orderedAscending }
    }

    /// Imports a user-selected `.dylib` or `.framework` into `Documents/Tweaks/<folderName>/`.
    static func importTweak(
        from sourceURL: URL,
        folderName: String = ContainerStorage.globalTweaksFolderName
    ) throws -> ContainerTweakItem {
        let ext = sourceURL.pathExtension.lowercased()
        guard ext == "dylib" || ext == "framework" else {
            throw ContainerError.tweakImportFailed("Only .dylib and .framework tweaks are supported.")
        }

        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
        }

        guard ContainerStorage.ensureDirectoryStructure(),
              let targetFolder = ContainerStorage.tweakFolderURL(named: folderName) else {
            throw ContainerError.workspaceUnavailable
        }

        try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        let destination = targetFolder.appendingPathComponent(sourceURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destination)

        let kind: ContainerTweakKind = (ext == "framework") ? .framework : .dylib
        let hashTarget: URL = (kind == .framework)
            ? destination.appendingPathComponent(destination.deletingPathExtension().lastPathComponent)
            : destination
        let sha256 = (try? ContainerMachOPatcher.sha256OfFile(at: hashTarget)) ?? ""
        let sanitizedFolder = ContainerStorage.sanitizeFolderComponent(folderName)

        return ContainerTweakItem(
            id: UUID(),
            name: destination.deletingPathExtension().lastPathComponent,
            relativePath: "\(sanitizedFolder)/\(destination.lastPathComponent)",
            folderName: sanitizedFolder,
            kind: kind,
            isEnabled: true,
            sha256: sha256,
            signedCertificateSHA256: nil,
            addedAt: Date()
        )
    }

    // MARK: - Profile & Manifest Helpers

    static func cloneDataProfile(
        from sourceProfile: ContainerDataProfile,
        newName: String
    ) throws -> ContainerDataProfile {
        guard let sourceRoot = sourceProfile.rootURL else {
            throw ContainerError.workspaceUnavailable
        }
        let newProfile = ContainerDataProfile.makeDefault(name: newName)
        guard let destRoot = newProfile.rootURL else {
            throw ContainerError.workspaceUnavailable
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: sourceRoot.path) {
            try fm.copyItem(at: sourceRoot, to: destRoot)
        } else {
            try ContainerStorage.ensureDataProfileSandbox(at: destRoot)
        }
        return newProfile
    }

    static func deleteDataProfile(_ profile: ContainerDataProfile) {
        if let rootURL = profile.rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
        ContainerKeychainBridge.purgeKeychainItems(for: profile)
    }

    static func writeManifest(for record: ContainerAppRecord, at appBundleURL: URL) throws {
        let manifest = ContainerAppDiskManifest(
            appID: record.id,
            bundleIdentifier: record.bundleIdentifier,
            displayName: record.displayName,
            activeDataProfileID: record.activeDataProfileID,
            dataProfiles: record.dataProfiles,
            configuration: record.configuration,
            patchReport: record.patchReport,
            signingStamp: record.signingStamp
        )
        try ContainerAppDiskManifest.write(manifest, toAppBundle: appBundleURL)
    }

    // MARK: - Private Bundle Parsing Helpers

    private struct ParsedBundleMetadata {
        let displayName: String
        let bundleIdentifier: String
        let version: String
        let buildNumber: String
        let executableName: String
        let minimumOSVersion: String?
        let urlSchemes: [String]
        let appGroupIdentifiers: [String]
        let rawInfoPlist: [String: Any]
    }

    private static func parseBundleMetadata(at appBundleURL: URL) throws -> ParsedBundleMetadata {
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw ContainerError.invalidAppBundle("Missing or unreadable Info.plist in \(appBundleURL.lastPathComponent).")
        }

        let bundleID = (plist["CFBundleIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bundleIdentifier = bundleID, !bundleIdentifier.isEmpty else {
            throw ContainerError.invalidAppBundle("Info.plist is missing CFBundleIdentifier.")
        }

        let displayName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? appBundleURL.deletingPathExtension().lastPathComponent
        let version = (plist["CFBundleShortVersionString"] as? String) ?? "1.0"
        let buildNumber = (plist["CFBundleVersion"] as? String) ?? "1"
        let executableName = (plist["CFBundleExecutable"] as? String)
            ?? appBundleURL.deletingPathExtension().lastPathComponent
        let minOS = plist["MinimumOSVersion"] as? String

        var urlSchemes: [String] = []
        if let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] {
            for entry in urlTypes {
                if let schemes = entry["CFBundleURLSchemes"] as? [String] {
                    urlSchemes.append(contentsOf: schemes)
                }
            }
        }

        var appGroups = Set<String>()
        let execURL = appBundleURL.appendingPathComponent(executableName)
        if let rawEnts = MachOEntitlementParser.extractEntitlementsPlist(from: execURL),
           let ents = try? PropertyListSerialization.propertyList(from: rawEnts, options: [], format: nil) as? [String: Any],
           let groups = ents["com.apple.security.application-groups"] as? [String] {
            appGroups.formUnion(groups)
        }
        let provisionURL = appBundleURL.appendingPathComponent("embedded.mobileprovision")
        if let provisionData = try? Data(contentsOf: provisionURL),
           let rawProvEnts = IPAPackageManager.extractEntitlementsFromProvision(provisionData),
           let provEnts = try? PropertyListSerialization.propertyList(from: rawProvEnts, options: [], format: nil) as? [String: Any],
           let groups = provEnts["com.apple.security.application-groups"] as? [String] {
            appGroups.formUnion(groups)
        }

        return ParsedBundleMetadata(
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            version: version,
            buildNumber: buildNumber,
            executableName: executableName,
            minimumOSVersion: minOS,
            urlSchemes: Array(Set(urlSchemes)).sorted(),
            appGroupIdentifiers: Array(appGroups).sorted(),
            rawInfoPlist: plist
        )
    }

    static func buildRecordFromAppBundle(
        at appBundleURL: URL,
        existing: ContainerAppRecord?,
        cacheIcon: Bool = true
    ) -> ContainerAppRecord? {
        guard let metadata = try? parseBundleMetadata(at: appBundleURL) else { return nil }
        let manifest = ContainerAppDiskManifest.read(fromAppBundle: appBundleURL)

        let appID = existing?.id ?? manifest?.appID ?? UUID()
        var profiles = existing?.dataProfiles ?? manifest?.dataProfiles ?? []
        if profiles.isEmpty {
            let defaultProfile = ContainerDataProfile.makeDefault()
            if let root = defaultProfile.rootURL {
                try? ContainerStorage.ensureDataProfileSandbox(at: root)
            }
            profiles = [defaultProfile]
        }

        let iconFileName = existing?.iconFileName
            ?? (cacheIcon ? cacheIconIfAvailable(from: appBundleURL, appID: appID, infoPlist: metadata.rawInfoPlist) : nil)

        let values = try? appBundleURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let now = Date()

        return ContainerAppRecord(
            id: appID,
            folderName: appBundleURL.lastPathComponent,
            displayName: manifest?.displayName ?? metadata.displayName,
            bundleIdentifier: metadata.bundleIdentifier,
            version: metadata.version,
            buildNumber: metadata.buildNumber,
            executableName: metadata.executableName,
            minimumOSVersion: metadata.minimumOSVersion,
            urlSchemes: metadata.urlSchemes,
            appGroupIdentifiers: metadata.appGroupIdentifiers,
            sourceName: existing?.sourceName,
            iconFileName: iconFileName,
            installedAt: existing?.installedAt ?? values?.creationDate ?? now,
            updatedAt: existing?.updatedAt ?? values?.contentModificationDate ?? now,
            lastLaunchedAt: existing?.lastLaunchedAt,
            activeDataProfileID: existing?.activeDataProfileID ?? manifest?.activeDataProfileID ?? profiles.first?.id,
            dataProfiles: profiles,
            configuration: existing?.configuration ?? manifest?.configuration ?? .default,
            patchReport: existing?.patchReport ?? manifest?.patchReport,
            signingStamp: existing?.signingStamp ?? manifest?.signingStamp
        )
    }

    private static func makeUniqueAppFolderName(bundleIdentifier: String, applicationsDir: URL) -> String {
        let base = ContainerStorage.sanitizeFolderComponent(bundleIdentifier)
        let preferred = "\(base).app"
        let fm = FileManager.default
        if !fm.fileExists(atPath: applicationsDir.appendingPathComponent(preferred).path) {
            return preferred
        }
        return "\(base)-\(UUID().uuidString.prefix(8)).app"
    }

    private static func cacheIconIfAvailable(
        from appBundleURL: URL,
        appID: UUID,
        infoPlist: [String: Any]
    ) -> String? {
        guard let iconData = extractBestIconPNG(from: appBundleURL, infoPlist: infoPlist),
              let iconsDir = ContainerStorage.containerIconsURL,
              let destURL = ContainerStorage.iconFileURL(for: appID) else {
            return nil
        }
        do {
            try FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
            try iconData.write(to: destURL, options: .atomic)
            return destURL.lastPathComponent
        } catch {
            return nil
        }
    }

    private static func cacheRemoteIconIfAvailable(
        from remoteURL: URL,
        appID: UUID
    ) async -> String? {
        guard let iconsDir = ContainerStorage.containerIconsURL,
              let destURL = ContainerStorage.iconFileURL(for: appID) else {
            return nil
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: remoteURL)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard let image = UIImage(data: data),
                  let pngData = image.pngData() else {
                return nil
            }
            try FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
            try pngData.write(to: destURL, options: .atomic)
            return destURL.lastPathComponent
        } catch {
            return nil
        }
    }

    private static func extractBestIconPNG(from appBundleURL: URL, infoPlist: [String: Any]) -> Data? {
        var candidateNames: [String] = []
        if let iconsDict = infoPlist["CFBundleIcons"] as? [String: Any],
           let primary = iconsDict["CFBundlePrimaryIcon"] as? [String: Any] {
            if let files = primary["CFBundleIconFiles"] as? [String] {
                candidateNames.append(contentsOf: files.reversed())
            }
            if let iconName = primary["CFBundleIconName"] as? String {
                candidateNames.append(iconName)
            }
        }
        if let legacyFiles = infoPlist["CFBundleIconFiles"] as? [String] {
            candidateNames.append(contentsOf: legacyFiles.reversed())
        }

        let fm = FileManager.default
        let topFiles = (try? fm.contentsOfDirectory(at: appBundleURL, includingPropertiesForKeys: nil)) ?? []
        let pngFiles = topFiles.filter { $0.pathExtension.lowercased() == "png" }

        for name in candidateNames {
            let matching = pngFiles
                .filter { $0.lastPathComponent.hasPrefix(name) }
                .sorted { $0.lastPathComponent.count > $1.lastPathComponent.count }
            for file in matching {
                if let image = UIImage(contentsOfFile: file.path),
                   let png = image.pngData() {
                    return png
                }
            }
        }

        // Fallback: largest AppIcon*.png in bundle root
        let fallbackIcons = pngFiles
            .filter { $0.lastPathComponent.localizedCaseInsensitiveContains("appicon") }
            .sorted {
                let s0 = (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let s1 = (try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return s0 > s1
            }
        for file in fallbackIcons {
            if let image = UIImage(contentsOfFile: file.path),
               let png = image.pngData() {
                return png
            }
        }
        return nil
    }
}
