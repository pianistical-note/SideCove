//
//  AltSourceModels.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import SwiftUI

/// Normalized storefront category for AltSource apps with SF Symbol and accent styling.
enum AltSourceCategory: Hashable, Codable, Sendable, Identifiable {
    case games
    case productivity
    case music
    case social
    case photography
    case entertainment
    case utilities
    case developerTools
    case education
    case lifestyle
    case custom(String)

    var id: String {
        title.lowercased()
    }

    var title: String {
        switch self {
        case .games: "Games"
        case .productivity: "Productivity"
        case .music: "Music"
        case .social: "Social"
        case .photography: "Photography"
        case .entertainment: "Entertainment"
        case .utilities: "Utilities"
        case .developerTools: "Developer Tools"
        case .education: "Education"
        case .lifestyle: "Lifestyle"
        case .custom(let name): name
        }
    }

    var editorialEyebrow: String {
        switch self {
        case .games: "PLAY MORE"
        case .productivity: "GET THINGS DONE"
        case .music: "LISTEN & CREATE"
        case .social: "STAY CONNECTED"
        case .photography: "CAPTURE & EDIT"
        case .entertainment: "WATCH & STREAM"
        case .utilities: "ESSENTIAL TOOLS"
        case .developerTools: "BUILD & DEBUG"
        case .education: "LEARN & READ"
        case .lifestyle: "EVERYDAY PICKS"
        case .custom: "CURATED COLLECTION"
        }
    }

    var systemImage: String {
        switch self {
        case .games: "gamecontroller.fill"
        case .productivity: "checkmark.circle.fill"
        case .music: "music.note"
        case .social: "bubble.left.and.bubble.right.fill"
        case .photography: "camera.fill"
        case .entertainment: "play.tv.fill"
        case .utilities: "wrench.and.screwdriver.fill"
        case .developerTools: "hammer.fill"
        case .education: "book.fill"
        case .lifestyle: "sparkles"
        case .custom: "square.grid.2x2.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .games: .purple
        case .productivity: .blue
        case .music: .pink
        case .social: .teal
        case .photography: .orange
        case .entertainment: .red
        case .utilities: .indigo
        case .developerTools: .cyan
        case .education: .brown
        case .lifestyle: .green
        case .custom: .accentColor
        }
    }

    var sortPriority: Int {
        switch self {
        case .games: 0
        case .productivity: 1
        case .music: 2
        case .social: 3
        case .photography: 4
        case .entertainment: 5
        case .utilities: 6
        case .developerTools: 7
        case .education: 8
        case .lifestyle: 9
        case .custom: 10
        }
    }

    /// Normalizes raw AltSource category strings (AltStore spec slugs and third-party labels).
    static func from(rawValue: String?) -> AltSourceCategory {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .utilities
        }

        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "&", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        switch normalized {
        case "games", "game", "gaming", "emulator", "emulators":
            return .games
        case "productivity", "business", "office", "notes", "clipboard", "finance":
            return .productivity
        case "music", "audio", "podcasts", "podcast", "radio", "sound":
            return .music
        case "social", "social networking", "messaging", "chat", "communication":
            return .social
        case "photography", "photo", "photos", "photo video", "photo and video", "camera", "graphics", "graphics design":
            return .photography
        case "entertainment", "video", "videos", "streaming", "movies", "tv", "media", "anime", "manga":
            return .entertainment
        case "utilities", "utility", "tools", "system", "tweaks", "other":
            return .utilities
        case "developer", "developer tools", "development", "dev", "devtools", "debugging":
            return .developerTools
        case "education", "books", "reading", "reference", "news", "magazines":
            return .education
        case "lifestyle", "health", "fitness", "health fitness", "weather", "travel", "navigation", "shopping", "food", "sports":
            return .lifestyle
        default:
            return .custom(trimmed.capitalized)
        }
    }

    /// Resolves a category from an AltSource entry, falling back to light keyword inference
    /// only when the source omits `category` or marks it as generic `"other"`.
    static func resolve(rawCategory: String?, appName: String, subtitle: String?) -> AltSourceCategory {
        let trimmed = rawCategory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, trimmed.lowercased() != "other" {
            return from(rawValue: trimmed)
        }

        let haystack = "\(appName) \(subtitle ?? "")".lowercased()

        if haystack.contains("emulator") || haystack.contains("retro") || haystack.contains("game") {
            return .games
        }
        if haystack.contains("spotify") || haystack.contains("music") || haystack.contains("audio") || haystack.contains("podcast") {
            return .music
        }
        if haystack.contains("instagram") || haystack.contains("twitter") || haystack.contains("reddit")
            || haystack.contains("discord") || haystack.contains("tiktok") || haystack.contains("telegram")
            || haystack.contains("whatsapp") || haystack.contains("social") {
            return .social
        }
        if haystack.contains("camera") || haystack.contains("photo") || haystack.contains("raw ") {
            return .photography
        }
        if haystack.contains("youtube") || haystack.contains("twitch") || haystack.contains("stream")
            || haystack.contains("movie") || haystack.contains("anime") || haystack.contains("manga") {
            return .entertainment
        }
        if haystack.contains("clipboard") || haystack.contains("notes") || haystack.contains("calendar")
            || haystack.contains("markdown") || haystack.contains("tasks") {
            return .productivity
        }
        if haystack.contains("debug") || haystack.contains("jit") || haystack.contains("virtual machine")
            || haystack.contains("terminal") || haystack.contains("ssh") {
            return .developerTools
        }

        return .utilities
    }
}

/// Representation of an AltStore / SideStore / Feather compatible repository feed.
struct AltSource: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let sourceURL: String
    let iconURL: URL?
    let tintHex: String
    let news: [AltSourceNewsItem]
    let apps: [AltSourceApp]

    var tintColor: Color {
        Color(altHex: tintHex) ?? .accentColor
    }
}

struct AltSourceNewsItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let caption: String
    let sourceName: String
    let sourceIconURL: URL?
    let imageURL: URL?
    let articleURL: URL?
    let date: Date
    let tintHex: String
    let appID: String?

    var tintColor: Color {
        Color(altHex: tintHex) ?? .accentColor
    }
}

struct AltSourceAppVersion: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let version: String
    let buildVersion: String?
    let date: Date?
    let localizedDescription: String
    let downloadURL: URL?
    let sizeBytes: Int64?
    let minOSVersion: String?
    let sourceName: String
    let bundleIdentifier: String
    let isBeta: Bool

    var sizeDescription: String {
        guard let sizeBytes, sizeBytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var displayVersion: String {
        if let buildVersion, !buildVersion.isEmpty, !version.contains(buildVersion) {
            return "\(version) (\(buildVersion))"
        }
        return version
    }
}

