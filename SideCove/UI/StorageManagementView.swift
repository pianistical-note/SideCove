//
//  StorageManagementView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

// MARK: - Category Appearance

private extension StorageCategory {
    var tintColor: Color {
        switch self {
        case .caches:
            .orange
        case .downloads:
            .blue
        case .certificates:
            .purple
        case .pairingAndAuth:
            .green
        case .appData:
            .teal
        }
    }
}

// MARK: - Main Storage Management View

struct StorageManagementView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(AppInstallCoordinator.self) private var installCoordinator

    let storageManager: StorageManager

    @State private var showingClearDownloadsConfirmation = false

    private var snapshot: StorageSnapshot {
        storageManager.snapshot
    }

    private var isInstallBusy: Bool {
        installCoordinator.activeDownload != nil
            || (installCoordinator.isSheetPresented && installCoordinator.phase.isBusy)
    }

    private var canClearCaches: Bool {
        !storageManager.isCleaning && (snapshot.cachesBytes > 0 || snapshot.urlCacheMemoryBytes > 0)
    }

    var body: some View {
        List {
            overviewSection

            if let message = storageManager.lastStatusMessage {
                statusBannerSection(message: message)
            }

            quickCleanupSection
            categoriesSection
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await rescan() }
                } label: {
                    if storageManager.isScanning {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(storageManager.isScanning || storageManager.isCleaning)
                .accessibilityLabel("Recalculate Storage")
            }
        }
        .refreshable {
            await rescan()
        }
        .task {
            await rescan()
        }
        .confirmationDialog(
            "Clear Downloads & Staging?",
            isPresented: $showingClearDownloadsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear \(StorageFormatter.format(snapshot.downloadsBytes))", role: .destructive) {
                Task {
                    await storageManager.clearDownloads(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes downloaded IPAs, temporary signing workspaces, and imported files in Documents. Installed apps on your device are not affected.")
        }
    }

    // MARK: - Sections

    private var overviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SideCove")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(storageManager.formattedTotalSize)
                            .font(.title2.weight(.bold).monospacedDigit())
                    }

                    Spacer()

                    if let available = snapshot.deviceAvailableBytes {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(StorageFormatter.format(available)) Available")
                                .font(.footnote.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let total = snapshot.deviceTotalBytes, total > 0 {
                                Text("of \(StorageFormatter.format(total))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }

                StorageBreakdownBar(
                    categories: snapshot.categories,
                    totalBytes: snapshot.totalUsedBytes
                )
                .animation(.easeInOut(duration: 0.25), value: snapshot.totalUsedBytes)

                StorageCategoryLegend(categories: snapshot.categories)
            }
            .padding(.vertical, 6)
        }
    }

    private func statusBannerSection(message: String) -> some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(message)
                    .font(.subheadline)
                Spacer()
                Button {
                    withAnimation {
                        storageManager.lastStatusMessage = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Status")
            }
        }
    }

    private var quickCleanupSection: some View {
        Section {
            Button {
                Task {
                    await storageManager.clearCaches(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            } label: {
                HStack {
                    Label("Clear Caches", systemImage: "sparkles")
                    Spacer()
                    Text(StorageFormatter.format(snapshot.cachesBytes))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!canClearCaches)

            if snapshot.downloadsBytes > 0 {
                Button(role: .destructive) {
                    showingClearDownloadsConfirmation = true
                } label: {
                    HStack {
                        Label("Clear Downloads & Staging", systemImage: "trash")
                        Spacer()
                        Text(StorageFormatter.format(snapshot.downloadsBytes))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(storageManager.isCleaning || isInstallBusy)

                if isInstallBusy {
                    Label {
                        Text("Finish or cancel the active download or install before clearing staging files.")
                            .font(.caption)
                    } icon: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.blue)
                    }
                    .foregroundStyle(.secondary)
                }
            }

            if !snapshot.orphanedFiles.isEmpty {
                Button {
                    Task {
                        await storageManager.cleanUpOrphanedFiles(
                            signingStore: signingStore,
                            sourceStore: sourceStore,
                            pairingStore: pairingStore
                        )
                    }
                } label: {
                    HStack {
                        Label("Clean Up Unused Files", systemImage: "wand.and.stars")
                        Spacer()
                        Text(StorageFormatter.format(snapshot.orphanedBytes))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(storageManager.isCleaning)
            }
        } header: {
            Text("Quick Cleanup")
        } footer: {
            Text("Clearing caches removes artwork, network responses, and temporary export files without affecting your accounts, certificates, or repositories.")
        }
    }

    private var categoriesSection: some View {
        Section {
            ForEach(StorageCategory.allCases) { category in
                NavigationLink {
                    destinationView(for: category)
                } label: {
                    StorageCategoryRow(
                        category: category,
                        subtitle: categorySubtitle(for: category),
                        sizeBytes: snapshot.sizeBytes(for: category)
                    )
                }
            }
        } header: {
            Text("Categories")
        } footer: {
            if storageManager.hasScannedOnce {
                Text("Last updated \(snapshot.scannedAt.formatted(date: .omitted, time: .shortened)). Pull down to recalculate.")
            }
        }
    }

    // MARK: - Routing & Subtitles

    @ViewBuilder
    private func destinationView(for category: StorageCategory) -> some View {
        switch category {
        case .caches:
            StorageCachesDetailView(storageManager: storageManager)
        case .downloads:
            StorageDownloadsDetailView(storageManager: storageManager)
        case .certificates:
            StorageCertificatesDetailView(storageManager: storageManager)
        case .pairingAndAuth:
            StoragePairingAuthDetailView(storageManager: storageManager)
        case .appData:
            StorageAppDataDetailView(storageManager: storageManager)
        }
    }

    private func categorySubtitle(for category: StorageCategory) -> String {
        switch category {
        case .caches:
            if snapshot.cacheItems.isEmpty && snapshot.urlCacheMemoryBytes == 0 {
                return "Empty"
            }
            if snapshot.urlCacheMemoryBytes > 0 {
                return "Disk cache & \(StorageFormatter.format(snapshot.urlCacheMemoryBytes)) in memory"
            }
            return "\(snapshot.cacheItems.count) cached \(snapshot.cacheItems.count == 1 ? "item" : "items")"

        case .downloads:
            let count = snapshot.downloadItems.count
            if count == 0 {
                return "No downloaded IPAs or staging files"
            }
            return "\(count) \(count == 1 ? "item" : "items")"

        case .certificates:
            let certCount = signingStore.certificates.count
            let portalKeyCount = signingStore.totalLocalSigningKeyCount
            if certCount == 0 && portalKeyCount == 0 {
                return "No stored certificates"
            }
            var parts: [String] = []
            if certCount > 0 {
                parts.append("\(certCount) .p12 \(certCount == 1 ? "bundle" : "bundles")")
            }
            if portalKeyCount > 0 {
                parts.append("\(portalKeyCount) Portal \(portalKeyCount == 1 ? "key" : "keys")")
            }
            return parts.joined(separator: " • ")

        case .pairingAndAuth:
            var parts: [String] = []
            parts.append(pairingStore.isPaired || snapshot.pairingFileExists ? "Paired" : "Unpaired")
            if snapshot.nativeAnisetteExists {
                parts.append("On-Device ADI")
            }
            if snapshot.remoteAnisetteServerCount > 0 {
                parts.append("\(snapshot.remoteAnisetteServerCount) Remote v3")
            }
            return parts.joined(separator: " • ")

        case .appData:
            let repoCount = sourceStore.sources.count
            let cachedIPACount = snapshot.cachedIPAFiles.count
            let iconCount = snapshot.appIconFiles.count
            var parts = ["\(repoCount) \(repoCount == 1 ? "repo" : "repos")"]
            if cachedIPACount > 0 {
                parts.append("\(cachedIPACount) refresh \(cachedIPACount == 1 ? "IPA" : "IPAs")")
            } else {
                parts.append("\(iconCount) \(iconCount == 1 ? "icon" : "icons")")
            }
            return parts.joined(separator: " • ")
        }
    }

    private func rescan() async {
        await storageManager.scan(
            signingStore: signingStore,
            sourceStore: sourceStore,
            pairingStore: pairingStore
        )
    }
}

// MARK: - Reusable Overview & Row Components

private struct StorageBreakdownBar: View {
    let categories: [StorageCategoryBreakdown]
    let totalBytes: Int64

    private var nonZeroCategories: [StorageCategoryBreakdown] {
        categories.filter { $0.sizeBytes > 0 }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(.tertiarySystemFill))

                if totalBytes > 0, !nonZeroCategories.isEmpty {
                    let count = nonZeroCategories.count
                    let spacing: CGFloat = 2
                    let totalSpacing = spacing * CGFloat(max(0, count - 1))
                    let usableWidth = max(0, width - totalSpacing)
                    let baseMinWidth = min(6, usableWidth / CGFloat(count))
                    let remainingWidth = max(0, usableWidth - baseMinWidth * CGFloat(count))

                    HStack(spacing: spacing) {
                        ForEach(nonZeroCategories) { entry in
                            let ratio = CGFloat(entry.sizeBytes) / CGFloat(totalBytes)
                            Rectangle()
                                .fill(entry.category.tintColor)
                                .frame(width: baseMinWidth + remainingWidth * ratio)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Storage breakdown bar")
        .accessibilityValue("Total used \(StorageFormatter.format(totalBytes))")
    }
}

private struct StorageCategoryLegend: View {
    let categories: [StorageCategoryBreakdown]

    private let columns = [
        GridItem(.adaptive(minimum: 95), alignment: .leading)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(categories) { entry in
                HStack(spacing: 6) {
                    Circle()
                        .fill(entry.sizeBytes > 0 ? entry.category.tintColor : Color(.quaternaryLabel))
                        .frame(width: 8, height: 8)
                    Text(entry.category.shortLegendTitle)
                        .font(.caption)
                        .foregroundStyle(entry.sizeBytes > 0 ? .primary : .secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

private struct StorageCategoryIconBadge: View {
    let category: StorageCategory

    var body: some View {
        Image(systemName: category.systemImage)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(category.tintColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct StorageCategoryRow: View {
    let category: StorageCategory
    let subtitle: String
    let sizeBytes: Int64

    var body: some View {
        HStack(spacing: 12) {
            StorageCategoryIconBadge(category: category)

            VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(StorageFormatter.format(sizeBytes))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct StoredFileItemRow: View {
    let item: StoredFileItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                .font(.body)
                .foregroundStyle(item.isOrphaned ? .orange : item.category.tintColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text(item.detail)
                    if let modifiedAt = item.modifiedAt {
                        Text("•")
                        Text(modifiedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(StorageFormatter.format(item.sizeBytes))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 1. Caches Detail View

private struct StorageCachesDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(RPPairingStore.self) private var pairingStore

    let storageManager: StorageManager

    private var snapshot: StorageSnapshot {
        storageManager.snapshot
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Library Caches", value: StorageFormatter.format(snapshot.libraryCachesBytes))
                LabeledContent("URL Cache (Disk)", value: StorageFormatter.format(snapshot.urlCacheDiskBytes))
                LabeledContent("URL Cache (Memory)", value: StorageFormatter.format(snapshot.urlCacheMemoryBytes))
                LabeledContent("Temporary Files", value: StorageFormatter.format(snapshot.miscTempBytes))

                Button(role: .destructive) {
                    Task {
                        await storageManager.clearCaches(
                            signingStore: signingStore,
                            sourceStore: sourceStore,
                            pairingStore: pairingStore
                        )
                    }
                } label: {
                    Label("Clear All Caches", systemImage: "trash")
                }
                .disabled(storageManager.isCleaning || (snapshot.cachesBytes == 0 && snapshot.urlCacheMemoryBytes == 0))
            } header: {
                Text("Overview")
            } footer: {
                Text("URL Cache disk usage is stored inside Library/Caches and is included in the Library Caches total. Clearing caches is always safe and forces artwork and HTTP responses to re-download when needed.")
            }

            if !snapshot.cacheItems.isEmpty {
                Section {
                    ForEach(snapshot.cacheItems) { item in
                        StoredFileItemRow(item: item)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task {
                                        await storageManager.deleteStoredItem(
                                            item,
                                            signingStore: signingStore,
                                            sourceStore: sourceStore,
                                            pairingStore: pairingStore
                                        )
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    Text("Cached Items")
                }
            }
        }
        .navigationTitle("Caches")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await storageManager.scan(
                signingStore: signingStore,
                sourceStore: sourceStore,
                pairingStore: pairingStore
            )
        }
    }
}

// MARK: - 2. Downloads & Staging Detail View

private struct StorageDownloadsDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(AppInstallCoordinator.self) private var installCoordinator

    let storageManager: StorageManager

    @State private var showingClearAllConfirmation = false

    private var snapshot: StorageSnapshot {
        storageManager.snapshot
    }

    private var isInstallBusy: Bool {
        installCoordinator.activeDownload != nil
            || (installCoordinator.isSheetPresented && installCoordinator.phase.isBusy)
    }

    var body: some View {
        List {
            if isInstallBusy {
                Section {
                    Label {
                        Text("An IPA download or installation is currently in progress. Wait until it finishes before removing staging files.")
                            .font(.subheadline)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }

            if snapshot.downloadItems.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Downloads", systemImage: "arrow.down.circle")
                    } description: {
                        Text("Downloaded IPAs, temporary signing workspaces, and files imported into Documents will appear here.")
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    LabeledContent("Total Size", value: StorageFormatter.format(snapshot.downloadsBytes))
                    Button(role: .destructive) {
                        showingClearAllConfirmation = true
                    } label: {
                        Label("Clear All Downloads", systemImage: "trash")
                    }
                    .disabled(storageManager.isCleaning || isInstallBusy)
                } header: {
                    Text("Summary")
                }

                Section {
                    ForEach(snapshot.downloadItems) { item in
                        StoredFileItemRow(item: item)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                if !isInstallBusy {
                                    Button(role: .destructive) {
                                        Task {
                                            await storageManager.deleteStoredItem(
                                                item,
                                                signingStore: signingStore,
                                                sourceStore: sourceStore,
                                                pairingStore: pairingStore
                                            )
                                        }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }
                } header: {
                    Text("Files & Workspaces")
                } footer: {
                    Text("Swipe left on any item to remove it individually. Temporary staging folders are normally cleaned up automatically when an install sheet closes.")
                }
            }
        }
        .navigationTitle("Downloads & Staging")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await storageManager.scan(
                signingStore: signingStore,
                sourceStore: sourceStore,
                pairingStore: pairingStore
            )
        }
        .confirmationDialog(
            "Clear All Downloads?",
            isPresented: $showingClearAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All (\(StorageFormatter.format(snapshot.downloadsBytes)))", role: .destructive) {
                Task {
                    await storageManager.clearDownloads(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes all downloaded IPAs, extracted signing workspaces, and files stored in Documents.")
        }
    }
}

// MARK: - 3. Certificates Detail View

private struct StorageCertificatesDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(RPPairingStore.self) private var pairingStore

    let storageManager: StorageManager

    @State private var certificatePendingDeletion: CertificateStorageItem?
    @State private var showingRemoveAllConfirmation = false

    private var snapshot: StorageSnapshot {
        storageManager.snapshot
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Imported .p12 Bundles", value: "\(snapshot.certificateItems.count)")
                LabeledContent("On-Disk Size", value: StorageFormatter.format(snapshot.certificatesBytes))
                LabeledContent("Apple ID Portal Keys (Keychain)", value: "\(signingStore.totalLocalSigningKeyCount)")
            } header: {
                Text("Overview")
            } footer: {
                Text("Imported .p12 certificates and .mobileprovision profiles are stored in Application Support, while certificate passwords and Apple ID RSA private keys are protected in the iOS Keychain.")
            }

            if !snapshot.certificateItems.isEmpty {
                Section {
                    ForEach(snapshot.certificateItems) { cert in
                        HStack(spacing: 12) {
                            Image(systemName: cert.isExpiredOrRevoked ? "exclamationmark.shield.fill" : "checkmark.seal.fill")
                                .foregroundStyle(cert.isExpiredOrRevoked ? .red : .purple)
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cert.displayName)
                                        .font(.body)
                                        .lineLimit(1)
                                    if cert.isActive {
                                        Text("Active")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                Text("\(cert.teamName) • \(cert.expirationSummary)")
                                    .font(.caption)
                                    .foregroundStyle(cert.isExpiredOrRevoked ? .red : .secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            Text(StorageFormatter.format(cert.sizeBytes))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                certificatePendingDeletion = cert
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }

                    Button(role: .destructive) {
                        showingRemoveAllConfirmation = true
                    } label: {
                        Label("Remove All Imported Certificates", systemImage: "trash")
                    }
                    .disabled(storageManager.isCleaning)
                } header: {
                    Text("Imported Certificates")
                }
            }

            if !snapshot.orphanedCertificateDirs.isEmpty {
                Section {
                    ForEach(snapshot.orphanedCertificateDirs) { item in
                        StoredFileItemRow(item: item)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task {
                                        await storageManager.deleteStoredItem(
                                            item,
                                            signingStore: signingStore,
                                            sourceStore: sourceStore,
                                            pairingStore: pairingStore
                                        )
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    Text("Orphaned Certificate Files")
                } footer: {
                    Text("Leftover certificate folders on disk that are no longer linked to an active certificate record.")
                }
            }

            Section {
                NavigationLink {
                    CertificatesManagementView()
                } label: {
                    Label("Manage Certificates (.p12)", systemImage: "checkmark.seal")
                }

                NavigationLink {
                    AppleIDsManagementView()
                } label: {
                    Label("Manage Apple IDs & Portal Keys", systemImage: "person.crop.circle")
                }
            } header: {
                Text("Management")
            }
        }
        .navigationTitle("Certificates")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await storageManager.scan(
                signingStore: signingStore,
                sourceStore: sourceStore,
                pairingStore: pairingStore
            )
        }
        .confirmationDialog(
            "Remove Certificate?",
            isPresented: Binding(
                get: { certificatePendingDeletion != nil },
                set: { if !$0 { certificatePendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let cert = certificatePendingDeletion {
                Button("Remove \"\(cert.displayName)\"", role: .destructive) {
                    certificatePendingDeletion = nil
                    Task {
                        await storageManager.removeCertificate(
                            id: cert.id,
                            signingStore: signingStore,
                            sourceStore: sourceStore,
                            pairingStore: pairingStore
                        )
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                certificatePendingDeletion = nil
            }
        } message: {
            Text("Deletes the stored .p12 file, provisioning profile, and saved Keychain password from SideCove.")
        }
        .confirmationDialog(
            "Remove All Imported Certificates?",
            isPresented: $showingRemoveAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove All Certificates", role: .destructive) {
                Task {
                    await storageManager.removeAllCertificates(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes every imported .p12 certificate, .mobileprovision profile, and saved Keychain password from SideCove. Apple ID portal keys are not removed.")
        }
    }
}

// MARK: - 4. Pairing & Auth Detail View

private struct StoragePairingAuthDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(RPPairingStore.self) private var pairingStore

    let storageManager: StorageManager

    @State private var showingUnpairConfirmation = false
    @State private var showingResetNativeAnisetteConfirmation = false
    @State private var showingResetRemoteAnisetteConfirmation = false
    @State private var errorMessage: String?

    private var snapshot: StorageSnapshot {
        storageManager.snapshot
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Status", value: pairingStore.isPaired ? "Paired" : "Not Paired")
                LabeledContent("Pairing File Size", value: StorageFormatter.format(snapshot.pairingFileBytes))

                NavigationLink {
                    RPPairingSettingsView()
                } label: {
                    Label("Open RPPairing Settings", systemImage: "link.circle")
                }

                if pairingStore.isPaired || snapshot.pairingFileExists {
                    Button(role: .destructive) {
                        showingUnpairConfirmation = true
                    } label: {
                        Label("Remove Pairing File", systemImage: "trash")
                    }
                    .disabled(storageManager.isCleaning)
                }
            } header: {
                Text("RPPairing")
            } footer: {
                Text("Stores rp_pairing_file.plist and peer metadata required for direct on-device installs over Loopback VPN.")
            }

            Section {
                LabeledContent(
                    "Status",
                    value: signingStore.nativeDeviceSummary?.isProvisioned == true ? "Provisioned" : (snapshot.nativeAnisetteExists ? "Initialized" : "Not Provisioned")
                )
                LabeledContent("ADI Data Size", value: StorageFormatter.format(snapshot.nativeAnisetteBytes))

                NavigationLink {
                    AnisetteSettingsView()
                } label: {
                    Label("Open Anisette Engine Settings", systemImage: "cpu")
                }

                if snapshot.nativeAnisetteExists {
                    Button(role: .destructive) {
                        showingResetNativeAnisetteConfirmation = true
                    } label: {
                        Label("Reset On-Device Anisette Data", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(storageManager.isCleaning)
                }
            } header: {
                Text("On-Device Anisette (Mac ADI)")
            } footer: {
                Text("Stores the encrypted local virtual Mac ADI identity used to authenticate Apple IDs without a remote server.")
            }

            Section {
                LabeledContent("Provisioned Servers (Keychain)", value: "\(snapshot.remoteAnisetteServerCount)")

                if snapshot.remoteAnisetteServerCount > 0 {
                    Button(role: .destructive) {
                        showingResetRemoteAnisetteConfirmation = true
                    } label: {
                        Label("Clear Remote Anisette v3 Data", systemImage: "trash")
                    }
                    .disabled(storageManager.isCleaning)
                }
            } header: {
                Text("Remote Anisette v3")
            }
        }
        .navigationTitle("Pairing & Auth")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await storageManager.scan(
                signingStore: signingStore,
                sourceStore: sourceStore,
                pairingStore: pairingStore
            )
        }
        .confirmationDialog(
            "Remove RPPairing File?",
            isPresented: $showingUnpairConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Pairing File", role: .destructive) {
                Task {
                    await storageManager.removePairingFile(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes rp_pairing_file.plist from SideCove. You will need to pair again or import a pairing file before installing apps directly.")
        }
        .confirmationDialog(
            "Reset On-Device Anisette?",
            isPresented: $showingResetNativeAnisetteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset Identity", role: .destructive) {
                Task {
                    do {
                        try await storageManager.resetNativeAnisette(
                            signingStore: signingStore,
                            sourceStore: sourceStore,
                            pairingStore: pairingStore
                        )
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes the local Mac ADI provisioning files. SideCove will provision a fresh identity on your next Apple ID authentication.")
        }
        .confirmationDialog(
            "Clear Remote Anisette v3 Data?",
            isPresented: $showingResetRemoteAnisetteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Remote Data", role: .destructive) {
                Task {
                    await storageManager.resetRemoteAnisette(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clears all cached Remote Anisette v3 server provisioning states from the Keychain.")
        }
        .alert("Reset Failed", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }
}

// MARK: - 5. Sources & App Data Detail View

private struct StorageAppDataDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(AppInstallCoordinator.self) private var installCoordinator

    let storageManager: StorageManager

    @State private var isRefreshingFeeds = false
    @State private var showingClearIconsConfirmation = false
    @State private var showingClearCachedIPAsConfirmation = false

    private var snapshot: StorageSnapshot {
        storageManager.snapshot
    }

    private var isRefreshBusy: Bool {
        installCoordinator.activeRefresh != nil
    }

    private var totalCatalogApps: Int {
        sourceStore.sources.reduce(0) { $0 + $1.apps.count }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Cached Feed Size", value: StorageFormatter.format(snapshot.repositoryCacheBytes))
                LabeledContent("Added Repositories", value: "\(sourceStore.sources.count)")
                LabeledContent("Catalog Apps Indexed", value: "\(totalCatalogApps)")

                Button {
                    Task {
                        isRefreshingFeeds = true
                        await sourceStore.refreshAll()
                        await storageManager.scan(
                            signingStore: signingStore,
                            sourceStore: sourceStore,
                            pairingStore: pairingStore
                        )
                        isRefreshingFeeds = false
                    }
                } label: {
                    HStack {
                        Label("Refresh Repository Feeds", systemImage: "arrow.clockwise")
                        if isRefreshingFeeds {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isRefreshingFeeds || storageManager.isCleaning)

                Button(role: .destructive) {
                    Task {
                        await storageManager.clearRepositoryCache(
                            signingStore: signingStore,
                            sourceStore: sourceStore,
                            pairingStore: pairingStore
                        )
                    }
                } label: {
                    Label("Clear Cached Repository Feeds", systemImage: "trash")
                }
                .disabled(storageManager.isCleaning || !snapshot.repositoryCacheExists)
            } header: {
                Text("Repository Feeds")
            } footer: {
                Text("Clearing cached feeds removes repositories.json from disk while preserving all your saved repository URLs in backup storage so they automatically re-sync.")
            }

            Section {
                LabeledContent("Cached IPAs Size", value: StorageFormatter.format(snapshot.cachedIPAsBytes))
                LabeledContent("Cached App Archives", value: "\(snapshot.cachedIPAFiles.count)")

                ForEach(snapshot.cachedIPAFiles) { item in
                    StoredFileItemRow(item: item)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if !isRefreshBusy {
                                Button(role: .destructive) {
                                    Task {
                                        await storageManager.deleteStoredItem(
                                            item,
                                            signingStore: signingStore,
                                            sourceStore: sourceStore,
                                            pairingStore: pairingStore
                                        )
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                }

                if !snapshot.orphanedCachedIPAFiles.isEmpty {
                    Button {
                        Task {
                            await storageManager.cleanUpOrphanedFiles(
                                signingStore: signingStore,
                                sourceStore: sourceStore,
                                pairingStore: pairingStore
                            )
                        }
                    } label: {
                        HStack {
                            Label("Remove Unused IPAs", systemImage: "wand.and.stars")
                            Spacer()
                            Text("\(snapshot.orphanedCachedIPAFiles.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(storageManager.isCleaning || isRefreshBusy)
                }

                if !snapshot.cachedIPAFiles.isEmpty {
                    Button(role: .destructive) {
                        showingClearCachedIPAsConfirmation = true
                    } label: {
                        Label("Clear All Cached Refresh IPAs", systemImage: "trash")
                    }
                    .disabled(storageManager.isCleaning || isRefreshBusy)
                }
            } header: {
                Text("Cached Refresh IPAs")
            } footer: {
                Text("Signed IPA archives are kept locally so apps can be instantly refreshed with 1 tap without re-importing the IPA. Swipe left to remove an individual archive.")
            }

            Section {
                LabeledContent("Saved Icons Size", value: StorageFormatter.format(snapshot.appIconsBytes))
                LabeledContent("Saved Icon Files", value: "\(snapshot.appIconFiles.count)")

                if !snapshot.orphanedAppIconFiles.isEmpty {
                    Button {
                        Task {
                            await storageManager.cleanUpOrphanedFiles(
                                signingStore: signingStore,
                                sourceStore: sourceStore,
                                pairingStore: pairingStore
                            )
                        }
                    } label: {
                        HStack {
                            Label("Remove Unused Icons", systemImage: "wand.and.stars")
                            Spacer()
                            Text("\(snapshot.orphanedAppIconFiles.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(storageManager.isCleaning)
                }

                if !snapshot.appIconFiles.isEmpty {
                    Button(role: .destructive) {
                        showingClearIconsConfirmation = true
                    } label: {
                        Label("Clear All Saved App Icons", systemImage: "trash")
                    }
                    .disabled(storageManager.isCleaning)
                }
            } header: {
                Text("Installed App Icons")
            } footer: {
                Text("Icons extracted from installed IPAs are saved locally for display in the Apps tab.")
            }

            Section {
                LabeledContent("State File Size", value: StorageFormatter.format(snapshot.signingStateBytes))
                LabeledContent("Tracked Installed Apps", value: "\(signingStore.installedApps.count)")
                LabeledContent("Signed-In Apple IDs", value: "\(signingStore.appleAccounts.count)")
            } header: {
                Text("App State & Metadata")
            }

            if !snapshot.otherAppSupportItems.isEmpty {
                Section {
                    ForEach(snapshot.otherAppSupportItems) { item in
                        StoredFileItemRow(item: item)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task {
                                        await storageManager.deleteStoredItem(
                                            item,
                                            signingStore: signingStore,
                                            sourceStore: sourceStore,
                                            pairingStore: pairingStore
                                        )
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    Text("Other Local Data")
                }
            }
        }
        .navigationTitle("Sources & App Data")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await storageManager.scan(
                signingStore: signingStore,
                sourceStore: sourceStore,
                pairingStore: pairingStore
            )
        }
        .confirmationDialog(
            "Clear Saved App Icons?",
            isPresented: $showingClearIconsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Saved Icons", role: .destructive) {
                Task {
                    await storageManager.clearSavedAppIcons(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes locally cached PNG icons for tracked sideloaded apps. Installed apps on your device are not affected and will display a default icon inside SideCove.")
        }
        .confirmationDialog(
            "Clear All Cached Refresh IPAs?",
            isPresented: $showingClearCachedIPAsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear \(StorageFormatter.format(snapshot.cachedIPAsBytes))", role: .destructive) {
                Task {
                    await storageManager.clearAllCachedIPAs(
                        signingStore: signingStore,
                        sourceStore: sourceStore,
                        pairingStore: pairingStore
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes all locally cached IPA archives used for 1-tap instant refresh. Installed apps on your device are not affected, but locally imported apps will require re-importing their IPA to refresh again.")
        }
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        StorageManagementView(storageManager: StorageManager(inMemory: true))
    }
    .environment(SigningStore(inMemory: true))
    .environment(AltSourceStore(inMemory: true))
    .environment(RPPairingStore(inMemory: true))
    .environment(AppInstallCoordinator())
}
