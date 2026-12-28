//
//  StorageManager.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import Observation

// MARK: - Storage Categories & Models

nonisolated enum StorageCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case caches
    case downloads
    case certificates
    case pairingAndAuth
    case appData

    var id: String { rawValue }

    var title: String {
        switch self {
        case .caches:
            "Caches"
        case .downloads:
            "Downloads & Staging"
        case .certificates:
            "Certificates"
        case .pairingAndAuth:
            "Pairing & Auth"
        case .appData:
            "Sources & App Data"
        }
    }

    var shortLegendTitle: String {
        switch self {
        case .caches:
            "Caches"
        case .downloads:
            "Downloads"
        case .certificates:
            "Certificates"
        case .pairingAndAuth:
            "Pairing & Auth"
        case .appData:
            "App Data"
        }
    }

    var systemImage: String {
        switch self {
        case .caches:
            "square.stack.3d.up.fill"
        case .downloads:
            "arrow.down.circle.fill"
        case .certificates:
            "checkmark.seal.fill"
        case .pairingAndAuth:
            "key.fill"
        case .appData:
            "folder.fill"
        }
    }
}

nonisolated struct StoredFileItem: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let name: String
    let detail: String
    let sizeBytes: Int64
    let modifiedAt: Date?
    let isDirectory: Bool
    let category: StorageCategory
    let isOrphaned: Bool
}

nonisolated struct CertificateStorageItem: Identifiable, Hashable, Sendable {
    let id: UUID
    let displayName: String
    let teamName: String
    let profileName: String
    let sizeBytes: Int64
    let expirationSummary: String
    let isExpiredOrRevoked: Bool
    let isActive: Bool
}

nonisolated struct StorageCategoryBreakdown: Identifiable, Hashable, Sendable {
    let category: StorageCategory
    let sizeBytes: Int64
    let itemCount: Int

    var id: StorageCategory { category }
}