struct AltSourceApp: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let developerName: String
    let subtitle: String
    let localizedDescription: String
    let version: String
    let sizeDescription: String
    let bundleIdentifier: String
    let sourceName: String
    let sourceNames: [String]
    let iconURL: URL?
    let tintHex: String
    let category: String
    let screenshotURLs: [URL]
    let versions: [AltSourceAppVersion]
    let minOSVersion: String?
    let isBeta: Bool

    var tintColor: Color {
        Color(altHex: tintHex) ?? .accentColor
    }

    var latestVersion: AltSourceAppVersion? {
        versions.first(where: { !$0.isBeta }) ?? versions.first
    }

    var latestReleaseDate: Date? {
        versions.compactMap(\.date).max()
    }

    var resolvedCategory: AltSourceCategory {
        AltSourceCategory.from(rawValue: category)
    }

    /// Returns all unique categories represented in `apps`, sorted in storefront order.
    static func categories(in apps: [AltSourceApp]) -> [AltSourceCategory] {
        var unique: Set<AltSourceCategory> = []
        for app in apps {
            unique.insert(app.resolvedCategory)
        }
        return unique.sorted { lhs, rhs in
            if lhs.sortPriority != rhs.sortPriority {
                return lhs.sortPriority < rhs.sortPriority
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    var sourcesSummary: String {
        if sourceNames.count <= 1 {
            return sourceNames.first ?? sourceName
        }
        return "\(sourceNames.count) Sources"
    }

    /// Canonical grouping key so identical apps (including `.beta`/`.alpha`/`.nightly` variants)
    /// collapse into a single listing with a unified version history within and across sources.
    static func canonicalCollapseKey(for bundleIdentifier: String) -> String {
        var normalized = bundleIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let variantSuffixes = [".beta", ".alpha", ".nightly", ".dev", ".altstore"]
        for suffix in variantSuffixes where normalized.hasSuffix(suffix) {
            normalized.removeLast(suffix.count)
            break
        }
        return normalized
    }

    var canonicalCollapseKey: String {
        Self.canonicalCollapseKey(for: bundleIdentifier)
    }

    /// Resolves the corresponding app for a news item's optional `appID` (bundle identifier).
    static func matching(appID: String?, in apps: [AltSourceApp]) -> AltSourceApp? {
        guard let rawID = appID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty else {
            return nil
        }

        let target = rawID.lowercased()

        if let exact = apps.first(where: { $0.bundleIdentifier.lowercased() == target }) {
            return exact
        }

        if let versionMatch = apps.first(where: { app in
            app.versions.contains { $0.bundleIdentifier.lowercased() == target }
        }) {
            return versionMatch
        }

        let canonicalTarget = canonicalCollapseKey(for: target)
        return apps.first(where: { $0.canonicalCollapseKey == canonicalTarget })
    }

    /// Collapses multiple entries of the same app (within one source or across multiple sources)
    /// into a single `AltSourceApp` containing a unified, chronologically sorted version history.
    static func collapse(_ apps: [AltSourceApp]) -> [AltSourceApp] {
        var orderedKeys: [String] = []
        var grouped: [String: [AltSourceApp]] = [:]

        for app in apps {
            let key = app.canonicalCollapseKey
            if grouped[key] == nil {
                orderedKeys.append(key)
            }
            grouped[key, default: []].append(app)
        }

        return orderedKeys.compactMap { key in
            guard let group = grouped[key], !group.isEmpty else { return nil }
            return mergeGroup(group, key: key)
        }
    }

    private static func mergeGroup(_ group: [AltSourceApp], key: String) -> AltSourceApp {
        // Prefer a non-beta entry with an icon and screenshots as the primary presentation record.
        let primary = group.sorted { lhs, rhs in
            if lhs.isBeta != rhs.isBeta { return !lhs.isBeta }
            if (lhs.iconURL != nil) != (rhs.iconURL != nil) { return lhs.iconURL != nil }
            if lhs.screenshotURLs.count != rhs.screenshotURLs.count {
                return lhs.screenshotURLs.count > rhs.screenshotURLs.count
            }
            return lhs.localizedDescription.count > rhs.localizedDescription.count
        }.first ?? group[0]

        // Collect unique source names preserving order.
        var seenSources: Set<String> = []
        var mergedSourceNames: [String] = []
        for entry in group {
            for name in entry.sourceNames where !name.isEmpty {
                if seenSources.insert(name.lowercased()).inserted {
                    mergedSourceNames.append(name)
                }
            }
        }

        // Collect unique screenshots preserving order.
        var seenScreenshots: Set<URL> = []
        var mergedScreenshots: [URL] = []
        for entry in group {
            for url in entry.screenshotURLs {
                if seenScreenshots.insert(url).inserted {
                    mergedScreenshots.append(url)
                }
            }
        }

        // Merge & deduplicate versions across all collapsed entries.
        var seenVersionKeys: Set<String> = []
        var mergedVersions: [AltSourceAppVersion] = []
        for entry in group {
            for entryVersion in entry.versions {
                let dedupeKey = [
                    entryVersion.version.lowercased(),
                    entryVersion.buildVersion?.lowercased() ?? "",
                    entryVersion.sourceName.lowercased(),
                    entryVersion.isBeta ? "beta" : "stable"
                ].joined(separator: "|")

                if seenVersionKeys.insert(dedupeKey).inserted {
                    mergedVersions.append(entryVersion)
                }
            }
        }

        mergedVersions.sort { lhs, rhs in
            switch (lhs.date, rhs.date) {
            case let (lDate?, rDate?) where lDate != rDate:
                return lDate > rDate
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.version.compare(rhs.version, options: .numeric) == .orderedDescending
            }
        }

        let preferredLatest = mergedVersions.first(where: { !$0.isBeta }) ?? mergedVersions.first
        let bestIconURL = primary.iconURL ?? group.compactMap(\.iconURL).first
        let bestSubtitle = primary.subtitle.isEmpty
            ? (group.first(where: { !$0.subtitle.isEmpty })?.subtitle ?? "")
            : primary.subtitle
        let bestDescription = primary.localizedDescription.isEmpty
            ? (group.first(where: { !$0.localizedDescription.isEmpty })?.localizedDescription ?? bestSubtitle)
            : primary.localizedDescription
        let resolvedMinOS = preferredLatest?.minOSVersion ?? primary.minOSVersion ?? group.compactMap(\.minOSVersion).first

        return AltSourceApp(
            id: key,
            name: primary.name,
            developerName: primary.developerName,
            subtitle: bestSubtitle,
            localizedDescription: bestDescription,
            version: preferredLatest?.version ?? primary.version,
            sizeDescription: preferredLatest?.sizeDescription ?? primary.sizeDescription,
            bundleIdentifier: primary.bundleIdentifier,
            sourceName: mergedSourceNames.first ?? primary.sourceName,
            sourceNames: mergedSourceNames.isEmpty ? [primary.sourceName] : mergedSourceNames,
            iconURL: bestIconURL,
            tintHex: primary.tintHex,
            category: primary.category,
            screenshotURLs: mergedScreenshots,
            versions: mergedVersions,
            minOSVersion: resolvedMinOS,
            isBeta: primary.isBeta && mergedVersions.allSatisfy(\.isBeta)
        )
    }

    /// Returns true when an installed app's bundle identifier (including a possible appended `.TEAMID`
    /// suffix from Apple ID signing) matches a source app's bundle identifier.
    nonisolated static func bundleIdentifier(
        _ installedBundleID: String,
        teamID: String? = nil,
        matches sourceBundleID: String
    ) -> Bool {
        let normalizedInstalled = installedBundleID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedSource = sourceBundleID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard !normalizedInstalled.isEmpty, !normalizedSource.isEmpty else {
            return false
        }

        if normalizedInstalled == normalizedSource {
            return true
        }

        if let rawTeamID = teamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTeamID.isEmpty,
           rawTeamID != "—" {
            let suffix = ".\(rawTeamID.lowercased())"
            if normalizedInstalled.hasSuffix(suffix) {
                let baseID = String(normalizedInstalled.dropLast(suffix.count))
                if baseID == normalizedSource {
                    return true
                }
            }
        }

        return false
    }

    /// Returns the highest-version matching `AltSourceAppVersion` strictly newer than `installedVersion`.
    func availableUpdateVersion(
        forBundleIdentifier installedBundleID: String,
        teamID: String? = nil,
        installedVersion: String
    ) -> AltSourceAppVersion? {
        let matchingVersions = versions.filter {
            Self.bundleIdentifier(installedBundleID, teamID: teamID, matches: $0.bundleIdentifier)
        }

        let candidates: [AltSourceAppVersion]
        if !matchingVersions.isEmpty {
            candidates = matchingVersions
        } else if Self.bundleIdentifier(installedBundleID, teamID: teamID, matches: bundleIdentifier) {
            candidates = [
                AltSourceAppVersion(
                    id: "\(id)-\(version)",
                    version: version,
                    buildVersion: nil,
                    date: nil,
                    localizedDescription: "",
                    downloadURL: nil,
                    sizeBytes: nil,
                    minOSVersion: minOSVersion,
                    sourceName: sourceName,
                    bundleIdentifier: bundleIdentifier,
                    isBeta: isBeta
                )
            ]
        } else {
            return nil
        }

        let installedLower = installedBundleID.lowercased()
        let installedIsBeta = installedLower.hasSuffix(".beta")
            || installedLower.hasSuffix(".alpha")
            || (SemanticVersion(installedVersion)?.prerelease.isEmpty == false)

        let channelCandidates: [AltSourceAppVersion]
        if !installedIsBeta {
            let stableOnly = candidates.filter { !$0.isBeta }
            channelCandidates = stableOnly.isEmpty ? candidates : stableOnly
        } else {
            channelCandidates = candidates
        }

        let downloadable = channelCandidates.filter { $0.downloadURL != nil }
        let pool = downloadable.isEmpty ? channelCandidates : downloadable

        let best = pool
            .compactMap { entry -> (version: AltSourceAppVersion, semver: SemanticVersion)? in
                guard let parsed = SemanticVersion(entry.version) else { return nil }
                return (entry, parsed)
            }
            .max { lhs, rhs in
                if lhs.semver != rhs.semver {
                    return lhs.semver < rhs.semver
                }
                switch (lhs.version.date, rhs.version.date) {
                case let (lDate?, rDate?):
                    return lDate < rDate
                case (nil, _?):
                    return true
                default:
                    return false
                }
            }

        guard let best,
              SemanticVersion.isNewer(best.version.version, than: installedVersion) else {
            return nil
        }
        return best.version
    }
}

// MARK: - Semantic Versioning & Update Matching

nonisolated struct SemanticVersion: Comparable, Hashable, Sendable {
    nonisolated enum PrereleaseIdentifier: Comparable, Hashable, Sendable {
        case numeric(Int)
        case alphanumeric(String)

        static func < (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(a), .numeric(b)):
                return a < b
            case (.numeric, .alphanumeric):
                return true
            case (.alphanumeric, .numeric):
                return false
            case let (.alphanumeric(a), .alphanumeric(b)):
                return a < b
            }
        }
    }

    let core: [Int]
    let prerelease: [PrereleaseIdentifier]

    init?(_ raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }

        if let plusIndex = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIndex])
        }

        let coreString: String
        let prereleaseString: String?
        if let dashIndex = cleaned.firstIndex(of: "-") {
            coreString = String(cleaned[..<dashIndex])
            let suffix = String(cleaned[cleaned.index(after: dashIndex)...])
            prereleaseString = suffix.isEmpty ? nil : suffix
        } else {
            coreString = cleaned
            prereleaseString = nil
        }

        let coreParts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard !coreParts.isEmpty else { return nil }

        var parsedCore: [Int] = []
        parsedCore.reserveCapacity(coreParts.count)
        for part in coreParts {
            guard !part.isEmpty, let value = Int(part), value >= 0 else {
                return nil
            }
            parsedCore.append(value)
        }

        var parsedPrerelease: [PrereleaseIdentifier] = []
        if let prereleaseString {
            for token in prereleaseString.split(separator: ".", omittingEmptySubsequences: true) {
                if let numeric = Int(token), numeric >= 0 {
                    parsedPrerelease.append(.numeric(numeric))
                } else {
                    parsedPrerelease.append(.alphanumeric(token.lowercased()))
                }
            }
        }

        self.core = parsedCore
        self.prerelease = parsedPrerelease
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let l = index < lhs.core.count ? lhs.core[index] : 0
            let r = index < rhs.core.count ? rhs.core[index] : 0
            if l != r { return false }
        }
        return lhs.prerelease == rhs.prerelease
    }

    func hash(into hasher: inout Hasher) {
        var trimmed = core
        while trimmed.count > 1 && trimmed.last == 0 {
            trimmed.removeLast()
        }
        hasher.combine(trimmed)
        hasher.combine(prerelease)
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let l = index < lhs.core.count ? lhs.core[index] : 0
            let r = index < rhs.core.count ? rhs.core[index] : 0
            if l != r {
                return l < r
            }
        }

        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty {
            return false
        }
        if lhs.prerelease.isEmpty {
            return false
        }
        if rhs.prerelease.isEmpty {
            return true
        }

        let preCount = min(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<preCount {
            if lhs.prerelease[index] != rhs.prerelease[index] {
                return lhs.prerelease[index] < rhs.prerelease[index]
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidateVersion = SemanticVersion(candidate),
              let currentVersion = SemanticVersion(current) else {
            return false
        }
        return candidateVersion > currentVersion
    }

    static func isEqual(_ lhs: String, to rhs: String) -> Bool {
        guard let l = SemanticVersion(lhs), let r = SemanticVersion(rhs) else {
            return lhs.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(rhs.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }
        return l == r
    }
}

struct SourceAppUpdateMatch: Hashable, Sendable {
    let sourceApp: AltSourceApp
    let targetVersion: AltSourceAppVersion
    let currentVersion: String
    let availableVersion: String
}

// MARK: - Color Hex Helper

extension Color {
    init?(altHex: String) {
        let cleaned = altHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")

        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }

        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        self.init(red: red, green: green, blue: blue)
    }
}

// MARK: - Live AltSource JSON Fetcher

enum AltSourceFetchError: LocalizedError {
    case invalidURL
    case badServerResponse
    case decodingFailed

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            "Enter a valid http:// or https:// repository URL."
        case .badServerResponse:
            "Could not download the repository feed."
        case .decodingFailed:
            "The URL did not return a valid AltSource JSON feed."
        }
    }
}

