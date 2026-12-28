//
//  AltSourceStore.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import Observation
import Security

/// Persists added AltSource repositories across three layers:
/// 1. `Application Support/SideCove/repositories.json` (full cached feeds + URLs)
/// 2. `UserDefaults` (container-level URL list fallback)
/// 3. iOS Keychain (`kSecClassGenericPassword`, survives even app delete + reinstall from Xcode)
@Observable
final class AltSourceStore {
    private struct PersistedEnvelope: Codable {
        static let currentSchemaVersion = 2

        let schemaVersion: Int
        let sourceURLs: [String]
        let sources: [AltSource]
    }

    /// Minimal envelope used to recover saved repository URLs even if a future app update
    /// changes cached `AltSource` fields.
    private struct MinimalURLsEnvelope: Decodable {
        let sourceURLs: [String]
    }

    private struct KeychainSnapshot: Codable {
        let initialized: Bool
        let urls: [String]
    }

    private enum StorageKeys {
        static let savedURLs = "sidecove.repositories.urls.v1"
        static let hasInitialized = "sidecove.repositories.initialized.v1"
        static let keychainService = "com.bertonicsoftwares.SideCove.repositories"
        static let keychainAccount = "saved-repositories-v1"
    }

    var sources: [AltSource] {
        didSet {
            guard !isLoading, !inMemoryOnly else { return }
            persist()
        }
    }

    private let inMemoryOnly: Bool
    private let useKeychain: Bool
    private let storageFileURL: URL?
    private let userDefaults: UserDefaults
    private var isLoading = false
    private var isRefreshing = false
    private var pendingRecoveryURLs: [String] = []
    private var needsSchemaRefresh = false

    init(
        inMemory: Bool = false,
        initialSources: [AltSource]? = nil,
        storageFileURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        useKeychain: Bool? = nil
    ) {
        self.inMemoryOnly = inMemory
        self.userDefaults = userDefaults
        self.storageFileURL = storageFileURL ?? Self.defaultStorageFileURL()
        // Default to Keychain backup for production persistence; disable in previews & isolated custom-path tests.
        self.useKeychain = useKeychain ?? (!inMemory && storageFileURL == nil)
        self.sources = []

        if inMemory {
            self.sources = initialSources ?? AltSource.defaultAddedSources
            return
        }

        isLoading = true
        loadFromDiskOrSeed()
        isLoading = false
    }

    // MARK: - Queries & Update Discovery

    var allCollapsedApps: [AltSourceApp] {
        AltSourceApp.collapse(sources.flatMap(\.apps))
    }

    /// Searches all configured sources for a matching App ID with a strictly higher semantic version.
    func availableUpdate(
        forBundleIdentifier bundleIdentifier: String,
        teamID: String? = nil,
        currentVersion: String
    ) -> SourceAppUpdateMatch? {
        var bestMatch: (match: SourceAppUpdateMatch, semver: SemanticVersion)?

        for sourceApp in allCollapsedApps {
            guard let targetVersion = sourceApp.availableUpdateVersion(
                forBundleIdentifier: bundleIdentifier,
                teamID: teamID,
                installedVersion: currentVersion
            ),
            let parsed = SemanticVersion(targetVersion.version) else {
                continue
            }

            let candidate = SourceAppUpdateMatch(
                sourceApp: sourceApp,
                targetVersion: targetVersion,
                currentVersion: currentVersion,
                availableVersion: targetVersion.version
            )

            if let existing = bestMatch {
                if parsed > existing.semver {
                    bestMatch = (candidate, parsed)
                }
            } else {
                bestMatch = (candidate, parsed)
            }
        }

        return bestMatch?.match
    }

    // MARK: - Mutations

    func contains(_ source: AltSource) -> Bool {
        sources.contains {
            $0.id == source.id || $0.sourceURL.caseInsensitiveCompare(source.sourceURL) == .orderedSame
        }
    }

