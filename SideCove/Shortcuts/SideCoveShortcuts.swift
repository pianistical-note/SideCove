//
//  SideCoveShortcuts.swift
//  SideCove
//

import AppIntents
import Foundation
import SideCoveJITCore
import UniformTypeIdentifiers

// MARK: - Shortcut Errors

nonisolated enum SideCoveShortcutError: Error, LocalizedError, CustomLocalizedStringResourceConvertible, Sendable {
    case containerGuestActive(actionDescription: String)
    case containerAppNotFound(String)
    case jitUnavailable(String)
    case cellularManualPromptUnavailable
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .containerGuestActive(let action):
            return "A container app is currently running inside SideCove. Run SideCove's \"Exit Container\" shortcut first, then \(action)."
        case .containerAppNotFound(let name):
            return "Could not find containerized app \"\(name)\". Open SideCove → Container to verify it is installed."
        case .jitUnavailable(let detail):
            return detail
        case .cellularManualPromptUnavailable:
            return "Refreshing over Cellular Data requires Airplane Mode handoff. Connect to Wi-Fi, turn on Airplane Mode, or switch Cellular Handoff to Automatic Shortcuts in SideCove Settings."
        case .operationFailed(let detail):
            return detail
        }
    }

    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: errorDescription ?? "SideCove shortcut failed.")
    }
}

// MARK: - Container App Entity & Query

/// Represents either a containerized app installed in SideCove OR the built-in
/// "SideCove (Exit Container)" option in Shortcuts dropdown pickers.
nonisolated struct ContainerAppEntity: AppEntity, Identifiable, Hashable, Sendable {
    static let exitContainerID = "sidecove.exit-container"

    let id: String
    let name: String
    let bundleIdentifier: String
    let isExitContainer: Bool

    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Container App",
        numericFormat: "\(placeholder: .int) Container Apps"
    )

    static let defaultQuery = ContainerAppEntityQuery()

    static var exitContainer: ContainerAppEntity {
        ContainerAppEntity(
            id: exitContainerID,
            name: "SideCove (Exit Container)",
            bundleIdentifier: ContainerShortcutCatalog.hostBundleIdentifier,
            isExitContainer: true
        )
    }

    init(id: String, name: String, bundleIdentifier: String, isExitContainer: Bool) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.isExitContainer = isExitContainer
    }

    init(record: ContainerAppRecord) {
        self.id = record.id.uuidString
        self.name = record.displayName
        self.bundleIdentifier = record.bundleIdentifier
        self.isExitContainer = false
    }

    var appUUID: UUID? {
        guard !isExitContainer else { return nil }
        return UUID(uuidString: id)
    }

    var displayRepresentation: DisplayRepresentation {
        if isExitContainer {
            return DisplayRepresentation(
                title: "SideCove (Exit Container)",
                subtitle: "Quit active container app & open SideCove",
                image: .init(systemName: "arrow.uturn.backward.circle.fill")
            )
        }

        let iconImage: DisplayRepresentation.Image
        if let uuid = appUUID,
           let iconURL = ContainerStorage.iconFileURL(for: uuid),
           let iconData = try? Data(contentsOf: iconURL),
           !iconData.isEmpty {
            iconImage = .init(data: iconData)
        } else {
            iconImage = .init(systemName: "shippingbox.fill")
        }

        return DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(bundleIdentifier)",
            image: iconImage
        )
    }
}

nonisolated struct ContainerAppEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    func allEntities() async throws -> [ContainerAppEntity] {
        let records = ContainerShortcutCatalog.loadContainerApps()
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        return [.exitContainer] + records.map(ContainerAppEntity.init(record:))
    }

    func entities(for identifiers: [String]) async throws -> [ContainerAppEntity] {
        let lookup = Dictionary(uniqueKeysWithValues: try await allEntities().map { ($0.id, $0) })
        return identifiers.compactMap { lookup[$0] }
    }

    func entities(matching string: String) async throws -> [ContainerAppEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = try await allEntities()
        guard !query.isEmpty else { return all }
        return all.filter { entity in
            entity.name.localizedCaseInsensitiveContains(query)
                || entity.bundleIdentifier.localizedCaseInsensitiveContains(query)
                || (entity.isExitContainer && "exit main sidecove".localizedCaseInsensitiveContains(query))
        }
    }

    func suggestedEntities() async throws -> [ContainerAppEntity] {
        try await allEntities()
    }
}