enum AltSourceFetcher {
    private struct RawSource: Decodable {
        let name: String
        let identifier: String?
        let subtitle: String?
        let description: String?
        let sourceURL: String?
        let iconURL: String?
        let tintColor: String?
        let apps: [RawApp]?
        let news: [RawNewsItem]?
    }

    private struct RawScreenshotObject: Decodable {
        let imageURL: String
    }

    private enum RawScreenshotEntry: Decodable {
        case urlString(String)
        case object(RawScreenshotObject)

        var url: URL? {
            switch self {
            case .urlString(let value): URL(string: value)
            case .object(let obj): URL(string: obj.imageURL)
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                self = .urlString(string)
            } else {
                let object = try container.decode(RawScreenshotObject.self)
                self = .object(object)
            }
        }
    }

    private struct RawCategorizedScreenshots: Decodable {
        let iphone: [RawScreenshotEntry]?
        let ipad: [RawScreenshotEntry]?
    }

    private enum RawScreenshotsField: Decodable {
        case list([RawScreenshotEntry])
        case categorized(RawCategorizedScreenshots)

        var urls: [URL] {
            switch self {
            case .list(let entries):
                return entries.compactMap(\.url)
            case .categorized(let grouped):
                let iphoneURLs = (grouped.iphone ?? []).compactMap(\.url)
                if !iphoneURLs.isEmpty {
                    return iphoneURLs
                }
                return (grouped.ipad ?? []).compactMap(\.url)
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let list = try? container.decode([RawScreenshotEntry].self) {
                self = .list(list)
            } else if let categorized = try? container.decode(RawCategorizedScreenshots.self) {
                self = .categorized(categorized)
            } else {
                self = .list([])
            }
        }
    }

