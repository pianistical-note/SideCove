//
//  IPAPackageManager.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import MachO
import UIKit
import ZIPFoundation

// MARK: - IPA Inspection & Customization Models

nonisolated enum ExtensionHandlingMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case onlyRegisterMainBundle = "onlyRegisterMainBundle"
    case keepAppExtensions = "keepAppExtensions"
    case removeExtensions = "removeExtensions"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onlyRegisterMainBundle:
            return "Only Register Main Bundle"
        case .keepAppExtensions:
            return "Keep App Extensions"
        case .removeExtensions:
            return "Remove Extensions"
        }
    }

    var shortTitle: String {
        switch self {
        case .onlyRegisterMainBundle:
            return "Main Bundle Only"
        case .keepAppExtensions:
            return "Keep Extensions"
        case .removeExtensions:
            return "Remove"
        }
    }

    var description: String {
        switch self {
        case .onlyRegisterMainBundle:
            return "Keeps all app extensions and signs them with the main bundle's App ID & provisioning profile (uses only 1 of 10 App IDs, like SideStore)."
        case .keepAppExtensions:
            return "Keeps all app extensions, rewrites their bundle IDs under the main App ID, and registers a separate App ID & profile for each extension."
        case .removeExtensions:
            return "Deletes PlugIns, Extensions, and Watch bundles before signing (uses 1 App ID)."
        }
    }
}

nonisolated struct IPAEntitlementEntry: Identifiable, Hashable, Sendable {
    let id: String
    let key: String
    let valueSummary: String
    let sourceLabel: String

    init(key: String, valueSummary: String, sourceLabel: String = "Main App") {
        self.id = "\(sourceLabel)::\(key)"
        self.key = key
        self.valueSummary = valueSummary
        self.sourceLabel = sourceLabel
    }

    var isSpecialEntitlement: Bool {
        key == "get-task-allow"
            || key == "com.apple.developer.kernel.increased-memory-limit"
            || key == "com.apple.developer.kernel.extended-virtual-addressing"
    }
}

nonisolated struct IPAExtensionInfo: Identifiable, Hashable, Sendable {
    let id: String
    let folderName: String
    let relativePath: String
    let displayName: String
    let bundleIdentifier: String
    let extensionPointIdentifier: String?
    let executableName: String?
    let entitlements: [IPAEntitlementEntry]
    let rawEntitlementsPlist: Data?

    /// Short, clean suffix used when rewriting under the main app's bundle identifier.
    func suffix(relativeTo mainBundleID: String) -> String {
        let lowerMain = mainBundleID.lowercased()
        let lowerExt = bundleIdentifier.lowercased()
        if lowerExt.hasPrefix(lowerMain + ".") {
            let suffixStart = bundleIdentifier.index(bundleIdentifier.startIndex, offsetBy: mainBundleID.count + 1)
            let remainder = String(bundleIdentifier[suffixStart...])
            if !remainder.isEmpty {
                return remainder
            }
        }
        if let lastComponent = bundleIdentifier.split(separator: ".").last, !lastComponent.isEmpty {
            return String(lastComponent)
        }
        let cleanFolder = folderName
            .replacingOccurrences(of: ".appex", with: "")
            .replacingOccurrences(of: " ", with: "")
        return cleanFolder.isEmpty ? "extension" : cleanFolder
    }

    var friendlyExtensionKind: String {
        guard let point = extensionPointIdentifier, !point.isEmpty else {
            return "App Extension"
        }
        switch point {
        case "com.apple.widgetkit-extension":
            return "WidgetKit Extension"
        case "com.apple.usernotifications.service":
            return "Notification Service"
        case "com.apple.usernotifications.content-extension":
            return "Notification Content"
        case "com.apple.share-services":
            return "Share Extension"
        case "com.apple.keyboard-service":
            return "Keyboard Extension"
        case "com.apple.intents-service":
            return "Siri Intents Extension"
        case "com.apple.fileprovider-nonui":
            return "File Provider"
        case "com.apple.Safari.web-extension":
            return "Safari Web Extension"
        case "com.apple.networkextension.packet-tunnel":
            return "Packet Tunnel Provider"
        default:
            return point.replacingOccurrences(of: "com.apple.", with: "")
        }
    }
}

nonisolated struct InspectedIPABundle: Sendable {
    let workingDirectory: URL
    let appBundleURL: URL
    let originalAppName: String
    let originalBundleIdentifier: String
    let version: String
    let buildVersion: String?
    let minimumOSVersion: String?
    let executableName: String
    let iconData: Data?
    let extensions: [IPAExtensionInfo]
    let mainEntitlements: [IPAEntitlementEntry]
    let mainEntitlementsPlist: Data?
    let existingProfileName: String?
    let sourceName: String?
    let sourceDownloadURL: String?
    let ipaFileSizeBytes: Int64?

    var allEntitlements: [IPAEntitlementEntry] {
        mainEntitlements + extensions.flatMap(\.entitlements)
    }

    var hasGetTaskAllow: Bool {
        mainEntitlements.contains { $0.key == "get-task-allow" && $0.valueSummary.lowercased() == "true" }
    }

    var hasIncreasedMemoryLimit: Bool {
        mainEntitlements.contains {
            $0.key == "com.apple.developer.kernel.increased-memory-limit" && $0.valueSummary.lowercased() == "true"
        }
    }

    var hasExtendedVirtualAddressing: Bool {
        mainEntitlements.contains {
            $0.key == "com.apple.developer.kernel.extended-virtual-addressing" && $0.valueSummary.lowercased() == "true"
        }
    }
}