// MARK: - Container Launch JIT Override Enum

nonisolated enum ContainerLaunchJITMode: String, AppEnum, Sendable {
    case appDefault
    case enabled
    case disabled

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "JIT Mode")

    static let caseDisplayRepresentations: [ContainerLaunchJITMode: DisplayRepresentation] = [
        .appDefault: DisplayRepresentation(title: "App Default", subtitle: "Use the app's Container JIT setting"),
        .enabled: DisplayRepresentation(title: "Enable JIT", subtitle: "Launch with JIT enabled"),
        .disabled: DisplayRepresentation(title: "Disable JIT", subtitle: "Launch without JIT")
    ]

    var overrideValue: Bool? {
        switch self {
        case .appDefault: nil
        case .enabled: true
        case .disabled: false
        }
    }
}

// MARK: - Launch Container App Intent

struct LaunchContainerAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Launch Container App"
    static let description = IntentDescription(
        "Instantly quits any running container app and opens the selected container app, or exits the container to launch the main SideCove app.",
        categoryName: "Container"
    )
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(
        title: "App",
        description: "Choose a containerized app to launch, or select SideCove (Exit Container) to return to the main app.",
        requestValueDialog: "Which container app would you like to launch?"
    )
    var app: ContainerAppEntity

    @Parameter(
        title: "JIT Mode",
        description: "Optionally override whether JIT is enabled when launching the container app.",
        default: .appDefault
    )
    var jitMode: ContainerLaunchJITMode

    @Parameter(
        title: "Restart If Already Running",
        description: "Force-restarts the container app even if it is already the active container.",
        default: false
    )
    var forceRestart: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Launch \(\.$app)") {
            \.$jitMode
            \.$forceRestart
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let dialogMessage: String
        if app.isExitContainer {
            dialogMessage = await performExitContainerAction()
        } else {
            let targetRecord = try resolveContainerRecord(for: app)
            dialogMessage = try await performContainerLaunchAction(
                record: targetRecord,
                overrideEnableJIT: jitMode.overrideValue,
                forceRestart: forceRestart
            )
        }
        return .result(dialog: "\(dialogMessage)")
    }

    private func resolveContainerRecord(for entity: ContainerAppEntity) throws -> ContainerAppRecord {
        let records = ContainerShortcutCatalog.loadContainerApps()
        if let uuid = entity.appUUID,
           let byID = records.first(where: { $0.id == uuid }) {
            return byID
        }
        if let byBundle = records.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(entity.bundleIdentifier) == .orderedSame
        }) {
            return byBundle
        }
        throw SideCoveShortcutError.containerAppNotFound(entity.name)
    }
}

// MARK: - Shared Container Launch & Exit Helpers

@MainActor
private func performExitContainerAction() -> String {
    PendingShortcutActionStore.clear()
    ContainerCrashGuard.clearPendingLaunch()

    if ContainerRuntimeHooks.isActive {
        ContainerShortcutCatalog.scheduleHostRelaunch()
        return "Exiting container and opening SideCove."
    }

    SideCoveAppServices.shared.containerStore.clearPendingLaunch()
    return "SideCove is open."
}

