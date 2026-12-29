//
//  AppsView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension AppSigningOrigin {
    var sheetSectionTitle: String {
        switch self {
        case .freeAppleID:
            "Free Apple ID Apps"
        case .paidAppleID:
            "Paid Apple ID Apps"
        case .certificate:
            "Certificate Apps"
        }
    }

    var accentTint: Color {
        switch self {
        case .freeAppleID:
            .blue
        case .paidAppleID:
            .green
        case .certificate:
            .indigo
        }
    }

    var hasFreeSlotCap: Bool {
        self == .freeAppleID
    }
}

private extension SigningCertificate {
    /// Returns true for Enterprise/Universal, Ad-Hoc/Distribution, or long-lived (paid) Developer certificates.
    var isPaidOrEnterpriseCertificate: Bool {
        if provisionsAllDevices || !getTaskAllow {
            return true
        }
        let referenceStart = creationDate ?? certificateNotBefore ?? importedAt
        let lifespanDays = Calendar.current.dateComponents([.day], from: referenceStart, to: effectiveExpirationDate).day ?? 365
        return lifespanDays > 14
    }
}

extension InstalledApp {
    var isExpired: Bool {
        guard let expirationDate else { return false }
        return expirationDate.timeIntervalSinceNow <= 0
    }

    var refreshBadgeText: String {
        guard let expirationDate else {
            return hasEmbeddedProfile ? "Signed" : "Debug"
        }
        let remaining = expirationDate.timeIntervalSinceNow
        if remaining <= 0 {
            return "Expired"
        }
        let days = max(1, Int(ceil(remaining / 86_400)))
        return days == 1 ? "1 Day" : "\(days) Days"
    }

    var isExpiringSoon: Bool {
        guard let expirationDate else { return false }
        return expirationDate.timeIntervalSinceNow < 2 * 86_400
    }

    /// When running without an embedded provisioning profile (for example in the Simulator or
    /// Xcode Previews), adapts the host app's displayed expiration, origin, and team metadata
    /// to the active signing mode. On a signed physical device, the real embedded profile
    /// remains the source of truth, and non-host apps keep their recorded signing origin.
    fileprivate func resolved(for mode: ActiveSigningMode) -> InstalledApp {
        guard isHostApp && !hasEmbeddedProfile else { return self }

        var copy = self
        switch mode {
        case .certificate(let cert):
            copy.expirationDate = cert.effectiveExpirationDate
            copy.teamName = cert.teamName
            copy.teamID = cert.teamID
            copy.profileName = cert.profileName
            copy.signingOrigin = .certificate
            copy.signingIdentityName = cert.displayName
            copy.signedWithCertificateID = cert.id
            return copy
        case .paidAppleID(let account):
            copy.expirationDate = Calendar.current.date(byAdding: .day, value: 365, to: .now)
            copy.teamName = account.teamName ?? account.displayTitle
            copy.teamID = account.teamID
            copy.profileName = "\(account.accountTier.displayName) Profile"
            copy.signingOrigin = .paidAppleID
            copy.signingIdentityName = account.appleID
            copy.signedWithAccountID = account.id
            return copy
        case .freeAppleID(let account):
            copy.expirationDate = Calendar.current.date(byAdding: .day, value: 7, to: .now)
            copy.teamName = account.teamName ?? account.displayTitle
            copy.teamID = account.teamID
            copy.signingOrigin = .freeAppleID
            copy.signingIdentityName = account.appleID
            copy.signedWithAccountID = account.id
            return copy
        case .unconfigured:
            return self
        }
    }
}

private enum ActiveSigningMode {
    case certificate(SigningCertificate)
    case paidAppleID(AppleIDAccount)
    case freeAppleID(AppleIDAccount)
    case unconfigured(invalidCertificate: SigningCertificate?)

    static let defaultFreeMaxSlots = 3
    static let defaultFreeMaxAppIDs = 10

    static func resolve(from store: SigningStore) -> ActiveSigningMode {
        if let cert = store.activeCertificate, !cert.isExpired, !cert.ocspStatus.isRevoked {
            return .certificate(cert)
        }
        if let account = store.activeAppleAccount {
            if account.accountTier.maxAppSlots == nil {
                return .paidAppleID(account)
            }
            return .freeAppleID(account)
        }
        return .unconfigured(invalidCertificate: store.activeCertificate)
    }

    var primaryOrigin: AppSigningOrigin {
        switch self {
        case .certificate:
            .certificate
        case .paidAppleID:
            .paidAppleID
        case .freeAppleID, .unconfigured:
            .freeAppleID
        }
    }

    var usesPaidOrEnterpriseCertificate: Bool {
        if case .certificate(let cert) = self {
            return cert.isPaidOrEnterpriseCertificate
        }
        return false
    }

    var maxActiveSlots: Int? {
        switch self {
        case .certificate(let cert):
            cert.isPaidOrEnterpriseCertificate ? nil : Self.defaultFreeMaxSlots
        case .paidAppleID:
            nil
        case .freeAppleID(let account):
            account.accountTier.maxAppSlots ?? Self.defaultFreeMaxSlots
        case .unconfigured:
            Self.defaultFreeMaxSlots
        }
    }

    var isUnlimited: Bool {
        maxActiveSlots == nil
    }

    var modeLabel: String {
        switch self {
        case .certificate(let cert):
            "Certificate (\(cert.distributionTypeLabel))"
        case .paidAppleID(let account):
            account.accountTier.displayName
        case .freeAppleID(let account):
            account.accountTier.displayName
        case .unconfigured:
            "Free Limit (Not Signed In)"
        }
    }

    func activeSlotsValue(installedCount: Int) -> String {
        if let maxSlots = maxActiveSlots {
            return "\(installedCount) / \(maxSlots)"
        }
        return "\(installedCount) / Unlimited"
    }

    func registeredAppIDsValue(fallbackCount: Int) -> String {
        switch self {
        case .certificate:
            return "Unlimited (Certificate)"
        case .paidAppleID(let account):
            return account.appIDsSummary
        case .freeAppleID(let account):
            return account.appIDsSummary
        case .unconfigured:
            return "\(fallbackCount) / \(Self.defaultFreeMaxAppIDs)"
        }
    }