nonisolated struct IPACustomizationOptions: Hashable, Sendable {
    var customAppName: String
    var customBundleIdentifier: String
    var customIconPNGData: Data?
    var appendTeamID: Bool
    var extensionHandling: ExtensionHandlingMode
    var addGetTaskAllow: Bool
    var addIncreasedMemoryLimit: Bool
    var addExtendedVirtualAddressing: Bool
    var injectElleKit: Bool = false
    var injectedTweakURLs: [URL] = []

    static func defaults(
        for bundle: InspectedIPABundle,
        isAppleID: Bool,
        injectElleKit: Bool = false
    ) -> IPACustomizationOptions {
        IPACustomizationOptions(
            customAppName: bundle.originalAppName,
            customBundleIdentifier: bundle.originalBundleIdentifier,
            customIconPNGData: nil,
            appendTeamID: isAppleID,
            extensionHandling: isAppleID ? .onlyRegisterMainBundle : .keepAppExtensions,
            addGetTaskAllow: bundle.hasGetTaskAllow || isAppleID,
            addIncreasedMemoryLimit: bundle.hasIncreasedMemoryLimit,
            addExtendedVirtualAddressing: bundle.hasExtendedVirtualAddressing,
            injectElleKit: injectElleKit,
            injectedTweakURLs: []
        )
    }

    func effectiveBundleIdentifier(teamID: String?) -> String {
        let trimmed = customBundleIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        guard appendTeamID,
              let rawTeam = teamID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTeam.isEmpty,
              rawTeam != "—" else {
            return trimmed
        }
        let suffix = ".\(rawTeam)"
        if trimmed.lowercased().hasSuffix(suffix.lowercased()) {
            return trimmed
        }
        return trimmed + suffix
    }

    func rewrittenExtensionBundleID(
        for ext: IPAExtensionInfo,
        originalMainBundleID: String,
        teamID: String?
    ) -> String {
        let effectiveMain = effectiveBundleIdentifier(teamID: teamID)
        switch extensionHandling {
        case .onlyRegisterMainBundle, .keepAppExtensions:
            return "\(effectiveMain).\(ext.suffix(relativeTo: originalMainBundleID))"
        case .removeExtensions:
            return ext.bundleIdentifier
        }
    }

    var enabledSpecialEntitlementKeys: [String] {
        var keys: [String] = []
        if addGetTaskAllow {
            keys.append("get-task-allow")
        }
        if addIncreasedMemoryLimit {
            keys.append("com.apple.developer.kernel.increased-memory-limit")
        }
        if addExtendedVirtualAddressing {
            keys.append("com.apple.developer.kernel.extended-virtual-addressing")
        }
        return keys
    }
}

// MARK: - IPA Errors

nonisolated enum IPAPackageError: LocalizedError, Sendable {
    case missingDownloadURL
    case downloadFailed(String)
    case extractionFailed(String)
    case invalidIPAStructure(String)
    case customizationFailed(String)
    case repackFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingDownloadURL:
            return "This app version does not provide a direct IPA download URL."
        case .downloadFailed(let detail):
            return "Failed to download IPA: \(detail)"
        case .extractionFailed(let detail):
            return "Could not extract IPA archive: \(detail)"
        case .invalidIPAStructure(let detail):
            return "Invalid IPA package: \(detail)"
        case .customizationFailed(let detail):
            return "Failed to customize app bundle: \(detail)"
        case .repackFailed(let detail):
            return "Failed to package signed IPA: \(detail)"
        }
    }
}

// MARK: - IPA Downloader

nonisolated enum IPADownloader {
    struct DownloadProgress: Sendable {
        let bytesWritten: Int64
        let totalBytesExpected: Int64

        var fractionCompleted: Double {
            guard totalBytesExpected > 0 else { return 0 }
            return min(max(Double(bytesWritten) / Double(totalBytesExpected), 0), 1)
        }
    }

    static func downloadIPA(
        from url: URL,
        onProgress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> URL {
        let stagingDir = try IPAPackageManager.makeStagingDirectory(prefix: "Download")
        let destinationURL = stagingDir.appendingPathComponent("downloaded.ipa")

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 900

        let delegate = DownloadSessionDelegate(
            destinationURL: destinationURL,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await delegate.start(using: session, url: url)
        } onCancel: {
            delegate.cancel()
        }
    }

    private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destinationURL: URL
        private let onProgress: @Sendable (DownloadProgress) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var task: URLSessionDownloadTask?
        private var isCancelled = false

        init(destinationURL: URL, onProgress: @escaping @Sendable (DownloadProgress) -> Void) {
            self.destinationURL = destinationURL
            self.onProgress = onProgress
        }

        func start(using session: URLSession, url: URL) async throws -> URL {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if isCancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                continuation = cont
                var request = URLRequest(url: url)
                request.setValue("SideCove/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
                let downloadTask = session.downloadTask(with: request)
                task = downloadTask
                lock.unlock()
                downloadTask.resume()
            }
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let activeTask = task
            lock.unlock()
            activeTask?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            onProgress(DownloadProgress(
                bytesWritten: totalBytesWritten,
                totalBytesExpected: totalBytesExpectedToWrite
            ))
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                finish(with: .failure(IPAPackageError.downloadFailed("Server returned HTTP \(http.statusCode).")))
                return
            }

            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }
                try fm.moveItem(at: location, to: destinationURL)
                finish(with: .success(destinationURL))
            } catch {
                finish(with: .failure(IPAPackageError.downloadFailed(error.localizedDescription)))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let error else { return }
            if (error as NSError).code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(IPAPackageError.downloadFailed(error.localizedDescription)))
            }
        }

        private func finish(with result: Result<URL, Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            task = nil
            lock.unlock()
            cont?.resume(with: result)
        }
    }
}

// MARK: - IPA Unpack, Inspect, Customize, and Repack Engine