nonisolated struct StorageSnapshot: Sendable {
    let scannedAt: Date
    let totalUsedBytes: Int64
    let deviceAvailableBytes: Int64?
    let deviceTotalBytes: Int64?

    let cachesBytes: Int64
    let downloadsBytes: Int64
    let certificatesBytes: Int64
    let pairingAndAuthBytes: Int64
    let appDataBytes: Int64

    let urlCacheDiskBytes: Int64
    let urlCacheMemoryBytes: Int64
    let libraryCachesBytes: Int64
    let miscTempBytes: Int64

    let cacheItems: [StoredFileItem]
    let downloadItems: [StoredFileItem]
    let certificateItems: [CertificateStorageItem]
    let orphanedCertificateDirs: [StoredFileItem]

    let pairingFileBytes: Int64
    let pairingFileExists: Bool
    let nativeAnisetteBytes: Int64
    let nativeAnisetteExists: Bool
    let remoteAnisetteServerCount: Int

    let repositoryCacheBytes: Int64
    let repositoryCacheExists: Bool
    let appIconsBytes: Int64
    let appIconFiles: [StoredFileItem]
    let orphanedAppIconFiles: [StoredFileItem]
    let cachedIPAsBytes: Int64
    let cachedIPAFiles: [StoredFileItem]
    let orphanedCachedIPAFiles: [StoredFileItem]
    let signingStateBytes: Int64
    let otherAppSupportItems: [StoredFileItem]

    var categories: [StorageCategoryBreakdown] {
        [
            StorageCategoryBreakdown(
                category: .caches,
                sizeBytes: cachesBytes,
                itemCount: cacheItems.count
            ),
            StorageCategoryBreakdown(
                category: .downloads,
                sizeBytes: downloadsBytes,
                itemCount: downloadItems.count
            ),
            StorageCategoryBreakdown(
                category: .certificates,
                sizeBytes: certificatesBytes,
                itemCount: certificateItems.count + orphanedCertificateDirs.count
            ),
            StorageCategoryBreakdown(
                category: .pairingAndAuth,
                sizeBytes: pairingAndAuthBytes,
                itemCount: (pairingFileExists ? 1 : 0) + (nativeAnisetteExists ? 1 : 0)
            ),
            StorageCategoryBreakdown(
                category: .appData,
                sizeBytes: appDataBytes,
                itemCount: (repositoryCacheExists ? 1 : 0) + appIconFiles.count + cachedIPAFiles.count + otherAppSupportItems.count
            )
        ]
    }

    var orphanedFiles: [StoredFileItem] {
        orphanedCertificateDirs + orphanedAppIconFiles + orphanedCachedIPAFiles
    }

    var orphanedBytes: Int64 {
        orphanedFiles.reduce(0) { $0 + $1.sizeBytes }
    }

    func sizeBytes(for category: StorageCategory) -> Int64 {
        switch category {
        case .caches: cachesBytes
        case .downloads: downloadsBytes
        case .certificates: certificatesBytes
        case .pairingAndAuth: pairingAndAuthBytes
        case .appData: appDataBytes
        }
    }

    static let empty = StorageSnapshot(
        scannedAt: Date(),
        totalUsedBytes: 0,
        deviceAvailableBytes: nil,
        deviceTotalBytes: nil,
        cachesBytes: 0,
        downloadsBytes: 0,
        certificatesBytes: 0,
        pairingAndAuthBytes: 0,
        appDataBytes: 0,
        urlCacheDiskBytes: 0,
        urlCacheMemoryBytes: 0,
        libraryCachesBytes: 0,
        miscTempBytes: 0,
        cacheItems: [],
        downloadItems: [],
        certificateItems: [],
        orphanedCertificateDirs: [],
        pairingFileBytes: 0,
        pairingFileExists: false,
        nativeAnisetteBytes: 0,
        nativeAnisetteExists: false,
        remoteAnisetteServerCount: 0,
        repositoryCacheBytes: 0,
        repositoryCacheExists: false,
        appIconsBytes: 0,
        appIconFiles: [],
        orphanedAppIconFiles: [],
        cachedIPAsBytes: 0,
        cachedIPAFiles: [],
        orphanedCachedIPAFiles: [],
        signingStateBytes: 0,
        otherAppSupportItems: []
    )

    static var previewSample: StorageSnapshot {
        let now = Date()
        let sampleURL = URL(fileURLWithPath: "/tmp/preview")
        let downloads: [StoredFileItem] = [
            StoredFileItem(
                id: "dl-1",
                url: sampleURL.appendingPathComponent("Delta-1.6.ipa"),
                name: "Delta-1.6.ipa",
                detail: "IPA Download",
                sizeBytes: 38_400_000,
                modifiedAt: now.addingTimeInterval(-3600),
                isDirectory: true,
                category: .downloads,
                isOrphaned: false
            ),
            StoredFileItem(
                id: "dl-2",
                url: sampleURL.appendingPathComponent("RetroArch.app"),
                name: "RetroArch.app",
                detail: "Signing Workspace",
                sizeBytes: 14_200_000,
                modifiedAt: now.addingTimeInterval(-7200),
                isDirectory: true,
                category: .downloads,
                isOrphaned: false
            )
        ]
        let caches: [StoredFileItem] = [
            StoredFileItem(
                id: "cache-1",
                url: sampleURL.appendingPathComponent("URLCache"),
                name: "Network & Artwork Cache",
                detail: "Library/Caches",
                sizeBytes: 18_500_000,
                modifiedAt: now,
                isDirectory: true,
                category: .caches,
                isOrphaned: false
            )
        ]
        let certs: [CertificateStorageItem] = [
            CertificateStorageItem(
                id: UUID(),
                displayName: "Apple Distribution: Sample Team",
                teamName: "Sample Team",
                profileName: "Wildcard Distribution",
                sizeBytes: 24_800,
                expirationSummary: "Dec 24, 2027 (365d left)",
                isExpiredOrRevoked: false,
                isActive: true
            )
        ]

        let cachesBytes: Int64 = 18_500_000
        let downloadsBytes: Int64 = 52_600_000
        let certsBytes: Int64 = 24_800
        let pairingAuthBytes: Int64 = 168_400
        let appDataBytes: Int64 = 4_820_000

        return StorageSnapshot(
            scannedAt: now,
            totalUsedBytes: cachesBytes + downloadsBytes + certsBytes + pairingAuthBytes + appDataBytes,
            deviceAvailableBytes: 84_200_000_000,
            deviceTotalBytes: 256_000_000_000,
            cachesBytes: cachesBytes,
            downloadsBytes: downloadsBytes,
            certificatesBytes: certsBytes,
            pairingAndAuthBytes: pairingAuthBytes,
            appDataBytes: appDataBytes,
            urlCacheDiskBytes: 16_200_000,
            urlCacheMemoryBytes: 2_400_000,
            libraryCachesBytes: 18_500_000,
            miscTempBytes: 0,
            cacheItems: caches,
            downloadItems: downloads,
            certificateItems: certs,
            orphanedCertificateDirs: [],
            pairingFileBytes: 4_400,
            pairingFileExists: true,
            nativeAnisetteBytes: 164_000,
            nativeAnisetteExists: true,
            remoteAnisetteServerCount: 1,
            repositoryCacheBytes: 3_620_000,
            repositoryCacheExists: true,
            appIconsBytes: 1_180_000,
            appIconFiles: [],
            orphanedAppIconFiles: [],
            cachedIPAsBytes: 0,
            cachedIPAFiles: [],
            orphanedCachedIPAFiles: [],
            signingStateBytes: 20_000,
            otherAppSupportItems: []
        )
    }
}

// MARK: - Formatting