    func refreshScheduleValue(autoRefreshEnabled: Bool) -> String {
        switch self {
        case .certificate(let cert):
            return cert.expirationSummary
        case .paidAppleID(let account):
            return account.accountTier.refreshScheduleLabel
        case .freeAppleID(let account):
            if !autoRefreshEnabled {
                return "Manual (Reminders Off)"
            }
            return account.accountTier.refreshScheduleLabel
        case .unconfigured:
            return autoRefreshEnabled ? "7-Day Schedule" : "Disabled"
        }
    }
}

struct AppsView: View {
    private struct InstalledAppUpdate: Identifiable {
        let installedApp: InstalledApp
        let match: SourceAppUpdateMatch

        var id: UUID { installedApp.id }
    }

    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(SigningStore.self) private var signingStore
    @Environment(AppInstallCoordinator.self) private var installCoordinator
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor

    @State private var isShowingSigningSheet = false
    @State private var isShowingIPAImporter = false
    @State private var importErrorMessage: String?
    @State private var inspectedApp: InstalledApp?

    private static var ipaContentTypes: [UTType] {
        var types: [UTType] = []
        if let ipa = UTType(filenameExtension: "ipa") {
            types.append(ipa)
        }
        types.append(.archive)
        types.append(.data)
        return types
    }

    private var signingMode: ActiveSigningMode {
        ActiveSigningMode.resolve(from: signingStore)
    }

    private var rawApps: [InstalledApp] {
        signingStore.allDisplayedApps
    }

    private var displayedApps: [InstalledApp] {
        rawApps.map { $0.resolved(for: signingMode) }
    }

    private func apps(for origin: AppSigningOrigin) -> [InstalledApp] {
        displayedApps.filter { $0.signingOrigin == origin }
    }

    private var freeAppleIDApps: [InstalledApp] {
        apps(for: .freeAppleID)
    }

    private var usesPaidOrEnterpriseCertificate: Bool {
        if signingMode.usesPaidOrEnterpriseCertificate {
            return true
        }
        return rawApps.contains {
            $0.isHostApp && $0.hasEmbeddedProfile && $0.signingOrigin == .certificate
        }
    }

    private var shouldShowFreeSlotCounter: Bool {
        if usesPaidOrEnterpriseCertificate {
            return false
        }
        if case .paidAppleID = signingMode {
            return false
        }
        if case .unconfigured = signingMode,
           rawApps.contains(where: { $0.isHostApp && $0.hasEmbeddedProfile && $0.signingOrigin == .paidAppleID }) {
            return false
        }
        return true
    }

    private var visibleOrigins: [AppSigningOrigin] {
        AppSigningOrigin.allCases.filter { origin in
            !apps(for: origin).isEmpty || signingMode.primaryOrigin == origin
        }
    }

    private var remainingFreeSlots: Int {
        let maxSlots = signingMode.maxActiveSlots ?? ActiveSigningMode.defaultFreeMaxSlots
        return max(0, maxSlots - freeAppleIDApps.count)
    }

    private var refreshableAppsCount: Int {
        displayedApps.filter { signingStore.canInstantRefresh($0) }.count
    }