nonisolated enum IPAPackageManager {
    static func makeStagingDirectory(prefix: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SideCoveSigning", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func cleanupDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Cleans up any orphaned `HostRefresh-*` staging folders left behind if iOS terminated
    /// SideCove while `installd` was replacing the running host app bundle.
    static func cleanupStaleHostRefreshDirectories() {
        let fm = FileManager.default
        let signingRoot = fm.temporaryDirectory.appendingPathComponent("SideCoveSigning", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: signingRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for item in items where item.lastPathComponent.hasPrefix("HostRefresh-") {
            try? fm.removeItem(at: item)
        }
    }

    /// Copies a security-scoped `.ipa` into a staging workspace so it stays readable after importer dismissal.
    static func copyImportedIPA(from securityScopedURL: URL) throws -> URL {
        let didAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let stagingDir = try makeStagingDirectory(prefix: "Import")
        let dest = stagingDir.appendingPathComponent(securityScopedURL.lastPathComponent.isEmpty ? "imported.ipa" : securityScopedURL.lastPathComponent)
        try FileManager.default.copyItem(at: securityScopedURL, to: dest)
        return dest
    }

    /// Extracts an `.ipa` archive and inspects its `Payload/*.app`, icon, extensions, and Mach-O entitlements.
    static func unpackAndInspect(
        ipaURL: URL,
        sourceName: String? = nil,
        fallbackIconURL: URL? = nil,
        sourceDownloadURL: String? = nil
    ) async throws -> InspectedIPABundle {
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: ipaURL.path)[.size] as? NSNumber)?.int64Value

        let workingDir = try makeStagingDirectory(prefix: "Work")
        let extractDir = workingDir.appendingPathComponent("Extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        do {
            try FileManager.default.unzipItem(at: ipaURL, to: extractDir)
        } catch {
            cleanupDirectory(workingDir)
            throw IPAPackageError.extractionFailed(error.localizedDescription)
        }

        let payloadDir = extractDir.appendingPathComponent("Payload", isDirectory: true)
        guard FileManager.default.fileExists(atPath: payloadDir.path) else {
            cleanupDirectory(workingDir)
            throw IPAPackageError.invalidIPAStructure("Missing Payload directory inside archive.")
        }

        let payloadItems = (try? FileManager.default.contentsOfDirectory(
            at: payloadDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        guard let appBundleURL = payloadItems.first(where: { $0.pathExtension.lowercased() == "app" }) else {
            cleanupDirectory(workingDir)
            throw IPAPackageError.invalidIPAStructure("No .app bundle found inside Payload/.")
        }

        return try await inspectStagedAppBundle(
            workingDir: workingDir,
            appBundleURL: appBundleURL,
            sourceName: sourceName,
            fallbackIconURL: fallbackIconURL,
            sourceDownloadURL: sourceDownloadURL,
            ipaFileSizeBytes: fileSize
        )
    }

    /// Copies the running SideCove host app bundle (`Bundle.main.bundleURL`) into a writable staging workspace
    /// so SideCove can re-sign and refresh itself on-device without importing an `.ipa`.
    static func stageAndInspectHostApp() async throws -> InspectedIPABundle {
        let sourceAppURL = Bundle.main.bundleURL
        guard FileManager.default.fileExists(atPath: sourceAppURL.path) else {
            throw IPAPackageError.invalidIPAStructure("Could not locate SideCove's installed app bundle.")
        }

        let workingDir = try makeStagingDirectory(prefix: "HostRefresh")
        let payloadDir = workingDir
            .appendingPathComponent("Extracted", isDirectory: true)
            .appendingPathComponent("Payload", isDirectory: true)
        let destAppURL = payloadDir.appendingPathComponent(sourceAppURL.lastPathComponent, isDirectory: true)

        do {
            try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)
                try fm.copyItem(at: sourceAppURL, to: destAppURL)
                makeTreeWritable(at: destAppURL)
                let scInfoURL = destAppURL.appendingPathComponent("SC_Info", isDirectory: true)
                if fm.fileExists(atPath: scInfoURL.path) {
                    try? fm.removeItem(at: scInfoURL)
                }
            }.value
        } catch {
            cleanupDirectory(workingDir)
            throw IPAPackageError.extractionFailed("Could not stage SideCove app bundle: \(error.localizedDescription)")
        }

        return try await inspectStagedAppBundle(
            workingDir: workingDir,
            appBundleURL: destAppURL,
            sourceName: "SideCove Host",
            fallbackIconURL: nil,
            sourceDownloadURL: nil,
            ipaFileSizeBytes: nil
        )
    }

    private static func makeTreeWritable(at rootURL: URL) {
        let fm = FileManager.default
        ensureWritable(at: rootURL, isDirectory: true, fm: fm)

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: nil
        ) else {
            return
        }

        for case let itemURL as URL in enumerator {
            guard let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true else {
                continue
            }
            ensureWritable(at: itemURL, isDirectory: values.isDirectory == true, fm: fm)
        }
    }

    private static func ensureWritable(at url: URL, isDirectory: Bool, fm: FileManager) {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let existingMode = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
            return
        }
        let neededBits = isDirectory ? 0o700 : 0o200
        let updatedMode = existingMode | neededBits
        if updatedMode != existingMode {
            try? fm.setAttributes([.posixPermissions: NSNumber(value: updatedMode)], ofItemAtPath: url.path)
        }
    }

    private static func inspectStagedAppBundle(
        workingDir: URL,
        appBundleURL: URL,
        sourceName: String?,
        fallbackIconURL: URL?,
        sourceDownloadURL: String?,
        ipaFileSizeBytes: Int64?
    ) async throws -> InspectedIPABundle {
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        guard let infoData = try? Data(contentsOf: infoPlistURL),
              let infoDict = try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any] else {
            cleanupDirectory(workingDir)
            throw IPAPackageError.invalidIPAStructure("Could not read Info.plist in \(appBundleURL.lastPathComponent).")
        }

        let bundleID = (infoDict["CFBundleIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bundleID.isEmpty else {
            cleanupDirectory(workingDir)
            throw IPAPackageError.invalidIPAStructure("Info.plist is missing CFBundleIdentifier.")
        }

        let displayName = (infoDict["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = (infoDict["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalAppName = [displayName, bundleName]
            .compactMap { $0 }
            .first(where: { !$0.isEmpty }) ?? appBundleURL.deletingPathExtension().lastPathComponent

        let version = (infoDict["CFBundleShortVersionString"] as? String) ?? "1.0"
        let buildVersion = infoDict["CFBundleVersion"] as? String
        let minOS = infoDict["MinimumOSVersion"] as? String
        let executableName = (infoDict["CFBundleExecutable"] as? String) ?? originalAppName

        // Parse main executable entitlements (Mach-O LC_CODE_SIGNATURE -> CSSLOT_ENTITLEMENTS)
        let executableURL = appBundleURL.appendingPathComponent(executableName)
        let mainRawEnts = MachOEntitlementParser.extractEntitlementsPlist(from: executableURL)
        var mainEntitlementEntries = parseEntitlementEntries(from: mainRawEnts, sourceLabel: "Main App")

        // Inspect existing embedded.mobileprovision if present (for profile label & fallback entitlements)
        var existingProfileName: String?
        let embeddedProvisionURL = appBundleURL.appendingPathComponent("embedded.mobileprovision")
        if let provisionData = try? Data(contentsOf: embeddedProvisionURL),
           let parsedProfile = try? CertificateParser.parseMobileProvision(data: provisionData) {
            existingProfileName = parsedProfile.name
            if mainEntitlementEntries.isEmpty,
               let profileEnts = extractEntitlementsFromProvision(provisionData) {
                mainEntitlementEntries = parseEntitlementEntries(from: profileEnts, sourceLabel: "Main App (Profile)")
            }
        }

        // Discover PlugIns/*.appex extensions
        let extensions = discoverExtensions(in: appBundleURL)

        // Extract best app icon from bundle (fallback to remote source icon URL if needed)
        var iconData = extractBestAppIconData(from: appBundleURL, infoPlist: infoDict)
        if iconData == nil, let fallbackIconURL {
            iconData = await fetchFallbackIconData(from: fallbackIconURL)
        }

        return InspectedIPABundle(
            workingDirectory: workingDir,
            appBundleURL: appBundleURL,
            originalAppName: originalAppName,
            originalBundleIdentifier: bundleID,
            version: version,
            buildVersion: buildVersion,
            minimumOSVersion: minOS,
            executableName: executableName,
            iconData: iconData,
            extensions: extensions,
            mainEntitlements: mainEntitlementEntries,
            mainEntitlementsPlist: mainRawEnts,
            existingProfileName: existingProfileName,
            sourceName: sourceName,
            sourceDownloadURL: sourceDownloadURL,
            ipaFileSizeBytes: ipaFileSizeBytes
        )
    }

    /// Applies user customizations (Name, Icon, Bundle ID, Extensions handling) directly to the staged `.app` bundle.
    /// Returns the list of remaining extension bundle identifiers (after any rewriting) so signing can provision them.
    static func applyCustomizations(
        to bundle: InspectedIPABundle,
        options: IPACustomizationOptions,
        teamID: String?
    ) throws -> (effectiveBundleID: String, effectiveAppName: String, remainingExtensions: [(url: URL, bundleID: String, originalInfo: IPAExtensionInfo)]) {
        let fm = FileManager.default
        let appURL = bundle.appBundleURL
        let infoPlistURL = appURL.appendingPathComponent("Info.plist")

        guard let infoData = try? Data(contentsOf: infoPlistURL),
              var infoDict = try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any] else {
            throw IPAPackageError.customizationFailed("Could not read Info.plist.")
        }

        let effectiveAppName = options.customAppName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? bundle.originalAppName
            : options.customAppName.trimmingCharacters(in: .whitespacesAndNewlines)

        let effectiveBundleID = options.effectiveBundleIdentifier(teamID: teamID)
        guard !effectiveBundleID.isEmpty else {
            throw IPAPackageError.customizationFailed("App ID (Bundle Identifier) cannot be empty.")
        }

        infoDict["CFBundleDisplayName"] = effectiveAppName
        infoDict["CFBundleName"] = effectiveAppName
        infoDict["CFBundleIdentifier"] = effectiveBundleID
        infoDict.removeValue(forKey: "UISupportedDevices")

        // Apply custom icon if user selected one
        if let customIconData = options.customIconPNGData,
           let iconImage = UIImage(data: customIconData) {
            try applyCustomIcon(iconImage, to: appURL, infoDict: &infoDict)
        }

        // Write updated main Info.plist
        let updatedInfoData = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .xml, options: 0)
        try updatedInfoData.write(to: infoPlistURL, options: .atomic)

        // Update localized InfoPlist.strings display names if the user changed the App Name
        if effectiveAppName != bundle.originalAppName {
            updateLocalizedDisplayNames(in: appURL, newName: effectiveAppName)
        }

        // Strip stale _CodeSignature from the root bundle and embedded frameworks so Zsign seals cleanly from scratch
        let mainCodeSig = appURL.appendingPathComponent("_CodeSignature")
        if fm.fileExists(atPath: mainCodeSig.path) {
            try? fm.removeItem(at: mainCodeSig)
        }
        let frameworksDir = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        if let frameworks = try? fm.contentsOfDirectory(
            at: frameworksDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for fw in frameworks where fw.pathExtension.lowercased() == "framework" {
                let fwCodeSig = fw.appendingPathComponent("_CodeSignature")
                if fm.fileExists(atPath: fwCodeSig.path) {
                    try? fm.removeItem(at: fwCodeSig)
                }
            }
        }

        // Handle App Extensions (PlugIns / Extensions / Watch)
        var remainingExtensions: [(url: URL, bundleID: String, originalInfo: IPAExtensionInfo)] = []
        let pluginsDir = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        let extensionsDir = appURL.appendingPathComponent("Extensions", isDirectory: true)
        let watchDir = appURL.appendingPathComponent("Watch", isDirectory: true)

        switch options.extensionHandling {
        case .removeExtensions:
            if fm.fileExists(atPath: pluginsDir.path) {
                try? fm.removeItem(at: pluginsDir)
            }
            if fm.fileExists(atPath: extensionsDir.path) {
                try? fm.removeItem(at: extensionsDir)
            }
            if fm.fileExists(atPath: watchDir.path) {
                try? fm.removeItem(at: watchDir)
            }

        case .onlyRegisterMainBundle, .keepAppExtensions:
            for ext in bundle.extensions {
                let extURL = appURL.appendingPathComponent(ext.relativePath, isDirectory: true)
                guard fm.fileExists(atPath: extURL.path) else { continue }

                let extCodeSig = extURL.appendingPathComponent("_CodeSignature")
                if fm.fileExists(atPath: extCodeSig.path) {
                    try? fm.removeItem(at: extCodeSig)
                }

                let targetExtBundleID = options.rewrittenExtensionBundleID(
                    for: ext,
                    originalMainBundleID: bundle.originalBundleIdentifier,
                    teamID: teamID
                )

                // Both `.onlyRegisterMainBundle` (SideStore style) and `.keepAppExtensions` rewrite
                // each extension's Info.plist CFBundleIdentifier under `<effectiveMain>.<suffix>`
                // so iOS installd accepts the .appex as a valid child bundle of the main app.
                let extInfoURL = extURL.appendingPathComponent("Info.plist")
                if let extData = try? Data(contentsOf: extInfoURL),
                   var extPlist = try? PropertyListSerialization.propertyList(from: extData, options: [], format: nil) as? [String: Any] {
                    extPlist["CFBundleIdentifier"] = targetExtBundleID
                    if let companion = extPlist["WKCompanionAppBundleIdentifier"] as? String,
                       companion.contains(bundle.originalBundleIdentifier) {
                        extPlist["WKCompanionAppBundleIdentifier"] = companion.replacingOccurrences(
                            of: bundle.originalBundleIdentifier,
                            with: effectiveBundleID
                        )
                    }
                    if var nsExt = extPlist["NSExtension"] as? [String: Any],
                       var attrs = nsExt["NSExtensionAttributes"] as? [String: Any],
                       let wkApp = attrs["WKAppBundleIdentifier"] as? String,
                       wkApp.contains(bundle.originalBundleIdentifier) {
                        attrs["WKAppBundleIdentifier"] = wkApp.replacingOccurrences(
                            of: bundle.originalBundleIdentifier,
                            with: effectiveBundleID
                        )
                        nsExt["NSExtensionAttributes"] = attrs
                        extPlist["NSExtension"] = nsExt
                    }
                    if let outData = try? PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0) {
                        try? outData.write(to: extInfoURL, options: .atomic)
                    }
                }

                remainingExtensions.append((url: extURL, bundleID: targetExtBundleID, originalInfo: ext))
            }
        }

        return (effectiveBundleID, effectiveAppName, remainingExtensions)
    }

    /// Zips `Extracted/Payload` back into a signed `.ipa` ready for `AFC` / `installation_proxy`.
    static func repackSignedIPA(
        workingDirectory: URL,
        appName: String
    ) throws -> URL {
        let extractDir = workingDirectory.appendingPathComponent("Extracted", isDirectory: true)
        let payloadDir = extractDir.appendingPathComponent("Payload", isDirectory: true)
        guard FileManager.default.fileExists(atPath: payloadDir.path) else {
            throw IPAPackageError.repackFailed("Payload folder missing.")
        }

        let safeName = appName
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        let ipaFileName = (safeName.isEmpty ? "SignedApp" : safeName) + "-signed.ipa"
        let outputURL = workingDirectory.appendingPathComponent(ipaFileName)

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        do {
            try FileManager.default.zipItem(
                at: payloadDir,
                to: outputURL,
                shouldKeepParent: true,
                compressionMethod: .deflate
            )
        } catch {
            throw IPAPackageError.repackFailed(error.localizedDescription)
        }

        return outputURL
    }

    // MARK: - Private Inspection & Icon Helpers

    private static func discoverExtensions(in appBundleURL: URL) -> [IPAExtensionInfo] {
        let extensionDirectories = ["PlugIns", "Extensions"]
        var discovered: [IPAExtensionInfo] = []

        for directoryName in extensionDirectories {
            let dirURL = appBundleURL.appendingPathComponent(directoryName, isDirectory: true)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            let found = items
                .filter { $0.pathExtension.lowercased() == "appex" }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
                .compactMap { extURL -> IPAExtensionInfo? in
                    let infoURL = extURL.appendingPathComponent("Info.plist")
                    guard let data = try? Data(contentsOf: infoURL),
                          let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                          let bundleID = dict["CFBundleIdentifier"] as? String else {
                        return nil
                    }

                    let displayName = (dict["CFBundleDisplayName"] as? String)
                        ?? (dict["CFBundleName"] as? String)
                        ?? extURL.deletingPathExtension().lastPathComponent
                    let nsExt = dict["NSExtension"] as? [String: Any]
                    let extPoint = nsExt?["NSExtensionPointIdentifier"] as? String
                    let exeName = dict["CFBundleExecutable"] as? String

                    var rawEnts: Data?
                    var entEntries: [IPAEntitlementEntry] = []
                    if let exeName {
                        rawEnts = MachOEntitlementParser.extractEntitlementsPlist(
                            from: extURL.appendingPathComponent(exeName)
                        )
                        entEntries = parseEntitlementEntries(from: rawEnts, sourceLabel: displayName)
                    }

                    let relativePath = "\(directoryName)/\(extURL.lastPathComponent)"
                    return IPAExtensionInfo(
                        id: relativePath + "::" + bundleID,
                        folderName: extURL.lastPathComponent,
                        relativePath: relativePath,
                        displayName: displayName,
                        bundleIdentifier: bundleID,
                        extensionPointIdentifier: extPoint,
                        executableName: exeName,
                        entitlements: entEntries,
                        rawEntitlementsPlist: rawEnts
                    )
                }

            discovered.append(contentsOf: found)
        }

        return discovered
    }

    static func parseEntitlementEntries(from plistData: Data?, sourceLabel: String) -> [IPAEntitlementEntry] {
        guard let plistData,
              let dict = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            return []
        }

        return dict.keys.sorted().map { key in
            IPAEntitlementEntry(
                key: key,
                valueSummary: formatEntitlementValue(dict[key]),
                sourceLabel: sourceLabel
            )
        }
    }

    static func formatEntitlementValue(_ value: Any?) -> String {
        switch value {
        case let bool as Bool:
            return bool ? "true" : "false"
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        case let string as String:
            return string
        case let array as [Any]:
            let items = array.map { formatEntitlementValue($0) }
            if items.isEmpty { return "[]" }
            if items.count <= 3 { return items.joined(separator: ", ") }
            return "\(items.prefix(2).joined(separator: ", ")) +\(items.count - 2) more"
        case let dict as [String: Any]:
            return "{\(dict.count) keys}"
        default:
            return String(describing: value ?? "")
        }
    }

    static func extractEntitlementsFromProvision(_ provisionData: Data) -> Data? {
        guard let startRange = provisionData.range(of: Data("<?xml".utf8)),
              let endRange = provisionData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<provisionData.endIndex) else {
            return nil
        }
        let xmlData = provisionData.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
              let ents = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return try? PropertyListSerialization.data(fromPropertyList: ents, format: .xml, options: 0)
    }

    private static func extractBestAppIconData(from appBundleURL: URL, infoPlist: [String: Any]) -> Data? {
        var candidateNames: [String] = []

        func collectIconFiles(from iconsDict: [String: Any]?) {
            guard let iconsDict else { return }
            if let primary = iconsDict["CFBundlePrimaryIcon"] as? [String: Any] {
                if let files = primary["CFBundleIconFiles"] as? [String] {
                    candidateNames.append(contentsOf: files)
                }
                if let iconName = primary["CFBundleIconName"] as? String {
                    candidateNames.append(iconName)
                }
            }
        }

        collectIconFiles(from: infoPlist["CFBundleIcons"] as? [String: Any])
        collectIconFiles(from: infoPlist["CFBundleIcons~ipad"] as? [String: Any])
        if let legacy = infoPlist["CFBundleIconFiles"] as? [String] {
            candidateNames.append(contentsOf: legacy)
        }
        if let legacyFile = infoPlist["CFBundleIconFile"] as? String {
            candidateNames.append(legacyFile)
        }

        let fm = FileManager.default
        let rootFiles = (try? fm.contentsOfDirectory(at: appBundleURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let pngFiles = rootFiles.filter { $0.pathExtension.lowercased() == "png" }

        var matchedURLs: [URL] = []
        for name in candidateNames {
            let cleanBase = name.replacingOccurrences(of: ".png", with: "")
            let matches = pngFiles.filter { url in
                let file = url.deletingPathExtension().lastPathComponent
                return file == cleanBase
                    || file.hasPrefix(cleanBase + "@")
                    || file.hasPrefix(cleanBase + "60")
                    || file.hasPrefix(cleanBase + "76")
                    || file.hasPrefix(cleanBase)
            }
            matchedURLs.append(contentsOf: matches)
        }

        if matchedURLs.isEmpty {
            matchedURLs = pngFiles.filter {
                let lower = $0.lastPathComponent.lowercased()
                return lower.contains("appicon") || lower.hasPrefix("icon")
            }
        }

        // Pick highest resolution decodable PNG (UIImage natively decodes both standard PNG & Apple CgBI PNG!)
        var bestImage: UIImage?
        var bestPixels: CGFloat = 0

        for url in matchedURLs {
            if let data = try? Data(contentsOf: url),
               let img = UIImage(data: data) {
                let pixels = img.size.width * img.scale * img.size.height * img.scale
                if pixels > bestPixels {
                    bestPixels = pixels
                    bestImage = img
                }
            }
        }

        return bestImage?.pngData()
    }

    private static func fetchFallbackIconData(from url: URL) async -> Data? {
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            if let img = UIImage(data: data) {
                return img.pngData()
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func applyCustomIcon(
        _ image: UIImage,
        to appBundleURL: URL,
        infoDict: inout [String: Any]
    ) throws {
        let baseName = "SideCoveCustomIcon60x60"
        let specs: [(fileName: String, pixels: CGFloat)] = [
            ("\(baseName)@2x.png", 120),
            ("\(baseName)@3x.png", 180),
            ("SideCoveCustomIcon76x76@2x~ipad.png", 152)
        ]

        for spec in specs {
            guard let rendered = renderSquareIconPNG(from: image, pixelSize: spec.pixels) else {
                throw IPAPackageError.customizationFailed("Failed to render custom app icon.")
            }
            let outURL = appBundleURL.appendingPathComponent(spec.fileName)
            try rendered.write(to: outURL, options: .atomic)
        }

        infoDict["CFBundleIcons"] = [
            "CFBundlePrimaryIcon": [
                "CFBundleIconFiles": [baseName],
                "UIPrerenderedIcon": true
            ]
        ]
        infoDict["CFBundleIcons~ipad"] = [
            "CFBundlePrimaryIcon": [
                "CFBundleIconFiles": [baseName, "SideCoveCustomIcon76x76"],
                "UIPrerenderedIcon": true
            ]
        ]
        infoDict.removeValue(forKey: "CFBundleIconFiles")
        infoDict.removeValue(forKey: "CFBundleIconFile")
    }

    private static func renderSquareIconPNG(from image: UIImage, pixelSize: CGFloat) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: pixelSize, height: pixelSize), format: format)
        let square = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
            let imgSize = image.size
            guard imgSize.width > 0, imgSize.height > 0 else { return }
            let scale = max(pixelSize / imgSize.width, pixelSize / imgSize.height)
            let drawW = imgSize.width * scale
            let drawH = imgSize.height * scale
            let origin = CGPoint(x: (pixelSize - drawW) / 2, y: (pixelSize - drawH) / 2)
            image.draw(in: CGRect(origin: origin, size: CGSize(width: drawW, height: drawH)))
        }
        return square.pngData()
    }

    private static func updateLocalizedDisplayNames(in appBundleURL: URL, newName: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: appBundleURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return
        }
        for dir in items where dir.pathExtension.lowercased() == "lproj" {
            let stringsURL = dir.appendingPathComponent("InfoPlist.strings")
            guard fm.fileExists(atPath: stringsURL.path),
                  let data = try? Data(contentsOf: stringsURL),
                  var dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                continue
            }
            var modified = false
            if dict["CFBundleDisplayName"] != nil {
                dict["CFBundleDisplayName"] = newName
                modified = true
            }
            if dict["CFBundleName"] != nil {
                dict["CFBundleName"] = newName
                modified = true
            }
            if modified,
               let outData = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) {
                try? outData.write(to: stringsURL, options: .atomic)
            }
        }
    }
}

