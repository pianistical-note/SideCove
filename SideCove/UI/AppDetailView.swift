//
//  AppDetailView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

// MARK: - Shared Remote App Icon

struct RemoteAppIconView: View {
    let url: URL?
    let tintColor: Color
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeInOut(duration: 0.2))) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFill()
            case .empty:
                ZStack {
                    Color(.tertiarySystemFill)
                    ProgressView()
                        .controlSize(.mini)
                }
            case .failure:
                ZStack {
                    tintColor.opacity(0.16)
                    Image(systemName: "app.fill")
                        .font(.system(size: size * 0.42))
                        .foregroundStyle(tintColor)
                }
            @unknown default:
                Color(.tertiarySystemFill)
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

// MARK: - Rich App Store-Style Detail View

struct AppDetailView: View {
    let app: AltSourceApp

    @Environment(AppInstallCoordinator.self) private var installCoordinator
    @Environment(ContainerStore.self) private var containerStore
    @Environment(SigningStore.self) private var signingStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private struct SelectedScreenshot: Identifiable {
        let id: URL
        var url: URL { id }
    }

    @State private var isDescriptionExpanded = false
    @State private var isVersionHistoryExpanded = false
    @State private var selectedScreenshot: SelectedScreenshot?
    @State private var topOverscroll: CGFloat = 0
    @State private var navBarBottomY: CGFloat = 0
    @State private var showNavigationTitle = false

    private var primaryVersion: AltSourceAppVersion? {
        app.latestVersion
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    blurredHeroBanner

                    VStack(alignment: .leading, spacing: 24) {
                        appHeaderSection
                        actionButtonsSection
                        quickStatsBar

                        if !app.screenshotURLs.isEmpty {
                            screenshotsSection
                        }

                        aboutSection
                        versionSection
                        informationSection
                    }
                    .padding(.horizontal)
                    .padding(.top, -54)
                    .padding(.bottom, 32)
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                let nextOverscroll = max(0, -offset)
                if abs(nextOverscroll - topOverscroll) > 0.5 {
                    topOverscroll = nextOverscroll
                }
            }
            .background(Color(.systemGroupedBackground))
            .ignoresSafeArea(edges: .top)

