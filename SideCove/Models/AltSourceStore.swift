//
//  AltSourceStore.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import Observation
import Security

/// Persists added AltSource repositories reliably across three layers:
/// 1. `Application Support/SideCove/repositories.json` (full cached feeds, ordered URLs, hidden sources)
/// 2. `UserDefaults` (container-level ordered URL list fallback)
/// 3. iOS Keychain (`kSecClassGenericPassword`, survives app delete + reinstall)
///
/// Persistence is driven explicitly by mutations and armed only after initial load completes,
/// preventing `@Observable` initializer assignments from ever overwriting stored state.
@Observable
final class AltSourceStore {
    // MARK: - Persistence Models

    /// Decodes an array of elements while skipping individual corrupted entries so a single
    /// schema mismatch never discards the rest of the cached repositories.
    private struct LossyDecodableArray<Element: Decodable>: Decodable {
        private struct AnyDecodable: Decodable {}

        let elements: [Element]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var decoded: [Element] = []
            while !container.isAtEnd {
                if let element = try? container.decode(Element.self) {
                    decoded.append(element)
                } else {
                    _ = try? container.decode(AnyDecodable.self)
                }
            }
            self.elements = decoded
        }
    }

    private struct PersistedEnvelope: Codable {
        static let currentSchemaVersion = 3

        let schemaVersion: Int
        let hasInitialized: Bool
        let savedSourceURLs: [String]
        let sources: [AltSource]
        let hiddenSources: [AltSource]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case hasInitialized
            case savedSourceURLs
            case sourceURLs // Legacy v1/v2 key
            case sources
            case hiddenSources
        }

        init(
            schemaVersion: Int,
            hasInitialized: Bool,
            savedSourceURLs: [String],
            sources: [AltSource],
            hiddenSources: [AltSource]
        ) {
            self.schemaVersion = schemaVersion
            self.hasInitialized = hasInitialized
            self.savedSourceURLs = savedSourceURLs
            self.sources = sources
            self.hiddenSources = hiddenSources
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.hasInitialized = try container.decodeIfPresent(Bool.self, forKey: .hasInitialized) ?? true

            if let modernURLs = try container.decodeIfPresent([String].self, forKey: .savedSourceURLs) {
                self.savedSourceURLs = modernURLs
            } else if let legacyURLs = try container.decodeIfPresent([String].self, forKey: .sourceURLs) {
                self.savedSourceURLs = legacyURLs
            } else {
                self.savedSourceURLs = []
            }

            if let lossySources = try container.decodeIfPresent(LossyDecodableArray<AltSource>.self, forKey: .sources) {
                self.sources = lossySources.elements
            } else {
                self.sources = []
            }

            if let lossyHidden = try container.decodeIfPresent(LossyDecodableArray<AltSource>.self, forKey: .hiddenSources) {
                self.hiddenSources = lossyHidden.elements
            } else {
                self.hiddenSources = []
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(hasInitialized, forKey: .hasInitialized)
            try container.encode(savedSourceURLs, forKey: .savedSourceURLs)
            // Keep legacy key populated too for clean downgrade/migration resilience.
            try container.encode(savedSourceURLs, forKey: .sourceURLs)
            try container.encode(sources, forKey: .sources)
            try container.encode(hiddenSources, forKey: .hiddenSources)
        }
    }

    /// Minimal envelope used to recover saved repository URLs even if cached model fields change.
    private struct MinimalURLsEnvelope: Decodable {
        let urls: [String]

        private enum CodingKeys: String, CodingKey {
            case savedSourceURLs
            case sourceURLs
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let modern = try container.decodeIfPresent([String].self, forKey: .savedSourceURLs) {
                self.urls = modern
            } else if let legacy = try container.decodeIfPresent([String].self, forKey: .sourceURLs) {
                self.urls = legacy
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.savedSourceURLs,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Neither savedSourceURLs nor sourceURLs was present."
                    )
                )
            }
        }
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

    // MARK: - Observable State (No `didSet` persistence side effects)

    private(set) var sources: [AltSource] = []

    /// Internal hidden sources (such as SideCove's own GitHub Releases feed) that participate in
    /// update checks without appearing in Today, Search, or the user's editable Sources list.
    private(set) var hiddenSources: [AltSource] = []

    /// Saved custom source URLs recovered from backup storage that are awaiting network re-fetch.
    private(set) var pendingRecoveryURLs: [String] = []

    // MARK: - Non-Observed Internals

    @ObservationIgnored private let inMemoryOnly: Bool
    @ObservationIgnored private let useKeychain: Bool
    @ObservationIgnored private let storageFileURL: URL?
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private var isPersistenceArmed = false
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var isRecoveringPendingSources = false
    @ObservationIgnored private var isRefreshingHiddenSources = false
    @ObservationIgnored private var lastHiddenSourceRefreshAt: Date?
    @ObservationIgnored private var needsSchemaRefresh = false

    // MARK: - Lifecycle

    init(
        inMemory: Bool = false,
        initialSources: [AltSource]? = nil,
        initialHiddenSources: [AltSource] = [],
        storageFileURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        useKeychain: Bool? = nil
    ) {
        self.inMemoryOnly = inMemory
        self.userDefaults = userDefaults
        self.storageFileURL = storageFileURL ?? Self.defaultStorageFileURL()
        // Default to Keychain backup for production persistence; disable in previews & isolated custom-path instances.
        self.useKeychain = useKeychain ?? (!inMemory && storageFileURL == nil)

        if inMemory {
            self.sources = initialSources ?? AltSource.defaultAddedSources
            self.hiddenSources = initialHiddenSources
            self.pendingRecoveryURLs = []
            self.isPersistenceArmed = false
            return
        }

        let shouldWriteBack = loadInitialStateFromStorage()
        self.isPersistenceArmed = true
        if shouldWriteBack {
            saveState()
        }
    }

    // MARK: - Queries & Update Discovery

    var allCollapsedApps: [AltSourceApp] {
        AltSourceApp.collapse(sources.flatMap(\.apps))
    }

    private var allUpdateApps: [AltSourceApp] {
        AltSourceApp.collapse((sources + hiddenSources).flatMap(\.apps))
    }

    /// Searches all configured visible and hidden sources for a matching App ID with a strictly higher semantic version.
    func availableUpdate(
        forBundleIdentifier bundleIdentifier: String,
        teamID: String? = nil,
        currentVersion: String,
        isHostApp: Bool = false
    ) -> SourceAppUpdateMatch? {
        var bestMatch: (match: SourceAppUpdateMatch, semver: SemanticVersion)?

        func consider(_ sourceApp: AltSourceApp, lookupBundleID: String, lookupTeamID: String?) {
            guard let targetVersion = sourceApp.availableUpdateVersion(
                forBundleIdentifier: lookupBundleID,
                teamID: lookupTeamID,
                installedVersion: currentVersion
            ),
            let parsed = SemanticVersion(targetVersion.version) else {
                return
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

        for sourceApp in allUpdateApps {
            consider(sourceApp, lookupBundleID: bundleIdentifier, lookupTeamID: teamID)
        }

        // Ensure SideCove's host app always matches its hidden GitHub Releases source even if
        // sideloaded under a custom bundle identifier or without a Team ID in debug builds.
        if isHostApp,
           let sideCoveHiddenSource = hiddenSources.first(where: { $0.id == AltSource.sideCoveGitHubReleasesSourceID }) {
            for sourceApp in sideCoveHiddenSource.apps {
                consider(sourceApp, lookupBundleID: sourceApp.bundleIdentifier, lookupTeamID: nil)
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
        saveState()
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
        saveState()
    }

    /// Explicitly flushes the current source list and cached feeds to persistent storage.
    func flushPersistence() {
        saveState()
    }

    /// Re-fetches any saved custom repository URLs recovered from backup (e.g. after cache clear,
    /// reinstall, or schema migration), keeping failed URLs queued so they are never lost offline.
    func recoverPendingSourcesIfNeeded() async {
        guard !inMemoryOnly, !isRecoveringPendingSources else { return }
        isRecoveringPendingSources = true
        defer { isRecoveringPendingSources = false }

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

            // Preserve any URLs that failed to fetch (e.g. offline/timeout) for the next retry,
            // plus any URLs that may have been queued while this task was awaiting network I/O.
            let recoveredKeys = Set(recovered.map { $0.sourceURL.lowercased() })
            let existingKeys = Set(sources.map { $0.sourceURL.lowercased() })
            var nextPending = stillPending
            for existingPending in pendingRecoveryURLs {
                let key = existingPending.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !recoveredKeys.contains(key),
                   !existingKeys.contains(key),
                   !nextPending.contains(where: { $0.caseInsensitiveCompare(existingPending) == .orderedSame }) {
                    nextPending.append(existingPending)
                }
            }
            pendingRecoveryURLs = nextPending

            if !recovered.isEmpty {
                var merged = sources
                for source in recovered where !merged.contains(where: {
                    $0.id == source.id || $0.sourceURL.caseInsensitiveCompare(source.sourceURL) == .orderedSame
                }) {
                    merged.append(source)
                }
                sources = merged
            }

            saveState()
        }

        if needsSchemaRefresh {
            needsSchemaRefresh = false
            await refreshAll()
        }
    }

    /// Refreshes internal hidden update sources (e.g., SideCove's GitHub Releases feed).
    func refreshHiddenSources(force: Bool = true) async {
        guard !inMemoryOnly, !isRefreshingHiddenSources else { return }
        if !force,
           let lastRefresh = lastHiddenSourceRefreshAt,
           Date().timeIntervalSince(lastRefresh) < 900 {
            return
        }

        isRefreshingHiddenSources = true
        defer { isRefreshingHiddenSources = false }

        if let sideCoveReleaseSource = try? await AltSourceFetcher.fetchSideCoveGitHubReleasesSource() {
            lastHiddenSourceRefreshAt = Date()
            var updated = hiddenSources.filter { $0.id != AltSource.sideCoveGitHubReleasesSourceID }
            updated.append(sideCoveReleaseSource)
            hiddenSources = updated
            saveState()
        }
    }

    func refreshHiddenSourcesIfStale(maxAge: TimeInterval = 900) async {
        guard !inMemoryOnly else { return }
        if let lastRefresh = lastHiddenSourceRefreshAt,
           Date().timeIntervalSince(lastRefresh) < maxAge {
            return
        }
        await refreshHiddenSources(force: true)
    }

    /// Fetches fresh repository feeds for all added sources (plus hidden self-update sources)
    /// and merges results into the current `sources` array without overwriting sources added or removed while refreshing.
    func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        await recoverPendingSourcesIfNeeded()
        await refreshHiddenSources(force: true)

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
        saveState()
    }

    /// Removes the cached `repositories.json` feed file from disk while keeping tracked repository
    /// URLs safely backed up in `UserDefaults` and Keychain so custom sources are never lost.
    func clearDiskFeedCache() {
        guard !inMemoryOnly, let fileURL = storageFileURL else { return }
        let urls = allTrackedSourceURLs()
        saveBackupURLs(urls)
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Persistence Implementation

    private static func defaultStorageFileURL() -> URL? {
        if let internalRoot = ContainerStorage.internalRootURL {
            return internalRoot.appendingPathComponent("repositories.json", isDirectory: false)
        }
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

    /// Combines currently loaded source URLs and any pending recovery URLs (deduplicated, preserving order)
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

    /// Loads persisted sources from disk, UserDefaults, or Keychain — or seeds defaults on first launch.
    /// Returns `true` if storage should be written back immediately once persistence is armed.
    private func loadInitialStateFromStorage() -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1. Primary load from Application Support/SideCove/repositories.json.
        if let fileURL = storageFileURL,
           FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL),
           !data.isEmpty {
            if let envelope = try? decoder.decode(PersistedEnvelope.self, from: data) {
                var loadedSources = envelope.sources
                var requiresSave = false

                if envelope.schemaVersion < 2 {
                    loadedSources = Self.backfillBuiltInNewsAppIDs(in: loadedSources)
                    needsSchemaRefresh = true
                    requiresSave = true
                } else if envelope.schemaVersion < PersistedEnvelope.currentSchemaVersion {
                    requiresSave = true
                }

                // Re-queue any tracked savedSourceURLs that were not materialized in `loadedSources`
                // (e.g., an entry skipped by lossy decoding or saved while offline).
                let loadedURLKeys = Set(loadedSources.map {
                    $0.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                })
                let missingURLs = envelope.savedSourceURLs.filter { url in
                    let normalized = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return !normalized.isEmpty && !loadedURLKeys.contains(normalized)
                }

                var hydratedMissing: [AltSource] = []
                var deferredMissing: [String] = []
                for rawURL in missingURLs {
                    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let recommended = AltSource.recommendedSources.first(where: {
                        $0.sourceURL.caseInsensitiveCompare(trimmed) == .orderedSame
                    }) {
                        hydratedMissing.append(recommended)
                        requiresSave = true
                    } else {
                        deferredMissing.append(trimmed)
                    }
                }

                self.sources = loadedSources + hydratedMissing
                self.hiddenSources = envelope.hiddenSources
                self.pendingRecoveryURLs = deferredMissing

                // Keep UserDefaults & Keychain backups synchronized if they lag behind disk.
                let trackedURLs = allTrackedSourceURLs()
                let storedDefaultsURLs = userDefaults.stringArray(forKey: StorageKeys.savedURLs)
                if !userDefaults.bool(forKey: StorageKeys.hasInitialized) || storedDefaultsURLs != trackedURLs {
                    requiresSave = true
                }

                return requiresSave
            }

            // Schema-migration fallback: recover URLs from file even if cached models changed.
            if let minimal = try? decoder.decode(MinimalURLsEnvelope.self, from: data) {
                hydrateRecoveredURLs(minimal.urls)
                return true
            }
        }

        // 2. Fallback to UserDefaults URL list (survives disk cache clear or app update).
        if userDefaults.bool(forKey: StorageKeys.hasInitialized),
           let backupURLs = userDefaults.stringArray(forKey: StorageKeys.savedURLs) {
            hydrateRecoveredURLs(backupURLs)
            return true
        }

        // 3. Fallback to iOS Keychain (survives full app delete + reinstall).
        if useKeychain,
           let keychainSnapshot = Self.loadFromKeychain(),
           keychainSnapshot.initialized {
            hydrateRecoveredURLs(keychainSnapshot.urls)
            return true
        }

        // 4. First-ever launch: seed default repositories and persist immediately.
        self.sources = AltSource.defaultAddedSources
        self.hiddenSources = []
        self.pendingRecoveryURLs = []
        return true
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

        self.sources = hydrated
        self.hiddenSources = []
        self.pendingRecoveryURLs = deferred
    }

    private func saveBackupURLs(_ urls: [String]) {
        userDefaults.set(urls, forKey: StorageKeys.savedURLs)
        userDefaults.set(true, forKey: StorageKeys.hasInitialized)

        if useKeychain {
            Self.saveToKeychain(KeychainSnapshot(initialized: true, urls: urls))
        }
    }

    private func saveState() {
        guard isPersistenceArmed, !inMemoryOnly else { return }

        let urls = allTrackedSourceURLs()

        // Tier 2 & Tier 3: UserDefaults and Keychain backups.
        saveBackupURLs(urls)

        // Tier 1: Atomic JSON file in Application Support/SideCove/repositories.json.
        guard let fileURL = storageFileURL else { return }

        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601

            let envelope = PersistedEnvelope(
                schemaVersion: PersistedEnvelope.currentSchemaVersion,
                hasInitialized: true,
                savedSourceURLs: urls,
                sources: sources,
                hiddenSources: hiddenSources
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
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus != errSecItemNotFound {
            SecItemDelete(baseQuery as CFDictionary)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(addQuery as CFDictionary, nil)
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
