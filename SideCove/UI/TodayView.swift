//
//  TodayView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UIKit

struct TodayView: View {
    private enum TodayFeedBlock: Identifiable {
        case newsHero(AltSourceNewsItem)
        case newsCarousel([AltSourceNewsItem])
        case featuredAppSpotlight(AltSourceApp)
        case categoryShowcase(AltSourceCategory, [AltSourceApp])

        var id: String {
            switch self {
            case .newsHero(let item):
                "news-\(item.id)"
            case .newsCarousel(let items):
                "news-carousel-\(items.map(\.id).joined(separator: "-"))"
            case .featuredAppSpotlight(let app):
                "spotlight-\(app.id)"
            case .categoryShowcase(let category, _):
                "category-\(category.id)"
            }
        }

        var isSingleCard: Bool {
            switch self {
            case .newsHero, .featuredAppSpotlight:
                true
            case .newsCarousel:
                false
            case .categoryShowcase(_, let apps):
                apps.count < 5
            }
        }
    }

    private enum TodayFeedSegment: Identifiable {
        case cardGrid([TodayFeedBlock])
        case fullWidth(TodayFeedBlock, isFirstBlock: Bool)

        var id: String {
            switch self {
            case .cardGrid(let blocks):
                "grid-\(blocks.map(\.id).joined(separator: "|"))"
            case .fullWidth(let block, _):
                "full-\(block.id)"
            }
        }
    }

    @Environment(AltSourceStore.self) private var sourceStore
    @Environment(AppInstallCoordinator.self) private var installCoordinator
    @Environment(SigningStore.self) private var signingStore
    @Environment(ContainerStore.self) private var containerStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(TunnelVPNMonitor.self) private var tunnelMonitor
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var navigationPath: [TodayRoute] = []
    @State private var isShowingAddSourceSheet = false
    @State private var isShowingAllNewsSheet = false
    @State private var selectedNewsItem: AltSourceNewsItem?
    @State private var pendingAppFromNews: AltSourceApp?
    @State private var pendingInstallFromNews: AltSourceApp?

    private let forceTwoColumnLayout: Bool

    init(forceTwoColumnLayout: Bool = false) {
        self.forceTwoColumnLayout = forceTwoColumnLayout
    }

    private var usesTwoColumnLayout: Bool {
        forceTwoColumnLayout || (UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular)
    }

    private var contentHorizontalPadding: CGFloat {
        usesTwoColumnLayout ? 24 : 20
    }

    private var twoColumnGridColumns: [GridItem] {
        [
            GridItem(.flexible(), spacing: 20, alignment: .top),
            GridItem(.flexible(), spacing: 20, alignment: .top)
        ]
    }

    private var sources: [AltSource] {
        sourceStore.sources
    }

    private var allNews: [AltSourceNewsItem] {
        sources
            .flatMap(\.news)
            .sorted { $0.date > $1.date }
    }

    private var allCollapsedApps: [AltSourceApp] {
        AltSourceApp.collapse(sources.flatMap(\.apps))
    }

    private var allCategories: [AltSourceCategory] {
        AltSourceApp.categories(in: allCollapsedApps)
    }

