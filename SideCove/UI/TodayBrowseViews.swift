//
//  TodayBrowseViews.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit

// MARK: - Today Navigation Routes

enum TodayRoute: Hashable {
    case app(AltSourceApp)
    case category(AltSourceCategory)
    case source(String)
    case search
}

// MARK: - Reusable Storefront Components

/// Compact, official App Store-style app row used inside elevated App List Cards and swimlanes.
struct AppStoreLockupRow: View {
    let app: AltSourceApp
    var showsCategoryTag: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            NavigationLink(value: TodayRoute.app(app)) {
                HStack(spacing: 12) {
                    RemoteAppIconView(
                        url: app.iconURL,
                        tintColor: app.tintColor,
                        size: 56,
                        cornerRadius: 13
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(app.subtitle.isEmpty ? app.developerName : app.subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if showsCategoryTag {
                            Text(app.resolvedCategory.title)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SourceGetButton(app: app, style: .standard)
        }
        .padding(.vertical, 6)
    }
}

struct SourceAppRowView: View {
    let app: AltSourceApp
    var showsCategoryTag: Bool = false

    var body: some View {
        HStack(spacing: 14) {
            NavigationLink(value: TodayRoute.app(app)) {
                HStack(spacing: 14) {
                    RemoteAppIconView(
                        url: app.iconURL,
                        tintColor: app.tintColor,
                        size: 58,
                        cornerRadius: 13
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(app.subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            if showsCategoryTag {
                                Text(app.resolvedCategory.title)
                                    .foregroundStyle(app.resolvedCategory.tintColor)
                                    .fontWeight(.medium)
                                    .layoutPriority(1)
                                Text("•")
                            }
                            Text(app.sourcesSummary)
                            Text("•")
                            Text("v\(app.version)")
                        }
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    }

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SourceGetButton(app: app, style: .standard)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct CategoryTileView: View {
    enum LayoutStyle {
        case gridCard
        case row
    }

    let category: AltSourceCategory
    let appCount: Int
    var style: LayoutStyle = .gridCard

    var body: some View {
        Group {
            switch style {
            case .gridCard:
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center) {
                        categoryIconBadge(size: 38, cornerRadius: 10, iconSize: 16)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.75))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(category.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(appCount == 1 ? "1 app" : "\(appCount) apps")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            case .row:
                HStack(spacing: 12) {
                    categoryIconBadge(size: 40, cornerRadius: 11, iconSize: 17)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(category.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Text(appCount == 1 ? "1 app" : "\(appCount) apps")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background {
            ZStack(alignment: .bottomTrailing) {
                Rectangle()
                    .fill(category.tintColor.gradient)

                LinearGradient(
                    colors: [.clear, .black.opacity(0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                if style == .gridCard {
                    Image(systemName: category.systemImage)
                        .font(.system(size: 56, weight: .bold))
                        .foregroundStyle(.white.opacity(0.13))
                        .rotationEffect(.degrees(-12))
                        .offset(x: 10, y: 12)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func categoryIconBadge(size: CGFloat, cornerRadius: CGFloat, iconSize: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.white.opacity(0.22))
                .frame(width: size, height: size)

            Image(systemName: category.systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

struct FilterChipButton: View {
    let title: String
    var systemImage: String? = nil
    var tintColor: Color = .accentColor
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            action()
        } label: {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption.weight(.semibold))
                }
                Text(title)
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(
                isSelected
                    ? AnyShapeStyle(tintColor)
                    : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                in: Capsule()
            )
            .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Search View

struct TodaySearchView: View {
    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(AppInstallCoordinator.self) private var installCoordinator
    @Environment(SigningStore.self) private var signingStore
    @Environment(ContainerStore.self) private var containerStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor
    @Binding var navigationPath: [TodayRoute]
    var forceThreeColumnLayout = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var searchText = ""
    @State private var isSearchPresented = true
    @State private var selectedNewsItem: AltSourceNewsItem?
    @State private var pendingAppFromNews: AltSourceApp?
    @State private var pendingInstallFromNews: AltSourceApp?

    private var sources: [AltSource] {
        sourceStore.sources
    }

    private var allCollapsedApps: [AltSourceApp] {
        AltSourceApp.collapse(sources.flatMap(\.apps))
    }

    private var allCategories: [AltSourceCategory] {
        AltSourceApp.categories(in: allCollapsedApps)
    }

    private var allNews: [AltSourceNewsItem] {
        sources
            .flatMap(\.news)
            .sorted { $0.date > $1.date }
    }

    private var usesThreeColumnCategoryGrid: Bool {
        forceThreeColumnLayout || (UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular)
    }

    private var categoryGridColumns: [GridItem] {
        let columnCount = usesThreeColumnCategoryGrid ? 3 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 12), count: columnCount)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingApps: [AltSourceApp] {
        guard !trimmedQuery.isEmpty else { return [] }
        return allCollapsedApps.filter { app in
            app.name.localizedCaseInsensitiveContains(trimmedQuery)
                || app.developerName.localizedCaseInsensitiveContains(trimmedQuery)
                || app.subtitle.localizedCaseInsensitiveContains(trimmedQuery)
                || app.localizedDescription.localizedCaseInsensitiveContains(trimmedQuery)
                || app.bundleIdentifier.localizedCaseInsensitiveContains(trimmedQuery)
                || app.resolvedCategory.title.localizedCaseInsensitiveContains(trimmedQuery)
                || app.sourceNames.contains { $0.localizedCaseInsensitiveContains(trimmedQuery) }
        }
    }

    private var matchingCategories: [AltSourceCategory] {
        guard !trimmedQuery.isEmpty else { return [] }
        return allCategories.filter { $0.title.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    private var matchingSources: [AltSource] {
        guard !trimmedQuery.isEmpty else { return [] }
        return sources.filter { source in
            source.name.localizedCaseInsensitiveContains(trimmedQuery)
                || source.subtitle.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var matchingNews: [AltSourceNewsItem] {
        guard !trimmedQuery.isEmpty else { return [] }
        return allNews.filter { item in
            item.title.localizedCaseInsensitiveContains(trimmedQuery)
                || item.caption.localizedCaseInsensitiveContains(trimmedQuery)
                || item.sourceName.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var hasAnyResults: Bool {
        !matchingApps.isEmpty
            || !matchingCategories.isEmpty
            || !matchingSources.isEmpty
            || !matchingNews.isEmpty
    }

    private func appCount(for category: AltSourceCategory) -> Int {
        allCollapsedApps.filter { $0.resolvedCategory == category }.count
    }

    private func linkedApp(for item: AltSourceNewsItem) -> AltSourceApp? {
        AltSourceApp.matching(appID: item.appID, in: allCollapsedApps)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if trimmedQuery.isEmpty {
                    discoverSection
                } else if !hasAnyResults {
                    ContentUnavailableView.search(text: trimmedQuery)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                } else {
                    searchResultsSection
                }
            }
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.large)
        .searchable(
            text: $searchText,
            isPresented: $isSearchPresented,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Apps, categories, sources, news"
        )
        .sheet(item: $selectedNewsItem, onDismiss: {
            if let app = pendingInstallFromNews {
                pendingInstallFromNews = nil
                installCoordinator.performPrimarySourceAction(
                    for: app,
                    signingStore: signingStore,
                    containerStore: containerStore,
                    pairingStore: pairingStore,
                    tunnelMonitor: tunnelMonitor
                )
            } else if let app = pendingAppFromNews {
                pendingAppFromNews = nil
                navigationPath.append(.app(app))
            }
        }) { item in
            NewsDetailSheet(
                item: item,
                linkedApp: linkedApp(for: item),
                onOpenApp: { app in
                    pendingAppFromNews = app
                    selectedNewsItem = nil
                },
                onInstallApp: { app in
                    pendingInstallFromNews = app
                    selectedNewsItem = nil
                }
            )
        }
    }

    @ViewBuilder
    private var discoverSection: some View {
        if !allCategories.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Browse Categories")
                    .font(.title3.bold())
                    .padding(.horizontal)

                LazyVGrid(columns: categoryGridColumns, spacing: 12) {
                    ForEach(allCategories) { category in
                        NavigationLink(value: TodayRoute.category(category)) {
                            CategoryTileView(
                                category: category,
                                appCount: appCount(for: category),
                                style: .gridCard
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }

        if !sources.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Added Sources")
                    .font(.title3.bold())
                    .padding(.horizontal)

                LazyVStack(spacing: 10) {
                    ForEach(sources) { source in
                        NavigationLink(value: TodayRoute.source(source.id)) {
                            sourceRow(for: source)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        if !matchingApps.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Apps")
                        .font(.title3.bold())
                    Spacer()
                    Text("\(matchingApps.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)

                LazyVStack(spacing: 12) {
                    ForEach(matchingApps) { app in
                        SourceAppRowView(app: app, showsCategoryTag: true)
                    }
                }
                .padding(.horizontal)
            }
        }

        if !matchingCategories.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Categories")
                    .font(.title3.bold())
                    .padding(.horizontal)

                LazyVStack(spacing: 10) {
                    ForEach(matchingCategories) { category in
                        NavigationLink(value: TodayRoute.category(category)) {
                            CategoryTileView(
                                category: category,
                                appCount: appCount(for: category),
                                style: .row
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }

        if !matchingSources.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sources")
                    .font(.title3.bold())
                    .padding(.horizontal)

                LazyVStack(spacing: 10) {
                    ForEach(matchingSources) { source in
                        NavigationLink(value: TodayRoute.source(source.id)) {
                            sourceRow(for: source)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }

        if !matchingNews.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("News")
                    .font(.title3.bold())
                    .padding(.horizontal)

                LazyVStack(spacing: 10) {
                    ForEach(matchingNews) { item in
                        Button {
                            selectedNewsItem = item
                        } label: {
                            HStack(spacing: 12) {
                                RemoteAppIconView(
                                    url: item.sourceIconURL,
                                    tintColor: item.tintColor,
                                    size: 40,
                                    cornerRadius: 10
                                )

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    Text("\(item.sourceName) • \(item.date.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 6)

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func sourceRow(for source: AltSource) -> some View {
        let count = AltSourceApp.collapse(source.apps).count
        return HStack(spacing: 12) {
            RemoteAppIconView(
                url: source.iconURL,
                tintColor: source.tintColor,
                size: 44,
                cornerRadius: 10
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(source.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(count == 1 ? "1 app" : "\(count) apps")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Category Detail View

struct CategoryAppsView: View {
    @Environment(AltSourceStore.self) private var sourceStore
    let category: AltSourceCategory

    @State private var selectedSourceID: String?

    private var contributingSources: [AltSource] {
        sourceStore.sources.filter { source in
            source.apps.contains { $0.resolvedCategory == category }
        }
    }

    private var apps: [AltSourceApp] {
        let baseApps: [AltSourceApp]
        if let selectedSourceID,
           let source = sourceStore.sources.first(where: { $0.id == selectedSourceID }) {
            baseApps = AltSourceApp.collapse(source.apps)
        } else {
            baseApps = AltSourceApp.collapse(sourceStore.sources.flatMap(\.apps))
        }
        return baseApps.filter { $0.resolvedCategory == category }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerBanner

                if contributingSources.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            FilterChipButton(
                                title: "All Sources",
                                tintColor: category.tintColor,
                                isSelected: selectedSourceID == nil
                            ) {
                                selectedSourceID = nil
                            }

                            ForEach(contributingSources) { source in
                                FilterChipButton(
                                    title: source.name,
                                    tintColor: category.tintColor,
                                    isSelected: selectedSourceID == source.id
                                ) {
                                    selectedSourceID = source.id
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                }

                if apps.isEmpty {
                    ContentUnavailableView(
                        "No \(category.title) Apps",
                        systemImage: category.systemImage,
                        description: Text("Add more AltSources to discover apps in this category.")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(apps) { app in
                            SourceAppRowView(app: app)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.large)
    }

    private var headerBanner: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(0.22))
                    .frame(width: 52, height: 52)

                Image(systemName: category.systemImage)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(category.title)
                    .font(.title3.bold())
                    .foregroundStyle(.white)

                Text(apps.count == 1 ? "1 sideloadable app" : "\(apps.count) sideloadable apps")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.88))
            }

            Spacer()
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [category.tintColor, category.tintColor.opacity(0.72)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .padding(.horizontal)
    }
}

// MARK: - Source Detail View

struct SourceAppsView: View {
    @Environment(AltSourceStore.self) private var sourceStore
    let sourceID: String

    @State private var selectedCategory: AltSourceCategory?

    private var source: AltSource? {
        sourceStore.sources.first { $0.id == sourceID }
    }

    private var collapsedApps: [AltSourceApp] {
        guard let source else { return [] }
        return AltSourceApp.collapse(source.apps)
    }

    private var availableCategories: [AltSourceCategory] {
        AltSourceApp.categories(in: collapsedApps)
    }

    private var visibleCategories: [AltSourceCategory] {
        if let selectedCategory {
            return availableCategories.contains(selectedCategory) ? [selectedCategory] : []
        }
        return availableCategories
    }

    var body: some View {
        ScrollView {
            if let source {
                VStack(alignment: .leading, spacing: 20) {
                    sourceHeaderCard(source)

                    if availableCategories.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                FilterChipButton(
                                    title: "All Categories",
                                    tintColor: source.tintColor,
                                    isSelected: selectedCategory == nil
                                ) {
                                    selectedCategory = nil
                                }

                                ForEach(availableCategories) { category in
                                    FilterChipButton(
                                        title: category.title,
                                        systemImage: category.systemImage,
                                        tintColor: category.tintColor,
                                        isSelected: selectedCategory == category
                                    ) {
                                        selectedCategory = category
                                    }
                                }
                            }
                            .padding(.horizontal)
                        }
                    }

                    if collapsedApps.isEmpty {
                        ContentUnavailableView(
                            "No Apps in Source",
                            systemImage: "app.dashed",
                            description: Text("Pull to refresh on Today to sync this repository.")
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else {
                        ForEach(visibleCategories) { category in
                            let categoryApps = collapsedApps.filter { $0.resolvedCategory == category }
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Image(systemName: category.systemImage)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(category.tintColor)

                                    Text(category.title)
                                        .font(.headline)

                                    Spacer()

                                    Text("\(categoryApps.count)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal)

                                LazyVStack(spacing: 12) {
                                    ForEach(categoryApps) { app in
                                        SourceAppRowView(app: app)
                                    }
                                }
                                .padding(.horizontal)
                            }
                        }
                    }
                }
                .padding(.vertical, 12)
            } else {
                ContentUnavailableView(
                    "Source Removed",
                    systemImage: "tray",
                    description: Text("This AltSource repository is no longer in your library.")
                )
                .padding(.top, 48)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(source?.name ?? "Source")
        .navigationBarTitleDisplayMode(.large)
    }

    private func sourceHeaderCard(_ source: AltSource) -> some View {
        HStack(spacing: 14) {
            RemoteAppIconView(
                url: source.iconURL,
                tintColor: source.tintColor,
                size: 56,
                cornerRadius: 14
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(source.name)
                    .font(.headline)

                Text(source.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                Text(source.sourceURL)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal)
    }
}

// MARK: - All News Sheet (Grouped by Source)

struct AllNewsSheet: View {
    let sourceStore: AltSourceStore
    let onOpenApp: (AltSourceApp) -> Void
    let onInstallApp: (AltSourceApp) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSourceID: String?

    private var sourcesWithNews: [AltSource] {
        sourceStore.sources.filter { !$0.news.isEmpty }
    }

    private var visibleSources: [AltSource] {
        if let selectedSourceID,
           let matched = sourcesWithNews.first(where: { $0.id == selectedSourceID }) {
            return [matched]
        }
        return sourcesWithNews
    }

    private var allCollapsedApps: [AltSourceApp] {
        AltSourceApp.collapse(sourceStore.sources.flatMap(\.apps))
    }

    private func linkedApp(for item: AltSourceNewsItem) -> AltSourceApp? {
        AltSourceApp.matching(appID: item.appID, in: allCollapsedApps)
    }

    var body: some View {
        NavigationStack {
            Group {
                if sourcesWithNews.isEmpty {
                    ContentUnavailableView(
                        "No News Yet",
                        systemImage: "newspaper",
                        description: Text("Announcements and release updates from your added AltSources will appear here.")
                    )
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if sourcesWithNews.count > 1 {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        FilterChipButton(
                                            title: "All Sources",
                                            isSelected: selectedSourceID == nil
                                        ) {
                                            selectedSourceID = nil
                                        }

                                        ForEach(sourcesWithNews) { source in
                                            FilterChipButton(
                                                title: source.name,
                                                tintColor: source.tintColor,
                                                isSelected: selectedSourceID == source.id
                                            ) {
                                                selectedSourceID = source.id
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }

                            ForEach(visibleSources) { source in
                                let sortedNews = source.news.sorted { $0.date > $1.date }
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack(spacing: 10) {
                                        RemoteAppIconView(
                                            url: source.iconURL,
                                            tintColor: source.tintColor,
                                            size: 28,
                                            cornerRadius: 7
                                        )

                                        Text(source.name)
                                            .font(.title3.bold())
                                            .lineLimit(1)

                                        Spacer()

                                        Text(sortedNews.count == 1 ? "1 update" : "\(sortedNews.count) updates")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 16)

                                    LazyVStack(spacing: 14) {
                                        ForEach(sortedNews) { item in
                                            NewsSheetCardView(
                                                item: item,
                                                linkedApp: linkedApp(for: item),
                                                onOpenApp: { app in
                                                    onOpenApp(app)
                                                },
                                                onInstallApp: { app in
                                                    onInstallApp(app)
                                                }
                                            )
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                        .padding(.vertical, 12)
                    }
                    .background(Color(.systemGroupedBackground))
                    .refreshable {
                        await sourceStore.refreshAll()
                    }
                }
            }
            .navigationTitle("News")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(for: AltSourceNewsItem.self) { item in
                NewsDetailContentView(
                    item: item,
                    linkedApp: linkedApp(for: item),
                    onOpenApp: { app in
                        onOpenApp(app)
                    },
                    onInstallApp: { app in
                        onInstallApp(app)
                    }
                )
                .navigationTitle(item.sourceName)
                .navigationBarTitleDisplayMode(.inline)
            }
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

private struct NewsSheetCardView: View {
    let item: AltSourceNewsItem
    let linkedApp: AltSourceApp?
    let onOpenApp: (AltSourceApp) -> Void
    let onInstallApp: (AltSourceApp) -> Void

    var body: some View {
        VStack(spacing: 0) {
            NavigationLink(value: item) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(item.date.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.30), in: Capsule())

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                    }

                    Spacer(minLength: 16)

                    Text(item.title)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Text(item.caption)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, linkedApp == nil ? 16 : 12)
                .frame(maxWidth: .infinity, minHeight: 158, alignment: .bottomLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let linkedApp {
                HStack(spacing: 10) {
                    Button {
                        onOpenApp(linkedApp)
                    } label: {
                        HStack(spacing: 10) {
                            RemoteAppIconView(
                                url: linkedApp.iconURL,
                                tintColor: linkedApp.tintColor,
                                size: 36,
                                cornerRadius: 8
                            )

                            VStack(alignment: .leading, spacing: 1) {
                                Text(linkedApp.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)

                                Text(linkedApp.subtitle.isEmpty ? linkedApp.developerName : linkedApp.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.84))
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 6)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    SourceGetButton(app: linkedApp, style: .compactOverlay) {
                        onInstallApp(linkedApp)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.black.opacity(0.30))
                .background(.ultraThinMaterial)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(.white.opacity(0.18))
                        .frame(height: 0.5)
                }
                .environment(\.colorScheme, .dark)
            }
        }
        .frame(maxWidth: .infinity)
        .background {
            ZStack {
                if let imageURL = item.imageURL {
                    AsyncImage(url: imageURL) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFill()
                        default:
                            LinearGradient(
                                colors: [item.tintColor, item.tintColor.opacity(0.68)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }
                    }
                } else {
                    LinearGradient(
                        colors: [item.tintColor, item.tintColor.opacity(0.68)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                LinearGradient(
                    colors: [.black.opacity(0.16), .black.opacity(0.45), .black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - News Detail Sheet

struct NewsDetailSheet: View {
    let item: AltSourceNewsItem
    let linkedApp: AltSourceApp?
    let onOpenApp: (AltSourceApp) -> Void
    let onInstallApp: (AltSourceApp) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            NewsDetailContentView(
                item: item,
                linkedApp: linkedApp,
                onOpenApp: onOpenApp,
                onInstallApp: onInstallApp
            )
            .navigationTitle("News")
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

struct NewsDetailContentView: View {
    let item: AltSourceNewsItem
    let linkedApp: AltSourceApp?
    let onOpenApp: (AltSourceApp) -> Void
    let onInstallApp: (AltSourceApp) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        RemoteAppIconView(
                            url: item.sourceIconURL,
                            tintColor: item.tintColor,
                            size: 18,
                            cornerRadius: 4
                        )
                        Text(item.sourceName)
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())

                    Text(item.title)
                        .font(.title2.bold())
                }
                .foregroundStyle(.white)
                .padding(18)
                .frame(maxWidth: .infinity, minHeight: 200, maxHeight: 200, alignment: .bottomLeading)
                .background {
                    ZStack {
                        if let imageURL = item.imageURL {
                            AsyncImage(url: imageURL) { phase in
                                switch phase {
                                case .success(let image):
                                    image
                                        .resizable()
                                        .scaledToFill()
                                default:
                                    LinearGradient(
                                        colors: [item.tintColor, item.tintColor.opacity(0.65)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                }
                            }
                        } else {
                            LinearGradient(
                                colors: [item.tintColor, item.tintColor.opacity(0.65)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }

                        LinearGradient(
                            colors: [.clear, .black.opacity(0.75)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(item.caption)
                    .font(.body)

                if let linkedApp {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Featured App")
                            .font(.headline)

                        HStack(spacing: 12) {
                            Button {
                                onOpenApp(linkedApp)
                            } label: {
                                HStack(spacing: 12) {
                                    RemoteAppIconView(
                                        url: linkedApp.iconURL,
                                        tintColor: linkedApp.tintColor,
                                        size: 52,
                                        cornerRadius: 12
                                    )

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(linkedApp.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)

                                        Text(linkedApp.subtitle.isEmpty ? linkedApp.developerName : linkedApp.subtitle)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)

                                        HStack(spacing: 6) {
                                            Text("v\(linkedApp.version)")
                                            Text("•")
                                            Text(linkedApp.sizeDescription)
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                    }

                                    Spacer(minLength: 8)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            SourceGetButton(app: linkedApp, style: .standard) {
                                onInstallApp(linkedApp)
                            }
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }

                if let articleURL = item.articleURL {
                    Link(destination: articleURL) {
                        Label("Open Announcement", systemImage: "safari")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
    }
}

#Preview("Today Search") {
    @Previewable @State var path: [TodayRoute] = []
    NavigationStack(path: $path) {
        TodaySearchView(navigationPath: $path)
    }
    .environment(
        AltSourceStore(
            inMemory: true,
            initialSources: AltSource.recommendedSources
        )
    )
    .environment(AppInstallCoordinator())
    .environment(SigningStore(inMemory: true))
    .environment(ContainerStore(inMemory: true))
    .environment(RPPairingStore(inMemory: true))
    .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
}

#Preview("Today Search iPad 3-Column") {
    @Previewable @State var path: [TodayRoute] = []
    NavigationStack(path: $path) {
        TodaySearchView(navigationPath: $path, forceThreeColumnLayout: true)
    }
    .environment(
        AltSourceStore(
            inMemory: true,
            initialSources: AltSource.recommendedSources
        )
    )
    .environment(AppInstallCoordinator())
    .environment(SigningStore(inMemory: true))
    .environment(ContainerStore(inMemory: true))
    .environment(RPPairingStore(inMemory: true))
    .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
}
