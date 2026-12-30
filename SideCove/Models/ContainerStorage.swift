//
//  ContainerStorage.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Darwin
import Foundation

/// Manages the user-visible `On My iPhone/SideCove` (`Documents/`) directory layout
/// and internal persistence paths for SideCove's Container runtime.
nonisolated enum ContainerStorage {
    /// Top-level `Documents/` folder names managed by the Container workspace.
    static let reservedDocumentsEntries: Set<String> = [
        "Applications",
        "Data",
        "Tweaks"
    ]

    /// Per-app metadata plist filename stored inside each containerized `.app` bundle.
    static let appManifestFileName = "SideCoveContainerInfo.plist"

    /// Internal store state filename under `Library/Application Support/SideCove/`.
    static let stateFileName = "container-state.json"

    /// Internal icon cache folder under `Library/Application Support/SideCove/`.
    static let iconsFolderName = "ContainerIcons"

    /// Internal cache folder for Apple ID container provisioning profiles under `Library/Application Support/SideCove/`.
    static let appleIDCacheFolderName = "ContainerAppleIDCache"

    /// Subfolder inside `Documents/Tweaks/` for tweaks applied globally to all container apps.
    static let globalTweaksFolderName = "Global"

    // MARK: - Canonical Host Sandbox Resolution (Pre-setenv Safe)

    /// Resolves symlinks via POSIX `realpath()` so `/var/...` becomes canonical `/private/var/...`.
    static func canonicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        if path.withCString({ realpath($0, &resolved) != nil }) {
            let canonical = String(cString: resolved)
            if !canonical.isEmpty {
                return canonical
            }
        }
        return path
    }

    /// Returns a `realpath()`-resolved file URL preserving canonical `/private/var/...` prefixes.
    static func canonicalURL(for url: URL, isDirectory: Bool? = nil) -> URL {
        let resolvedPath = canonicalPath(url.path)
        if let isDirectory {
            return URL(fileURLWithPath: resolvedPath, isDirectory: isDirectory)
        }
        return URL(fileURLWithPath: resolvedPath, isDirectory: url.hasDirectoryPath)
    }

    /// Resolves SideCove's real host container root (`HOME`) directly from POSIX environment variables
    /// WITHOUT calling `NSHomeDirectory()` or `FileManager.urls(for:in:)` — avoiding premature caching
    /// of the host home directory by Foundation before a guest container's `HOME` is applied via `setenv`.
    static var hostHomeURL: URL? {
        if let activeHostHome = ContainerRuntimeHooks.activeContext?.hostSnapshot.hostHomeDirectoryPath,
           !activeHostHome.isEmpty {
            return URL(fileURLWithPath: canonicalPath(activeHostHome), isDirectory: true)
        }

        if let saved = getenv("SIDECOVE_HOST_HOME").map({ String(cString: $0) }), !saved.isEmpty {
            return URL(fileURLWithPath: canonicalPath(saved), isDirectory: true)
        }

        if let rawHome = getenv("HOME").map({ String(cString: $0) }), !rawHome.isEmpty {
            let canonical = canonicalPath(rawHome)
            // Persist the real host HOME once so future lookups remain anchored to SideCove's host sandbox
            // even after `HOME` is redirected to a guest data profile.
            setenv("SIDECOVE_HOST_HOME", canonical, 0)
            return URL(fileURLWithPath: canonical, isDirectory: true)
        }

        return nil
    }

    // MARK: - User-Visible Documents Layout (`On My iPhone/SideCove`)

    /// The app's `Documents/` directory, exposed by iOS as `On My iPhone/SideCove` in Files.
    /// Always resolves SideCove's real host Documents (canonical `/private/var/...`) even while
    /// guest runtime hooks are active, and without priming Foundation's `NSHomeDirectory()` cache.
    static var documentsURL: URL? {
        if let hostDocs = ContainerRuntimeHooks.activeContext?.hostSnapshot.hostDocumentsURL {
            return hostDocs
        }
        if let hostHome = hostHomeURL {
            return hostHome.appendingPathComponent("Documents", isDirectory: true)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            .map { canonicalURL(for: $0, isDirectory: true) }
    }

    /// `Documents/Applications/` — stores containerized `.app` bundles.
    static var applicationsURL: URL? {
        documentsURL?.appendingPathComponent("Applications", isDirectory: true)
    }

    /// `Documents/Data/` — root for isolated per-app and shared App Group data containers.
    static var dataURL: URL? {
        documentsURL?.appendingPathComponent("Data", isDirectory: true)
    }

    /// `Documents/Data/Application/` — per-app isolated data sandboxes.
    static var applicationDataURL: URL? {
        dataURL?.appendingPathComponent("Application", isDirectory: true)
    }

    /// `Documents/Data/AppGroup/` — shared App Group data containers.
    static var appGroupDataURL: URL? {
        dataURL?.appendingPathComponent("AppGroup", isDirectory: true)
    }

    /// `Documents/Tweaks/` — user-provided tweaks and dynamic libraries for injection.
    static var tweaksURL: URL? {
        documentsURL?.appendingPathComponent("Tweaks", isDirectory: true)
    }

    /// `Documents/Tweaks/Global/` — tweaks loaded into all enabled container apps.
    static var globalTweaksURL: URL? {
        tweaksURL?.appendingPathComponent(globalTweaksFolderName, isDirectory: true)
    }

    // MARK: - Internal App Support Paths (`Library/Application Support/SideCove`)

    static var internalRootURL: URL? {
        if let hostAppSupport = ContainerRuntimeHooks.activeContext?.hostSnapshot.hostAppSupportURL {
            return hostAppSupport.appendingPathComponent("SideCove", isDirectory: true)
        }
        if let hostHome = hostHomeURL {
            return hostHome
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("SideCove", isDirectory: true)
        }
        let baseAppSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map { canonicalURL(for: $0, isDirectory: true) }
        return baseAppSupport?.appendingPathComponent("SideCove", isDirectory: true)
    }

    static var stateFileURL: URL? {
        internalRootURL?.appendingPathComponent(stateFileName)
    }

    static var containerIconsURL: URL? {
        internalRootURL?.appendingPathComponent(iconsFolderName, isDirectory: true)
    }

    static var appleIDCacheRootURL: URL? {
        internalRootURL?.appendingPathComponent(appleIDCacheFolderName, isDirectory: true)
    }

    static func appleIDCacheURL(for accountID: UUID) -> URL? {
        appleIDCacheRootURL?.appendingPathComponent(accountID.uuidString, isDirectory: true)
    }

    // MARK: - Scoped Path Builders

    static func appBundleURL(folderName: String) -> URL? {
        applicationsURL?.appendingPathComponent(folderName, isDirectory: true)
    }

    static func appManifestURL(forAppBundle appBundleURL: URL) -> URL {
        appBundleURL.appendingPathComponent(appManifestFileName)
    }

    static func dataProfileURL(folderName: String) -> URL? {
        applicationDataURL?.appendingPathComponent(folderName, isDirectory: true)
    }

    static func appGroupContainerURL(groupIdentifier: String) -> URL? {
        let trimmed = groupIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let sanitized = sanitizeFolderComponent(trimmed)
        return appGroupDataURL?.appendingPathComponent(sanitized, isDirectory: true)
    }

    static func tweakFolderURL(named folderName: String) -> URL? {
        let sanitized = sanitizeFolderComponent(folderName)
        return tweaksURL?.appendingPathComponent(sanitized, isDirectory: true)
    }

    static func iconFileURL(for appID: UUID) -> URL? {
        containerIconsURL?.appendingPathComponent("\(appID.uuidString).png")
    }

    /// Builds a `shareddocuments://` URL that opens a directory inside SideCove's
    /// exposed `Documents/` hierarchy directly in the iOS Files app.
    static func filesAppURL(for directoryURL: URL) -> URL? {
        let canonical = canonicalURL(for: directoryURL, isDirectory: true)
        guard var components = URLComponents(url: canonical, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = "shareddocuments"
        components.host = ""
        return components.url
    }

    // MARK: - Directory Bootstrapping

    /// Creates the `On My iPhone/SideCove` Container directory hierarchy if missing.
    ///
    /// Note: iOS's Files app hides an app's `On My iPhone/<AppName>` folder until
    /// `Documents/` is non-empty, so creating these directories on launch ensures
    /// the folder immediately appears in Files.
    @discardableResult
    static func ensureDirectoryStructure(fileManager: FileManager = .default) -> Bool {
        let directories = [
            applicationsURL,
            applicationDataURL,
            appGroupDataURL,
            tweaksURL,
            globalTweaksURL
        ].compactMap { $0 }

        guard !directories.isEmpty else { return false }

        var allSucceeded = true
        for directory in directories {
            do {
                try fileManager.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
            } catch {
                allSucceeded = false
            }
        }
        return allSucceeded
    }

    /// Creates a standard iOS sandbox directory tree inside a guest app data container:
    /// `Documents/`, `Library/Application Support/`, `Library/Caches/`, `Library/Preferences/`, and `tmp/`.
    static func ensureDataProfileSandbox(
        at profileRootURL: URL,
        fileManager: FileManager = .default
    ) throws {
        let subpaths = [
            "Documents",
            "Library/Application Support",
            "Library/Caches",
            "Library/Cookies",
            "Library/Preferences",
            "Library/Saved Application State",
            "SystemData"
        ]
        try fileManager.createDirectory(at: profileRootURL, withIntermediateDirectories: true)
        for subpath in subpaths {
            let dir = profileRootURL.appendingPathComponent(subpath, isDirectory: true)
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Handle `tmp` carefully because runtime launches symlink it to the host's short `TMPDIR`.
        let tmpURL = profileRootURL.appendingPathComponent("tmp", isDirectory: true)
        var st = stat()
        if lstat(tmpURL.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                // Keep valid symlinks; remove dangling symlinks (e.g. after host container UUID changed).
                if !fileManager.fileExists(atPath: tmpURL.path) {
                    unlink(tmpURL.path)
                    try fileManager.createDirectory(at: tmpURL, withIntermediateDirectories: true)
                }
            }
        } else {
            try fileManager.createDirectory(at: tmpURL, withIntermediateDirectories: true)
        }
    }

    /// Creates an isolated App Group container directory with `Library/Caches/` and `Library/Preferences/`.
    static func ensureAppGroupSandbox(
        groupIdentifier: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard let groupRoot = appGroupContainerURL(groupIdentifier: groupIdentifier) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try fileManager.createDirectory(at: groupRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: groupRoot.appendingPathComponent("Library/Caches", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: groupRoot.appendingPathComponent("Library/Preferences", isDirectory: true),
            withIntermediateDirectories: true
        )
        return groupRoot
    }

    /// Removes volatile caches (`Library/Caches`, `Library/Saved Application State`, and non-symlink `tmp`)
    /// from a guest data profile without touching user data (`Documents`, `Library/Application Support`,
    /// `Library/Preferences`, `Library/Cookies`, or Keychain).
    ///
    /// Clearing version-dependent caches during app updates prevents stale `NSCoding`/`NSKeyedArchiver`
    /// disk caches (such as `IGObjectDiskStorage`) from crashing newer app versions on startup.
    @discardableResult
    static func clearEphemeralCaches(
        at profileRootURL: URL,
        fileManager: FileManager = .default
    ) -> Int64 {
        var reclaimedBytes: Int64 = 0
        let clearableSubpaths = [
            "Library/Caches",
            "Library/Saved Application State"
        ]
        for subpath in clearableSubpaths {
            let dirURL = profileRootURL.appendingPathComponent(subpath, isDirectory: true)
            reclaimedBytes += clearDirectoryContents(at: dirURL, recreate: true, fileManager: fileManager)
        }

        // Only clear `tmp` when it is a real directory — never follow symlinks to SideCove's host TMPDIR.
        let tmpURL = profileRootURL.appendingPathComponent("tmp", isDirectory: true)
        var st = stat()
        if lstat(tmpURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR {
            reclaimedBytes += clearDirectoryContents(at: tmpURL, recreate: true, fileManager: fileManager)
        }

        return reclaimedBytes
    }

    /// Removes volatile `Library/Caches` contents from an isolated App Group container while preserving
    /// its preferences and all other persistent App Group data.
    @discardableResult
    static func clearAppGroupCaches(
        groupIdentifier: String,
        fileManager: FileManager = .default
    ) -> Int64 {
        guard let groupRoot = appGroupContainerURL(groupIdentifier: groupIdentifier) else {
            return 0
        }
        let cachesURL = groupRoot.appendingPathComponent("Library/Caches", isDirectory: true)
        return clearDirectoryContents(at: cachesURL, recreate: true, fileManager: fileManager)
    }

    private static func clearDirectoryContents(
        at directoryURL: URL,
        recreate: Bool,
        fileManager: FileManager
    ) -> Int64 {
        var st = stat()
        guard lstat(directoryURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            if recreate {
                try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            return 0
        }

        let children = (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: []
        )) ?? []

        var reclaimedBytes: Int64 = 0
        for child in children {
            reclaimedBytes += directoryAllocatedSize(at: child, fileManager: fileManager)
            try? fileManager.removeItem(at: child)
        }
        if recreate {
            try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        return reclaimedBytes
    }

    private static func directoryAllocatedSize(at url: URL, fileManager: FileManager) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        if (st.st_mode & S_IFMT) != S_IFDIR {
            return Int64(st.st_size)
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Restores SideCove's real `Library/Cookies` directory if a previous guest WebKit session
    /// temporarily redirected it to the guest container via a symlink (with original backed up at `Cookies2`).
    static func restoreHostCookiesIfNeeded(fileManager: FileManager = .default) {
        guard let hostHome = hostHomeURL else { return }
        let libraryURL = hostHome.appendingPathComponent("Library", isDirectory: true)
        let cookiesPath = libraryURL.appendingPathComponent("Cookies", isDirectory: false).path
        let cookies2Path = libraryURL.appendingPathComponent("Cookies2", isDirectory: false).path

        var cookies2Stat = stat()
        guard lstat(cookies2Path, &cookies2Stat) == 0 else { return }

        var cookiesStat = stat()
        if lstat(cookiesPath, &cookiesStat) == 0 {
            if (cookiesStat.st_mode & S_IFMT) == S_IFLNK {
                unlink(cookiesPath)
            } else {
                try? fileManager.removeItem(atPath: cookiesPath)
            }
        }
        try? fileManager.moveItem(atPath: cookies2Path, toPath: cookiesPath)
    }

    /// Sanitizes an arbitrary identifier or folder name into a safe single path component.
    static func sanitizeFolderComponent(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_ "))
        let mapped = trimmed.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let result = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return result.isEmpty ? UUID().uuidString : result
    }
}