    private var formattedTodayDate: String {
        Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day()).uppercased()
    }

    /// Builds an App Store-style editorial feed that distributes large full-width news hero cards
    /// interlaced with category showcases, keeping all added sources intact in Browse by Source.
    private var interlacedFeedBlocks: [TodayFeedBlock] {
        let categoryBlocks: [TodayFeedBlock] = allCategories.compactMap { category in
            let apps = allCollapsedApps.filter { $0.resolvedCategory == category }
            guard !apps.isEmpty else { return nil }
            return .categoryShowcase(category, apps)
        }

        var blocks: [TodayFeedBlock] = []

        if allNews.isEmpty {
            // If added sources have no news feed, highlight the newest app in a hero card.
            let spotlightApp = allCollapsedApps.sorted { lhs, rhs in
                switch (lhs.latestReleaseDate, rhs.latestReleaseDate) {
                case let (lDate?, rDate?) where lDate != rDate:
                    return lDate > rDate
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.screenshotURLs.count > rhs.screenshotURLs.count
                }
            }.first

            if let spotlightApp {
                blocks.append(.featuredAppSpotlight(spotlightApp))
            }
            blocks.append(contentsOf: categoryBlocks)
        } else {
            let newsCount = allNews.count
            let categoryCount = categoryBlocks.count
            // On iPad's two-column grid, place news stories in pairs so a row is never left half empty.
            let newsPerStep = usesTwoColumnLayout ? 2 : 1
            let stepCount = Int(ceil(Double(newsCount) / Double(newsPerStep)))
            let categoriesPerNews = max(1, Int(ceil(Double(categoryCount) / Double(stepCount))))

            var newsIndex = 0
            var categoryIndex = 0

            while newsIndex < newsCount || categoryIndex < categoryCount {
                for _ in 0..<newsPerStep where newsIndex < newsCount {
                    blocks.append(.newsHero(allNews[newsIndex]))
                    newsIndex += 1
                }

                if categoryIndex < categoryCount {
                    let remainingNews = newsCount - newsIndex
                    let countToInsert = remainingNews == 0
                        ? (categoryCount - categoryIndex)
                        : min(categoriesPerNews, categoryCount - categoryIndex)

                    for _ in 0..<countToInsert {
                        blocks.append(categoryBlocks[categoryIndex])
                        categoryIndex += 1
                    }
                }
            }
        }

        return collapseAdjacentNews(in: blocks)
    }

    /// Collapses any run of more than 2 adjacent news hero cards into a horizontal carousel
    /// so users never have to scroll past long stacks of news to reach apps below.
    private func collapseAdjacentNews(in rawBlocks: [TodayFeedBlock]) -> [TodayFeedBlock] {
        var result: [TodayFeedBlock] = []
        var pendingNews: [AltSourceNewsItem] = []

        func flushPendingNews() {
            guard !pendingNews.isEmpty else { return }
            if pendingNews.count > 2 {
                result.append(.newsCarousel(pendingNews))
            } else {
                for item in pendingNews {
                    result.append(.newsHero(item))
                }
            }
            pendingNews.removeAll()
        }

        for block in rawBlocks {
            if case .newsHero(let item) = block {
                pendingNews.append(item)
            } else {
                flushPendingNews()
                result.append(block)
            }
        }

        flushPendingNews()
        return result
    }

    private func linkedApp(for item: AltSourceNewsItem) -> AltSourceApp? {
        AltSourceApp.matching(appID: item.appID, in: allCollapsedApps)
    }

    private func appCount(for category: AltSourceCategory) -> Int {
        allCollapsedApps.filter { $0.resolvedCategory == category }.count
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if sources.isEmpty {
                    emptyStateView
                } else {
                    todayEditorialScrollView
                }
            }
            .navigationTitle("Today")
            .navigationDestination(for: TodayRoute.self) { route in
                switch route {
                case .app(let app):
                    AppDetailView(app: app)
                case .category(let category):
                    CategoryAppsView(category: category)
                case .source(let sourceID):
                    SourceAppsView(sourceID: sourceID)
                case .search:
                    TodaySearchView(navigationPath: $navigationPath)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isShowingAllNewsSheet = true
                    } label: {
                        Image(systemName: "newspaper")
                    }
                    .accessibilityLabel("News")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        navigationPath.append(.search)
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Search")

                    Button {
                        isShowingAddSourceSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add AltSource")
                }
            }
            .sheet(isPresented: $isShowingAddSourceSheet) {
                AddAltSourceSheet(sourceStore: sourceStore)
            }
            .sheet(isPresented: $isShowingAllNewsSheet, onDismiss: {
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
            }) {
                AllNewsSheet(
                    sourceStore: sourceStore,
                    onOpenApp: { app in
                        pendingAppFromNews = app
                        isShowingAllNewsSheet = false
                    },
                    onInstallApp: { app in
                        pendingInstallFromNews = app
                        isShowingAllNewsSheet = false
                    }
                )
            }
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
            .task {
                await sourceStore.recoverPendingSourcesIfNeeded()
            }
        }
    }

    // MARK: - Editorial Feed

    private var todayEditorialScrollView: some View {
        let blocks = interlacedFeedBlocks
        let segments = feedSegments(for: blocks)

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                todayHeaderStrip

                if usesTwoColumnLayout {
                    ForEach(segments) { segment in
                        switch segment {
                        case .cardGrid(let gridBlocks):
                            let heroHeight = uniformNewsHeroHeight(for: gridBlocks)
                            LazyVGrid(columns: twoColumnGridColumns, spacing: 20) {
                                ForEach(gridBlocks) { block in
                                    feedBlockView(
                                        block,
                                        isFirstBlock: false,
                                        newsHeroHeight: heroHeight,
                                        horizontalPadding: 0
                                    )
                                }
                            }
                            .padding(.horizontal, contentHorizontalPadding)

                        case .fullWidth(let block, let isFirstBlock):
                            feedBlockView(
                                block,
                                isFirstBlock: isFirstBlock,
                                newsHeroHeight: nil,
                                horizontalPadding: 20
                            )
                        }
                    }
                } else {
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        feedBlockView(
                            block,
                            isFirstBlock: index == 0,
                            newsHeroHeight: nil,
                            horizontalPadding: 20
                        )
                    }
                }

                if !sources.isEmpty {
                    sourcesDirectorySection(sources: sources)
                }

                if allCategories.count > 1 {
                    categoriesDirectorySection
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .background(Color(.systemBackground))
        .refreshable {
            await sourceStore.refreshAll()
        }
    }

    private func feedSegments(for blocks: [TodayFeedBlock]) -> [TodayFeedSegment] {
        var segments: [TodayFeedSegment] = []
        var pendingCards: [TodayFeedBlock] = []

        for (index, block) in blocks.enumerated() {
            if block.isSingleCard {
                pendingCards.append(block)
            } else {
                if !pendingCards.isEmpty {
                    segments.append(.cardGrid(pendingCards))
                    pendingCards = []
                }
                segments.append(.fullWidth(block, isFirstBlock: index == 0))
            }
        }

        if !pendingCards.isEmpty {
            segments.append(.cardGrid(pendingCards))
        }

        return segments
    }

    /// Uses one hero height per grid so side-by-side news cards stay aligned.
    private func uniformNewsHeroHeight(for blocks: [TodayFeedBlock]) -> CGFloat? {
        var hasNews = false
        var hasLinkedApp = false

        for block in blocks {
            if case .newsHero(let item) = block {
                hasNews = true
                if linkedApp(for: item) != nil {
                    hasLinkedApp = true
                }
            }
        }

        guard hasNews else { return nil }
        return hasLinkedApp ? 395 : 350
    }

    @ViewBuilder
    private func feedBlockView(
        _ block: TodayFeedBlock,
        isFirstBlock: Bool,
        newsHeroHeight: CGFloat?,
        horizontalPadding: CGFloat
    ) -> some View {
        switch block {
        case .newsHero(let item):
            EditorialNewsHeroCard(
                item: item,
                linkedApp: linkedApp(for: item),
                fixedHeight: newsHeroHeight
            ) {
                selectedNewsItem = item
            }
            .padding(.horizontal, horizontalPadding)

        case .newsCarousel(let items):
            newsCarouselSection(items: items, isFirstBlock: isFirstBlock)

        case .featuredAppSpotlight(let app):
            SpotlightAppHeroCard(app: app)
                .padding(.horizontal, horizontalPadding)

        case .categoryShowcase(let category, let apps):
            if apps.count >= 5 {
                CategorySwimlaneSection(category: category, apps: apps)
            } else {
                CategoryAppListCard(category: category, apps: apps)
                    .padding(.horizontal, horizontalPadding)
            }
        }
    }

    private var todayHeaderStrip: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(formattedTodayDate)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
                .tracking(0.5)
                .padding(.horizontal, 20)

            if !allCategories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(allCategories) { category in
                            NavigationLink(value: TodayRoute.category(category)) {
                                HStack(spacing: 6) {
                                    Image(systemName: category.systemImage)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(category.tintColor)

                                    Text(category.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
        }
    }

    private func newsCarouselSection(items: [AltSourceNewsItem], isFirstBlock: Bool) -> some View {
        let hasLinkedApp = items.contains { linkedApp(for: $0) != nil }
        let cardHeight: CGFloat = hasLinkedApp ? 380 : 340

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isFirstBlock ? "LATEST UPDATES • \(items.count) STORIES" : "MORE STORIES • \(items.count) MORE")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .tracking(0.8)

                    Text(isFirstBlock ? "News" : "More News")
                        .font(.title2.bold())
                }

                Spacer()

                Button {
                    isShowingAllNewsSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Text("See All")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(items) { item in
                        EditorialNewsHeroCard(
                            item: item,
                            linkedApp: linkedApp(for: item),
                            fixedHeight: cardHeight
                        ) {
                            selectedNewsItem = item
                        }
                        .containerRelativeFrame(.horizontal) { length, _ in
                            min(380, max(280, length - 56))
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollClipDisabled()
        }
    }

    // MARK: - Sources Section

    private func sourcesDirectorySection(sources: [AltSource]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()
                .padding(.horizontal, 20)

            VStack(alignment: .leading, spacing: 2) {
                Text("REPOSITORIES")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.8)

                Text("Browse by Source")
                    .font(.title2.bold())
            }
            .padding(.horizontal, 20)

            if usesTwoColumnLayout {
                LazyVGrid(columns: twoColumnGridColumns, spacing: 20) {
                    ForEach(sources) { source in
                        SourceCollectionCard(
                            source: source,
                            apps: AltSourceApp.collapse(source.apps)
                        )
                    }
                }
                .padding(.horizontal, contentHorizontalPadding)
            } else {
                VStack(spacing: 20) {
                    ForEach(sources) { source in
                        SourceCollectionCard(
                            source: source,
                            apps: AltSourceApp.collapse(source.apps)
                        )
                        .padding(.horizontal, 20)
                    }
                }
            }
        }
    }

    // MARK: - Bottom Categories Directory

    private var categoriesDirectorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
                .padding(.horizontal, 20)

            Text("All Categories")
                .font(.title2.bold())
                .padding(.horizontal, 20)

            VStack(spacing: 0) {
                ForEach(Array(allCategories.enumerated()), id: \.element.id) { index, category in
                    NavigationLink(value: TodayRoute.category(category)) {
                        HStack(spacing: 14) {
                            Image(systemName: category.systemImage)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(
                                    category.tintColor.gradient,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )

                            Text(category.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)

                            Spacer()

                            Text("\(appCount(for: category))")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < allCategories.count - 1 {
                        Divider()
                            .padding(.leading, 66)
                            .padding(.trailing, 20)
                    }
                }
            }
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Sources Added", systemImage: "newspaper")
        } description: {
            Text("Add an AltSource repository to browse editorial stories and sideloadable apps.")
        } actions: {
            Button("Add AltSource") {
                isShowingAddSourceSheet = true
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - Official App Store Editorial News Hero Card

private struct EditorialNewsHeroCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let item: AltSourceNewsItem
    let linkedApp: AltSourceApp?
    var fixedHeight: CGFloat? = nil
    let onOpenNews: () -> Void

    private var eyebrowText: String {
        if linkedApp != nil {
            return "\(item.sourceName.uppercased()) • FEATURED UPDATE"
        }
        return "\(item.sourceName.uppercased()) • STORY"
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                onOpenNews()
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(spacing: 6) {
                            RemoteAppIconView(
                                url: item.sourceIconURL,
                                tintColor: item.tintColor,
                                size: 20,
                                cornerRadius: 5
                            )
                            Text(item.sourceName)
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.28))
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .environment(\.colorScheme, .dark)

                        Spacer()

                        Text(item.date, style: .relative)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.28), in: Capsule())
                    }

                    Spacer(minLength: 24)

                    Text(eyebrowText)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.82))
                        .tracking(0.8)
                        .lineLimit(1)

                    Text(item.title)
                        .font(.title.bold())
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)

                    Text(item.caption)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, linkedApp == nil ? 22 : 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let linkedApp {
                linkedAppFooter(for: linkedApp)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: fixedHeight ?? (linkedApp == nil ? 350 : 395))
        .background {
            ZStack {
                newsArtwork

                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.18), location: 0.0),
                        .init(color: .black.opacity(0.06), location: 0.32),
                        .init(color: .black.opacity(0.55), location: 0.65),
                        .init(color: .black.opacity(0.86), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? .white.opacity(0.10) : .black.opacity(0.06),
                    lineWidth: 0.5
                )
        }
        .shadow(
            color: colorScheme == .dark ? .black.opacity(0.42) : .black.opacity(0.14),
            radius: 18,
            x: 0,
            y: 9
        )
    }

    private func linkedAppFooter(for app: AltSourceApp) -> some View {
        HStack(spacing: 12) {
            NavigationLink(value: TodayRoute.app(app)) {
                HStack(spacing: 12) {
                    RemoteAppIconView(
                        url: app.iconURL,
                        tintColor: app.tintColor,
                        size: 46,
                        cornerRadius: 11
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(app.subtitle.isEmpty ? app.developerName : app.subtitle)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SourceGetButton(app: app, style: .overlay)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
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

    @ViewBuilder
    private var newsArtwork: some View {
        if let imageURL = item.imageURL {
            AsyncImage(url: imageURL) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFill()
                default:
                    gradientArtwork
                }
            }
        } else {
            gradientArtwork
        }
    }

    private var gradientArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [
                    item.tintColor,
                    item.tintColor.opacity(0.75),
                    Color(.systemIndigo).opacity(0.55)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Circle()
                .fill(.white.opacity(0.16))
                .frame(width: 240, height: 240)
                .blur(radius: 40)
                .offset(x: 90, y: -70)
        }
    }
}

// MARK: - Spotlight App Hero Card (Fallback when Sources Have No News)

private struct SpotlightAppHeroCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let app: AltSourceApp

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: TodayRoute.app(app)) {
                VStack(alignment: .leading, spacing: 8) {
                    Spacer(minLength: 24)

                    Text("FEATURED APP")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.84))
                        .tracking(0.8)

                    Text(app.name)
                        .font(.title.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    Text(app.subtitle.isEmpty ? app.developerName : app.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 12) {
                NavigationLink(value: TodayRoute.app(app)) {
                    HStack(spacing: 12) {
                        RemoteAppIconView(
                            url: app.iconURL,
                            tintColor: app.tintColor,
                            size: 46,
                            cornerRadius: 11
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            Text("\(app.resolvedCategory.title) • v\(app.version)")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.84))
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                SourceGetButton(app: app, style: .overlay)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(.black.opacity(0.30))
            .background(.ultraThinMaterial)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(.white.opacity(0.18))
                    .frame(height: 0.5)
            }
            .environment(\.colorScheme, .dark)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 360)
        .background {
            ZStack {
                if let artworkURL = app.screenshotURLs.first ?? app.iconURL {
                    AsyncImage(url: artworkURL) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFill()
                                .blur(radius: app.screenshotURLs.isEmpty ? 28 : 0)
                        default:
                            LinearGradient(
                                colors: [app.tintColor, app.tintColor.opacity(0.65)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }
                    }
                } else {
                    LinearGradient(
                        colors: [app.tintColor, app.tintColor.opacity(0.65)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                LinearGradient(
                    colors: [.black.opacity(0.15), .black.opacity(0.55), .black.opacity(0.88)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(
            color: colorScheme == .dark ? .black.opacity(0.42) : .black.opacity(0.14),
            radius: 18,
            x: 0,
            y: 9
        )
    }
}

// MARK: - Official App Store Elevated Category List Card (1–4 Apps)

private struct CategoryAppListCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let category: AltSourceCategory
    let apps: [AltSourceApp]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NavigationLink(value: TodayRoute.category(category)) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(category.editorialEyebrow)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .tracking(0.8)

                        HStack(spacing: 5) {
                            Text(category.title)
                                .font(.title2.bold())
                                .foregroundStyle(.primary)

                            Image(systemName: "chevron.right")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Image(systemName: category.systemImage)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(
                            category.tintColor.gradient,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VStack(spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                    AppStoreLockupRow(app: app)

                    if index < apps.count - 1 {
                        Divider()
                            .padding(.leading, 68)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            colorScheme == .dark
                ? Color(.secondarySystemBackground)
                : Color(.systemBackground)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? .white.opacity(0.08) : .black.opacity(0.06),
                    lineWidth: 0.5
                )
        }
        .shadow(
            color: colorScheme == .dark ? .clear : .black.opacity(0.08),
            radius: 16,
            x: 0,
            y: 6
        )
    }
}

// MARK: - Official App Store 3-Row Paged Category Swimlane (5+ Apps)

private struct CategorySwimlaneSection: View {
    let category: AltSourceCategory
    let apps: [AltSourceApp]

    private var columns: [[AltSourceApp]] {
        stride(from: 0, to: apps.count, by: 3).map { start in
            Array(apps[start..<min(start + 3, apps.count)])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
                .padding(.horizontal, 20)

            NavigationLink(value: TodayRoute.category(category)) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(category.editorialEyebrow)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .tracking(0.8)

                        HStack(spacing: 5) {
                            Text(category.title)
                                .font(.title2.bold())
                                .foregroundStyle(.primary)

                            Image(systemName: "chevron.right")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Image(systemName: category.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(category.tintColor)
                }
                .padding(.horizontal, 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, columnApps in
                        VStack(spacing: 0) {
                            ForEach(Array(columnApps.enumerated()), id: \.element.id) { index, app in
                                AppStoreLockupRow(app: app)

                                if index < columnApps.count - 1 {
                                    Divider()
                                        .padding(.leading, 68)
                                }
                            }
                        }
                        .frame(width: 316, alignment: .top)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

// MARK: - Official App Store Source Collection Card

private struct SourceCollectionCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let source: AltSource
    let apps: [AltSourceApp]

    private var previewApps: [AltSourceApp] {
        Array(apps.prefix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NavigationLink(value: TodayRoute.source(source.id)) {
                HStack(spacing: 12) {
                    RemoteAppIconView(
                        url: source.iconURL,
                        tintColor: source.tintColor,
                        size: 40,
                        cornerRadius: 10
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("ALTSOURCE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .tracking(0.8)

                        HStack(spacing: 5) {
                            Text(source.name)
                                .font(.title3.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)

                    if apps.count > previewApps.count {
                        Text("\(apps.count) apps")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if previewApps.isEmpty {
                Text("No apps listed in this repository yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(previewApps.enumerated()), id: \.element.id) { index, app in
                        AppStoreLockupRow(app: app, showsCategoryTag: true)

                        if index < previewApps.count - 1 {
                            Divider()
                                .padding(.leading, 68)
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            colorScheme == .dark
                ? Color(.secondarySystemBackground)
                : Color(.systemBackground)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? .white.opacity(0.08) : .black.opacity(0.06),
                    lineWidth: 0.5
                )
        }
        .shadow(
            color: colorScheme == .dark ? .clear : .black.opacity(0.08),
            radius: 16,
            x: 0,
            y: 6
        )
    }
}

// MARK: - Add AltSource Sheet

struct AddAltSourceSheet: View {
    let sourceStore: AltSourceStore
    @Environment(\.dismiss) private var dismiss

    @State private var sourceURLText = ""
    @State private var validationError: String?
    @State private var isAddingSource = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("https://apps.example.com/source.json", text: $sourceURLText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit {
                            Task {
                                await addCustomSource()
                            }
                        }

                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Button {
                        Task {
                            await addCustomSource()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if isAddingSource {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "plus.circle.fill")
                            }
                            Text(isAddingSource ? "Fetching Source..." : "Add Source URL")
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .disabled(
                        isAddingSource ||
                        sourceURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                } header: {
                    Text("AltSource URL")
                } footer: {
                    Text("Supports AltStore, SideStore, and Feather compatible JSON repository feeds.")
                }

                if !sourceStore.sources.isEmpty {
                    Section {
                        ForEach(sourceStore.sources) { source in
                            HStack(spacing: 12) {
                                RemoteAppIconView(
                                    url: source.iconURL,
                                    tintColor: source.tintColor,
                                    size: 30,
                                    cornerRadius: 7
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(source.name)
                                        .font(.subheadline.weight(.medium))
                                    Text(source.sourceURL)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .onDelete { offsets in
                            sourceStore.remove(at: offsets)
                        }
                    } header: {
                        Text("Added Sources")
                    }
                }

                Section {
                    ForEach(AltSource.recommendedSources) { source in
                        RecommendedSourceRow(
                            source: source,
                            isAdded: sourceStore.contains(source)
                        ) {
                            sourceStore.add(source)
                        }
                    }
                } header: {
                    Text("Recommended Sources")
                }
            }
            .navigationTitle("Add AltSource")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func addCustomSource() async {
        let trimmed = sourceURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if sourceStore.contains(urlString: trimmed) {
            validationError = "This source is already added."
            return
        }

        if let matchingRecommended = AltSource.recommendedSources.first(where: {
            $0.sourceURL.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            sourceStore.add(matchingRecommended)
            validationError = nil
            sourceURLText = ""
            return
        }

        isAddingSource = true
        validationError = nil
        defer { isAddingSource = false }

        do {
            let fetchedSource = try await AltSourceFetcher.fetch(from: trimmed)
            if sourceStore.contains(fetchedSource) {
                validationError = "This source is already added."
                return
            }
            sourceStore.add(fetchedSource)
            sourceURLText = ""
        } catch {
            validationError = error.localizedDescription
        }
    }
}

private struct RecommendedSourceRow: View {
    let source: AltSource
    let isAdded: Bool
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            RemoteAppIconView(
                url: source.iconURL,
                tintColor: source.tintColor,
                size: 42,
                cornerRadius: 10
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                    .font(.subheadline.weight(.semibold))

                Text(source.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if isAdded {
                Label("Added", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            } else {
                Button("Add") {
                    onAdd()
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

#Preview {
    TodayView()
        .environment(AltSourceStore(inMemory: true))
        .environment(AppInstallCoordinator())
        .environment(SigningStore(inMemory: true))
        .environment(ContainerStore(inMemory: true))
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
}
#Preview("iPad 2-Column") {
    TodayView(forceTwoColumnLayout: true)
        .environment(AltSourceStore(inMemory: true, initialSources: AltSource.recommendedSources))
        .environment(AppInstallCoordinator())
        .environment(SigningStore(inMemory: true))
        .environment(ContainerStore(inMemory: true))
        .environment(RPPairingStore(inMemory: true))
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
}