nonisolated enum StorageFormatter {
    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

// MARK: - Off-Main-Actor Disk Scanner

nonisolated private struct StorageScanInput: Sendable {
    struct CertificateInput: Sendable {
        let id: UUID
        let displayName: String
        let teamName: String
        let profileName: String
        let expirationSummary: String
        let isExpiredOrRevoked: Bool
        let isActive: Bool
    }

    let certificates: [CertificateInput]
    let activeAppIconFileNames: Set<String>
    let activeCachedIPAFileNames: Set<String>
    let cachedIPAAppNamesByFileName: [String: String]
    let remoteAnisetteServerCount: Int
    let urlCacheDiskBytes: Int64
    let urlCacheMemoryBytes: Int64
}

nonisolated private enum StorageScanner {
    static let signingTempFolderName = "SideCoveSigning"
    static let exportTempPrefix = "SideCoveExport-"

    private static let knownAppSupportEntries: Set<String> = [
        "Certificates",
        "AppIcons",
        "InstalledIPAs",
        "ContainerIcons",
        "ContainerAppleIDCache",
        "AppleAuthDevice",
        "rp_pairing_file.plist",
        "rp_pairing_metadata.json",
        "repositories.json",
        "signing-state.json",
        "container-state.json",
        "container-launch-guard.json"
    ]

    static func scan(input: StorageScanInput) -> StorageSnapshot {
        let fm = FileManager.default

        let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
        let documentsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        let appSupportSideCoveDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("SideCove", isDirectory: true)
        let tempDir = fm.temporaryDirectory

        // 1. Device available & total capacity
        let volumeValues = try? tempDir.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ])
        let deviceAvailableBytes = volumeValues?.volumeAvailableCapacityForImportantUsage
        let deviceTotalBytes = volumeValues?.volumeTotalCapacity.map(Int64.init)

        // 2. Caches (Library/Caches + misc temp files outside SideCoveSigning)
        var cacheItems: [StoredFileItem] = []
        var libraryCachesBytes: Int64 = 0

        if let cachesDir, fm.fileExists(atPath: cachesDir.path) {
            let children = topLevelContents(of: cachesDir, fm: fm)
            for child in children {
                let size = itemSize(at: child, fm: fm)
                libraryCachesBytes += size
                if size > 0 {
                    cacheItems.append(
                        StoredFileItem(
                            id: child.standardizedFileURL.path,
                            url: child,
                            name: friendlyCacheName(for: child),
                            detail: "Library/Caches",
                            sizeBytes: size,
                            modifiedAt: modificationDate(at: child, fm: fm),
                            isDirectory: isDirectory(at: child),
                            category: .caches,
                            isOrphaned: false
                        )
                    )
                }
            }
        }

        var miscTempBytes: Int64 = 0
        if fm.fileExists(atPath: tempDir.path) {
            let children = topLevelContents(of: tempDir, fm: fm)
            for child in children where child.lastPathComponent != signingTempFolderName {
                let size = itemSize(at: child, fm: fm)
                miscTempBytes += size
                if size > 0 {
                    let (name, detail) = friendlyMiscTempDisplay(for: child, fm: fm)
                    cacheItems.append(
                        StoredFileItem(
                            id: child.standardizedFileURL.path,
                            url: child,
                            name: name,
                            detail: detail,
                            sizeBytes: size,
                            modifiedAt: modificationDate(at: child, fm: fm),
                            isDirectory: isDirectory(at: child),
                            category: .caches,
                            isOrphaned: false
                        )
                    )
                }
            }
        }
        cacheItems.sort { $0.sizeBytes > $1.sizeBytes }
        let cachesBytes = libraryCachesBytes + miscTempBytes

        // 3. Downloads & Staging (tmp/SideCoveSigning/* + Documents/*)
        var downloadItems: [StoredFileItem] = []

        let signingTempDir = tempDir.appendingPathComponent(signingTempFolderName, isDirectory: true)
        if fm.fileExists(atPath: signingTempDir.path) {
            let children = topLevelContents(of: signingTempDir, fm: fm)
            for child in children {
                let size = itemSize(at: child, fm: fm)
                let (name, detail) = friendlySigningStagingDisplay(for: child, fm: fm)
                downloadItems.append(
                    StoredFileItem(
                        id: child.standardizedFileURL.path,
                        url: child,
                        name: name,
                        detail: detail,
                        sizeBytes: size,
                        modifiedAt: modificationDate(at: child, fm: fm),
                        isDirectory: isDirectory(at: child),
                        category: .downloads,
                        isOrphaned: false
                    )
                )
            }
        }

        if let documentsDir, fm.fileExists(atPath: documentsDir.path) {
            let children = topLevelContents(of: documentsDir, fm: fm)
            for child in children {
                if ContainerStorage.reservedDocumentsEntries.contains(child.lastPathComponent) {
                    continue
                }
                if child.lastPathComponent == "Inbox", isDirectory(at: child) {
                    let inboxFiles = topLevelContents(of: child, fm: fm)
                    for inboxFile in inboxFiles {
                        let size = itemSize(at: inboxFile, fm: fm)
                        downloadItems.append(
                            StoredFileItem(
                                id: inboxFile.standardizedFileURL.path,
                                url: inboxFile,
                                name: inboxFile.lastPathComponent,
                                detail: "Imported via Files / Share",
                                sizeBytes: size,
                                modifiedAt: modificationDate(at: inboxFile, fm: fm),
                                isDirectory: isDirectory(at: inboxFile),
                                category: .downloads,
                                isOrphaned: false
                            )
                        )
                    }
                } else {
                    let size = itemSize(at: child, fm: fm)
                    downloadItems.append(
                        StoredFileItem(
                            id: child.standardizedFileURL.path,
                            url: child,
                            name: child.lastPathComponent,
                            detail: child.pathExtension.lowercased() == "ipa" ? "IPA Document" : "Documents",
                            sizeBytes: size,
                            modifiedAt: modificationDate(at: child, fm: fm),
                            isDirectory: isDirectory(at: child),
                            category: .downloads,
                            isOrphaned: false
                        )
                    )
                }
            }
        }
        downloadItems.sort { $0.sizeBytes > $1.sizeBytes }
        let downloadsBytes = downloadItems.reduce(0) { $0 + $1.sizeBytes }

        // 4. Certificates (Application Support/SideCove/Certificates/*)
        var certificateItems: [CertificateStorageItem] = []
        var orphanedCertificateDirs: [StoredFileItem] = []
        let knownCertIDs = Set(input.certificates.map { $0.id.uuidString.uppercased() })
        let certsDir = appSupportSideCoveDir?.appendingPathComponent("Certificates", isDirectory: true)

        for cert in input.certificates {
            let folderURL = certsDir?.appendingPathComponent(cert.id.uuidString, isDirectory: true)
            let size = folderURL.map { itemSize(at: $0, fm: fm) } ?? 0
            certificateItems.append(
                CertificateStorageItem(
                    id: cert.id,
                    displayName: cert.displayName,
                    teamName: cert.teamName,
                    profileName: cert.profileName,
                    sizeBytes: size,
                    expirationSummary: cert.expirationSummary,
                    isExpiredOrRevoked: cert.isExpiredOrRevoked,
                    isActive: cert.isActive
                )
            )
        }
        certificateItems.sort { $0.sizeBytes > $1.sizeBytes }

        if let certsDir, fm.fileExists(atPath: certsDir.path) {
            for child in topLevelContents(of: certsDir, fm: fm) {
                if !knownCertIDs.contains(child.lastPathComponent.uppercased()) {
                    let size = itemSize(at: child, fm: fm)
                    orphanedCertificateDirs.append(
                        StoredFileItem(
                            id: child.standardizedFileURL.path,
                            url: child,
                            name: child.lastPathComponent,
                            detail: "Orphaned Certificate Folder",
                            sizeBytes: size,
                            modifiedAt: modificationDate(at: child, fm: fm),
                            isDirectory: isDirectory(at: child),
                            category: .certificates,
                            isOrphaned: true
                        )
                    )
                }
            }
        }
        let certificatesBytes = certificateItems.reduce(0) { $0 + $1.sizeBytes }
            + orphanedCertificateDirs.reduce(0) { $0 + $1.sizeBytes }

        // 5. Pairing & Auth (rp_pairing_file.plist, rp_pairing_metadata.json, AppleAuthDevice/)
        var pairingFileBytes: Int64 = 0
        var pairingFileExists = false
        var nativeAnisetteBytes: Int64 = 0
        var nativeAnisetteExists = false

        if let appSupportSideCoveDir {
            let plistURL = appSupportSideCoveDir.appendingPathComponent("rp_pairing_file.plist")
            let metaURL = appSupportSideCoveDir.appendingPathComponent("rp_pairing_metadata.json")
            if fm.fileExists(atPath: plistURL.path) {
                pairingFileExists = true
                pairingFileBytes += itemSize(at: plistURL, fm: fm)
            }
            if fm.fileExists(atPath: metaURL.path) {
                pairingFileExists = true
                pairingFileBytes += itemSize(at: metaURL, fm: fm)
            }

            let authDir = appSupportSideCoveDir.appendingPathComponent("AppleAuthDevice", isDirectory: true)
            if fm.fileExists(atPath: authDir.path) {
                nativeAnisetteExists = true
                nativeAnisetteBytes = itemSize(at: authDir, fm: fm)
            }
        }
        let pairingAndAuthBytes = pairingFileBytes + nativeAnisetteBytes

        // 6. Sources & App Data (repositories.json, AppIcons/, InstalledIPAs/, signing-state.json, other)
        var repositoryCacheBytes: Int64 = 0
        var repositoryCacheExists = false
        var appIconsBytes: Int64 = 0
        var appIconFiles: [StoredFileItem] = []
        var orphanedAppIconFiles: [StoredFileItem] = []
        var cachedIPAsBytes: Int64 = 0
        var cachedIPAFiles: [StoredFileItem] = []
        var orphanedCachedIPAFiles: [StoredFileItem] = []
        var signingStateBytes: Int64 = 0
        var otherAppSupportItems: [StoredFileItem] = []

        if let appSupportSideCoveDir, fm.fileExists(atPath: appSupportSideCoveDir.path) {
            let repoURL = appSupportSideCoveDir.appendingPathComponent("repositories.json")
            if fm.fileExists(atPath: repoURL.path) {
                repositoryCacheExists = true
                repositoryCacheBytes = itemSize(at: repoURL, fm: fm)
            }

            let stateURL = appSupportSideCoveDir.appendingPathComponent("signing-state.json")
            if fm.fileExists(atPath: stateURL.path) {
                signingStateBytes = itemSize(at: stateURL, fm: fm)
            }

            let iconsDir = appSupportSideCoveDir.appendingPathComponent("AppIcons", isDirectory: true)
            if fm.fileExists(atPath: iconsDir.path) {
                for child in topLevelContents(of: iconsDir, fm: fm) {
                    let size = itemSize(at: child, fm: fm)
                    appIconsBytes += size
                    let isOrphan = !input.activeAppIconFileNames.contains(child.lastPathComponent)
                    let fileItem = StoredFileItem(
                        id: child.standardizedFileURL.path,
                        url: child,
                        name: child.lastPathComponent,
                        detail: isOrphan ? "Unused App Icon" : "Installed App Icon",
                        sizeBytes: size,
                        modifiedAt: modificationDate(at: child, fm: fm),
                        isDirectory: isDirectory(at: child),
                        category: .appData,
                        isOrphaned: isOrphan
                    )
                    appIconFiles.append(fileItem)
                    if isOrphan {
                        orphanedAppIconFiles.append(fileItem)
                    }
                }
            }

            let ipasDir = appSupportSideCoveDir.appendingPathComponent("InstalledIPAs", isDirectory: true)
            if fm.fileExists(atPath: ipasDir.path) {
                for child in topLevelContents(of: ipasDir, fm: fm) {
                    let size = itemSize(at: child, fm: fm)
                    cachedIPAsBytes += size
                    let fileName = child.lastPathComponent
                    let isOrphan = !input.activeCachedIPAFileNames.contains(fileName)
                    let displayName = input.cachedIPAAppNamesByFileName[fileName].map { "\($0).ipa" } ?? fileName
                    let fileItem = StoredFileItem(
                        id: child.standardizedFileURL.path,
                        url: child,
                        name: displayName,
                        detail: isOrphan ? "Unused Cached IPA" : "Cached Refresh IPA",
                        sizeBytes: size,
                        modifiedAt: modificationDate(at: child, fm: fm),
                        isDirectory: isDirectory(at: child),
                        category: .appData,
                        isOrphaned: isOrphan
                    )
                    cachedIPAFiles.append(fileItem)
                    if isOrphan {
                        orphanedCachedIPAFiles.append(fileItem)
                    }
                }
            }

            for child in topLevelContents(of: appSupportSideCoveDir, fm: fm) {
                if !knownAppSupportEntries.contains(child.lastPathComponent) {
                    let size = itemSize(at: child, fm: fm)
                    otherAppSupportItems.append(
                        StoredFileItem(
                            id: child.standardizedFileURL.path,
                            url: child,
                            name: child.lastPathComponent,
                            detail: "Application Support",
                            sizeBytes: size,
                            modifiedAt: modificationDate(at: child, fm: fm),
                            isDirectory: isDirectory(at: child),
                            category: .appData,
                            isOrphaned: false
                        )
                    )
                }
            }
        }
        cachedIPAFiles.sort { $0.sizeBytes > $1.sizeBytes }
        otherAppSupportItems.sort { $0.sizeBytes > $1.sizeBytes }
        let otherBytes = otherAppSupportItems.reduce(0) { $0 + $1.sizeBytes }
        let appDataBytes = repositoryCacheBytes + appIconsBytes + cachedIPAsBytes + signingStateBytes + otherBytes

        let totalUsedBytes = cachesBytes + downloadsBytes + certificatesBytes + pairingAndAuthBytes + appDataBytes

        return StorageSnapshot(
            scannedAt: Date(),
            totalUsedBytes: totalUsedBytes,
            deviceAvailableBytes: deviceAvailableBytes,
            deviceTotalBytes: deviceTotalBytes,
            cachesBytes: cachesBytes,
            downloadsBytes: downloadsBytes,
            certificatesBytes: certificatesBytes,
            pairingAndAuthBytes: pairingAndAuthBytes,
            appDataBytes: appDataBytes,
            urlCacheDiskBytes: input.urlCacheDiskBytes,
            urlCacheMemoryBytes: input.urlCacheMemoryBytes,
            libraryCachesBytes: libraryCachesBytes,
            miscTempBytes: miscTempBytes,
            cacheItems: cacheItems,
            downloadItems: downloadItems,
            certificateItems: certificateItems,
            orphanedCertificateDirs: orphanedCertificateDirs,
            pairingFileBytes: pairingFileBytes,
            pairingFileExists: pairingFileExists,
            nativeAnisetteBytes: nativeAnisetteBytes,
            nativeAnisetteExists: nativeAnisetteExists,
            remoteAnisetteServerCount: input.remoteAnisetteServerCount,
            repositoryCacheBytes: repositoryCacheBytes,
            repositoryCacheExists: repositoryCacheExists,
            appIconsBytes: appIconsBytes,
            appIconFiles: appIconFiles,
            orphanedAppIconFiles: orphanedAppIconFiles,
            cachedIPAsBytes: cachedIPAsBytes,
            cachedIPAFiles: cachedIPAFiles,
            orphanedCachedIPAFiles: orphanedCachedIPAFiles,
            signingStateBytes: signingStateBytes,
            otherAppSupportItems: otherAppSupportItems
        )
    }

    static func clearCachesDirectoryAndMiscTemp() {
        let fm = FileManager.default

        if let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            for child in topLevelContents(of: cachesDir, fm: fm) {
                try? fm.removeItem(at: child)
            }
        }

        let tempDir = fm.temporaryDirectory
        for child in topLevelContents(of: tempDir, fm: fm) where child.lastPathComponent != signingTempFolderName {
            try? fm.removeItem(at: child)
        }
    }

    static func clearDownloadsAndStaging(urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            try? fm.removeItem(at: url)
        }
        let signingTempDir = fm.temporaryDirectory.appendingPathComponent(signingTempFolderName, isDirectory: true)
        if fm.fileExists(atPath: signingTempDir.path) {
            for child in topLevelContents(of: signingTempDir, fm: fm) {
                try? fm.removeItem(at: child)
            }
        }
    }

    static func removeItems(at urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            try? fm.removeItem(at: url)
        }
    }

    // MARK: - Private Filesystem Helpers

    private static func topLevelContents(of directory: URL, fm: FileManager) -> [URL] {
        (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey, .totalFileSizeKey],
            options: []
        )) ?? []
    }

    private static func isDirectory(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func modificationDate(at url: URL, fm: FileManager) -> Date? {
        if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            return date
        }
        return (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    private static func itemSize(at url: URL, fm: FileManager) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .totalFileSizeKey,
            .fileSizeKey
        ]) else {
            return 0
        }

        if values.isSymbolicLink == true {
            return 0
        }

        if values.isRegularFile == true {
            return Int64(values.totalFileSize ?? values.fileSize ?? 0)
        }

        guard values.isDirectory == true else {
            return 0
        }

        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileSizeKey, .fileSizeKey],
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let fileValues = try? fileURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .totalFileSizeKey,
                .fileSizeKey
            ]) else {
                continue
            }
            if fileValues.isSymbolicLink == true {
                continue
            }
            if fileValues.isRegularFile == true {
                total += Int64(fileValues.totalFileSize ?? fileValues.fileSize ?? 0)
            }
        }
        return total
    }

    private static func friendlyCacheName(for url: URL) -> String {
        let name = url.lastPathComponent
        if let bundleID = Bundle.main.bundleIdentifier, name == bundleID {
            return "Network & Artwork Cache"
        }
        if name.contains("com.apple.nsurlsessiond") {
            return "Background URLSession Cache"
        }
        if name.contains("Snapshots") {
            return "UI Snapshots Cache"
        }
        return name
    }

    private static func friendlyMiscTempDisplay(for url: URL, fm: FileManager) -> (name: String, detail: String) {
        let rawName = url.lastPathComponent
        if rawName.hasPrefix(exportTempPrefix), isDirectory(at: url) {
            if let exported = topLevelContents(of: url, fm: fm).first {
                return (exported.lastPathComponent, "Temporary Export")
            }
            return ("Exported Signing Asset", "Temporary Export")
        }
        return (rawName, "Temporary File")
    }

    private static func friendlySigningStagingDisplay(for url: URL, fm: FileManager) -> (name: String, detail: String) {
        let rawName = url.lastPathComponent
        if rawName.hasPrefix("Download-"), isDirectory(at: url) {
            if let ipa = topLevelContents(of: url, fm: fm).first(where: { $0.pathExtension.lowercased() == "ipa" }) {
                return (ipa.lastPathComponent, "IPA Download")
            }
            return (rawName, "IPA Download")
        }
        if rawName.hasPrefix("Import-"), isDirectory(at: url) {
            if let ipa = topLevelContents(of: url, fm: fm).first(where: { $0.pathExtension.lowercased() == "ipa" }) {
                return (ipa.lastPathComponent, "Imported IPA")
            }
            return (rawName, "Imported IPA")
        }
        if rawName.hasPrefix("HostRefresh-"), isDirectory(at: url) {
            return ("SideCove Host Refresh", "Signing Workspace")
        }
        if rawName.hasPrefix("Work-"), isDirectory(at: url) {
            let payloadDir = url
                .appendingPathComponent("Extracted", isDirectory: true)
                .appendingPathComponent("Payload", isDirectory: true)
            if let appBundle = topLevelContents(of: payloadDir, fm: fm)
                .first(where: { $0.pathExtension.lowercased() == "app" }) {
                return (appBundle.lastPathComponent, "Signing Workspace")
            }
            return (rawName, "Signing Workspace")
        }
        return (rawName, "Staging Data")
    }
}