@MainActor
private func performContainerLaunchAction(
    record: ContainerAppRecord,
    overrideEnableJIT: Bool?,
    forceRestart: Bool
) async throws -> String {
    // Path 1: A container guest app is currently running inside SideCove's process.
    if ContainerRuntimeHooks.isActive {
        let activeAppID = ContainerRuntimeHooks.activeContext?.app.id
        if activeAppID == record.id && !forceRestart && overrideEnableJIT == nil {
            return "\(record.displayName) is already open."
        }

        // Fast 1-hop switch: if target app is already patched & signed on disk, arm its
        // launch ticket directly and relaunch so the previous guest quits and the new app boots immediately.
        if ContainerShortcutCatalog.isReadyForDirectColdBoot(record) {
            let ticket = try ContainerShortcutCatalog.makeDirectLaunchTicket(
                for: record,
                overrideEnableJIT: overrideEnableJIT
            )
            PendingShortcutActionStore.clear()
            ContainerCrashGuard.armNextLaunch(ticket)
            ContainerShortcutCatalog.scheduleHostRelaunch()
            return "Switching to \(record.displayName)."
        }

        // Target needs first-time patching or JIT-less signing: hand off to a clean boot of
        // the main SideCove app, which immediately prepares and launches it.
        PendingShortcutActionStore.save(
            .launchContainerApp(appID: record.id, overrideEnableJIT: overrideEnableJIT)
        )
        ContainerCrashGuard.clearPendingLaunch()
        ContainerShortcutCatalog.scheduleHostRelaunch()
        return "Preparing \(record.displayName) in SideCove…"
    }

    // Path 2: Main SideCove app is running. Prepare launch using full ContainerStore pipeline.
    let services = SideCoveAppServices.shared
    let containerStore = services.containerStore
    let signingStore = services.signingStore
    let pairingStore = services.pairingStore
    let tunnelVPNMonitor = services.tunnelVPNMonitor
    let jitCoordinator = services.jitCoordinator

    if !containerStore.apps.contains(where: { $0.id == record.id }) {
        await containerStore.refreshLibrary()
    }

    guard let liveApp = containerStore.apps.first(where: { $0.id == record.id })
            ?? containerStore.app(forBundleIdentifier: record.bundleIdentifier) else {
        throw SideCoveShortcutError.containerAppNotFound(record.displayName)
    }

    let wantsJIT = overrideEnableJIT
        ?? (liveApp.configuration.enableJITOnLaunch || liveApp.configuration.signingMode == .jitBypass)
    if wantsJIT {
        if !pairingStore.isPaired {
            throw SideCoveShortcutError.jitUnavailable(JITError.missingPairingFile.localizedDescription)
        }
        #if !targetEnvironment(simulator)
        if !JITProcessSecurity.currentProcessHasGetTaskAllow() {
            throw SideCoveShortcutError.jitUnavailable(JITError.missingGetTaskAllow.localizedDescription)
        }
        #endif
    }

    let prepared = try await containerStore.prepareLaunch(
        appID: liveApp.id,
        signingStore: signingStore,
        pairingStore: pairingStore,
        tunnelVPNMonitor: tunnelVPNMonitor,
        jitCoordinator: jitCoordinator,
        overrideEnableJIT: overrideEnableJIT
    )

    PendingShortcutActionStore.clear()
    ContainerCrashGuard.armNextLaunch(prepared.ticket)
    containerStore.pendingLaunchTicket = prepared.ticket
    UserDefaults.standard.synchronize()

    ContainerShortcutCatalog.scheduleHostRelaunch()
    return "Launching \(liveApp.displayName)."
}

// MARK: - Exit Container Intent

struct ExitContainerIntent: AppIntent {
    static let title: LocalizedStringResource = "Exit Container"
    static let description = IntentDescription(
        "Instantly quits the currently running container app and launches the main SideCove app.",
        categoryName: "Container"
    )
    static let supportedModes: IntentModes = .foreground(.immediate)

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await performExitContainerAction()
        return .result(dialog: "\(message)")
    }
}

// MARK: - Export Container App Icon Intent

struct ExportContainerAppIconIntent: AppIntent {
    static let title: LocalizedStringResource = "Export Container App Icon"
    static let description = IntentDescription(
        "Exports a 1024×1024 Light, Dark, or Clear icon PNG for a containerized app or SideCove for use on your Home Screen.",
        categoryName: "Container"
    )
    static let supportedModes: IntentModes = .background

    @Parameter(
        title: "App",
        description: "Choose a containerized app, or SideCove (Exit Container) to export SideCove's own icon.",
        requestValueDialog: "Which app icon would you like to export?"
    )
    var app: ContainerAppEntity

    @Parameter(
        title: "Style",
        description: "Choose Light, Dark, or Clear (Liquid Glass) Home Screen icon appearance.",
        default: .light
    )
    var style: ShortcutIconAppearance