// MARK: - Host App Signing Info (For Fast Signature-Only Refresh)

nonisolated struct HostBundleSigningInfo: Sendable {
    let bundleID: String
    let teamID: String?
    let exactSignerSHA256: String?
    let embeddedCertSHA256s: Set<String>
    let distinctExtensionBundleIDs: [String]
}

extension IPAPackageManager {
    /// Inspects SideCove's own running bundle (`Bundle.main`) without copying any files,
    /// extracting its signing certificate SHA-256 fingerprint(s) and any separately-provisioned extensions.
    static func inspectHostBundleSigningInfo() -> HostBundleSigningInfo {
        let bundle = Bundle.main
        let bundleID = bundle.bundleIdentifier ?? "com.bertonicsoftwares.SideCove"

        var teamID: String?
        var exactSignerSHA256: String?
        var embeddedCertSHA256s: Set<String> = []

        if let provURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let provData = try? Data(contentsOf: provURL),
           let parsed = try? CertificateParser.parseMobileProvision(data: provData) {
            if parsed.teamID != "—" && !parsed.teamID.isEmpty {
                teamID = parsed.teamID
            }
            for certDER in parsed.developerCertificates {
                embeddedCertSHA256s.insert(CertificateParser.sha256Fingerprint(of: certDER))
            }
            // Match the exact leaf certificate embedded inside the executable's CMS signature blob.
            if let exeURL = bundle.executableURL,
               let cmsData = MachOEntitlementParser.extractCMSSignature(from: exeURL) {
                for certDER in parsed.developerCertificates {
                    if cmsData.range(of: certDER) != nil {
                        exactSignerSHA256 = CertificateParser.sha256Fingerprint(of: certDER)
                        break
                    }
                }
            }
        }

        // Check PlugIns/*.appex for any extension with its own distinct embedded provisioning profile.
        var distinctExtensionBundleIDs: [String] = []
        let pluginsDir = bundle.bundleURL.appendingPathComponent("PlugIns", isDirectory: true)
        if let items = try? FileManager.default.contentsOfDirectory(
            at: pluginsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for item in items where item.pathExtension.lowercased() == "appex" {
                let infoURL = item.appendingPathComponent("Info.plist")
                guard let infoData = try? Data(contentsOf: infoURL),
                      let infoDict = try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any],
                      let extBundleID = infoDict["CFBundleIdentifier"] as? String,
                      !extBundleID.isEmpty,
                      extBundleID.caseInsensitiveCompare(bundleID) != .orderedSame else {
                    continue
                }
                let extProvURL = item.appendingPathComponent("embedded.mobileprovision")
                if let extProvData = try? Data(contentsOf: extProvURL),
                   let rawEnts = extractEntitlementsFromProvision(extProvData),
                   let ents = try? PropertyListSerialization.propertyList(from: rawEnts, options: [], format: nil) as? [String: Any],
                   let appID = ents["application-identifier"] as? String,
                   appID.lowercased().hasSuffix("." + extBundleID.lowercased()) {
                    distinctExtensionBundleIDs.append(extBundleID)
                }
            }
        }