            // Measures the exact bottom edge of the navigation bar across devices & orientations.
            Color.clear
                .allowsHitTesting(false)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .global).minY
                } action: { _, minY in
                    if abs(minY - navBarBottomY) > 0.5 {
                        navBarBottomY = minY
                    }
                }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(showNavigationTitle ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if showNavigationTitle {
                    Text(app.name)
                        .font(.headline)
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
        }
        .sheet(item: $selectedScreenshot) { screenshot in
            ScreenshotViewerSheet(url: screenshot.url, appName: app.name)
        }
    }

    // MARK: - Blurred Icon Banner

    private var blurredHeroBanner: some View {
        let bannerHeight: CGFloat = 220
        let extraTopHeight: CGFloat = 320 + topOverscroll

        return ZStack(alignment: .bottom) {
            app.tintColor.opacity(0.45)
                .overlay {
                    AsyncImage(url: app.iconURL) { phase in
                        if case .success(let image) = phase {
                            image
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 40, opaque: true)
                                .saturation(1.35)
                        }
                    }
                }
                .overlay(Color.black.opacity(0.14))
                .frame(height: bannerHeight + extraTopHeight)
                .clipped()

            LinearGradient(
                colors: [
                    Color(.systemGroupedBackground).opacity(0.0),
                    Color(.systemGroupedBackground).opacity(0.75),
                    Color(.systemGroupedBackground)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 130)
        }
        .frame(height: bannerHeight, alignment: .bottom)
    }

    // MARK: - Header (Icon, Name, Developer, Sources)

    private var appHeaderSection: some View {
        HStack(alignment: .bottom, spacing: 16) {
            RemoteAppIconView(
                url: app.iconURL,
                tintColor: app.tintColor,
                size: 96,
                cornerRadius: 22
            )
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 6)

            VStack(alignment: .leading, spacing: 4) {
                Text(app.name)
                    .font(.title2.bold())
                    .lineLimit(2)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .global).maxY
                    } action: { _, titleBottomY in
                        let threshold = navBarBottomY > 0 ? navBarBottomY : 100
                        let hasPassedAppName = titleBottomY <= threshold
                        if hasPassedAppName != showNavigationTitle {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showNavigationTitle = hasPassedAppName
                            }
                        }
                    }

                if !app.subtitle.isEmpty {
                    Text(app.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    Text(app.developerName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    if app.sourceNames.count > 1 {
                        Text("•")
                            .foregroundStyle(.tertiary)
                        Text("\(app.sourceNames.count) sources")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(app.tintColor)
                    }
                }
                .padding(.top, 2)
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - Install & Container Buttons

    private func handleSideloadVersionAction(_ version: AltSourceAppVersion?) {
        let targetVersion = version ?? primaryVersion
        let targetBundleID = targetVersion?.bundleIdentifier ?? app.bundleIdentifier
        let targetVersionString = targetVersion?.version ?? app.version

        if let installedApp = signingStore.installedApp(matchingBundleIdentifier: targetBundleID) {
            if SemanticVersion.isNewer(targetVersionString, than: installedApp.version) {
                installCoordinator.requestSourceInstall(
                    app: app,
                    version: targetVersion,
                    updatingInstalledApp: installedApp
                )
            } else if SemanticVersion.isEqual(targetVersionString, to: installedApp.version),
                      signingStore.canInstantRefresh(installedApp) {
                installCoordinator.refreshAppInstantly(
                    installedApp,
                    signingStore: signingStore,
                    pairingStore: pairingStore,
                    tunnelMonitor: tunnelMonitor
                )
            } else {
                installCoordinator.requestSourceInstall(
                    app: app,
                    version: targetVersion,
                    updatingInstalledApp: installedApp
                )
            }
        } else {
            installCoordinator.requestSourceInstall(app: app, version: targetVersion)
        }
    }

    private var actionButtonsSection: some View {
        let targetBundleID = primaryVersion?.bundleIdentifier ?? app.bundleIdentifier
        let targetVersionString = primaryVersion?.version ?? app.version
        let installedApp = signingStore.installedApp(matchingBundleIdentifier: targetBundleID)
        let isSideloadUpdate = installedApp.map {
            SemanticVersion.isNewer(targetVersionString, than: $0.version)
        } ?? false
        let activeDownload = installCoordinator.activeDownload(for: app)
        let activeRefresh = installedApp.flatMap { installCoordinator.activeRefresh(for: $0) }
        let activeContainerDownload = containerStore.activeDownload(for: app)
        let containerApp = containerStore.app(forBundleIdentifier: targetBundleID)
        let isInContainer = containerApp != nil
        let isContainerUpdate = containerApp.map {
            SemanticVersion.isNewer(targetVersionString, than: $0.version)
        } ?? false

        return HStack(spacing: 12) {
            Button {
                if activeDownload != nil {
                    installCoordinator.cancelInlineDownload()
                } else if activeRefresh != nil {
                    installCoordinator.cancelActiveRefresh()
                } else if let installedApp {
                    if isSideloadUpdate {
                        installCoordinator.requestSourceInstall(
                            app: app,
                            version: primaryVersion,
                            updatingInstalledApp: installedApp
                        )
                    } else if signingStore.canInstantRefresh(installedApp) {
                        installCoordinator.refreshAppInstantly(
                            installedApp,
                            signingStore: signingStore,
                            pairingStore: pairingStore,
                            tunnelMonitor: tunnelMonitor
                        )
                    } else {
                        installCoordinator.requestSourceInstall(
                            app: app,
                            version: primaryVersion,
                            updatingInstalledApp: installedApp
                        )
                    }
                } else {
                    installCoordinator.requestSourceInstall(app: app, version: primaryVersion)
                }
            } label: {
                Group {
                    if let download = activeDownload {
                        HStack(spacing: 8) {
                            CircularDownloadProgressView(
                                progress: download.progress,
                                isIndeterminate: download.isUnpacking || download.progress <= 0.005,
                                tint: .white,
                                trackColor: .white.opacity(0.32),
                                size: 18
                            )

                            if download.isUnpacking {
                                Text("Unpacking…")
                                    .font(.subheadline.weight(.semibold))
                            } else if download.progress > 0.005 {
                                Text("\(Int(download.progress * 100))%")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                            }
                        }
                    } else if let refresh = activeRefresh {
                        HStack(spacing: 8) {
                            CircularDownloadProgressView(
                                progress: refresh.stage.progress ?? 0,
                                isIndeterminate: refresh.stage.progress == nil || (refresh.stage.progress ?? 0) <= 0.005,
                                tint: .white,
                                trackColor: .white.opacity(0.32),
                                size: 18
                            )

                            Text(refresh.stage.shortStatus)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                    } else if isSideloadUpdate {
                        Label("Update", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                    } else if installedApp != nil {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    } else {
                        Label("Install", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 22)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
            .accessibilityLabel(
                activeDownload.map {
                    $0.isUnpacking
                        ? "Unpacking \(app.name). Tap to cancel."
                        : "Downloading \(app.name), \(Int($0.progress * 100)) percent. Tap to cancel."
                } ?? (activeRefresh != nil
                    ? "Cancel refreshing \(app.name)"
                    : (isSideloadUpdate
                        ? "Update \(app.name)"
                        : (installedApp != nil ? "Refresh \(app.name)" : "Install \(app.name)")))
            )

            Button {
                containerStore.requestInstallFromSource(
                    app: app,
                    version: primaryVersion,
                    signingStore: signingStore,
                    pairingStore: pairingStore
                )
            } label: {
                Group {
                    if let containerDownload = activeContainerDownload {
                        HStack(spacing: 8) {
                            CircularDownloadProgressView(
                                progress: containerDownload.progress,
                                isIndeterminate: containerDownload.isProcessing || containerDownload.progress <= 0.005,
                                tint: Color.accentColor,
                                trackColor: Color.accentColor.opacity(0.24),
                                size: 18
                            )

                            if containerDownload.isProcessing {
                                Text(containerDownload.statusLabel)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            } else if containerDownload.progress > 0.005 {
                                Text("\(Int(containerDownload.progress * 100))%")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                            }
                        }
                    } else if isContainerUpdate {
                        Label("Update", systemImage: "shippingbox.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    } else {
                        Label(
                            isInContainer ? "In Container" : "Container",
                            systemImage: isInContainer ? "checkmark.circle.fill" : "shippingbox.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 22)
                .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .controlSize(.large)
            .accessibilityLabel(
                activeContainerDownload.map {
                    $0.isProcessing
                        ? "\($0.statusLabel) \(app.name) for Container. Tap to cancel."
                        : "Downloading \(app.name) for Container, \(Int($0.progress * 100)) percent. Tap to cancel."
                } ?? (isContainerUpdate
                    ? "Update \(app.name) in Container"
                    : (isInContainer ? "Re-install \(app.name) in Container" : "Install \(app.name) into Container"))
            )
        }
    }

    // MARK: - Quick Stats Strip

    private var quickStatsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                statItem(title: "VERSION", value: "v\(app.version)")
                statDivider
                statItem(title: "SIZE", value: app.sizeDescription)
                statDivider
                statItem(title: "CATEGORY", value: app.category)
                if let minOS = app.minOSVersion {
                    statDivider
                    statItem(title: "REQUIRES", value: "iOS \(minOS)+")
                }
                statDivider
                statItem(title: "SOURCES", value: app.sourcesSummary)
            }
            .padding(.vertical, 12)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func statItem(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .frame(minWidth: 88)
        .padding(.horizontal, 10)
    }

    private var statDivider: some View {
        Divider()
            .frame(height: 28)
    }

    // MARK: - Screenshots

    private var screenshotMaxHeight: CGFloat {
        horizontalSizeClass == .regular ? 460 : 440
    }

    private var screenshotMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 520 : 320
    }

    private var screenshotPlaceholderWidth: CGFloat {
        // Matches a modern 9:19.5 iPhone screenshot so loading placeholders closely match final size.
        round(screenshotMaxHeight * (9.0 / 19.5))
    }

    private var screenshotsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preview")
                .font(.title3.bold())

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(app.screenshotURLs, id: \.self) { url in
                        Button {
                            selectedScreenshot = SelectedScreenshot(id: url)
                        } label: {
                            AsyncImage(url: url, transaction: Transaction(animation: .easeInOut(duration: 0.2))) { phase in
                                switch phase {
                                case .success(let image):
                                    FittedScreenshotLayout(
                                        maxWidth: screenshotMaxWidth,
                                        maxHeight: screenshotMaxHeight
                                    ) {
                                        image
                                            .resizable()
                                            .scaledToFit()
                                    }
                                case .empty:
                                    ZStack {
                                        Color(.secondarySystemGroupedBackground)
                                        ProgressView()
                                    }
                                    .frame(width: screenshotPlaceholderWidth, height: screenshotMaxHeight)
                                case .failure:
                                    ZStack {
                                        Color(.secondarySystemGroupedBackground)
                                        Image(systemName: "photo")
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(width: screenshotPlaceholderWidth, height: screenshotMaxHeight)
                                @unknown default:
                                    Color(.secondarySystemGroupedBackground)
                                        .frame(width: screenshotPlaceholderWidth, height: screenshotMaxHeight)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("About")
                .font(.title3.bold())

            VStack(alignment: .leading, spacing: 8) {
                Text(app.localizedDescription)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(isDescriptionExpanded ? nil : 4)
                    .animation(.easeInOut(duration: 0.2), value: isDescriptionExpanded)

                if app.localizedDescription.count > 160 {
                    Button(isDescriptionExpanded ? "Show Less" : "Read More") {
                        isDescriptionExpanded.toggle()
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - Versions & Collapsed Version History

    private var versionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("What's New")
                    .font(.title3.bold())

                Spacer()

                if app.versions.count > 1 {
                    NavigationLink {
                        AppVersionHistoryView(app: app) { version, isContainer in
                            if isContainer {
                                containerStore.requestInstallFromSource(
                                    app: app,
                                    version: version,
                                    signingStore: signingStore,
                                    pairingStore: pairingStore
                                )
                            } else {
                                handleSideloadVersionAction(version)
                            }
                        }
                    } label: {
                        Text("Version History")
                            .font(.subheadline.weight(.medium))
                    }
                }
            }

            if let latest = primaryVersion {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center) {
                        Text("Version \(latest.displayVersion)")
                            .font(.headline)

                        if latest.isBeta {
                            betaBadge
                        }

                        Spacer()

                        if let date = latest.date {
                            Text(date, style: .relative)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        sourceBadge(latest.sourceName)
                        Text(latest.sizeDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let minOS = latest.minOSVersion {
                            Text("• iOS \(minOS)+")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !latest.localizedDescription.isEmpty {
                        Text(latest.localizedDescription)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            if app.versions.count > 1 {
                DisclosureGroup(isExpanded: $isVersionHistoryExpanded) {
                    VStack(spacing: 12) {
                        ForEach(app.versions) { version in
                            VersionHistoryRow(app: app, version: version) { isContainer in
                                if isContainer {
                                    containerStore.requestInstallFromSource(
                                        app: app,
                                        version: version,
                                        signingStore: signingStore,
                                        pairingStore: pairingStore
                                    )
                                } else {
                                    handleSideloadVersionAction(version)
                                }
                            }

                            if version.id != app.versions.last?.id {
                                Divider()
                            }
                        }
                    }
                    .padding(.top, 10)
                } label: {
                    HStack {
                        Label("All Versions (\(app.versions.count))", systemImage: "clock.arrow.circlepath")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if app.sourceNames.count > 1 {
                            Text("\(app.sourceNames.count) sources")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    // MARK: - Information

    private var informationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Information")
                .font(.title3.bold())

            VStack(spacing: 12) {
                LabeledContent("Developer", value: app.developerName)
                Divider()
                LabeledContent("Bundle ID", value: app.bundleIdentifier)
                Divider()
                LabeledContent("Category", value: app.category)
                Divider()
                LabeledContent("Size", value: app.sizeDescription)
                if let minOS = app.minOSVersion {
                    Divider()
                    LabeledContent("Compatibility", value: "iOS \(minOS) or later")
                }
                Divider()
                LabeledContent("Sources", value: app.sourceNames.joined(separator: ", "))
            }
            .font(.subheadline)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var betaBadge: some View {
        Text("BETA")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.orange.opacity(0.18), in: Capsule())
            .foregroundStyle(.orange)
    }

    private func sourceBadge(_ name: String) -> some View {
        Text(name)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(app.tintColor.opacity(0.15), in: Capsule())
            .foregroundStyle(app.tintColor)
    }
}

// MARK: - Full Version History Screen

struct AppVersionHistoryView: View {
    let app: AltSourceApp
    let onInstall: (AltSourceAppVersion, Bool) -> Void

    var body: some View {
        List {
            Section {
                ForEach(app.versions) { version in
                    VersionHistoryRow(app: app, version: version) { isContainer in
                        onInstall(version, isContainer)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("\(app.versions.count) Versions across \(app.sourcesSummary)")
            }
        }
        .navigationTitle("Version History")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct VersionHistoryRow: View {
    @Environment(AppInstallCoordinator.self) private var installCoordinator
    @Environment(ContainerStore.self) private var containerStore
    @Environment(SigningStore.self) private var signingStore

    let app: AltSourceApp
    let version: AltSourceAppVersion
    let onInstall: (Bool) -> Void

    private var activeDownload: ActiveSourceDownload? {
        installCoordinator.activeDownload(for: app, version: version)
    }

    private var activeContainerDownload: ActiveContainerDownload? {
        containerStore.activeDownload(for: app, version: version)
    }

    private var installedApp: InstalledApp? {
        signingStore.installedApp(matchingBundleIdentifier: version.bundleIdentifier)
    }

    private var containerApp: ContainerAppRecord? {
        containerStore.app(forBundleIdentifier: version.bundleIdentifier)
    }

    private var isSideloadUpdate: Bool {
        installedApp.map { SemanticVersion.isNewer(version.version, than: $0.version) } ?? false
    }

    private var isSideloadSameVersion: Bool {
        installedApp.map { SemanticVersion.isEqual(version.version, to: $0.version) } ?? false
    }

    private var isContainerUpdate: Bool {
        containerApp.map { SemanticVersion.isNewer(version.version, than: $0.version) } ?? false
    }

    private var pillTitle: String {
        if isSideloadUpdate || isContainerUpdate {
            return "Update"
        }
        if isSideloadSameVersion {
            return "Refresh"
        }
        return "Get"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("v\(version.displayVersion)")
                    .font(.subheadline.weight(.semibold))

                if version.isBeta {
                    Text("BETA")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                }

                Spacer()

                if let download = activeDownload {
                    Button {
                        installCoordinator.cancelInlineDownload()
                    } label: {
                        CircularDownloadProgressView(
                            progress: download.progress,
                            isIndeterminate: download.isUnpacking || download.progress <= 0.005,
                            tint: Color.accentColor,
                            trackColor: Color.accentColor.opacity(0.22),
                            size: 15,
                            lineWidth: 2
                        )
                        .frame(minWidth: 48, minHeight: 24)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel downloading version \(version.displayVersion)")
                } else if let containerDownload = activeContainerDownload {
                    Button {
                        containerStore.cancelSourceInstall()
                    } label: {
                        CircularDownloadProgressView(
                            progress: containerDownload.progress,
                            isIndeterminate: containerDownload.isProcessing || containerDownload.progress <= 0.005,
                            tint: Color.accentColor,
                            trackColor: Color.accentColor.opacity(0.22),
                            size: 15,
                            lineWidth: 2
                        )
                        .frame(minWidth: 48, minHeight: 24)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel installing version \(version.displayVersion) into Container")
                } else {
                    Menu {
                        Button {
                            onInstall(false)
                        } label: {
                            if isSideloadUpdate {
                                Label("Update", systemImage: "arrow.down.circle")
                            } else if isSideloadSameVersion {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            } else {
                                Label("Install", systemImage: "arrow.down.circle")
                            }
                        }

                        Button {
                            onInstall(true)
                        } label: {
                            Label(
                                isContainerUpdate ? "Update in Container" : "Install into Container",
                                systemImage: "shippingbox"
                            )
                        }
                    } label: {
                        Text(pillTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .frame(minWidth: 52, minHeight: 24)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                }
            }

            HStack(spacing: 6) {
                Text(version.sourceName)
                    .fontWeight(.medium)
                Text("•")
                Text(version.sizeDescription)
                if let date = version.date {
                    Text("•")
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if !version.localizedDescription.isEmpty {
                Text(version.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
    }
}

// MARK: - Screenshot Lightbox

private struct ScreenshotViewerSheet: View {
    let url: URL
    let appName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .padding()
                    case .empty:
                        ProgressView()
                            .tint(.white)
                    case .failure:
                        ContentUnavailableView("Unable to Load Screenshot", systemImage: "photo")
                    @unknown default:
                        EmptyView()
                    }
                }
            }
            .navigationTitle(appName)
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

// MARK: - Aspect-Ratio-Preserving Screenshot Layout

/// Sizes a screenshot image to fit within a maximum bounding box while preserving its exact natural aspect ratio,
/// avoiding cropping inside a horizontal scroll container where proposed width is unspecified.
private struct FittedScreenshotLayout: Layout {
    let maxWidth: CGFloat
    let maxHeight: CGFloat

    nonisolated func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: maxHeight))
    }

    nonisolated func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(bounds.size)
        )
    }
}

#Preview {
    NavigationStack {
        AppDetailView(app: AltSource.altStoreClassic.apps[0])
    }
    .environment(AppInstallCoordinator())
    .environment(ContainerStore(inMemory: true))
    .environment(SigningStore(inMemory: true))
    .environment(RPPairingStore(inMemory: true))
    .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
}