    private struct RawApp: Decodable {
        let name: String
        let bundleIdentifier: String
        let developerName: String?
        let subtitle: String?
        let localizedDescription: String?
        let iconURL: String?
        let tintColor: String?
        let category: String?
        let version: String?
        let versionDate: String?
        let versionDescription: String?
        let downloadURL: String?
        let size: Int64?
        let minOSVersion: String?
        let versions: [RawAppVersion]?
        let screenshots: RawScreenshotsField?
        let screenshotURLs: [String]?
        let beta: Bool?
    }

    private struct RawAppVersion: Decodable {
        let version: String
        let buildVersion: String?
        let date: String?
        let localizedDescription: String?
        let downloadURL: String?
        let size: Int64?
        let minOSVersion: String?
        let isBeta: Bool?
    }

    private struct RawNewsItem: Decodable {
        let title: String
        let identifier: String
        let caption: String
        let tintColor: String?
        let imageURL: String?
        let url: String?
        let date: String?
        let appID: String?
    }

    static func fetch(from urlString: String) async throws -> AltSource {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            throw AltSourceFetchError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw AltSourceFetchError.badServerResponse
        }

        let raw: RawSource
        do {
            raw = try JSONDecoder().decode(RawSource.self, from: data)
        } catch {
            throw AltSourceFetchError.decodingFailed
        }

        let rawApps = raw.apps ?? []
        let firstAppIconURL = rawApps.compactMap { $0.iconURL.flatMap(URL.init(string:)) }.first
        let sourceIconURL = raw.iconURL.flatMap(URL.init(string:)) ?? firstAppIconURL
        let sourceTintHex = raw.tintColor ?? rawApps.first?.tintColor ?? "007AFF"
        let sourceIdentifier = raw.identifier ?? urlString.lowercased()

        let decodedApps: [AltSourceApp] = rawApps.map { app in
            let entryIsBeta = app.beta == true
                || app.bundleIdentifier.lowercased().hasSuffix(".beta")
                || app.bundleIdentifier.lowercased().hasSuffix(".alpha")

            var parsedVersions: [AltSourceAppVersion] = (app.versions ?? []).enumerated().map { index, item in
                AltSourceAppVersion(
                    id: "\(sourceIdentifier)-\(app.bundleIdentifier)-\(item.version)-\(index)",
                    version: item.version,
                    buildVersion: item.buildVersion,
                    date: parseAltSourceDate(item.date),
                    localizedDescription: item.localizedDescription ?? "",
                    downloadURL: item.downloadURL.flatMap(URL.init(string:)),
                    sizeBytes: item.size,
                    minOSVersion: item.minOSVersion,
                    sourceName: raw.name,
                    bundleIdentifier: app.bundleIdentifier,
                    isBeta: item.isBeta ?? entryIsBeta
                )
            }

            if parsedVersions.isEmpty, let legacyVersion = app.version {
                parsedVersions.append(
                    AltSourceAppVersion(
                        id: "\(sourceIdentifier)-\(app.bundleIdentifier)-\(legacyVersion)",
                        version: legacyVersion,
                        buildVersion: nil,
                        date: parseAltSourceDate(app.versionDate),
                        localizedDescription: app.versionDescription ?? "",
                        downloadURL: app.downloadURL.flatMap(URL.init(string:)),
                        sizeBytes: app.size,
                        minOSVersion: app.minOSVersion,
                        sourceName: raw.name,
                        bundleIdentifier: app.bundleIdentifier,
                        isBeta: entryIsBeta
                    )
                )
            }

            let latestVersion = parsedVersions.first
            let versionString = latestVersion?.version ?? app.version ?? "1.0"
            let sizeDescription = latestVersion?.sizeDescription
                ?? app.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                ?? "—"

            let screenshots = (app.screenshots?.urls.isEmpty == false)
                ? (app.screenshots?.urls ?? [])
                : (app.screenshotURLs ?? []).compactMap(URL.init(string:))

            return AltSourceApp(
                id: "\(sourceIdentifier)-\(app.bundleIdentifier)",
                name: app.name,
                developerName: app.developerName ?? raw.name,
                subtitle: app.subtitle ?? app.localizedDescription?.components(separatedBy: .newlines).first ?? "",
                localizedDescription: app.localizedDescription ?? app.subtitle ?? "",
                version: versionString,
                sizeDescription: sizeDescription,
                bundleIdentifier: app.bundleIdentifier,
                sourceName: raw.name,
                sourceNames: [raw.name],
                iconURL: app.iconURL.flatMap(URL.init(string:)),
                tintHex: app.tintColor ?? sourceTintHex,
                category: AltSourceCategory.resolve(
                    rawCategory: app.category,
                    appName: app.name,
                    subtitle: app.subtitle
                ).title,
                screenshotURLs: screenshots,
                versions: parsedVersions,
                minOSVersion: latestVersion?.minOSVersion ?? app.minOSVersion,
                isBeta: entryIsBeta
            )
        }

        let collapsedSourceApps = AltSourceApp.collapse(decodedApps)

        let news: [AltSourceNewsItem] = (raw.news ?? []).map { item in
            let normalizedAppID = item.appID?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedAppID = (normalizedAppID?.isEmpty == false) ? normalizedAppID : nil

            return AltSourceNewsItem(
                id: "\(sourceIdentifier)-\(item.identifier)",
                title: item.title,
                caption: item.caption,
                sourceName: raw.name,
                sourceIconURL: sourceIconURL,
                imageURL: item.imageURL.flatMap(URL.init(string:)),
                articleURL: item.url.flatMap(URL.init(string:)),
                date: parseAltSourceDate(item.date) ?? .now,
                tintHex: item.tintColor ?? sourceTintHex,
                appID: resolvedAppID
            )
        }

        let canonicalSourceURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)

