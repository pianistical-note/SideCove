//
//  TweakInjectionEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/28/26.
//

import Foundation
import Zsign

nonisolated enum TweakFileKind: String, Hashable, Sendable {
    case dylib
    case deb
    case framework

    var badgeLabel: String {
        switch self {
        case .dylib: return ".dylib"
        case .deb: return ".deb"
        case .framework: return ".framework"
        }
    }

    var systemImage: String {
        switch self {
        case .dylib: return "puzzlepiece.extension.fill"
        case .deb: return "shippingbox.fill"
        case .framework: return "cube.box.fill"
        }
    }

    static func from(url: URL) -> TweakFileKind? {
        switch url.pathExtension.lowercased() {
        case "dylib": return .dylib
        case "deb": return .deb
        case "framework": return .framework
        default: return nil
        }
    }
}

nonisolated struct AvailableTweakFile: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let fileName: String
    let url: URL
    let kind: TweakFileKind
    let folderName: String?
    let isElleKit: Bool
}

nonisolated struct TweakInjectionResult: Sendable {
    let injectedNames: [String]
    let unpackedDebCount: Int
    let embeddedResourceBundleNames: [String]
    let injectedElleKit: Bool
    let rewrittenSubstrateCount: Int
}

nonisolated enum TweakInjectionError: LocalizedError, Sendable {
    case invalidTweakFile(String)
    case binaryNotFound(String)
    case loadCommandFailed(String)
    case storageUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidTweakFile(let name):
            return "'\(name)' is not a supported .dylib, .deb, or .framework tweak."
        case .binaryNotFound(let name):
            return "Could not locate the Mach-O binary inside '\(name)'."
        case .loadCommandFailed(let name):
            return "Failed to inject LC_LOAD_DYLIB command for '\(name)'."
        case .storageUnavailable:
            return "SideCove application storage is unavailable."
        }
    }
}