    private var availableUpdates: [InstalledAppUpdate] {
        displayedApps.compactMap { app in
            guard let match = sourceStore.availableUpdate(
                forBundleIdentifier: app.bundleIdentifier,
                teamID: app.teamID,
                currentVersion: app.version,
                isHostApp: app.isHostApp
            ) else {
                return nil
            }
            return InstalledAppUpdate(installedApp: app, match: match)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let active = installCoordinator.activeRefresh,
                   let idx = active.batchIndex,
                   let total = active.batchTotal {
                    batchRefreshBannerSection(active: active, index: idx, total: total)
                }

                if tunnelMonitor.cellularRestoreReminderActive {
                    cellularRestoreBannerSection
                }

                if let statusMessage = installCoordinator.refreshStatusMessage {
                    refreshStatusBannerSection(message: statusMessage)
                }

                if !availableUpdates.isEmpty {
                    updatesSection
                }

                ForEach(visibleOrigins) { origin in
                    originSection(for: origin)
                }
            }
            .refreshable {
                await sourceStore.refreshAll()
            }
            .task {
                await sourceStore.refreshHiddenSourcesIfStale()
            }
            .navigationTitle("Apps")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isShowingSigningSheet = true
                    } label: {
                        Image(systemName: "signature")
                    }
                    .accessibilityLabel("Signing")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        installCoordinator.refreshAllApps(
                            displayedApps,
                            signingStore: signingStore,
                            pairingStore: pairingStore,
                            tunnelMonitor: tunnelMonitor
                        )
                    } label: {
                        if let active = installCoordinator.activeRefresh {
                            CircularDownloadProgressView(
                                progress: active.stage.progress ?? 0,
                                isIndeterminate: active.stage.progress == nil || (active.stage.progress ?? 0) <= 0.005,
                                tint: .accentColor,
                                trackColor: .accentColor.opacity(0.25),
                                size: 17,
                                lineWidth: 2
                            )
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(
                        installCoordinator.activeRefresh == nil
                            && (refreshableAppsCount == 0 || (installCoordinator.isSheetPresented && installCoordinator.phase.isBusy))
                    )
                    .accessibilityLabel(installCoordinator.activeRefresh != nil ? "Cancel Refresh" : "Refresh All Apps")

                    Button {
                        isShowingIPAImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Import IPA")
                }
            }
            .fileImporter(
                isPresented: $isShowingIPAImporter,
                allowedContentTypes: Self.ipaContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        installCoordinator.startLocalIPAImport(from: url, signingStore: signingStore)
                    }
                case .failure(let error):
                    importErrorMessage = error.localizedDescription
                }
            }
            .sheet(isPresented: $isShowingSigningSheet) {
                SigningSheet(
                    installedApps: displayedApps,
                    usesPaidOrEnterpriseCertificate: usesPaidOrEnterpriseCertificate
                )
            }
            .sheet(item: $inspectedApp) { app in
                let resolved = displayedApps.first(where: {
                    $0.id == app.id || ($0.isHostApp && app.isHostApp)
                }) ?? app.resolved(for: signingMode)
                let hasCached = signingStore.hasCachedIPA(for: resolved)
                InstalledAppDetailSheet(
                    app: resolved,
                    iconURL: signingStore.appIconURL(for: resolved),
                    freeSlotCount: freeAppleIDApps.count,
                    originAppCount: apps(for: resolved.signingOrigin).count,
                    hasCachedIPA: hasCached,
                    cachedIPASizeBytes: signingStore.cachedIPASizeBytes(for: resolved),
                    canFastProfileRefresh: signingStore.canFastProfileRefresh(resolved),
                    canInstantRefresh: signingStore.canInstantRefresh(resolved),
                    isRefreshingThis: installCoordinator.activeRefresh(for: resolved) != nil,
                    isAnyRefreshRunning: installCoordinator.activeRefresh != nil,
                    onRefresh: {
                        inspectedApp = nil
                        installCoordinator.refreshAppInstantly(
                            resolved,
                            signingStore: signingStore,
                            pairingStore: pairingStore,
                            tunnelMonitor: tunnelMonitor
                        )
                    },
                    onReSignWithOptions: (!resolved.isHostApp && hasCached) ? {
                        inspectedApp = nil
                        installCoordinator.startReSignFromCachedIPA(
                            for: resolved,
                            signingStore: signingStore
                        )
                    } : nil,
                    onRemove: resolved.isHostApp ? nil : {
                        signingStore.removeInstalledApp(id: resolved.id)
                        inspectedApp = nil
                    }
                )
            }
            .alert(
                "Unable to Import IPA",
                isPresented: Binding(
                    get: { importErrorMessage != nil },
                    set: { isPresented in
                        if !isPresented {
                            importErrorMessage = nil
                        }
                    }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importErrorMessage ?? "The selected file could not be opened.")
            }
        }
    }

    private var updatesSection: some View {
        Section {
            ForEach(availableUpdates) { update in
                InstalledAppUpdateRow(
                    installedApp: update.installedApp,
                    match: update.match,
                    iconURL: signingStore.appIconURL(for: update.installedApp),
                    activeDownload: installCoordinator.activeDownload(
                        for: update.match.sourceApp,
                        version: update.match.targetVersion
                    ),
                    onInspect: {
                        inspectedApp = update.installedApp
                    },
                    onUpdate: {
                        installCoordinator.requestSourceInstall(
                            app: update.match.sourceApp,
                            version: update.match.targetVersion,
                            updatingInstalledApp: update.installedApp
                        )
                    }
                )
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)

                Text("Updates")

                Spacer()

                Text("\(availableUpdates.count) Available")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var cellularRestoreBannerSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "airplane")
                    .font(.title3)
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Turn Off Airplane Mode")
                        .font(.subheadline.weight(.semibold))
                    Text("You can turn off Airplane Mode in Control Center now that the local transfer is done.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    tunnelMonitor.dismissCellularRestoreReminder()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Airplane Mode Reminder")
            }
            .padding(.vertical, 2)
        }
    }

    private func batchRefreshBannerSection(active: ActiveAppRefresh, index: Int, total: Int) -> some View {
        Section {
            HStack(spacing: 12) {
                CircularDownloadProgressView(
                    progress: active.stage.progress ?? 0,
                    isIndeterminate: active.stage.progress == nil || (active.stage.progress ?? 0) <= 0.005,
                    tint: .accentColor,
                    trackColor: .accentColor.opacity(0.22),
                    size: 20,
                    lineWidth: 2.2
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text("Refreshing \(index) of \(total) — \(active.appName)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Text(active.stage.shortStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button("Cancel", role: .destructive) {
                    installCoordinator.cancelActiveRefresh()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 2)
        }
    }

    private func refreshStatusBannerSection(message: String) -> some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)

                Text(message)
                    .font(.subheadline)

                Spacer()

                Button {
                    withAnimation {
                        installCoordinator.refreshStatusMessage = nil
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

    private var slotUsageRow: some View {
        let maxSlots = signingMode.maxActiveSlots ?? ActiveSigningMode.defaultFreeMaxSlots

        return Button {
            isShowingSigningSheet = true
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                switch signingMode {
                case .freeAppleID(let account):
                    cappedSlotContent(
                        usedSlots: freeAppleIDApps.count,
                        maxSlots: maxSlots,
                        tierBadge: account.accountTier.shortBadge,
                        caption: freeAccountSlotCaption(account: account),
                        warningTint: nil
                    )

                case .unconfigured(let invalidCertificate):
                    if let invalidCertificate {
                        let reason = invalidCertificate.ocspStatus.isRevoked ? "is revoked" : "has expired"
                        cappedSlotContent(
                            usedSlots: freeAppleIDApps.count,
                            maxSlots: maxSlots,
                            tierBadge: nil,
                            caption: "Certificate \"\(invalidCertificate.displayName)\" \(reason) — using the 3-app free limit. Tap to manage signing.",
                            warningTint: invalidCertificate.ocspStatus.isRevoked ? .red : .orange
                        )
                    } else {
                        cappedSlotContent(
                            usedSlots: freeAppleIDApps.count,
                            maxSlots: maxSlots,
                            tierBadge: nil,
                            caption: unconfiguredSlotCaption,
                            warningTint: nil
                        )
                    }

                case .certificate(let cert):
                    cappedSlotContent(
                        usedSlots: freeAppleIDApps.count,
                        maxSlots: maxSlots,
                        tierBadge: "Dev Cert",
                        caption: "\(cert.displayName) • Expires \(cert.expirationSummary)",
                        warningTint: nil
                    )

                case .paidAppleID:
                    EmptyView()
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Signing settings")
    }

    @ViewBuilder
    private func cappedSlotContent(
        usedSlots: Int,
        maxSlots: Int,
        tierBadge: String?,
        caption: String,
        warningTint: Color?
    ) -> some View {
        let isFull = usedSlots >= maxSlots

        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Free Apple ID Slots")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            if let tierBadge {
                Text(tierBadge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.blue.opacity(0.12), in: Capsule())
            }

            Spacer()

            Text("\(usedSlots) of \(maxSlots) Used")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isFull ? .orange : .secondary)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }

        HStack(spacing: 6) {
            ForEach(0..<maxSlots, id: \.self) { index in
                Capsule()
                    .fill(
                        index < usedSlots
                            ? (isFull ? Color.orange : Color.accentColor)
                            : Color(.tertiarySystemFill)
                    )
                    .frame(height: 8)
            }
        }

        if let warningTint {
            Label(caption, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(warningTint)
        } else {
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func freeAccountSlotCaption(account: AppleIDAccount) -> String {
        let slotText = remainingFreeSlots == 1
            ? "1 slot remaining"
            : "\(remainingFreeSlots) slots remaining"
        return "\(slotText) • \(account.displayTitle) • \(account.accountTier.refreshScheduleLabel)"
    }

    private var unconfiguredSlotCaption: String {
        let slotText = remainingFreeSlots == 1
            ? "1 sideload slot remaining on a free Apple account."
            : "\(remainingFreeSlots) sideload slots remaining on a free Apple account."
        return "\(slotText) Sign in with a paid Developer account or import a certificate for unlimited slots."
    }

    private func sectionFooterText(for origin: AppSigningOrigin, apps: [InstalledApp]) -> String {
        let includesHost = apps.contains(where: \.isHostApp)

        switch origin {
        case .freeAppleID:
            if includesHost {
                return "SideCove occupies 1 of \(ActiveSigningMode.defaultFreeMaxSlots) active Free Apple ID slots as the host app. Apps signed with a Free Apple ID expire every 7 days."
            }
            return "Apps signed with a Free Apple ID share a \(ActiveSigningMode.defaultFreeMaxSlots)-app active slot limit and require refreshing every 7 days."

        case .paidAppleID:
            if case .paidAppleID(let account) = signingMode {
                return "Signed with \(account.accountTier.displayName) (\(account.displayTitle)). Unlimited active apps and App IDs with a 1-year certificate."
            }
            return "Apps signed with a Paid Apple Developer account have no 3-app slot limit and remain valid for up to 1 year."

        case .certificate:
            if case .certificate(let cert) = signingMode {
                return "Signed with \(cert.displayName) (\(cert.distributionTypeLabel)) • Expires \(cert.expirationSummary). Unlimited active apps."
            }
            return "Apps signed with an imported or enterprise certificate have no 3-app slot limit and follow the certificate's expiration date."
        }
    }

    @ViewBuilder
    private func originSection(for origin: AppSigningOrigin) -> some View {
        let sectionApps = apps(for: origin)

        Section {
            if origin == .freeAppleID && shouldShowFreeSlotCounter {
                slotUsageRow
            }

            if sectionApps.isEmpty {
                Button {
                    isShowingIPAImporter = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: origin.systemImage)
                            .font(.title3)
                            .foregroundStyle(origin.accentTint)
                            .frame(width: 32)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("No Apps Signed Yet")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("Tap + to import an IPA and sign with \(origin.sectionTitle).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            } else {
                ForEach(sectionApps) { app in
                    InstalledAppRow(
                        app: app,
                        iconURL: signingStore.appIconURL(for: app),
                        activeRefresh: installCoordinator.activeRefresh(for: app),
                        isAnyRefreshRunning: installCoordinator.activeRefresh != nil,
                        canInstantRefresh: signingStore.canInstantRefresh(app),
                        onInspect: {
                            inspectedApp = app
                        },
                        onRefresh: {
                            installCoordinator.refreshAppInstantly(
                                app,
                                signingStore: signingStore,
                                pairingStore: pairingStore,
                                tunnelMonitor: tunnelMonitor
                            )
                        }
                    )
                    .swipeActions(edge: .trailing) {
                        if !app.isHostApp {
                            Button("Remove", role: .destructive) {
                                signingStore.removeInstalledApp(id: app.id)
                            }
                        }
                    }
                }
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: origin.systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(origin.accentTint)

                Text(origin.sectionTitle)

                Spacer()

                if origin.hasFreeSlotCap {
                    Text("\(sectionApps.count) / \(ActiveSigningMode.defaultFreeMaxSlots) Slots")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(sectionApps.count) Active • Unlimited")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(origin.accentTint)
                }
            }
        } footer: {
            Text(sectionFooterText(for: origin, apps: sectionApps))
        }
    }
}

private struct InstalledAppUpdateRow: View {
    let installedApp: InstalledApp
    let match: SourceAppUpdateMatch
    let iconURL: URL?
    let activeDownload: ActiveSourceDownload?
    let onInspect: () -> Void
    let onUpdate: () -> Void

    private var hasLocalIcon: Bool {
        installedApp.isHostApp || (iconURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                onInspect()
            } label: {
                HStack(spacing: 12) {
                    if hasLocalIcon {
                        InstalledAppIconView(
                            app: installedApp,
                            iconURL: iconURL,
                            size: 52,
                            cornerRadius: 12
                        )
                    } else {
                        RemoteAppIconView(
                            url: match.sourceApp.iconURL,
                            tintColor: match.sourceApp.tintColor,
                            size: 52,
                            cornerRadius: 12
                        )
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(installedApp.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text("v\(match.currentVersion) → v\(match.availableVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if let activeDownload {
                            Text(
                                activeDownload.isUnpacking
                                    ? "Unpacking…"
                                    : "Downloading (\(Int(activeDownload.progress * 100))%)…"
                            )
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                        } else {
                            HStack(spacing: 5) {
                                Text(match.targetVersion.sourceName)
                                if match.targetVersion.sizeDescription != "—" {
                                    Text("•")
                                    Text(match.targetVersion.sizeDescription)
                                }
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onUpdate()
            } label: {
                Group {
                    if let activeDownload {
                        CircularDownloadProgressView(
                            progress: activeDownload.progress,
                            isIndeterminate: activeDownload.isUnpacking || activeDownload.progress <= 0.005,
                            tint: .white,
                            trackColor: .white.opacity(0.32),
                            size: 16,
                            lineWidth: 2
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    } else {
                        Text("Update")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                    }
                }
                .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                activeDownload != nil
                    ? "Cancel updating \(installedApp.name)"
                    : "Update \(installedApp.name) to version \(match.availableVersion)"
            )
        }
        .padding(.vertical, 4)
    }
}

private struct InstalledAppRow: View {
    let app: InstalledApp
    let iconURL: URL?
    let activeRefresh: ActiveAppRefresh?
    let isAnyRefreshRunning: Bool
    let canInstantRefresh: Bool
    let onInspect: () -> Void
    let onRefresh: () -> Void

    private var isOtherRefreshRunning: Bool {
        isAnyRefreshRunning && activeRefresh == nil
    }

    private var pillBackgroundColor: Color {
        if activeRefresh != nil {
            return app.signingOrigin.accentTint
        }
        return app.isExpired
            ? Color.red
            : (app.isExpiringSoon ? Color.orange : app.signingOrigin.accentTint)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                onInspect()
            } label: {
                HStack(spacing: 12) {
                    InstalledAppIconView(
                        app: app,
                        iconURL: iconURL,
                        size: 52,
                        cornerRadius: 12
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(app.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if app.isHostApp {
                                Text("Host")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(app.signingOrigin.accentTint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(app.signingOrigin.accentTint.opacity(0.14), in: Capsule())
                            }
                        }

                        HStack(spacing: 5) {
                            Text("v\(app.version)")
                            if let sourceName = app.sourceName, !sourceName.isEmpty {
                                Text("•")
                                Text(sourceName)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        if let activeRefresh {
                            Text(activeRefresh.stage.shortStatus)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(app.signingOrigin.accentTint)
                                .lineLimit(1)
                        } else {
                            HStack(spacing: 5) {
                                Image(systemName: app.signingOrigin.systemImage)
                                    .font(.caption2)
                                    .foregroundStyle(app.signingOrigin.accentTint)

                                Text(app.signingIdentityName)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onRefresh()
            } label: {
                Group {
                    if let activeRefresh {
                        CircularDownloadProgressView(
                            progress: activeRefresh.stage.progress ?? 0,
                            isIndeterminate: activeRefresh.stage.progress == nil || (activeRefresh.stage.progress ?? 0) <= 0.005,
                            tint: .white,
                            trackColor: .white.opacity(0.32),
                            size: 16,
                            lineWidth: 2
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    } else {
                        Text(app.refreshBadgeText)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                    }
                }
                .background(pillBackgroundColor, in: Capsule())
            }
            .buttonStyle(.borderless)
            .disabled(isOtherRefreshRunning)
            .opacity(isOtherRefreshRunning ? 0.5 : 1)
            .accessibilityLabel(
                activeRefresh != nil
                    ? "Cancel refreshing \(app.name)"
                    : (canInstantRefresh
                        ? "Instantly refresh \(app.name), \(app.refreshBadgeText) remaining"
                        : "Refresh \(app.name), \(app.refreshBadgeText) remaining")
            )
        }
        .padding(.vertical, 4)
    }
}

private struct InstalledAppIconView: View {
    let app: InstalledApp
    let iconURL: URL?
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        if app.isHostApp {
            HostAppIconView(size: size, cornerRadius: cornerRadius)
        } else if let iconURL, let image = UIImage(contentsOfFile: iconURL.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
                }
        } else {
            SideloadedAppPlaceholderIcon(
                origin: app.signingOrigin,
                size: size,
                cornerRadius: cornerRadius
            )
        }
    }
}

private struct SideloadedAppPlaceholderIcon: View {
    let origin: AppSigningOrigin
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [origin.accentTint, origin.accentTint.opacity(0.7)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: origin.systemImage)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
        }
    }
}

private struct HostAppIconView: View {
    let size: CGFloat
    let cornerRadius: CGFloat

    private static let bundleIcon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let iconFiles = primary["CFBundleIconFiles"] as? [String],
              let iconName = iconFiles.last else {
            return nil
        }
        return UIImage(named: iconName)
    }()

    var body: some View {
        Group {
            if let icon = Self.bundleIcon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color.blue, Color.indigo],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
        }
    }
}

private struct InstalledAppDetailSheet: View {
    let app: InstalledApp
    let iconURL: URL?
    let freeSlotCount: Int
    let originAppCount: Int
    let hasCachedIPA: Bool
    let cachedIPASizeBytes: Int64?
    let canFastProfileRefresh: Bool
    let canInstantRefresh: Bool
    let isRefreshingThis: Bool
    let isAnyRefreshRunning: Bool
    let onRefresh: () -> Void
    let onReSignWithOptions: (() -> Void)?
    let onRemove: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    private var instantRefreshReadinessLabel: String {
        if canFastProfileRefresh {
            return "Ready (Signature Only)"
        }
        if app.isHostApp {
            return "Ready (App Bundle)"
        }
        if hasCachedIPA {
            return "Ready (Cached IPA)"
        }
        if let urlString = app.sourceDownloadURL, URL(string: urlString) != nil {
            return "Ready (AltSource)"
        }
        return "IPA Required"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        InstalledAppIconView(
                            app: app,
                            iconURL: iconURL,
                            size: 60,
                            cornerRadius: 14
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(app.name)
                                    .font(.title3.bold())

                                if app.isHostApp {
                                    Text("Host")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(app.signingOrigin.accentTint)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(app.signingOrigin.accentTint.opacity(0.14), in: Capsule())
                                }
                            }

                            Text("Version \(app.version)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)

                            Label(app.signingOrigin.shortBadgeTitle, systemImage: app.signingOrigin.systemImage)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(app.signingOrigin.accentTint)
                        }
                    }
                    .padding(.vertical, 4)

                    Button {
                        onRefresh()
                    } label: {
                        Label(
                            isRefreshingThis
                                ? "Refreshing…"
                                : (canInstantRefresh
                                    ? "Refresh App Now (\(app.refreshBadgeText))"
                                    : "Refresh App (\(app.refreshBadgeText) Left)"),
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .disabled(isAnyRefreshRunning)

                    if let onReSignWithOptions {
                        Button {
                            onReSignWithOptions()
                        } label: {
                            Label("Re-Sign with Custom Options…", systemImage: "slider.horizontal.3")
                        }
                        .disabled(isAnyRefreshRunning)
                    }
                }

                Section {
                    LabeledContent("Bundle Identifier", value: app.bundleIdentifier)
                    LabeledContent("Signing Source", value: app.signingOrigin.shortBadgeTitle)
                    LabeledContent(app.signingOrigin.identityFieldLabel, value: app.signingIdentityName)
                    if !app.teamName.isEmpty && app.teamName != app.signingIdentityName {
                        LabeledContent("Signing Team", value: app.teamName)
                    }
                    if let teamID = app.teamID, !teamID.isEmpty {
                        LabeledContent("Team ID", value: teamID)
                    }
                    if !app.profileName.isEmpty {
                        LabeledContent("Provisioning Profile", value: app.profileName)
                    }
                    if let sourceName = app.sourceName, !sourceName.isEmpty {
                        LabeledContent("Source", value: sourceName)
                    }
                    LabeledContent("Instant Refresh", value: instantRefreshReadinessLabel)
                    if let cachedIPASizeBytes {
                        LabeledContent("Cached IPA Size", value: StorageFormatter.format(cachedIPASizeBytes))
                    }
                    if app.signingOrigin.hasFreeSlotCap {
                        LabeledContent(
                            "Sideload Slot",
                            value: "Active (1 of \(ActiveSigningMode.defaultFreeMaxSlots))"
                        )
                        LabeledContent(
                            "Free Slots Used",
                            value: "\(freeSlotCount) / \(ActiveSigningMode.defaultFreeMaxSlots)"
                        )
                    } else {
                        LabeledContent("Sideload Slot", value: "Unlimited (\(app.signingOrigin.sectionTitle))")
                        LabeledContent(
                            "\(app.signingOrigin.sectionTitle) Apps",
                            value: "\(originAppCount) Active"
                        )
                    }
                    if let expirationDate = app.expirationDate {
                        LabeledContent(
                            "Expires",
                            value: expirationDate.formatted(date: .abbreviated, time: .shortened)
                        )
                    } else {
                        LabeledContent("Expires", value: app.expirationSummary)
                    }
                    if let lastRefreshedAt = app.lastRefreshedAt {
                        LabeledContent(
                            "Last Refreshed",
                            value: lastRefreshedAt.formatted(date: .abbreviated, time: .shortened)
                        )
                    }
                    if !app.isHostApp {
                        LabeledContent(
                            "Installed",
                            value: app.installedAt.formatted(date: .abbreviated, time: .shortened)
                        )
                    }
                } header: {
                    Text("App Details")
                } footer: {
                    if canFastProfileRefresh {
                        Text("Refresh renews only the app's provisioning profile via iOS misagent without re-signing or reinstalling the full IPA. SideCove automatically falls back to a full re-sign only if your signing certificate changes.")
                    } else if app.isHostApp {
                        Text("SideCove stays active as the host app so it can sign and refresh your sideloaded apps on-device.")
                    } else if hasCachedIPA {
                        Text("SideCove keeps a local copy of the signed IPA so you can refresh or re-sign this app without re-importing the file.")
                    }
                }

                if app.extensionHandlingSummary != nil || !app.appliedSpecialEntitlements.isEmpty {
                    Section("Signing Customizations") {
                        if let extensionSummary = app.extensionHandlingSummary {
                            LabeledContent("App Extensions", value: extensionSummary)
                        }
                        if !app.appliedSpecialEntitlements.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Special Entitlements")
                                    .font(.subheadline)
                                ForEach(app.appliedSpecialEntitlements, id: \.self) { entitlement in
                                    Text(entitlement)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if let onRemove {
                    Section {
                        Button(role: .destructive) {
                            onRemove()
                        } label: {
                            Label("Remove from SideCove List", systemImage: "trash")
                        }
                    } footer: {
                        Text("Removes this entry and its cached refresh IPA from SideCove. To uninstall the app from iOS, delete it from your Home Screen.")
                    }
                }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct SigningSheet: View {
    private enum PresentedModal: Identifiable {
        case signInAppleID
        case importCertificate

        var id: Self { self }
    }

    let installedApps: [InstalledApp]
    let usesPaidOrEnterpriseCertificate: Bool

    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss
    @State private var presentedModal: PresentedModal?

    private var signingMode: ActiveSigningMode {
        ActiveSigningMode.resolve(from: signingStore)
    }

    private func apps(for origin: AppSigningOrigin) -> [InstalledApp] {
        installedApps.filter { $0.signingOrigin == origin }
    }

    private var freeAppleIDApps: [InstalledApp] {
        apps(for: .freeAppleID)
    }

    private var paidAppleIDApps: [InstalledApp] {
        apps(for: .paidAppleID)
    }

    private var certificateApps: [InstalledApp] {
        apps(for: .certificate)
    }

    private var originsWithApps: [AppSigningOrigin] {
        AppSigningOrigin.allCases.filter { !apps(for: $0).isEmpty }
    }

    private var registeredAppIDsDisplay: String {
        signingMode.registeredAppIDsValue(fallbackCount: freeAppleIDApps.count)
    }

    private var refreshScheduleDisplay: String {
        signingMode.refreshScheduleValue(autoRefreshEnabled: signingStore.enableAutoRefresh)
    }

    var body: some View {
        NavigationStack {
            List {
                sideloadStatusSection
                ForEach(originsWithApps) { origin in
                    signedAppsSection(for: origin)
                }
                appleIDSection
                certificatesSection
                signingPipelineSection
            }
            .navigationTitle("Signing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            presentedModal = .signInAppleID
                        } label: {
                            Label("Sign In with Apple ID", systemImage: "person.badge.key")
                        }

                        Button {
                            presentedModal = .importCertificate
                        } label: {
                            Label("Import Certificate (.p12)", systemImage: "signature")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Signing Identity")
                }
            }
            .sheet(item: $presentedModal) { modal in
                switch modal {
                case .signInAppleID:
                    AppleIDSignInSheet()
                case .importCertificate:
                    ImportCertificateSheet()
                }
            }
        }
    }

    @ViewBuilder
    private var sideloadStatusSection: some View {
        Section {
            LabeledContent("Signing Mode", value: signingMode.modeLabel)
            if !usesPaidOrEnterpriseCertificate || !freeAppleIDApps.isEmpty {
                LabeledContent(
                    "Free Apple ID Slots",
                    value: "\(freeAppleIDApps.count) / \(ActiveSigningMode.defaultFreeMaxSlots)"
                )
            }
            if !paidAppleIDApps.isEmpty || signingMode.primaryOrigin == .paidAppleID {
                LabeledContent("Paid Apple ID Apps", value: "\(paidAppleIDApps.count) (Unlimited)")
            }
            if !certificateApps.isEmpty || signingMode.primaryOrigin == .certificate {
                LabeledContent("Certificate Apps", value: "\(certificateApps.count) (Unlimited)")
            }
            LabeledContent("Registered App IDs", value: registeredAppIDsDisplay)
            LabeledContent("Refresh Schedule", value: refreshScheduleDisplay)
        } header: {
            Text("Sideload Status")
        }
    }

    @ViewBuilder
    private func signedAppsSection(for origin: AppSigningOrigin) -> some View {
        let sectionApps = apps(for: origin)

        Section {
            ForEach(sectionApps) { app in
                HStack(spacing: 12) {
                    InstalledAppIconView(
                        app: app,
                        iconURL: signingStore.appIconURL(for: app),
                        size: 36,
                        cornerRadius: 8
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(app.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)

                            if app.isHostApp {
                                Text("Host")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(origin.accentTint)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(origin.accentTint.opacity(0.14), in: Capsule())
                            }
                        }

                        Text(app.signingIdentityName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Text(app.refreshBadgeText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(app.isExpired ? .red : (app.isExpiringSoon ? .orange : origin.accentTint))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            (app.isExpired ? Color.red : (app.isExpiringSoon ? Color.orange : origin.accentTint)).opacity(0.14),
                            in: Capsule()
                        )
                }
                .padding(.vertical, 2)
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: origin.systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(origin.accentTint)
                Text(origin.sheetSectionTitle)
                Spacer()
                if origin.hasFreeSlotCap {
                    Text("\(sectionApps.count) / \(ActiveSigningMode.defaultFreeMaxSlots)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(sectionApps.count) • Unlimited")
                        .font(.caption)
                        .foregroundStyle(origin.accentTint)
                }
            }
        }
    }

    @ViewBuilder
    private var appleIDSection: some View {
        Section {
            if let activeAccount = signingStore.activeAppleAccount {
                ForEach(signingStore.appleAccounts) { account in
                    NavigationLink {
                        AppleIDAccountDetailView(accountID: account.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: account.accountTier.maxAppSlots == nil ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                                .font(.title2)
                                .foregroundStyle(account.accountTier.maxAppSlots == nil ? .green : .blue)
                                .frame(width: 34)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(account.displayTitle)
                                        .font(.headline)
                                        .lineLimit(1)

                                    Text(account.accountTier.shortBadge)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            (account.accountTier.maxAppSlots == nil ? Color.green : Color.blue).opacity(0.14),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(account.accountTier.maxAppSlots == nil ? .green : .blue)

                                    if activeAccount.id == account.id {
                                        Text("Active")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.blue.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.blue)
                                    }
                                }
                                Text(account.appleID)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Sign Out", role: .destructive) {
                            signingStore.signOutAppleID(id: account.id)
                        }
                    }
                }

                LabeledContent("Account Tier", value: activeAccount.accountTier.displayName)
                LabeledContent("Team ID", value: activeAccount.teamID ?? "—")
                if let teamName = activeAccount.teamName {
                    LabeledContent("Team Name", value: teamName)
                }
                NavigationLink {
                    AppleIDCertificateManagementView(accountID: activeAccount.id)
                } label: {
                    LabeledContent(
                        "Manage Certificates",
                        value: "\(activeAccount.developmentCertificates.count) Portal"
                    )
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .font(.title2)
                        .foregroundStyle(.blue)
                        .frame(width: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("No Apple ID Connected")
                            .font(.headline)
                        Text("Sign in with a free (3 apps, 7-day) or paid Apple Developer account (unlimited apps, 1-year) for automatic signing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                LabeledContent("Account Tier", value: "Not Signed In")
                LabeledContent("Team ID", value: "—")
            }

            NavigationLink {
                AnisetteSettingsView()
            } label: {
                LabeledContent("Anisette Engine", value: signingStore.anisetteSettingsSummary)
            }

            Button {
                presentedModal = .signInAppleID
            } label: {
                Label(
                    signingStore.appleAccounts.isEmpty ? "Sign In with Apple ID" : "Add Another Apple ID",
                    systemImage: "person.badge.key.fill"
                )
            }
        } header: {
            Text("Apple ID")
        } footer: {
            Text("Supports multiple free and paid Apple IDs using GSA SRP-6a with Remote Anisette v3 or local C++20 Mac ADI Anisette.")
        }
    }

    @ViewBuilder
    private var certificatesSection: some View {
        Section {
            if let activeCert = signingStore.activeCertificate {
                ForEach(signingStore.certificates) { cert in
                    NavigationLink {
                        CertificateDetailView(certificateID: cert.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: cert.ocspStatus.isRevoked ? "xmark.seal.fill" : "checkmark.seal.fill")
                                .font(.title2)
                                .foregroundStyle(cert.ocspStatus.isRevoked ? .red : (cert.isExpired ? .orange : .indigo))
                                .frame(width: 34)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cert.displayName)
                                        .font(.headline)
                                        .lineLimit(1)
                                    if activeCert.id == cert.id {
                                        Text("Active")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.indigo.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.indigo)
                                    }
                                }
                                Text("\(cert.teamName) • \(cert.distributionTypeLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Delete", role: .destructive) {
                            signingStore.removeCertificate(id: cert.id)
                        }
                    }
                }

                LabeledContent("Active Certificate", value: activeCert.certificateCommonName)
                LabeledContent("Provisioning Profile", value: activeCert.profileName)
                LabeledContent("Team ID", value: activeCert.teamID)
                HStack {
                    Text("OCSP Status")
                    Spacer()
                    OCSPStatusBadge(status: activeCert.ocspStatus)
                }
                LabeledContent("Expires", value: activeCert.expirationSummary)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(.indigo)
                        .frame(width: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("No Certificates Imported")
                            .font(.headline)
                        Text("Import a .p12 certificate and .mobileprovision profile for ad-hoc, distribution, or developer signing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                LabeledContent("Active Certificate", value: "None")
                LabeledContent("Provisioning Profile", value: "None")
                LabeledContent("OCSP Status", value: "—")
                LabeledContent("Expires", value: "—")
            }

            Button {
                presentedModal = .importCertificate
            } label: {
                Label("Import .p12 & Profile", systemImage: "doc.badge.plus")
            }
        } header: {
            Text("Certificates")
        } footer: {
            Text("Certificates are validated via live OCSP revocation checks against Apple and prepared for on-device signing with ZsignSwift.")
        }
    }

    private var tweakInjectionStatusText: String {
        guard signingStore.enableElleKitByDefault else {
            return "Manual Only"
        }
        if TweakInjectionEngine.locateElleKit() != nil {
            return "ElleKit Ready"
        }
        return "ElleKit (Import Needed)"
    }

    @ViewBuilder
    private var signingPipelineSection: some View {
        Section {
            LabeledContent("Signing Engine", value: "ZsignSwift")
            LabeledContent("Tweak Injection", value: tweakInjectionStatusText)
            LabeledContent("Signing Audit", value: signingStore.enableSigningAudit ? "Enabled" : "Disabled")
        } header: {
            Text("Signing Pipeline")
        }
    }
}

#Preview("Free / Default") {
    AppsView()
        .environment(SigningStore(inMemory: true))
        .environment(AltSourceStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor())
}

#Preview("Free Apple ID") {
    AppsView()
        .environment(
            SigningStore(
                inMemory: true,
                initialAccounts: [
                    AppleIDAccount(
                        id: UUID(),
                        appleID: "alex@icloud.com",
                        adsid: "000000-00-000000",
                        firstName: "Alex",
                        lastName: "Rivera",
                        teamID: "ABCD123456",
                        teamName: "Alex Rivera (Personal Team)",
                        accountTier: .free,
                        registeredAppIDs: [],
                        developmentCertificates: [],
                        lastAuthenticatedAt: .now,
                        lastSyncedAt: .now
                    )
                ]
            )
        )
        .environment(AltSourceStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor())
}

#Preview("Paid Developer Account") {
    AppsView()
        .environment(
            SigningStore(
                inMemory: true,
                initialAccounts: [
                    AppleIDAccount(
                        id: UUID(),
                        appleID: "dev@sidecove.app",
                        adsid: "000000-00-000001",
                        firstName: "Jordan",
                        lastName: "Chen",
                        teamID: "DEV9876543",
                        teamName: "SideCove Labs",
                        accountTier: .paidIndividual,
                        registeredAppIDs: [],
                        developmentCertificates: [],
                        lastAuthenticatedAt: .now,
                        lastSyncedAt: .now
                    )
                ]
            )
        )
        .environment(AltSourceStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor())
}

#Preview("Imported Certificate") {
    AppsView()
        .environment(
            SigningStore(
                inMemory: true,
                initialCertificates: [
                    SigningCertificate(
                        id: UUID(),
                        displayName: "Apple Distribution: SideCove Labs",
                        certificateCommonName: "Apple Distribution: SideCove Labs (CERT123456)",
                        certificateSerialNumber: "4A7F91C2",
                        certificateSHA256Fingerprint: "AB:CD:EF:01",
                        certificateIssuer: "Apple Worldwide Developer Relations Certification Authority",
                        certificateNotBefore: .now,
                        certificateNotAfter: Calendar.current.date(byAdding: .day, value: 320, to: .now),
                        profileName: "SideCove Ad-Hoc Wildcard",
                        profileUUID: UUID().uuidString,
                        appIDName: "XC Wildcard",
                        teamName: "SideCove Labs",
                        teamID: "CERT123456",
                        applicationIdentifierPrefix: ["CERT123456"],
                        creationDate: .now,
                        profileExpirationDate: Calendar.current.date(byAdding: .day, value: 320, to: .now) ?? .now,
                        provisionsAllDevices: false,
                        provisionedDeviceCount: 12,
                        getTaskAllow: false,
                        ppqCheck: false,
                        certificateMatchesProfile: true,
                        ocspURL: "http://ocsp.apple.com/ocsp03-wwdrg3",
                        caIssuersURL: nil,
                        ocspStatus: .valid,
                        lastOCSPCheck: .now,
                        p12FileName: "certificate.p12",
                        provisionFileName: "profile.mobileprovision",
                        importedAt: .now
                    )
                ]
            )
        )
        .environment(AltSourceStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor())
}

#Preview("Mixed Signing Sources") {
    AppsView()
        .environment(
            SigningStore(
                inMemory: true,
                initialAccounts: [
                    AppleIDAccount(
                        id: UUID(),
                        appleID: "alex@icloud.com",
                        adsid: "000000-00-000000",
                        firstName: "Alex",
                        lastName: "Rivera",
                        teamID: "ABCD123456",
                        teamName: "Alex Rivera (Personal Team)",
                        accountTier: .free,
                        registeredAppIDs: [],
                        developmentCertificates: [],
                        lastAuthenticatedAt: .now,
                        lastSyncedAt: .now
                    )
                ],
                initialCertificates: [
                    SigningCertificate(
                        id: UUID(),
                        displayName: "iPhone Distribution: Enterprise Signing Corp",
                        certificateCommonName: "iPhone Distribution: Enterprise Signing Corp",
                        certificateSerialNumber: "8B12E9F0",
                        certificateSHA256Fingerprint: "11:22:33:44",
                        certificateIssuer: "Apple Worldwide Developer Relations Certification Authority",
                        certificateNotBefore: .now,
                        certificateNotAfter: Calendar.current.date(byAdding: .day, value: 290, to: .now),
                        profileName: "Enterprise Universal Profile",
                        profileUUID: UUID().uuidString,
                        appIDName: "Enterprise Wildcard",
                        teamName: "Enterprise Signing Corp",
                        teamID: "ENT9988776",
                        applicationIdentifierPrefix: ["ENT9988776"],
                        creationDate: .now,
                        profileExpirationDate: Calendar.current.date(byAdding: .day, value: 290, to: .now) ?? .now,
                        provisionsAllDevices: true,
                        provisionedDeviceCount: 0,
                        getTaskAllow: false,
                        ppqCheck: false,
                        certificateMatchesProfile: true,
                        ocspURL: "http://ocsp.apple.com/ocsp03-wwdrg3",
                        caIssuersURL: nil,
                        ocspStatus: .valid,
                        lastOCSPCheck: .now,
                        p12FileName: "certificate.p12",
                        provisionFileName: "profile.mobileprovision",
                        importedAt: .now
                    )
                ],
                initialInstalledApps: [
                    InstalledApp(
                        name: "Delta",
                        bundleIdentifier: "com.rileytestut.Delta",
                        version: "1.6",
                        signingOrigin: .paidAppleID,
                        signingIdentityName: "dev@sidecove.app",
                        teamName: "SideCove Labs",
                        teamID: "DEV9876543",
                        profileName: "Paid Developer Wildcard",
                        expirationDate: Calendar.current.date(byAdding: .day, value: 340, to: .now),
                        sourceName: "AltStore Classic"
                    ),
                    InstalledApp(
                        name: "uYouEnhanced",
                        bundleIdentifier: "com.google.ios.youtube.sideload",
                        version: "19.42",
                        signingOrigin: .certificate,
                        signingIdentityName: "iPhone Distribution: Enterprise Signing Corp",
                        teamName: "Enterprise Signing Corp",
                        teamID: "ENT9988776",
                        profileName: "Enterprise Universal Profile",
                        expirationDate: Calendar.current.date(byAdding: .day, value: 290, to: .now),
                        appliedSpecialEntitlements: ["com.apple.developer.kernel.increased-memory-limit"],
                        extensionHandlingSummary: "Removed 2 extensions",
                        sourceName: "Imported IPA"
                    )
                ]
            )
        )
        .environment(AltSourceStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor())
}