        return AltSource(
            id: sourceIdentifier,
            name: raw.name,
            subtitle: raw.subtitle ?? raw.description ?? url.host ?? "AltSource Repository",
            sourceURL: canonicalSourceURL,
            iconURL: sourceIconURL,
            tintHex: sourceTintHex,
            news: news,
            apps: collapsedSourceApps
        )
    }

    private static func parseAltSourceDate(_ value: String?) -> Date? {
        guard let value else { return nil }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = isoWithFractional.date(from: value) {
            return parsed
        }

        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]
        if let parsed = isoStandard.date(from: value) {
            return parsed
        }

        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        return dayFormatter.date(from: value)
    }

    // MARK: - GitHub Releases Hidden Source Fetcher

    private struct RawGitHubRelease: Decodable {
        let id: Int
        let tagName: String
        let name: String?
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let publishedAt: String?
        let createdAt: String?
        let assets: [RawGitHubAsset]?

        private enum CodingKeys: String, CodingKey {
            case id
            case tagName = "tag_name"
            case name
            case body
            case draft
            case prerelease
            case publishedAt = "published_at"
            case createdAt = "created_at"
            case assets
        }
    }

    private struct RawGitHubAsset: Decodable {
        let id: Int
        let name: String
        let size: Int64?
        let browserDownloadURL: String

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case size
            case browserDownloadURL = "browser_download_url"
        }
    }

    /// Fetches SideCove's hidden self-update source directly from GitHub Releases.
    static func fetchSideCoveGitHubReleasesSource() async throws -> AltSource {
        try await fetchGitHubReleasesSource(
            apiURLString: AltSource.sideCoveGitHubReleasesAPIURL,
            pageURLString: AltSource.sideCoveGitHubReleasesPageURL,
            sourceID: AltSource.sideCoveGitHubReleasesSourceID,
            sourceName: "GitHub Releases",
            appName: "SideCove",
            developerName: "pianistical-note",
            subtitle: "On-device iOS sideloader and app container",
            bundleIdentifier: AltSource.sideCoveCanonicalBundleIdentifier,
            tintHex: "007AFF"
        )
    }

    static func fetchGitHubReleasesSource(
        apiURLString: String,
        pageURLString: String,
        sourceID: String,
        sourceName: String,
        appName: String,
        developerName: String,
        subtitle: String,
        bundleIdentifier: String,
        tintHex: String
    ) async throws -> AltSource {
        guard let url = URL(string: apiURLString) else {
            throw AltSourceFetchError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let hostVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
        request.setValue("SideCove/\(hostVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw AltSourceFetchError.badServerResponse
        }

        return try decodeGitHubReleasesSource(
            from: data,
            pageURLString: pageURLString,
            sourceID: sourceID,
            sourceName: sourceName,
            appName: appName,
            developerName: developerName,
            subtitle: subtitle,
            bundleIdentifier: bundleIdentifier,
            tintHex: tintHex
        )
    }

    static func decodeGitHubReleasesSource(
        from data: Data,
        pageURLString: String,
        sourceID: String,
        sourceName: String,
        appName: String,
        developerName: String,
        subtitle: String,
        bundleIdentifier: String,
        tintHex: String
    ) throws -> AltSource {
        let releases: [RawGitHubRelease]
        do {
            releases = try JSONDecoder().decode([RawGitHubRelease].self, from: data)
        } catch {
            throw AltSourceFetchError.decodingFailed
        }

        let lowerAppName = appName.lowercased()
        var versions: [AltSourceAppVersion] = []

        for release in releases {
            if release.draft == true { continue }

            let ipaAssets = (release.assets ?? []).filter {
                $0.name.lowercased().hasSuffix(".ipa")
            }
            guard let asset = ipaAssets.first(where: { $0.name.lowercased().contains(lowerAppName) }) ?? ipaAssets.first,
                  let downloadURL = URL(string: asset.browserDownloadURL),
                  let versionString = extractSemanticVersion(from: release.tagName, fallbackName: release.name) else {
                continue
            }

            let notes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackNotes = (release.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isPrerelease = (release.prerelease == true)
                || (SemanticVersion(versionString)?.prerelease.isEmpty == false)

            versions.append(
                AltSourceAppVersion(
                    id: "\(sourceID)-\(release.id)-\(asset.id)",
                    version: versionString,
                    buildVersion: nil,
                    date: parseAltSourceDate(release.publishedAt ?? release.createdAt),
                    localizedDescription: notes.isEmpty ? fallbackNotes : notes,
                    downloadURL: downloadURL,
                    sizeBytes: asset.size,
                    minOSVersion: nil,
                    sourceName: sourceName,
                    bundleIdentifier: bundleIdentifier,
                    isBeta: isPrerelease
                )
            )
        }

        versions.sort { lhs, rhs in
            if let lSemver = SemanticVersion(lhs.version),
               let rSemver = SemanticVersion(rhs.version),
               lSemver != rSemver {
                return lSemver > rSemver
            }
            switch (lhs.date, rhs.date) {
            case let (lDate?, rDate?) where lDate != rDate:
                return lDate > rDate
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.version.compare(rhs.version, options: .numeric) == .orderedDescending
            }
        }

        var apps: [AltSourceApp] = []
        if let preferredLatest = versions.first(where: { !$0.isBeta }) ?? versions.first {
            let description = preferredLatest.localizedDescription.isEmpty
                ? subtitle
                : preferredLatest.localizedDescription
            apps.append(
                AltSourceApp(
                    id: AltSourceApp.canonicalCollapseKey(for: bundleIdentifier),
                    name: appName,
                    developerName: developerName,
                    subtitle: subtitle,
                    localizedDescription: description,
                    version: preferredLatest.version,
                    sizeDescription: preferredLatest.sizeDescription,
                    bundleIdentifier: bundleIdentifier,
                    sourceName: sourceName,
                    sourceNames: [sourceName],
                    iconURL: nil,
                    tintHex: tintHex,
                    category: AltSourceCategory.utilities.title,
                    screenshotURLs: [],
                    versions: versions,
                    minOSVersion: nil,
                    isBeta: versions.allSatisfy(\.isBeta)
                )
            )
        }

        return AltSource(
            id: sourceID,
            name: "\(appName) \(sourceName)",
            subtitle: "Official \(appName) releases from GitHub",
            sourceURL: pageURLString,
            iconURL: nil,
            tintHex: tintHex,
            news: [],
            apps: apps
        )
    }

    static func extractSemanticVersion(from tagName: String, fallbackName: String? = nil) -> String? {
        func normalizeDirect(_ raw: String) -> String? {
            var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("v") || candidate.hasPrefix("V") {
                candidate.removeFirst()
            }
            guard !candidate.isEmpty, SemanticVersion(candidate) != nil else {
                return nil
            }
            return candidate
        }

        if let direct = normalizeDirect(tagName) {
            return direct
        }

        let candidates = [tagName, fallbackName].compactMap { $0 }
        let pattern = #"(?i)\bv?(\d+\.\d+(?:\.\d+)*(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }

        for text in candidates {
            if let direct = normalizeDirect(text) {
                return direct
            }
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = regex.firstMatch(in: text, range: nsRange),
               let range = Range(match.range(at: 1), in: text) {
                let extracted = String(text[range])
                if SemanticVersion(extracted) != nil {
                    return extracted
                }
            }
        }

        return nil
    }
}

// MARK: - Default & Recommended Sources (Real Official Icon & Screenshot URLs)

extension AltSource {
    /// Hidden self-update source identifier backed by SideCove's GitHub Releases page.
    static let sideCoveGitHubReleasesSourceID = "com.bertonicsoftwares.SideCove.github-releases"
    static let sideCoveGitHubReleasesPageURL = "https://github.com/pianistical-note/SideCove/releases"
    static let sideCoveGitHubReleasesAPIURL = "https://api.github.com/repos/pianistical-note/SideCove/releases"
    static let sideCoveCanonicalBundleIdentifier = "com.bertonicsoftwares.SideCove"
    /// Pre-loaded default sources with real official icon, screenshot, and version data.
    static let defaultAddedSources: [AltSource] = [
        altStoreClassic,
        sideStoreOfficial
    ]

    /// Curated recommended AltSources shown in the Add AltSource sheet.
    static let recommendedSources: [AltSource] = [
        altStoreClassic,
        sideStoreOfficial,
        stikDebugOfficial,
        liveContainerOfficial,
        provenanceEmu,
        utmOfficial
    ]

    static let altStoreClassic = AltSource(
        id: "com.rileytestut.AltStore",
        name: "AltStore",
        subtitle: "A home for apps that push the boundaries of iOS.",
        sourceURL: "https://apps.altstore.io",
        iconURL: URL(string: "https://user-images.githubusercontent.com/705880/65270980-1eb96f80-dad1-11e9-9367-78ccd25ceb02.png"),
        tintHex: "018084",
        news: [
            AltSourceNewsItem(
                id: "altstore-delta-2.0",
                title: "Delta 2.0 – Our Biggest Update Yet",
                caption: "Featuring an all-new UI, Sega Genesis, Duo support, RetroAchievements, and more!",
                sourceName: "AltStore",
                sourceIconURL: URL(string: "https://user-images.githubusercontent.com/705880/65270980-1eb96f80-dad1-11e9-9367-78ccd25ceb02.png"),
                imageURL: URL(string: "https://cdn.altstore.io/file/altstore/images/delta/delta_2_0_promo_clean.jpg"),
                articleURL: URL(string: "https://altstore.io"),
                date: Calendar.current.date(byAdding: .day, value: -2, to: .now) ?? .now,
                tintHex: "8A28F7",
                appID: "com.rileytestut.Delta"
            ),
            AltSourceNewsItem(
                id: "altstore-2.3-remote",
                title: "Start Sideloading Without a Computer",
                caption: "Install, refresh, and manage apps anywhere on Wi-Fi with Remote AltServer support.",
                sourceName: "AltStore",
                sourceIconURL: URL(string: "https://user-images.githubusercontent.com/705880/65270980-1eb96f80-dad1-11e9-9367-78ccd25ceb02.png"),
                imageURL: URL(string: "https://cdn.altstore.io/file/altstore/images/altstore-classic/altstore_2_3_promo.jpg"),
                articleURL: URL(string: "https://altstore.io"),
                date: Calendar.current.date(byAdding: .day, value: -5, to: .now) ?? .now,
                tintHex: "38B1A5",
                appID: nil
            )
        ],
        apps: [
            AltSourceApp(
                id: "com.rileytestut.delta",
                name: "Delta",
                developerName: "Riley Testut",
                subtitle: "All-in-one classic console emulator",
                localizedDescription: "Delta is an all-in-one emulator for iOS supporting NES, SNES, N64, Game Boy, GBA, Nintendo DS, and Sega Genesis.\n\nIncludes customizable controller skins, save states, cheat codes, RetroAchievements, online DS multiplayer, and hardware game controller support.",
                version: "2.0.2",
                sizeDescription: "198.9 MB",
                bundleIdentifier: "com.rileytestut.Delta",
                sourceName: "AltStore",
                sourceNames: ["AltStore"],
                iconURL: URL(string: "https://cdn.altstore.io/file/altstore/images/delta/Delta4.png"),
                tintHex: "8A28F7",
                category: "Games",
                screenshotURLs: [
                    "https://user-images.githubusercontent.com/705880/277049094-8458028c-92e0-4e73-99de-5dd865b76487.PNG",
                    "https://user-images.githubusercontent.com/705880/277049686-975b9d37-140a-481e-8668-765acdd1dedb.PNG",
                    "https://user-images.githubusercontent.com/705880/277049074-15aabbaf-58f3-4609-b578-60ac7539ced0.PNG",
                    "https://user-images.githubusercontent.com/705880/277049050-e0d90f06-1f38-4736-8c1b-d41ec45d201b.PNG"
                ].compactMap(URL.init(string:)),
                versions: [
                    AltSourceAppVersion(
                        id: "delta-2.0.2",
                        version: "2.0.2",
                        buildVersion: "159",
                        date: Calendar.current.date(byAdding: .day, value: -12, to: .now),
                        localizedDescription: "• Redesigned pause menu and cheats screen for Liquid Glass\n• Recents & Favorites pages in Game Library\n• Full RetroAchievements progress banners\n• Sega Genesis and Epilogue GB/SN Operator support",
                        downloadURL: URL(string: "https://cdn.altstore.io/file/altstore/apps/delta/2_0_b3.ipa"),
                        sizeBytes: 198_892_266,
                        minOSVersion: "17.4",
                        sourceName: "AltStore",
                        bundleIdentifier: "com.rileytestut.Delta",
                        isBeta: false
                    ),
                    AltSourceAppVersion(
                        id: "delta-1.7rc",
                        version: "1.7",
                        buildVersion: "134",
                        date: Calendar.current.date(byAdding: .month, value: -6, to: .now),
                        localizedDescription: "• Added RetroAchievements support for NES, SNES, and N64\n• Online multiplayer WFC server picker for Nintendo DS\n• Controller case skin layout insets",
                        downloadURL: URL(string: "https://cdn.altstore.io/file/altstore/apps/delta/1_7_b5.ipa"),
                        sizeBytes: 196_007_753,
                        minOSVersion: "14.0",
                        sourceName: "AltStore",
                        bundleIdentifier: "com.rileytestut.Delta",
                        isBeta: false
                    )
                ],
                minOSVersion: "17.4",
                isBeta: false
            ),
            AltSourceApp(
                id: "com.rileytestut.clip",
                name: "Clip",
                developerName: "Riley Testut",
                subtitle: "Manage your clipboard history with ease.",
                localizedDescription: "Clip is a simple clipboard manager for iOS and iPadOS that monitors your clipboard in the background.\n\n• Save text, URLs, and images copied to the clipboard\n• Built-in 3rd-party keyboard to paste clippings anywhere\n• Copy, edit, delete, or share any saved clipping",
                version: "1.2",
                sizeDescription: "765 KB",
                bundleIdentifier: "com.rileytestut.Clip",
                sourceName: "AltStore",
                sourceNames: ["AltStore"],
                iconURL: URL(string: "https://user-images.githubusercontent.com/705880/63391981-5326f800-c37a-11e9-99d8-760fd06bb601.png"),
                tintHex: "EC008C",
                category: "Productivity",
                screenshotURLs: [
                    "https://user-images.githubusercontent.com/705880/277759370-15119bc7-a9d9-40a5-9f88-11a8146aba3b.PNG",
                    "https://user-images.githubusercontent.com/705880/277759409-f8bd1286-ce84-4914-96b5-0c611e678918.PNG",
                    "https://user-images.githubusercontent.com/705880/277759432-15a62f4f-8fe8-4a76-b6ec-31631a5eaf0c.PNG"
                ].compactMap(URL.init(string:)),
                versions: [
                    AltSourceAppVersion(
                        id: "clip-1.3b1",
                        version: "1.3b1",
                        buildVersion: "17",
                        date: Calendar.current.date(byAdding: .day, value: -18, to: .now),
                        localizedDescription: "• Automatic silent background saving on iOS 27+\n• Save Clipping App Intent for Shortcuts\n• Initial Liquid Glass UI support and inline text editing",
                        downloadURL: nil,
                        sizeBytes: 4_203_117,
                        minOSVersion: "17.4",
                        sourceName: "AltStore",
                        bundleIdentifier: "com.rileytestut.Clip.Beta",
                        isBeta: true
                    ),
                    AltSourceAppVersion(
                        id: "clip-1.2",
                        version: "1.2",
                        buildVersion: "15",
                        date: Calendar.current.date(byAdding: .month, value: -4, to: .now),
                        localizedDescription: "• Full iPad multi-window support\n• 3rd-party keyboard to paste clippings into any text field",
                        downloadURL: URL(string: "https://cdn.altstore.io/file/altstore/apps/clip/1_2.ipa"),
                        sizeBytes: 765_019,
                        minOSVersion: "16.0",
                        sourceName: "AltStore",
                        bundleIdentifier: "com.rileytestut.Clip",
                        isBeta: false
                    ),
                    AltSourceAppVersion(
                        id: "clip-1.1",
                        version: "1.1",
                        buildVersion: "14",
                        date: Calendar.current.date(byAdding: .year, value: -1, to: .now),
                        localizedDescription: "• Improved background clipboard monitoring on iOS 17",
                        downloadURL: URL(string: "https://cdn.altstore.io/file/altstore/apps/clip/1_1.ipa"),
                        sizeBytes: 601_183,
                        minOSVersion: "15.0",
                        sourceName: "AltStore",
                        bundleIdentifier: "com.rileytestut.Clip",
                        isBeta: false
                    )
                ],
                minOSVersion: "16.0",
                isBeta: false
            )
        ]
    )

    static let sideStoreOfficial = AltSource(
        id: "com.SideStore.SideStore",
        name: "SideStore Official",
        subtitle: "Untethered alternative app store for iOS.",
        sourceURL: "https://apps.sidestore.io",
        iconURL: URL(string: "https://apps.sidestore.io/apps/sidestore/v0.1.1/icon.png"),
        tintHex: "A405FA",
        news: [
            AltSourceNewsItem(
                id: "sidestore-update-062",
                title: "SideStore 0.6.2 Released",
                caption: "Stability improvements for AltSource feeds, loopback VPN installs, and provisioning profile refreshes.",
                sourceName: "SideStore Official",
                sourceIconURL: URL(string: "https://apps.sidestore.io/apps/sidestore/v0.1.1/icon.png"),
                imageURL: nil,
                articleURL: URL(string: "https://github.com/SideStore/SideStore/releases/tag/0.6.2"),
                date: Calendar.current.date(byAdding: .day, value: -1, to: .now) ?? .now,
                tintHex: "A405FA",
                appID: "com.SideStore.SideStore"
            )
        ],
        apps: [
            AltSourceApp(
                id: "com.sidestore.sidestore",
                name: "SideStore",
                developerName: "SideStore Team",
                subtitle: "Sideload and refresh apps over loopback VPN",
                localizedDescription: "SideStore is an alternative app store for non-jailbroken iOS devices that resigns and installs IPAs directly on-device using a local loopback VPN.",
                version: "0.6.2",
                sizeDescription: "28.9 MB",
                bundleIdentifier: "com.SideStore.SideStore",
                sourceName: "SideStore Official",
                sourceNames: ["SideStore Official"],
                iconURL: URL(string: "https://apps.sidestore.io/apps/sidestore/v0.1.1/icon.png"),
                tintHex: "A405FA",
                category: "Utilities",
                screenshotURLs: [
                    "https://apps.sidestore.io/apps/sidestore/v0.1.1/browse-dark.png",
                    "https://apps.sidestore.io/apps/sidestore/v0.1.1/apps-dark.png",
                    "https://apps.sidestore.io/apps/sidestore/v0.1.1/news-dark.png"
                ].compactMap(URL.init(string:)),
                versions: [
                    AltSourceAppVersion(
                        id: "sidestore-0.6.2",
                        version: "0.6.2",
                        buildVersion: nil,
                        date: Calendar.current.date(byAdding: .month, value: -3, to: .now),
                        localizedDescription: "• Bulk source staging and stability improvements\n• Improved loopback VPN transport and profile renewal\n• Certificate import/export support",
                        downloadURL: URL(string: "https://github.com/SideStore/SideStore/releases/download/0.6.2/SideStore.ipa"),
                        sizeBytes: 28_873_303,
                        minOSVersion: "16.0",
                        sourceName: "SideStore Official",
                        bundleIdentifier: "com.SideStore.SideStore",
                        isBeta: false
                    ),
                    AltSourceAppVersion(
                        id: "sidestore-0.5.10",
                        version: "0.5.10",
                        buildVersion: nil,
                        date: Calendar.current.date(byAdding: .month, value: -9, to: .now),
                        localizedDescription: "• Source stability patch and Anisette server fallback improvements",
                        downloadURL: URL(string: "https://github.com/SideStore/SideStore/releases/download/0.5.10/SideStore.ipa"),
                        sizeBytes: 9_300_000,
                        minOSVersion: "15.0",
                        sourceName: "SideStore Official",
                        bundleIdentifier: "com.SideStore.SideStore",
                        isBeta: false
                    )
                ],
                minOSVersion: "16.0",
                isBeta: false
            )
        ]
    )

    static let stikDebugOfficial = AltSource(
        id: "com.stik.stikdebug",
        name: "StikDebug Source",
        subtitle: "Official AltSource for StikDebug on-device JIT.",
        sourceURL: "https://stikdebug.xyz/index.json",
        iconURL: URL(string: "https://raw.githubusercontent.com/StikDebug/StikDebug/main/assets/StikDebug.png"),
        tintHex: "3B86F7",
        news: [],
        apps: [
            AltSourceApp(
                id: "com.stik.stikdebug",
                name: "StikDebug",
                developerName: "StikDebug Team",
                subtitle: "On-device JIT enabler and device toolbox.",
                localizedDescription: "An on-device debugger and developer toolbox for iOS 17.4+ powered by idevice with pre-TXM and iOS 26/27 TXM JIT support.",
                version: "3.4.0",
                sizeDescription: "17.4 MB",
                bundleIdentifier: "com.stik.stikdebug",
                sourceName: "StikDebug Source",
                sourceNames: ["StikDebug Source"],
                iconURL: URL(string: "https://raw.githubusercontent.com/StikDebug/StikDebug/main/assets/StikDebug.png"),
                tintHex: "3B86F7",
                category: "Developer Tools",
                screenshotURLs: [
                    "https://stikdebug.xyz/assets/source/home.png",
                    "https://stikdebug.xyz/assets/source/scripts.png",
                    "https://stikdebug.xyz/assets/source/settings.png"
                ].compactMap(URL.init(string:)),
                versions: [
                    AltSourceAppVersion(
                        id: "stikdebug-3.4.0",
                        version: "3.4.0",
                        buildVersion: nil,
                        date: Calendar.current.date(byAdding: .day, value: -8, to: .now),
                        localizedDescription: "• Loopback VPN migration and reliability fixes\n• Proper Apple TV support\n• Expanded supported app script catalog",
                        downloadURL: URL(string: "https://github.com/StikDebug/StikDebug/releases/download/3.4.0/StikDebug-3.4.0.ipa"),
                        sizeBytes: 17_399_661,
                        minOSVersion: "17.4",
                        sourceName: "StikDebug Source",
                        bundleIdentifier: "com.stik.stikdebug",
                        isBeta: false
                    )
                ],
                minOSVersion: "17.4",
                isBeta: false
            )
        ]
    )

    static let liveContainerOfficial = AltSource(
        id: "com.livecontainer.source",
        name: "LiveContainer",
        subtitle: "Run iOS apps without actually installing them.",
        sourceURL: "https://github.com/LiveContainer/LiveContainer/releases/download/1.0/apps.json",
        iconURL: URL(string: "https://raw.githubusercontent.com/LiveContainer/LiveContainer/main/screenshots/AppIcon1024.png"),
        tintHex: "0784FC",
        news: [],
        apps: [
            AltSourceApp(
                id: "com.kdt.livecontainer",
                name: "LiveContainer",
                developerName: "LiveContainer Team",
                subtitle: "Run iOS apps without actually installing them!",
                localizedDescription: "Executes guest IPAs inside a host container with multithreaded JIT-less re-signing, per-app data isolation, storage management, and multitasking windows.",
                version: "3.8.0",
                sizeDescription: "4.7 MB",
                bundleIdentifier: "com.kdt.livecontainer",
                sourceName: "LiveContainer",
                sourceNames: ["LiveContainer"],
                iconURL: URL(string: "https://raw.githubusercontent.com/LiveContainer/LiveContainer/main/screenshots/AppIcon1024.png"),
                tintHex: "0784FC",
                category: "Utilities",
                screenshotURLs: [
                    "https://raw.githubusercontent.com/LiveContainer/LiveContainer/main/screenshots/1.png"
                ].compactMap(URL.init(string:)),
                versions: [
                    AltSourceAppVersion(
                        id: "livecontainer-3.8.0",
                        version: "3.8.0",
                        buildVersion: nil,
                        date: Calendar.current.date(byAdding: .month, value: -2, to: .now),
                        localizedDescription: "• New storage management breakdown & cache cleaner\n• Per-app multitask preferences and improved dock padding\n• Multithreaded JIT-less signing for apps and tweaks\n• Added support for iOS 27",
                        downloadURL: URL(string: "https://github.com/LiveContainer/LiveContainer/releases/download/3.8.0/LiveContainer.ipa"),
                        sizeBytes: 4_707_271,
                        minOSVersion: "16.0",
                        sourceName: "LiveContainer",
                        bundleIdentifier: "com.kdt.livecontainer",
                        isBeta: false
                    )
                ],
                minOSVersion: "16.0",
                isBeta: false
            )
        ]
    )

    static let provenanceEmu = AltSource(
        id: "com.provenance-emu.provenance.altstore",
        name: "Provenance Emulator",
        subtitle: "Multi-system retro emulator for iOS & tvOS.",
        sourceURL: "https://provenance-emu.com/apps.json",
        iconURL: URL(string: "https://raw.githubusercontent.com/Provenance-Emu/Provenance/develop/Provenance/Resources/Assets.xcassets/AppIcon.appiconset/iTunesArtwork%402x.png"),
        tintHex: "8A2BE2",
        news: [],
        apps: [
            AltSourceApp(
                id: "org.provenance-emu.provenance",
                name: "Provenance",
                developerName: "Provenance-EMU",
                subtitle: "Multi-system retro emulator for iOS & tvOS",
                localizedDescription: "Provenance supports 60+ retro gaming systems including NES, SNES, N64, Genesis, PlayStation, GBA, Dreamcast, and more with iCloud sync, Metal shaders, and controller skins.",
                version: "3.3.0",
                sizeDescription: "1.08 GB",
                bundleIdentifier: "org.provenance-emu.provenance",
                sourceName: "Provenance Emulator",
                sourceNames: ["Provenance Emulator"],
                iconURL: URL(string: "https://raw.githubusercontent.com/Provenance-Emu/Provenance/develop/Provenance/Resources/Assets.xcassets/AppIcon.appiconset/iTunesArtwork%402x.png"),
                tintHex: "8A2BE2",
                category: "Games",
                screenshotURLs: [],
                versions: [
                    AltSourceAppVersion(
                        id: "provenance-3.4.0-alpha",
                        version: "3.4.0-alpha",
                        buildVersion: "11787",
                        date: .now,
                        localizedDescription: "• Latest develop branch build with input navigation and controller shortcut improvements",
                        downloadURL: URL(string: "https://github.com/Provenance-Emu/Provenance/releases/download/alpha/Provenance-iOS-NoExtensions.ipa"),
                        sizeBytes: 826_626_764,
                        minOSVersion: "17.0",
                        sourceName: "Provenance Emulator",
                        bundleIdentifier: "org.provenance-emu.provenance.alpha",
                        isBeta: true
                    ),
                    AltSourceAppVersion(
                        id: "provenance-3.3.0",
                        version: "3.3.0",
                        buildVersion: nil,
                        date: Calendar.current.date(byAdding: .month, value: -6, to: .now),
                        localizedDescription: "• Full iCloud / CloudKit sync for ROMs, save states, and artwork\n• Unified Metal video filters & shaders\n• Core and controller fixes across RetroArch, Dolphin, and Mupen64Plus",
                        downloadURL: URL(string: "https://github.com/Provenance-Emu/Provenance/releases/download/3.3.0/Provenance-3.3.0-iOS.ipa"),
                        sizeBytes: 1_076_407_494,
                        minOSVersion: "16.0",
                        sourceName: "Provenance Emulator",
                        bundleIdentifier: "org.provenance-emu.provenance",
                        isBeta: false
                    )
                ],
                minOSVersion: "16.0",
                isBeta: false
            )
        ]
    )

    static let utmOfficial = AltSource(
        id: "com.utmapp.repos.UTM",
        name: "UTM Repository",
        subtitle: "Virtual machines for iOS (with JIT support).",
        sourceURL: "https://alt.getutm.app",
        iconURL: URL(string: "https://alt.getutm.app/icon.png"),
        tintHex: "1A2CC2",
        news: [],
        apps: [
            AltSourceApp(
                id: "com.utmapp.utm",
                name: "UTM",
                developerName: "osy",
                subtitle: "Virtual machines for iOS (with JIT support)",
                localizedDescription: "UTM is a full-featured QEMU virtual machine host for iOS allowing you to run Windows, Linux, and 30+ processor architectures natively on iPhone and iPad.",
                version: "5.0.9",
                sizeDescription: "150.7 MB",
                bundleIdentifier: "com.utmapp.UTM",
                sourceName: "UTM Repository",
                sourceNames: ["UTM Repository"],
                iconURL: URL(string: "https://alt.getutm.app/icon.png"),
                tintHex: "1A2CC2",
                category: "Developer Tools",
                screenshotURLs: [
                    "https://alt.getutm.app/screen0.png",
                    "https://alt.getutm.app/screen1.png",
                    "https://alt.getutm.app/screen2.png",
                    "https://alt.getutm.app/screen3.png"
                ].compactMap(URL.init(string:)),
                versions: [
                    AltSourceAppVersion(
                        id: "utm-5.0.9",
                        version: "5.0.9",
                        buildVersion: nil,
                        date: Calendar.current.date(byAdding: .day, value: -35, to: .now),
                        localizedDescription: "• Snapshots tab to save and restore QEMU VM state on iOS 26+\n• Vulkan 1.3 graphics support for Linux guests\n• Improved touch controls and external display scaling",
                        downloadURL: URL(string: "https://github.com/utmapp/UTM/releases/download/v5.0.9-2/UTM.ipa"),
                        sizeBytes: 150_730_029,
                        minOSVersion: "15.0",
                        sourceName: "UTM Repository",
                        bundleIdentifier: "com.utmapp.UTM",
                        isBeta: false
                    )
                ],
                minOSVersion: "15.0",
                isBeta: false
            )
        ]
    )
}