    static var parameterSummary: some ParameterSummary {
        Summary("Export \(\.$style) icon for \(\.$app)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        let target: ShortcutIconTarget
        if app.isExitContainer {
            target = .sideCoveHost
        } else {
            let records = ContainerShortcutCatalog.loadContainerApps()
            guard let record = (app.appUUID.flatMap { id in records.first(where: { $0.id == id }) })
                    ?? records.first(where: {
                        $0.bundleIdentifier.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame
                    }) else {
                throw SideCoveShortcutError.containerAppNotFound(app.name)
            }
            target = .containerApp(record)
        }

        let selectedStyle = style
        let (pngData, filename) = try await Task.detached(priority: .userInitiated) {
            let data = try ShortcutIconExporter.exportPNGData(for: target, appearance: selectedStyle)
            let name = ShortcutIconExporter.suggestedFilename(for: target, appearance: selectedStyle)
            return (data, name)
        }.value

        let file = IntentFile(data: pngData, filename: filename, type: .png)
        return .result(
            value: file,
            dialog: "Exported \(selectedStyle.displayName) icon for \(target.displayName)."
        )
    }
}

// MARK: - Refresh All Apps Intent

struct RefreshAllAppsIntent: LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "Refresh All Apps"
    static let description = IntentDescription(
        "Refreshes provisioning profiles and signatures for all eligible sideloaded apps in SideCove.",
        categoryName: "Apps"
    )
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard !ContainerRuntimeHooks.isActive else {
            throw SideCoveShortcutError.containerGuestActive(actionDescription: "refresh your sideloaded apps")
        }

        // If cellular-only manual Airplane Mode handoff is required while running in background,
        // transition to foreground if permitted so the user can toggle Airplane Mode cleanly.
        let needsForegroundPrompt = await MainActor.run { () -> Bool in
            let monitor = SideCoveAppServices.shared.tunnelVPNMonitor
            monitor.refresh()
            return monitor.isCellularOnly && monitor.cellularHandoffMode == .manualPrompt
        }
        if needsForegroundPrompt && systemContext.currentMode == .background {
            if systemContext.currentMode.canContinueInForeground {
                try await continueInForeground()
            } else {
                throw SideCoveShortcutError.cellularManualPromptUnavailable
            }
        }

        let summary = try await performBackgroundTask {
            self.progress.totalUnitCount = 100
            self.progress.completedUnitCount = 2
            self.progress.localizedDescription = "Refreshing Sideloaded Apps"
            self.progress.localizedAdditionalDescription = "Preparing apps…"

            let outcome = try await Self.executeRefresh { active in
                let total = max(1, active.batchTotal ?? 1)
                let index = max(1, min(active.batchIndex ?? 1, total))
                let subProgress = active.stage.progress ?? 0.35
                let overallFraction = (Double(index - 1) + subProgress) / Double(total)
                self.progress.completedUnitCount = max(
                    self.progress.completedUnitCount,
                    min(98, Int64((overallFraction * 100.0).rounded()))
                )
                self.progress.localizedAdditionalDescription = "\(active.appName): \(active.stage.shortStatus)"
            }

            self.progress.completedUnitCount = 100
            self.progress.localizedAdditionalDescription = "Finished"

            if outcome.failures.isEmpty {
                return outcome.succeededCount == 1
                    ? "Refreshed 1 app signature."
                    : "Refreshed all \(outcome.succeededCount) app signatures."
            } else {
                let failedNames = outcome.failures.map(\.appName).joined(separator: ", ")
                return "Refreshed \(outcome.succeededCount) of \(outcome.totalEligible) apps. Failed: \(failedNames)."
            }
        } onCancel: { _ in
            Task { @MainActor in
                SideCoveAppServices.shared.installCoordinator.cancelActiveRefresh()
            }
        }

        return .result(dialog: "\(summary)")
    }

    @MainActor
    private static func executeRefresh(
        onProgress: @escaping @MainActor (ActiveAppRefresh) -> Void
    ) async throws -> RefreshAllAppsOutcome {
        let services = SideCoveAppServices.shared
        let displayedApps = services.signingStore.allDisplayedApps
        return try await services.installCoordinator.refreshAllAppsForShortcut(
            apps: displayedApps,
            signingStore: services.signingStore,
            pairingStore: services.pairingStore,
            tunnelMonitor: services.tunnelVPNMonitor,
            onProgress: onProgress
        )
    }
}

// MARK: - JIT App Entity & Query