    func contains(urlString: String) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        return sources.contains {
            $0.sourceURL.caseInsensitiveCompare(trimmed) == .orderedSame
        } || pendingRecoveryURLs.contains {
            $0.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    func add(_ source: AltSource) {
        guard !contains(source) else { return }
        pendingRecoveryURLs.removeAll {
            $0.caseInsensitiveCompare(source.sourceURL) == .orderedSame
        }
        sources.append(source)
    }

    func remove(at offsets: IndexSet) {
        var updated = sources
        var removedURLs: [String] = []
        for index in offsets.sorted(by: >) where updated.indices.contains(index) {
            removedURLs.append(updated[index].sourceURL)
            updated.remove(at: index)
        }
        for removedURL in removedURLs {
            pendingRecoveryURLs.removeAll {
                $0.caseInsensitiveCompare(removedURL) == .orderedSame
            }
        }
        sources = updated
    }

    /// Re-fetches any saved custom repository URLs recovered from backup (e.g. after reinstall
    /// or schema migration), keeping failed URLs queued so they are never lost offline.
    func recoverPendingSourcesIfNeeded() async {
        if !pendingRecoveryURLs.isEmpty {
            let urlsToRecover = pendingRecoveryURLs
            var stillPending: [String] = []
            var recovered: [AltSource] = []

            for urlString in urlsToRecover {
                if sources.contains(where: { $0.sourceURL.caseInsensitiveCompare(urlString) == .orderedSame }) {
                    continue
                }

                if let fetched = try? await AltSourceFetcher.fetch(from: urlString) {
                    recovered.append(fetched)
                } else {
                    stillPending.append(urlString)
                }
            }

            // Preserve any URLs that failed to fetch (e.g. offline/timeout) for the next retry.
            pendingRecoveryURLs = stillPending

            if !recovered.isEmpty {
                var merged = sources
                for source in recovered where !merged.contains(where: {
                    $0.id == source.id || $0.sourceURL.caseInsensitiveCompare(source.sourceURL) == .orderedSame
                }) {
                    merged.append(source)
                }
                sources = merged
            } else if !inMemoryOnly {
                persist()
            }
        }

        if needsSchemaRefresh {
            needsSchemaRefresh = false
            await refreshAll()
        }
    }

    /// Fetches fresh repository feeds for all added sources and merges results into the current
    /// `sources` array without overwriting sources added or removed while refreshing.
    func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        await recoverPendingSourcesIfNeeded()

        let targets = sources.map { (id: $0.id, url: $0.sourceURL) }
        var fetchedByURL: [String: AltSource] = [:]

        for target in targets {
            if let fresh = try? await AltSourceFetcher.fetch(from: target.url) {
                fetchedByURL[target.url.lowercased()] = fresh
            }
        }

        guard !fetchedByURL.isEmpty else { return }

        // Merge into the *current* sources array so any repos added/deleted mid-refresh are preserved.
        var merged = sources
        for index in merged.indices {
            let key = merged[index].sourceURL.lowercased()
            if let fresh = fetchedByURL[key] {
                merged[index] = fresh
            }
        }
        sources = merged
    }

    /// Removes the cached `repositories.json` feed file from disk while keeping tracked repository
    /// URLs safely backed up in `UserDefaults` and Keychain so custom sources are never lost.
    func clearDiskFeedCache() {
        guard !inMemoryOnly, let fileURL = storageFileURL else { return }
        let urls = allTrackedSourceURLs()
        userDefaults.set(urls, forKey: StorageKeys.savedURLs)
        userDefaults.set(true, forKey: StorageKeys.hasInitialized)
        if useKeychain {
            Self.saveToKeychain(KeychainSnapshot(initialized: true, urls: urls))
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Persistence

    private static func defaultStorageFileURL() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }

        return appSupport
            .appendingPathComponent("SideCove", isDirectory: true)
            .appendingPathComponent("repositories.json", isDirectory: false)
    }