        return HostBundleSigningInfo(
            bundleID: bundleID,
            teamID: teamID,
            exactSignerSHA256: exactSignerSHA256,
            embeddedCertSHA256s: embeddedCertSHA256s,
            distinctExtensionBundleIDs: distinctExtensionBundleIDs
        )
    }
}

// MARK: - Mach-O Embedded Entitlements & Code Signature Parser

nonisolated enum MachOEntitlementParser {
    private static let csMagicEmbeddedSignature: UInt32 = 0xfade0cc0
    private static let csMagicEmbeddedEntitlements: UInt32 = 0xfade7171
    private static let csMagicBlobWrapper: UInt32 = 0xfade0b01
    private static let csSlotEntitlements: UInt32 = 5
    private static let csSlotSignatureSlot: UInt32 = 0x10000

    static func extractEntitlementsPlist(from binaryURL: URL) -> Data? {
        extractSuperBlobSlot(
            from: binaryURL,
            targetSlot: csSlotEntitlements,
            expectedMagic: csMagicEmbeddedEntitlements
        )
    }

    static func extractCMSSignature(from binaryURL: URL) -> Data? {
        extractSuperBlobSlot(
            from: binaryURL,
            targetSlot: csSlotSignatureSlot,
            expectedMagic: csMagicBlobWrapper
        )
    }

    private static func extractSuperBlobSlot(
        from binaryURL: URL,
        targetSlot: UInt32,
        expectedMagic: UInt32
    ) -> Data? {
        guard let data = try? Data(contentsOf: binaryURL, options: .mappedIfSafe),
              data.count >= 32 else {
            return nil
        }

        let magic = readUInt32LE(data, at: 0)
        switch magic {
        case MH_MAGIC_64, MH_CIGAM_64, MH_MAGIC, MH_CIGAM:
            return extractFromThinSlice(data, sliceOffset: 0, targetSlot: targetSlot, expectedMagic: expectedMagic)

        case FAT_MAGIC, FAT_CIGAM:
            let isSwapped = (magic == FAT_CIGAM)
            let rawCount = readUInt32LE(data, at: 4)
            let archCount = Int(isSwapped ? rawCount.byteSwapped : rawCount)
            for idx in 0..<min(archCount, 16) {
                let entryOffset = 8 + idx * 20
                guard entryOffset + 20 <= data.count else { break }
                let rawOffset = readUInt32LE(data, at: entryOffset + 8)
                let sliceOffset = Int(isSwapped ? rawOffset.byteSwapped : rawOffset)
                if let found = extractFromThinSlice(data, sliceOffset: sliceOffset, targetSlot: targetSlot, expectedMagic: expectedMagic) {
                    return found
                }
            }
            return nil

        case FAT_MAGIC_64, FAT_CIGAM_64:
            let isSwapped = (magic == FAT_CIGAM_64)
            let rawCount = readUInt32LE(data, at: 4)
            let archCount = Int(isSwapped ? rawCount.byteSwapped : rawCount)
            for idx in 0..<min(archCount, 16) {
                let entryOffset = 8 + idx * 32
                guard entryOffset + 32 <= data.count else { break }
                let rawOffset = readUInt64LE(data, at: entryOffset + 8)
                let sliceOffset = Int(isSwapped ? rawOffset.byteSwapped : rawOffset)
                if let found = extractFromThinSlice(data, sliceOffset: sliceOffset, targetSlot: targetSlot, expectedMagic: expectedMagic) {
                    return found
                }
            }
            return nil

        default:
            return nil
        }
    }

    private static func extractFromThinSlice(
        _ data: Data,
        sliceOffset: Int,
        targetSlot: UInt32,
        expectedMagic: UInt32
    ) -> Data? {
        guard sliceOffset >= 0, sliceOffset + 32 <= data.count else { return nil }
        let magic = readUInt32LE(data, at: sliceOffset)
        let is64: Bool
        let swap: Bool

        switch magic {
        case MH_MAGIC_64:
            is64 = true; swap = false
        case MH_CIGAM_64:
            is64 = true; swap = true
        case MH_MAGIC:
            is64 = false; swap = false
        case MH_CIGAM:
            is64 = false; swap = true
        default:
            return nil
        }

        let headerSize = is64 ? 32 : 28
        let rawNcmds = readUInt32LE(data, at: sliceOffset + 16)
        let ncmds = Int(swap ? rawNcmds.byteSwapped : rawNcmds)
        var cursor = sliceOffset + headerSize

        for _ in 0..<min(ncmds, 4096) {
            guard cursor + 8 <= data.count else { break }
            let rawCmd = readUInt32LE(data, at: cursor)
            let rawCmdSize = readUInt32LE(data, at: cursor + 4)
            let cmd = swap ? rawCmd.byteSwapped : rawCmd
            let cmdSize = Int(swap ? rawCmdSize.byteSwapped : rawCmdSize)
            guard cmdSize >= 8, cursor + cmdSize <= data.count else { break }

            if cmd == UInt32(LC_CODE_SIGNATURE), cmdSize >= 16 {
                let rawDataOff = readUInt32LE(data, at: cursor + 8)
                let rawDataSize = readUInt32LE(data, at: cursor + 12)
                let sigOff = sliceOffset + Int(swap ? rawDataOff.byteSwapped : rawDataOff)
                let sigSize = Int(swap ? rawDataSize.byteSwapped : rawDataSize)
                if sigOff >= 0, sigSize >= 12, sigOff + sigSize <= data.count {
                    return extractSlotFromSuperBlob(
                        data,
                        offset: sigOff,
                        size: sigSize,
                        targetSlot: targetSlot,
                        expectedMagic: expectedMagic
                    )
                }
            }
            cursor += cmdSize
        }
        return nil
    }

    private static func extractSlotFromSuperBlob(
        _ data: Data,
        offset: Int,
        size: Int,
        targetSlot: UInt32,
        expectedMagic: UInt32
    ) -> Data? {
        guard offset + 12 <= data.count else { return nil }
        let magic = readUInt32BE(data, at: offset)
        guard magic == csMagicEmbeddedSignature else { return nil }
        let count = Int(readUInt32BE(data, at: offset + 8))

        for i in 0..<min(count, 64) {
            let indexOffset = offset + 12 + i * 8
            guard indexOffset + 8 <= offset + size else { break }
            let slotType = readUInt32BE(data, at: indexOffset)
            let blobRelOffset = Int(readUInt32BE(data, at: indexOffset + 4))
            guard slotType == targetSlot else { continue }

            let blobAbs = offset + blobRelOffset
            guard blobAbs + 8 <= offset + size else { continue }
            let blobMagic = readUInt32BE(data, at: blobAbs)
            let blobLength = Int(readUInt32BE(data, at: blobAbs + 4))
            guard blobMagic == expectedMagic,
                  blobLength > 8,
                  blobAbs + blobLength <= offset + size else {
                continue
            }
            return data.subdata(in: (blobAbs + 8)..<(blobAbs + blobLength))
        }
        return nil
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &value) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 8))
        }
        return UInt64(littleEndian: value)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 4))
        }
        return UInt32(bigEndian: value)
    }
}