/// Represents an app eligible for JIT activation — either a debuggable sideloaded app
/// or a containerized app installed inside SideCove.
nonisolated struct JITAppEntity: AppEntity, Identifiable, Hashable, Sendable {
    static let containerPrefix = "container:"

    let id: String
    let name: String
    let bundleIdentifier: String
    let isContainerApp: Bool

    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "App",
        numericFormat: "\(placeholder: .int) Apps"
    )

    static let defaultQuery = JITAppEntityQuery()

    var containerAppUUID: UUID? {
        guard isContainerApp, id.hasPrefix(Self.containerPrefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(Self.containerPrefix.count)))
    }

    var displayRepresentation: DisplayRepresentation {
        let iconImage: DisplayRepresentation.Image
        if let uuid = containerAppUUID,
           let iconURL = ContainerStorage.iconFileURL(for: uuid),
           let data = try? Data(contentsOf: iconURL),
           !data.isEmpty {
            iconImage = .init(data: data)
        } else if !isContainerApp,
                  let data = JITAppShortcutCache.iconData(for: bundleIdentifier),
                  !data.isEmpty {
            iconImage = .init(data: data)
        } else {
            iconImage = .init(systemName: isContainerApp ? "shippingbox.fill" : "bolt.circle.fill")
        }

        let subtitle: LocalizedStringResource = isContainerApp
            ? "Container • \(bundleIdentifier)"
            : "\(bundleIdentifier)"

        return DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle,
            image: iconImage
        )
    }
}