    /// Combines currently loaded source URLs and any pending recovery URLs (deduplicated)
    /// so custom repositories are never erased while waiting to be re-fetched.
    private func allTrackedSourceURLs() -> [String] {
        var seen: Set<String> = []
        var result: [String] = []

        for urlString in sources.map(\.sourceURL) + pendingRecoveryURLs {
            let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private func loadFromDiskOrSeed() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1. Primary load from Application Support/SideCove/repositories.json.
        if let fileURL = storageFileURL,
           FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL) {
            if let envelope = try? decoder.decode(PersistedEnvelope.self, from: data) {
                let loadedSources: [AltSource]
                if envelope.schemaVersion < PersistedEnvelope.currentSchemaVersion {
                    loadedSources = Self.backfillBuiltInNewsAppIDs(in: envelope.sources)
                    needsSchemaRefresh = true
                } else {
                    loadedSources = envelope.sources
                }

                sources = loadedSources

                // Re-queue any tracked sourceURLs that were not yet materialized in `sources`.
                let loadedURLKeys = Set(loadedSources.map { $0.sourceURL.lowercased() })
                pendingRecoveryURLs = envelope.sourceURLs.filter { url in
                    !loadedURLKeys.contains(url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                }

                persist()
                return
            }

            // Schema-migration fallback: recover URLs from file if cached models changed.
            if let minimal = try? decoder.decode(MinimalURLsEnvelope.self, from: data) {
                hydrateRecoveredURLs(minimal.sourceURLs)
                persist()
                return
            }
        }

        // 2. Fallback to UserDefaults URL list (survives app updates even if cache file is reset).
        if userDefaults.bool(forKey: StorageKeys.hasInitialized),
           let backupURLs = userDefaults.stringArray(forKey: StorageKeys.savedURLs) {
            hydrateRecoveredURLs(backupURLs)
            persist()
            return
        }

        // 3. Fallback to iOS Keychain (survives full app delete + reinstall from Xcode).
        if useKeychain,
           let keychainSnapshot = Self.loadFromKeychain(),
           keychainSnapshot.initialized {
            hydrateRecoveredURLs(keychainSnapshot.urls)
            persist()
            return
        }

        // 4. First-ever launch: seed default repositories and persist immediately.
        sources = AltSource.defaultAddedSources
        persist()
    }

    /// Backfills `appID` on cached built-in news items saved before schema v2.
    private static func backfillBuiltInNewsAppIDs(in cachedSources: [AltSource]) -> [AltSource] {
        let builtInAppIDByNewsID: [String: String] = Dictionary(
            uniqueKeysWithValues: AltSource.recommendedSources
                .flatMap(\.news)
                .compactMap { item in
                    guard let appID = item.appID else { return nil }
                    return (item.id, appID)
                }
        )

        return cachedSources.map { source in
            let updatedNews = source.news.map { item -> AltSourceNewsItem in
                guard item.appID == nil, let backfilledAppID = builtInAppIDByNewsID[item.id] else {
                    return item
                }
                return AltSourceNewsItem(
                    id: item.id,
                    title: item.title,
                    caption: item.caption,
                    sourceName: item.sourceName,
                    sourceIconURL: item.sourceIconURL,
                    imageURL: item.imageURL,
                    articleURL: item.articleURL,
                    date: item.date,
                    tintHex: item.tintHex,
                    appID: backfilledAppID
                )
            }
            return AltSource(
                id: source.id,
                name: source.name,
                subtitle: source.subtitle,
                sourceURL: source.sourceURL,
                iconURL: source.iconURL,
                tintHex: source.tintHex,
                news: updatedNews,
                apps: source.apps
            )
        }
    }

    private func hydrateRecoveredURLs(_ urls: [String]) {
        var hydrated: [AltSource] = []
        var deferred: [String] = []
        var seen: Set<String> = []

        for rawURL in urls {
            let urlString = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !urlString.isEmpty, seen.insert(urlString.lowercased()).inserted else {
                continue
            }

            if let recommended = AltSource.recommendedSources.first(where: {
                $0.sourceURL.caseInsensitiveCompare(urlString) == .orderedSame
            }) {
                hydrated.append(recommended)
            } else {
                deferred.append(urlString)
            }
        }

        sources = hydrated
        pendingRecoveryURLs = deferred
    }

    private func persist() {
        let urls = allTrackedSourceURLs()

        // Tier 2: Container UserDefaults backup.
        userDefaults.set(urls, forKey: StorageKeys.savedURLs)
        userDefaults.set(true, forKey: StorageKeys.hasInitialized)

        // Tier 3: Keychain backup (survives uninstall + reinstall).
        if useKeychain {
            Self.saveToKeychain(KeychainSnapshot(initialized: true, urls: urls))
        }

        // Tier 1: Atomic JSON file in Application Support.
        guard let fileURL = storageFileURL else { return }

        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601

            let envelope = PersistedEnvelope(
                schemaVersion: PersistedEnvelope.currentSchemaVersion,
                sourceURLs: urls,
                sources: sources
            )

            let data = try encoder.encode(envelope)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // URL list remains safely persisted in UserDefaults and Keychain if disk write fails.
        }
    }

    // MARK: - Keychain Backup Helpers

    private static func saveToKeychain(_ snapshot: KeychainSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: StorageKeys.keychainService,
            kSecAttrAccount as String: StorageKeys.keychainAccount
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private static func loadFromKeychain() -> KeychainSnapshot? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: StorageKeys.keychainService,
            kSecAttrAccount as String: StorageKeys.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }

        return try? JSONDecoder().decode(KeychainSnapshot.self, from: data)
    }
}