nonisolated enum TweakInjectionEngine {
    private static let knownElleKitFileNames: Set<String> = [
        "ellekit.framework",
        "ellekit.dylib",
        "libellekit.dylib",
        "libellekit.0.dylib",
        "ellekit"
    ]

    private static let substratePatterns: [String] = [
        "cydiasubstrate",
        "libsubstrate",
        "libsubstitute",
        "substrate.framework",
        "ellekit.framework",
        "ellekit.dylib",
        "libellekit"
    ]

    // MARK: - Storage Locations

    static var elleKitDirectoryURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("SideCove", isDirectory: true)
            .appendingPathComponent("ElleKit", isDirectory: true)
    }

    static func isElleKitFileName(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        if knownElleKitFileNames.contains(lower) {
            return true
        }
        return lower.contains("ellekit") && (lower.hasSuffix(".dylib") || lower.hasSuffix(".framework"))
    }

    /// Searches SideCove's managed ElleKit directory, `Documents/Tweaks/`, and the app bundle for an ElleKit runtime.
    static func locateElleKit() -> URL? {
        let fm = FileManager.default
        var candidateDirectories: [URL] = []

        if let managed = elleKitDirectoryURL {
            candidateDirectories.append(managed)
        }
        if let tweaksRoot = ContainerStorage.tweaksURL {
            candidateDirectories.append(tweaksRoot)
            candidateDirectories.append(tweaksRoot.appendingPathComponent(ContainerStorage.globalTweaksFolderName, isDirectory: true))
        }
        if let bundleFrameworks = Bundle.main.privateFrameworksURL {
            candidateDirectories.append(bundleFrameworks)
        }
        candidateDirectories.append(Bundle.main.bundleURL)

        for directory in candidateDirectories {
            guard let items = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            if let match = items.first(where: { isElleKitFileName($0.lastPathComponent) }) {
                return match
            }
        }
        return nil
    }

    /// Imports an `ElleKit.framework` or `ellekit.dylib` / `libellekit.dylib` into SideCove's managed runtime folder.
    @discardableResult
    static func importElleKit(from securityScopedURL: URL) throws -> URL {
        guard let targetDir = elleKitDirectoryURL else {
            throw TweakInjectionError.storageUnavailable
        }

        let didAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let ext = securityScopedURL.pathExtension.lowercased()
        guard ext == "dylib" || ext == "framework" else {
            throw TweakInjectionError.invalidTweakFile(securityScopedURL.lastPathComponent)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        // Replace any previously imported ElleKit runtime so locateElleKit() is deterministic.
        if let existing = try? fm.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil) {
            for item in existing {
                try? fm.removeItem(at: item)
            }
        }

        let destination = targetDir.appendingPathComponent(securityScopedURL.lastPathComponent)
        try fm.copyItem(at: securityScopedURL, to: destination)
        stripCodeSignature(in: destination)
        return destination
    }

    static func removeImportedElleKit() throws {
        guard let targetDir = elleKitDirectoryURL else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetDir.path) else { return }
        let items = try fm.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil)
        for item in items {
            try fm.removeItem(at: item)
        }
    }

    /// Copies a user-selected `.dylib`, `.deb`, or `.framework` into a per-install staging directory
    /// so it remains readable after the Files picker closes without modifying `Documents/Tweaks/`.
    @discardableResult
    static func stageAttachedTweak(from securityScopedURL: URL, into stagingDirectory: URL) throws -> URL {
        let didAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        guard let kind = TweakFileKind.from(url: securityScopedURL) else {
            throw TweakInjectionError.invalidTweakFile(securityScopedURL.lastPathComponent)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        let fileName = securityScopedURL.lastPathComponent
        let destination = stagingDirectory.appendingPathComponent(fileName)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: securityScopedURL, to: destination)
        if kind != .deb {
            stripCodeSignature(in: destination)
        }
        return destination
    }

    /// Copies a user-selected `.dylib`, `.deb`, or `.framework` into `Documents/Tweaks/` so it can be reused across installs.
    @discardableResult
    static func importTweakToLibrary(from securityScopedURL: URL) throws -> URL {
        ContainerStorage.ensureDirectoryStructure()
        guard let tweaksDir = ContainerStorage.tweaksURL else {
            throw TweakInjectionError.storageUnavailable
        }

        let didAccess = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        guard let kind = TweakFileKind.from(url: securityScopedURL) else {
            throw TweakInjectionError.invalidTweakFile(securityScopedURL.lastPathComponent)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: tweaksDir, withIntermediateDirectories: true)
        let destination = tweaksDir.appendingPathComponent(securityScopedURL.lastPathComponent)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: securityScopedURL, to: destination)
        if kind != .deb {
            stripCodeSignature(in: destination)
        }
        return destination
    }

    /// Discovers `.dylib`, `.deb`, and `.framework` tweaks located in `Documents/Tweaks/` and its immediate subfolders.
    static func discoverAvailableTweaks() -> [AvailableTweakFile] {
        guard let tweaksRoot = ContainerStorage.tweaksURL else { return [] }
        let fm = FileManager.default
        var results: [AvailableTweakFile] = []
        var seenPaths = Set<String>()

        func scanDirectory(_ dir: URL, folderName: String?) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for item in items {
                let canonical = ContainerStorage.canonicalPath(item.path)

                if let kind = TweakFileKind.from(url: item) {
                    guard seenPaths.insert(canonical).inserted else { continue }
                    let baseName = item.deletingPathExtension().lastPathComponent
                    results.append(
                        AvailableTweakFile(
                            id: canonical,
                            name: baseName.isEmpty ? item.lastPathComponent : baseName,
                            fileName: item.lastPathComponent,
                            url: item,
                            kind: kind,
                            folderName: folderName,
                            isElleKit: kind != .deb && isElleKitFileName(item.lastPathComponent)
                        )
                    )
                } else if folderName == nil {
                    let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    if isDir {
                        scanDirectory(item, folderName: item.lastPathComponent)
                    }
                }
            }
        }

        scanDirectory(tweaksRoot, folderName: nil)

        return results.sorted { lhs, rhs in
            if lhs.isElleKit != rhs.isElleKit {
                return lhs.isElleKit && !rhs.isElleKit
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - Inspection Helpers

    static func resolveBinaryURL(for itemURL: URL) -> URL? {
        let fm = FileManager.default
        let ext = itemURL.pathExtension.lowercased()
        if ext == "dylib" {
            return fm.fileExists(atPath: itemURL.path) ? itemURL : nil
        }
        if ext == "framework" {
            let plistURL = itemURL.appendingPathComponent("Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               let execName = plist["CFBundleExecutable"] as? String,
               !execName.isEmpty {
                let candidate = itemURL.appendingPathComponent(execName)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            let fallback = itemURL.appendingPathComponent(itemURL.deletingPathExtension().lastPathComponent)
            if fm.fileExists(atPath: fallback.path) {
                return fallback
            }
        }
        return nil
    }

    static func tweakRequiresSubstrateOrElleKit(at tweakURL: URL) -> Bool {
        guard !isElleKitFileName(tweakURL.lastPathComponent),
              let binaryURL = resolveBinaryURL(for: tweakURL) else {
            return false
        }
        let linked = Zsign.listDylibs(appExecutable: binaryURL.path)
        return linked.contains { path in
            let lower = path.lowercased()
            return substratePatterns.contains { lower.contains($0) }
        }
    }

    // MARK: - Injection Pipeline

    private struct PendingTweakBinary {
        let sourceURL: URL
        let fileName: String
        let kind: TweakFileKind
        var injectIntoMain: Bool
        var aliasFileNames: [String]
    }

    private struct EmbeddedTweakBinary {
        let fileName: String
        let kind: TweakFileKind
        let copiedBinaryURL: URL
        let loadPath: String
        let injectIntoMain: Bool
        let isElleKit: Bool
        let aliasFileNames: [String]
    }

    /// Unpacks any `.deb` packages, embeds selected tweaks (and optionally ElleKit) into `Frameworks/`
    /// plus any `.bundle` resources into the app root, rewrites Substrate and sibling dependency paths,
    /// and adds `LC_LOAD_DYLIB` commands to the app's main executable.
    static func injectTweaks(
        into appBundleURL: URL,
        executableName: String,
        tweakURLs: [URL],
        injectElleKit: Bool
    ) throws -> TweakInjectionResult {
        guard !tweakURLs.isEmpty else {
            return TweakInjectionResult(
                injectedNames: [],
                unpackedDebCount: 0,
                embeddedResourceBundleNames: [],
                injectedElleKit: false,
                rewrittenSubstrateCount: 0
            )
        }

        let fm = FileManager.default
        let mainExecutableURL = appBundleURL.appendingPathComponent(executableName)
        guard fm.fileExists(atPath: mainExecutableURL.path) else {
            throw TweakInjectionError.binaryNotFound(executableName)
        }

        let frameworksURL = appBundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworksURL, withIntermediateDirectories: true)

        let tempDebRoot = fm.temporaryDirectory.appendingPathComponent(
            "SideCove-DebUnpack-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            if fm.fileExists(atPath: tempDebRoot.path) {
                try? fm.removeItem(at: tempDebRoot)
            }
        }

        // Deduplicate input URLs while preserving user order.
        var orderedInputs: [URL] = []
        var seenInputCanon = Set<String>()
        for url in tweakURLs {
            let canon = ContainerStorage.canonicalPath(url.path)
            if seenInputCanon.insert(canon).inserted {
                orderedInputs.append(url)
            }
        }

        // Expand `.dylib`, `.framework`, and `.deb` inputs into concrete binaries + resource bundles.
        var pendingBinaries: [PendingTweakBinary] = []
        var pendingBinaryIndices: [String: Int] = [:]
        var resourceBundles: [URL] = []
        var seenResourceBundleNames = Set<String>()
        var unpackedDebCount = 0

        func enqueueBinary(_ candidate: PendingTweakBinary) {
            let key = candidate.fileName.lowercased()
            if let existingIndex = pendingBinaryIndices[key] {
                if candidate.injectIntoMain {
                    pendingBinaries[existingIndex].injectIntoMain = true
                }
                for alias in candidate.aliasFileNames where !pendingBinaries[existingIndex].aliasFileNames.contains(alias) {
                    pendingBinaries[existingIndex].aliasFileNames.append(alias)
                }
            } else {
                pendingBinaryIndices[key] = pendingBinaries.count
                pendingBinaries.append(candidate)
            }
        }

        for (index, inputURL) in orderedInputs.enumerated() {
            let fileName = inputURL.lastPathComponent
            guard let kind = TweakFileKind.from(url: inputURL) else {
                throw TweakInjectionError.invalidTweakFile(fileName)
            }

            switch kind {
            case .dylib, .framework:
                enqueueBinary(
                    PendingTweakBinary(
                        sourceURL: inputURL,
                        fileName: fileName,
                        kind: kind,
                        injectIntoMain: true,
                        aliasFileNames: []
                    )
                )

            case .deb:
                let debExtractDir = tempDebRoot.appendingPathComponent("deb-\(index)", isDirectory: true)
                let extracted = try DebPackageExtractor.extract(debURL: inputURL, to: debExtractDir)
                unpackedDebCount += 1

                for dylib in extracted.dylibs {
                    enqueueBinary(
                        PendingTweakBinary(
                            sourceURL: dylib.url,
                            fileName: dylib.fileName,
                            kind: .dylib,
                            injectIntoMain: dylib.isPrimaryTweak || isElleKitFileName(dylib.fileName),
                            aliasFileNames: dylib.aliasFileNames
                        )
                    )
                }

                for frameworkURL in extracted.frameworks {
                    let fwName = frameworkURL.lastPathComponent
                    enqueueBinary(
                        PendingTweakBinary(
                            sourceURL: frameworkURL,
                            fileName: fwName,
                            kind: .framework,
                            injectIntoMain: extracted.dylibs.isEmpty || isElleKitFileName(fwName),
                            aliasFileNames: []
                        )
                    )
                }

                for bundleURL in extracted.resourceBundles {
                    let bundleKey = bundleURL.lastPathComponent.lowercased()
                    if seenResourceBundleNames.insert(bundleKey).inserted {
                        resourceBundles.append(bundleURL)
                    }
                }
            }
        }

        // Ensure ElleKit is ordered first so it initializes before dependent tweaks.
        if let elleKitIndex = pendingBinaries.firstIndex(where: { isElleKitFileName($0.fileName) }) {
            var elleKitBinary = pendingBinaries.remove(at: elleKitIndex)
            elleKitBinary.injectIntoMain = true
            pendingBinaries.insert(elleKitBinary, at: 0)
        } else if injectElleKit, let locatedElleKit = locateElleKit(),
                  let elleKitKind = TweakFileKind.from(url: locatedElleKit),
                  elleKitKind != .deb {
            pendingBinaries.insert(
                PendingTweakBinary(
                    sourceURL: locatedElleKit,
                    fileName: locatedElleKit.lastPathComponent,
                    kind: elleKitKind,
                    injectIntoMain: true,
                    aliasFileNames: []
                ),
                at: 0
            )
        }

        // Pass 1: Copy all binaries into `Frameworks/` and record their load paths.
        var embeddedBinaries: [EmbeddedTweakBinary] = []
        var embeddedElleKitLoadPath: String?
        var embeddedDylibLoadPathsByFileName: [String: String] = [:]
        var embeddedFrameworkLoadPathsByFolderName: [String: String] = [:]
        var didInjectElleKit = false

        for pending in pendingBinaries {
            let copiedURL = frameworksURL.appendingPathComponent(pending.fileName)
            if fm.fileExists(atPath: copiedURL.path) {
                try fm.removeItem(at: copiedURL)
            }
            try fm.copyItem(at: pending.sourceURL, to: copiedURL)
            stripCodeSignature(in: copiedURL)

            guard let copiedBinaryURL = resolveBinaryURL(for: copiedURL) else {
                throw TweakInjectionError.binaryNotFound(pending.fileName)
            }

            let loadPath: String
            if pending.kind == .framework {
                loadPath = "@executable_path/Frameworks/\(pending.fileName)/\(copiedBinaryURL.lastPathComponent)"
                embeddedFrameworkLoadPathsByFolderName[pending.fileName.lowercased()] = loadPath
            } else {
                loadPath = "@executable_path/Frameworks/\(pending.fileName)"
                embeddedDylibLoadPathsByFileName[pending.fileName.lowercased()] = loadPath
                for alias in pending.aliasFileNames {
                    embeddedDylibLoadPathsByFileName[alias.lowercased()] = loadPath
                }
            }

            let isCurrentElleKit = isElleKitFileName(pending.fileName)
            if isCurrentElleKit {
                embeddedElleKitLoadPath = loadPath
                didInjectElleKit = true
            }

            embeddedBinaries.append(
                EmbeddedTweakBinary(
                    fileName: pending.fileName,
                    kind: pending.kind,
                    copiedBinaryURL: copiedBinaryURL,
                    loadPath: loadPath,
                    injectIntoMain: pending.injectIntoMain,
                    isElleKit: isCurrentElleKit,
                    aliasFileNames: pending.aliasFileNames
                )
            )
        }

        // Copy unpacked `.bundle` resources into the `.app` root so tweaks can find them via `Bundle.main`.
        var embeddedResourceBundleNames: [String] = []
        for bundleURL in resourceBundles {
            let bundleName = bundleURL.lastPathComponent
            let destURL = appBundleURL.appendingPathComponent(bundleName)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: bundleURL, to: destURL)
            stripCodeSignature(in: destURL)
            embeddedResourceBundleNames.append(bundleName)
        }

        // Pass 2: Rewrite Substrate/ElleKit paths and sibling embedded dylib/framework references.
        var rewrittenSubstrateCount = 0
        for embedded in embeddedBinaries where !embedded.isElleKit {
            rewrittenSubstrateCount += rewriteDependencies(
                in: embedded,
                elleKitLoadPath: embeddedElleKitLoadPath,
                embeddedDylibLoadPathsByFileName: embeddedDylibLoadPathsByFileName,
                embeddedFrameworkLoadPathsByFolderName: embeddedFrameworkLoadPathsByFolderName
            )
        }

        // Pass 3: Inject `LC_LOAD_DYLIB` commands into the main executable for all primary binaries.
        var existingLoadPaths = Set(Zsign.listDylibs(appExecutable: mainExecutableURL.path))
        var injectedNames: [String] = []

        for embedded in embeddedBinaries where embedded.injectIntoMain {
            if !existingLoadPaths.contains(embedded.loadPath) {
                let ok = Zsign.injectDyLib(
                    appExecutable: mainExecutableURL.path,
                    with: embedded.loadPath,
                    weak: false
                )
                guard ok else {
                    throw TweakInjectionError.loadCommandFailed(embedded.fileName)
                }
                existingLoadPaths.insert(embedded.loadPath)
            }
            injectedNames.append(embedded.fileName)
        }

        return TweakInjectionResult(
            injectedNames: injectedNames,
            unpackedDebCount: unpackedDebCount,
            embeddedResourceBundleNames: embeddedResourceBundleNames,
            injectedElleKit: didInjectElleKit,
            rewrittenSubstrateCount: rewrittenSubstrateCount
        )
    }

    private static func rewriteDependencies(
        in embedded: EmbeddedTweakBinary,
        elleKitLoadPath: String?,
        embeddedDylibLoadPathsByFileName: [String: String],
        embeddedFrameworkLoadPathsByFolderName: [String: String]
    ) -> Int {
        let linked = Zsign.listDylibs(appExecutable: embedded.copiedBinaryURL.path)
        let selfNames = Set(([embedded.fileName] + embedded.aliasFileNames).map { $0.lowercased() })
        var rewrittenSubstrate = 0

        for oldPath in linked {
            let lower = oldPath.lowercased()
            if lower.hasPrefix("/system/library/") {
                continue
            }

            if let elleKitLoadPath,
               oldPath != elleKitLoadPath,
               substratePatterns.contains(where: { lower.contains($0) }) {
                if Zsign.changeDylibPath(
                    appExecutable: embedded.copiedBinaryURL.path,
                    for: oldPath,
                    with: elleKitLoadPath
                ) {
                    rewrittenSubstrate += 1
                }
                continue
            }

            if let matchedFrameworkLoadPath = embeddedFrameworkLoadPathsByFolderName.first(where: { folderLower, _ in
                lower.contains("/\(folderLower)/") || lower.hasPrefix("\(folderLower)/")
            })?.value,
               oldPath != matchedFrameworkLoadPath {
                _ = Zsign.changeDylibPath(
                    appExecutable: embedded.copiedBinaryURL.path,
                    for: oldPath,
                    with: matchedFrameworkLoadPath
                )
                continue
            }

            let baseName = (oldPath as NSString).lastPathComponent.lowercased()
            if !selfNames.contains(baseName),
               let targetDylibLoadPath = embeddedDylibLoadPathsByFileName[baseName],
               oldPath != targetDylibLoadPath {
                _ = Zsign.changeDylibPath(
                    appExecutable: embedded.copiedBinaryURL.path,
                    for: oldPath,
                    with: targetDylibLoadPath
                )
            }
        }

        return rewrittenSubstrate
    }

    private static func stripCodeSignature(in itemURL: URL) {
        let sigDir = itemURL.appendingPathComponent("_CodeSignature", isDirectory: true)
        if FileManager.default.fileExists(atPath: sigDir.path) {
            try? FileManager.default.removeItem(at: sigDir)
        }
    }
}