nonisolated struct JITAppEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    func allEntities() async throws -> [JITAppEntity] {
        var entitiesByID: [String: JITAppEntity] = [:]
        var seenExternalBundles = Set<String>()
        let hostBundleID = ContainerShortcutCatalog.hostBundleIdentifier.lowercased()

        func addExternal(bundleID: String, name: String) {
            let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, trimmedID.lowercased() != hostBundleID else { return }
            let key = trimmedID.lowercased()
            guard !seenExternalBundles.contains(key) else { return }
            seenExternalBundles.insert(key)
            entitiesByID[trimmedID] = JITAppEntity(
                id: trimmedID,
                name: name.isEmpty ? trimmedID : name,
                bundleIdentifier: trimmedID,
                isContainerApp: false
            )
        }

        // 1. Live debuggable apps & sideloaded apps when in host mode
        if !ContainerRuntimeHooks.isActive {
            let hostResults: (debuggable: [(String, String)], installed: [(String, String)]) = await MainActor.run {
                let services = SideCoveAppServices.shared
                let debuggable = services.jitCoordinator.debuggableApps.map { ($0.bundleIdentifier, $0.displayName) }
                let installed = services.signingStore.installedApps
                    .filter { !$0.isHostApp }
                    .map { ($0.bundleIdentifier, $0.name) }
                return (debuggable, installed)
            }
            for (bundleID, name) in hostResults.debuggable {
                addExternal(bundleID: bundleID, name: name)
            }

            // If no live debuggable apps have been fetched yet this session and VPN + pairing are ready,
            // do a fast background lookup (icons skipped) so freshly sideloaded apps appear immediately.
            if hostResults.debuggable.isEmpty {
                let fetched = await fetchQuickDebuggableAppsIfConnected()
                for app in fetched {
                    addExternal(bundleID: app.bundleIdentifier, name: app.displayName)
                }
            }

            for (bundleID, name) in hostResults.installed {
                addExternal(bundleID: bundleID, name: name)
            }
        }

        // 2. Persisted JIT app cache (works even when VPN is off or a container guest is running)
        for cached in JITAppShortcutCache.load() {
            addExternal(bundleID: cached.bundleIdentifier, name: cached.displayName)
        }

        // 3. Containerized apps (allows "Enable JIT for (app)" to launch container apps with JIT too)
        for containerApp in ContainerShortcutCatalog.loadContainerApps() {
            let id = "\(JITAppEntity.containerPrefix)\(containerApp.id.uuidString)"
            entitiesByID[id] = JITAppEntity(
                id: id,
                name: containerApp.displayName,
                bundleIdentifier: containerApp.bundleIdentifier,
                isContainerApp: true
            )
        }

        return entitiesByID.values.sorted { lhs, rhs in
            if lhs.isContainerApp != rhs.isContainerApp {
                return !lhs.isContainerApp
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    func entities(for identifiers: [String]) async throws -> [JITAppEntity] {
        let all = try await allEntities()
        let lookup = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return identifiers.compactMap { identifier in
            if let existing = lookup[identifier] {
                return existing
            }
            if !identifier.hasPrefix(JITAppEntity.containerPrefix) && !identifier.isEmpty {
                return JITAppEntity(
                    id: identifier,
                    name: identifier,
                    bundleIdentifier: identifier,
                    isContainerApp: false
                )
            }
            return nil
        }
    }

    func entities(matching string: String) async throws -> [JITAppEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = try await allEntities()
        guard !query.isEmpty else { return all }
        return all.filter { entity in
            entity.name.localizedCaseInsensitiveContains(query)
                || entity.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }
    }

    func suggestedEntities() async throws -> [JITAppEntity] {
        try await allEntities()
    }

    private func fetchQuickDebuggableAppsIfConnected() async -> [JITDebuggableApp] {
        let connectionInfo: (pairing: JITPairingSource, config: JITEndpointConfiguration)? = await MainActor.run {
            let services = SideCoveAppServices.shared
            services.tunnelVPNMonitor.refresh()
            guard services.tunnelVPNMonitor.status.hasAnyTunnelInterface,
                  let pairing = try? services.jitCoordinator.pairingSource(from: services.pairingStore) else {
                return nil
            }
            let config = services.jitCoordinator.endpointConfiguration(
                tunnelVPNMonitor: services.tunnelVPNMonitor,
                pairingStore: services.pairingStore
            )
            return (pairing, config)
        }

        guard let connectionInfo else { return [] }

        return await Task.detached(priority: .userInitiated) {
            let apps = (try? JITDebugSession.fetchDebuggableApps(
                pairingSource: connectionInfo.pairing,
                configuration: connectionInfo.config,
                includeIcons: false
            )) ?? []
            if !apps.isEmpty {
                let ownBundleID = ContainerShortcutCatalog.hostBundleIdentifier
                let filtered = apps.filter { $0.bundleIdentifier != ownBundleID }
                JITAppShortcutCache.save(apps: filtered)
                return filtered
            }
            return []
        }.value
    }
}

// MARK: - Enable JIT Intent

struct EnableJITIntent: LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "Enable JIT"
    static let description = IntentDescription(
        "Enables JIT compilation for the selected sideloaded or containerized app.",
        categoryName: "JIT"
    )
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Parameter(
        title: "App",
        description: "Choose the app to launch and enable JIT for.",
        requestValueDialog: "Which app would you like to enable JIT for?"
    )
    var app: JITAppEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Enable JIT for \(\.$app)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Containerized app selected: launch it with JIT enabled.
        if app.isContainerApp {
            if systemContext.currentMode == .background && systemContext.currentMode.canContinueInForeground {
                try await continueInForeground()
            }

            let records = ContainerShortcutCatalog.loadContainerApps()
            guard let record = (app.containerAppUUID.flatMap { id in records.first(where: { $0.id == id }) })
                    ?? records.first(where: {
                        $0.bundleIdentifier.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame
                    }) else {
                throw SideCoveShortcutError.containerAppNotFound(app.name)
            }

            let message = try await performContainerLaunchAction(
                record: record,
                overrideEnableJIT: true,
                forceRestart: true
            )
            return .result(dialog: "\(message)")
        }

        // External sideloaded app selected: requires clean host SideCove process.
        guard !ContainerRuntimeHooks.isActive else {
            throw SideCoveShortcutError.containerGuestActive(
                actionDescription: "enable JIT for \(app.name)"
            )
        }

        // On TXM devices using silent-audio keep-alive, briefly foregrounding ensures
        // AVAudioSession activates reliably before debugserver launches the target app to foreground.
        let prefersForegroundForTXM = await MainActor.run { () -> Bool in
            let coordinator = SideCoveAppServices.shared.jitCoordinator
            return coordinator.effectiveUsesTXMScript && coordinator.keepAliveAudioEnabled
        }
        if prefersForegroundForTXM && systemContext.currentMode == .background && systemContext.currentMode.canContinueInForeground {
            try? await continueInForeground()
        }

        let targetBundleID = app.bundleIdentifier
        let targetName = app.name

        let result = try await performBackgroundTask {
            self.progress.totalUnitCount = 100
            self.progress.completedUnitCount = 10
            self.progress.localizedDescription = "Enabling JIT for \(targetName)"
            self.progress.localizedAdditionalDescription = "Connecting to device…"

            let activation = try await Self.executeEnableJIT(
                bundleID: targetBundleID,
                displayName: targetName
            ) { stage in
                let (percent, label) = Self.progressInfo(for: stage)
                self.progress.completedUnitCount = max(self.progress.completedUnitCount, percent)
                self.progress.localizedAdditionalDescription = label
            }

            self.progress.completedUnitCount = 100
            self.progress.localizedAdditionalDescription = "JIT Active"
            return activation
        } onCancel: { _ in
            Task { @MainActor in
                SideCoveAppServices.shared.jitCoordinator.stopActiveSession()
            }
        }

        return .result(dialog: "JIT enabled for \(result.targetName) (PID \(result.pid)).")
    }

    @MainActor
    private static func executeEnableJIT(
        bundleID: String,
        displayName: String,
        onStage: @escaping @MainActor (JITExecutionStage) -> Void
    ) async throws -> JITShortcutActivationResult {
        let services = SideCoveAppServices.shared
        return try await services.jitCoordinator.enableJITForShortcut(
            bundleID: bundleID,
            displayName: displayName,
            tunnelVPNMonitor: services.tunnelVPNMonitor,
            pairingStore: services.pairingStore,
            onStage: onStage
        )
    }

    private static func progressInfo(for stage: JITExecutionStage) -> (Int64, String) {
        switch stage {
        case .resolvingEndpoint:
            return (15, "Resolving endpoint…")
        case .checkingDDI:
            return (25, "Checking Developer Disk Image…")
        case .downloadingDDI(let fraction, let detail):
            return (Int64(25 + (fraction * 25)), detail)
        case .mountingDDI(let fraction, let detail):
            return (Int64(50 + (fraction * 15)), detail)
        case .launchingTarget:
            return (70, "Launching app…")
        case .connectingDebugProxy:
            return (82, "Attaching debugger…")
        case .attached:
            return (92, "Debugger attached…")
        case .runningScript, .completed:
            return (100, "JIT active")
        case .cancelled:
            return (100, "Cancelled")
        }
    }
}