// MARK: - Observable Storage Manager

@Observable
final class StorageManager {
    var snapshot: StorageSnapshot
    var isScanning: Bool = false
    var isCleaning: Bool = false
    var hasScannedOnce: Bool = false
    var lastStatusMessage: String?

    private let inMemoryOnly: Bool

    init(inMemory: Bool = false, previewSnapshot: StorageSnapshot? = nil) {
        self.inMemoryOnly = inMemory
        if let previewSnapshot {
            self.snapshot = previewSnapshot
            self.hasScannedOnce = true
        } else if inMemory {
            self.snapshot = .previewSample
            self.hasScannedOnce = true
        } else {
            self.snapshot = .empty
        }
    }

    var formattedTotalSize: String {
        StorageFormatter.format(snapshot.totalUsedBytes)
    }

    func scan(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemoryOnly else {
            hasScannedOnce = true
            return
        }
        guard !isScanning else { return }

        isScanning = true
        defer {
            isScanning = false
            hasScannedOnce = true
        }

        let input = makeScanInput(signingStore: signingStore)
        let scanned = await Task.detached(priority: .userInitiated) {
            StorageScanner.scan(input: input)
        }.value

        snapshot = scanned
    }

    @discardableResult
    func clearCaches(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let before = snapshot.cachesBytes
        guard !inMemoryOnly else {
            lastStatusMessage = before > 0
                ? "Cleared \(StorageFormatter.format(before)) of caches."
                : "Caches are already empty."
            return before
        }

        isCleaning = true
        defer { isCleaning = false }

        URLCache.shared.removeAllCachedResponses()
        await Task.detached(priority: .userInitiated) {
            StorageScanner.clearCachesDirectoryAndMiscTemp()
        }.value

        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.cachesBytes)
        lastStatusMessage = freed > 0
            ? "Freed \(StorageFormatter.format(freed)) from caches."
            : "Cleared network and temporary caches."
        return freed
    }

    @discardableResult
    func clearDownloads(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let before = snapshot.downloadsBytes
        let urls = snapshot.downloadItems.map(\.url)
        guard !inMemoryOnly else {
            lastStatusMessage = "Cleared \(StorageFormatter.format(before)) of downloads."
            return before
        }

        isCleaning = true
        defer { isCleaning = false }

        await Task.detached(priority: .userInitiated) {
            StorageScanner.clearDownloadsAndStaging(urls: urls)
        }.value

        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.downloadsBytes)
        lastStatusMessage = freed > 0
            ? "Freed \(StorageFormatter.format(freed)) from downloads."
            : "Cleared downloads and staging files."
        return freed
    }

    @discardableResult
    func deleteStoredItem(
        _ item: StoredFileItem,
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let before = snapshot.totalUsedBytes
        guard !inMemoryOnly else {
            lastStatusMessage = "Removed \(item.name)."
            return item.sizeBytes
        }

        isCleaning = true
        defer { isCleaning = false }

        let targetURL = item.url
        if targetURL.deletingLastPathComponent().lastPathComponent == "InstalledIPAs",
           let matchedApp = signingStore.installedApps.first(where: {
               $0.cachedIPAFileName == targetURL.lastPathComponent
           }) {
            signingStore.clearCachedIPA(for: matchedApp.id)
        }
        await Task.detached(priority: .userInitiated) {
            StorageScanner.removeItems(at: [targetURL])
        }.value

        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.totalUsedBytes)
        lastStatusMessage = freed > 0
            ? "Removed \(item.name) (\(StorageFormatter.format(freed)))."
            : "Removed \(item.name)."
        return freed
    }

    @discardableResult
    func cleanUpOrphanedFiles(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let urls = snapshot.orphanedFiles.map(\.url)
        let before = snapshot.orphanedBytes
        guard !urls.isEmpty else { return 0 }

        guard !inMemoryOnly else {
            lastStatusMessage = "Cleaned up \(StorageFormatter.format(before)) of orphaned files."
            return before
        }

        isCleaning = true
        defer { isCleaning = false }

        await Task.detached(priority: .userInitiated) {
            StorageScanner.removeItems(at: urls)
        }.value

        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.orphanedBytes)
        lastStatusMessage = "Cleaned up \(StorageFormatter.format(max(freed, before))) of unused files."
        return freed
    }

    @discardableResult
    func clearRepositoryCache(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let before = snapshot.repositoryCacheBytes
        isCleaning = true
        defer { isCleaning = false }

        sourceStore.clearDiskFeedCache()
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.repositoryCacheBytes)
        lastStatusMessage = freed > 0
            ? "Cleared \(StorageFormatter.format(freed)) of repository feed cache."
            : "Cleared repository feed cache."
        return freed
    }

    @discardableResult
    func clearSavedAppIcons(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let before = snapshot.appIconsBytes
        isCleaning = true
        defer { isCleaning = false }

        signingStore.clearSavedAppIcons()
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.appIconsBytes)
        lastStatusMessage = freed > 0
            ? "Cleared \(StorageFormatter.format(freed)) of saved app icons."
            : "Cleared saved app icons."
        return freed
    }

    @discardableResult
    func clearAllCachedIPAs(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async -> Int64 {
        let before = snapshot.cachedIPAsBytes
        isCleaning = true
        defer { isCleaning = false }

        signingStore.clearAllCachedIPAs()
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        let freed = max(0, before - snapshot.cachedIPAsBytes)
        lastStatusMessage = freed > 0
            ? "Cleared \(StorageFormatter.format(freed)) of cached refresh IPAs."
            : "Cleared cached refresh IPAs."
        return freed
    }

    func removeCertificate(
        id: UUID,
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async {
        isCleaning = true
        defer { isCleaning = false }

        signingStore.removeCertificate(id: id)
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        lastStatusMessage = "Removed certificate and Keychain password."
    }

    func removeAllCertificates(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async {
        isCleaning = true
        defer { isCleaning = false }

        let orphanURLs = snapshot.orphanedCertificateDirs.map(\.url)
        signingStore.removeAllCertificates()
        if !inMemoryOnly, !orphanURLs.isEmpty {
            await Task.detached(priority: .userInitiated) {
                StorageScanner.removeItems(at: orphanURLs)
            }.value
        }
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        lastStatusMessage = "Removed all imported certificates."
    }

    func removePairingFile(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async {
        isCleaning = true
        defer { isCleaning = false }

        pairingStore.unpair()
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        lastStatusMessage = "Removed RPPairing file."
    }

    func resetNativeAnisette(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async throws {
        isCleaning = true
        defer { isCleaning = false }

        try await signingStore.resetNativeAnisette()
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        lastStatusMessage = "Reset On-Device Anisette identity."
    }

    func resetRemoteAnisette(
        signingStore: SigningStore,
        sourceStore: AltSourceStore,
        pairingStore: RPPairingStore
    ) async {
        isCleaning = true
        defer { isCleaning = false }

        signingStore.resetAllRemoteAnisetteProvisioning()
        await scan(signingStore: signingStore, sourceStore: sourceStore, pairingStore: pairingStore)
        lastStatusMessage = "Cleared Remote Anisette v3 provisioning data."
    }

    // MARK: - Private Helpers

    private func makeScanInput(signingStore: SigningStore) -> StorageScanInput {
        let certInputs = signingStore.certificates.map { cert in
            StorageScanInput.CertificateInput(
                id: cert.id,
                displayName: cert.displayName,
                teamName: cert.teamName,
                profileName: cert.profileName,
                expirationSummary: cert.expirationSummary,
                isExpiredOrRevoked: cert.isExpired || cert.ocspStatus.isRevoked,
                isActive: signingStore.activeCertificateID == cert.id
            )
        }
        let activeIcons = Set(signingStore.installedApps.compactMap(\.iconFileName))
        var activeCachedIPAs: Set<String> = []
        var cachedIPANames: [String: String] = [:]
        for app in signingStore.installedApps {
            if let fileName = app.cachedIPAFileName {
                activeCachedIPAs.insert(fileName)
                cachedIPANames[fileName] = app.name
            }
        }
        return StorageScanInput(
            certificates: certInputs,
            activeAppIconFileNames: activeIcons,
            activeCachedIPAFileNames: activeCachedIPAs,
            cachedIPAAppNamesByFileName: cachedIPANames,
            remoteAnisetteServerCount: signingStore.remoteAnisetteProvisionedServerCount,
            urlCacheDiskBytes: Int64(URLCache.shared.currentDiskUsage),
            urlCacheMemoryBytes: Int64(URLCache.shared.currentMemoryUsage)
        )
    }
}