// MARK: - App Shortcuts Provider

nonisolated struct SideCoveAppShortcutsProvider: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .purple }

    /// Convenience wrapper so other modules/files can refresh App Shortcuts parameters
    /// without importing `AppIntents`.
    static func refreshRegisteredParameters() {
        updateAppShortcutParameters()
    }

    @AppShortcutsBuilder
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshAllAppsIntent(),
            phrases: [
                "Refresh all apps in \(.applicationName)",
                "Refresh sideloaded apps in \(.applicationName)",
                "Update app signatures in \(.applicationName)"
            ],
            shortTitle: "Refresh All Apps",
            systemImageName: "arrow.clockwise.circle.fill"
        )

        AppShortcut(
            intent: LaunchContainerAppIntent(),
            phrases: [
                "Launch \(\.$app) in \(.applicationName)",
                "Open \(\.$app) in \(.applicationName)",
                "Switch container to \(\.$app) in \(.applicationName)"
            ],
            shortTitle: "Launch Container App",
            systemImageName: "shippingbox.fill"
        )

        AppShortcut(
            intent: ExitContainerIntent(),
            phrases: [
                "Exit container in \(.applicationName)",
                "Return to \(.applicationName)",
                "Open main \(.applicationName)"
            ],
            shortTitle: "Exit Container",
            systemImageName: "arrow.uturn.backward.circle.fill"
        )

        AppShortcut(
            intent: EnableJITIntent(),
            phrases: [
                "Enable JIT for \(\.$app) in \(.applicationName)",
                "Run \(\.$app) with JIT in \(.applicationName)",
                "Start JIT for \(\.$app) in \(.applicationName)"
            ],
            shortTitle: "Enable JIT",
            systemImageName: "bolt.circle.fill"
        )
    }
}
