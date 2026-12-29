//
//  JITCoordinator.swift
//  SideCove
//

import Foundation
import Observation
import SideCoveJITCore
import UIKit

/// Result returned to Apple Shortcuts once JIT has successfully attached/activated for a target app.
nonisolated struct JITShortcutActivationResult: Sendable {
    let pid: Int32
    let targetName: String
    let isLongLivedTXMSession: Bool
}

/// Snapshot of an active or recently finished Mode 1 (external app) JIT debugger session.
struct JITActiveSession: Identifiable, Equatable {
    let id: UUID
    let targetName: String
    let bundleID: String?
    var pid: Int32?
    let scriptName: String
    var stage: JITExecutionStage
    let startedAt: Date
    var logs: [String]
    var isRunning: Bool
}

/// Coordinates Mode 1 external JIT debugging, DDI preparation, custom script management,
/// and incoming `stikdebug://`, `stikjit://`, and `sidecove://` JIT request URLs.
@Observable
@MainActor
final class JITCoordinator {
    static let universalScriptID = "universal.js"
    static let legacyScriptID = "legacy.js"

    private enum DefaultsKeys {
        static let defaultScript = "SideCove.JIT.defaultScript"
        static let txmOverride = "SideCove.JIT.txmOverride"
        static let confirmExternalRequests = "SideCove.JIT.confirmExternalRequests"
        static let keepAliveAudioEnabled = "SideCove.JIT.keepAliveAudioEnabled"
        static let perAppScriptOverrides = "SideCove.JIT.perAppScriptOverrides"
    }

    // MARK: - Observable State

    private(set) var txmStatus: TXMStatus = .unknown
    private(set) var ddiStatus: DDIMountStatus = .unknown
    private(set) var debuggableApps: [JITDebuggableApp] = []
    private(set) var isLoadingApps: Bool = false
    private(set) var runningProcesses: [JITRunningProcess] = []
    private(set) var isLoadingProcesses: Bool = false
    private(set) var activeSession: JITActiveSession?
    private(set) var customScriptNames: [String] = []
    private(set) var isBusyWithDDI: Bool = false

    var pendingExternalSignal: JITRequestSignal?
    var shouldSwitchToJITTab: Bool = false
    var lastStatusMessage: String?
    var lastErrorMessage: String?

    var defaultScriptID: String {
        didSet {
            if !inMemory {
                UserDefaults.standard.set(defaultScriptID, forKey: DefaultsKeys.defaultScript)
            }
        }
    }

    var txmOverride: TXMOverrideMode {
        didSet {
            if !inMemory {
                UserDefaults.standard.set(txmOverride.rawValue, forKey: DefaultsKeys.txmOverride)
            }
        }
    }

    var confirmExternalRequests: Bool {
        didSet {
            if !inMemory {
                UserDefaults.standard.set(confirmExternalRequests, forKey: DefaultsKeys.confirmExternalRequests)
            }
        }
    }

    var keepAliveAudioEnabled: Bool {
        didSet {
            if !inMemory {
                UserDefaults.standard.set(keepAliveAudioEnabled, forKey: DefaultsKeys.keepAliveAudioEnabled)
            }
        }
    }

    private(set) var perAppScriptOverrides: [String: String] = [:] {
        didSet {
            if !inMemory {
                UserDefaults.standard.set(perAppScriptOverrides, forKey: DefaultsKeys.perAppScriptOverrides)
            }
        }
    }

    // MARK: - Private Infrastructure

    private let inMemory: Bool
    private let workerQueue = DispatchQueue(
        label: "com.bertonicsoftwares.SideCove.jitWorker",
        qos: .userInitiated
    )
    private let keepAliveController = JITKeepAliveController()
    private var activeCancellationToken: JITSessionCancellationToken?
    @ObservationIgnored private var shortcutActivationWaiter: (
        sessionID: UUID,
        targetName: String,
        continuation: CheckedContinuation<JITShortcutActivationResult, Error>,
        onStage: (@MainActor (JITExecutionStage) -> Void)?
    )?

    // MARK: - Init

    init(inMemory: Bool = false) {
        self.inMemory = inMemory
        self.txmStatus = TXMDetector.detectStatus()

        if inMemory {
            self.defaultScriptID = Self.universalScriptID
            self.txmOverride = .automatic
            self.confirmExternalRequests = true
            self.keepAliveAudioEnabled = true
            self.perAppScriptOverrides = [:]
            self.ddiStatus = .notMounted(method: .currentLocalOS)
            return
        }

        let defaults = UserDefaults.standard
        let savedScript = defaults.string(forKey: DefaultsKeys.defaultScript)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.defaultScriptID = (savedScript?.isEmpty == false ? savedScript : nil) ?? Self.universalScriptID

        if let rawOverride = defaults.string(forKey: DefaultsKeys.txmOverride),
           let parsed = TXMOverrideMode(rawValue: rawOverride) {
            self.txmOverride = parsed
        } else {
            self.txmOverride = .automatic
        }

        if defaults.object(forKey: DefaultsKeys.confirmExternalRequests) != nil {
            self.confirmExternalRequests = defaults.bool(forKey: DefaultsKeys.confirmExternalRequests)
        } else {
            self.confirmExternalRequests = true
        }

        if defaults.object(forKey: DefaultsKeys.keepAliveAudioEnabled) != nil {
            self.keepAliveAudioEnabled = defaults.bool(forKey: DefaultsKeys.keepAliveAudioEnabled)
        } else {
            self.keepAliveAudioEnabled = true
        }

        if let savedOverrides = defaults.dictionary(forKey: DefaultsKeys.perAppScriptOverrides) as? [String: String] {
            self.perAppScriptOverrides = savedOverrides
        } else {
            self.perAppScriptOverrides = [:]
        }

        reloadCustomScripts()
    }

    // MARK: - Derived Helpers

    var availableScriptIDs: [String] {
        [Self.universalScriptID, Self.legacyScriptID] + customScriptNames
    }

    var effectiveUsesTXMScript: Bool {
        TXMDetector.shouldUseTXMScript(override: txmOverride)
    }

    var hostHasGetTaskAllow: Bool {
        JITProcessSecurity.currentProcessHasGetTaskAllow()
    }

    static func ddiCachePaths() -> DDICachePaths {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        let root = base
            .appendingPathComponent("SideCove", isDirectory: true)
            .appendingPathComponent("DDI", isDirectory: true)
        return DDICachePaths(rootDirectory: root)
    }

    static func customScriptsDirectoryURL() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("SideCove", isDirectory: true)
            .appendingPathComponent("JITScripts", isDirectory: true)
    }

    func endpointConfiguration(
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) -> JITEndpointConfiguration {
        let host = tunnelVPNMonitor.peerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return JITEndpointConfiguration(
            deviceAddress: host.isEmpty ? JITEndpointConfiguration.defaultDeviceAddress : host,
            rsdPort: tunnelVPNMonitor.peerPort,
            automaticallyDiscoverRSDPort: true,
            hostName: pairingStore.effectiveHostName,
            connectionTimeoutSeconds: 5.0
        )
    }

    func pairingSource(from pairingStore: RPPairingStore) throws -> JITPairingSource {
        if let url = pairingStore.pairingFileURL {
            return .fileURL(url)
        }
        if let pairingFile = pairingStore.record?.pairingFile,
           let xmlData = try? pairingFile.toXMLPlistData() {
            return .plistData(xmlData)
        }
        throw JITError.missingPairingFile
    }

    // MARK: - Script Management

    func reloadCustomScripts() {
        guard !inMemory else { return }
        let dir = Self.customScriptsDirectoryURL()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            customScriptNames = []
            return
        }
        customScriptNames = entries
            .filter { $0.pathExtension.lowercased() == "js" }
            .map(\.lastPathComponent)
            .filter {
                $0.caseInsensitiveCompare(Self.universalScriptID) != .orderedSame
                    && $0.caseInsensitiveCompare(Self.legacyScriptID) != .orderedSame
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    @discardableResult
    func importCustomScript(from url: URL) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        guard data.count <= JITRequestSignal.maxExternalScriptBytes else {
            throw JITError.invalidScript("Script exceeds the 512 KiB size limit.")
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JITError.invalidScript("Selected script is not valid UTF-8 text.")
        }

        var filename = url.lastPathComponent
        if !filename.lowercased().hasSuffix(".js") {
            filename += ".js"
        }
        if filename.caseInsensitiveCompare(Self.universalScriptID) == .orderedSame
            || filename.caseInsensitiveCompare(Self.legacyScriptID) == .orderedSame {
            filename = "custom-\(filename)"
        }

        let dir = Self.customScriptsDirectoryURL()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destination = dir.appendingPathComponent(filename, isDirectory: false)
        try text.write(to: destination, atomically: true, encoding: .utf8)

        reloadCustomScripts()
        lastStatusMessage = "Imported script \(filename)."
        return filename
    }

    func deleteCustomScript(named name: String) {
        let dir = Self.customScriptsDirectoryURL()
        let file = dir.appendingPathComponent(name, isDirectory: false)
        try? FileManager.default.removeItem(at: file)

        if defaultScriptID == name {
            defaultScriptID = Self.universalScriptID
        }
        for (bundleID, assigned) in perAppScriptOverrides where assigned == name {
            perAppScriptOverrides.removeValue(forKey: bundleID)
        }
        reloadCustomScripts()
    }

    func setScriptOverride(_ scriptID: String?, forBundleID bundleID: String) {
        if let scriptID, !scriptID.isEmpty {
            perAppScriptOverrides[bundleID] = scriptID
        } else {
            perAppScriptOverrides.removeValue(forKey: bundleID)
        }
    }

    func assignedScriptID(forBundleID bundleID: String) -> String? {
        perAppScriptOverrides[bundleID]
    }

    func resolveScriptSelection(
        bundleID: String? = nil,
        explicitName: String? = nil,
        explicitData: Data? = nil
    ) -> JITScriptSelection {
        if let explicitData,
           let source = String(data: explicitData, encoding: .utf8),
           !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .customSource(name: explicitName ?? "external-script.js", source: source)
        }

        let candidateName = explicitName
            ?? bundleID.flatMap { perAppScriptOverrides[$0] }
            ?? defaultScriptID

        return selectionForScriptID(candidateName)
    }

    func selectionForScriptID(_ identifier: String) -> JITScriptSelection {
        if let bundled = JITScriptSelection.fromBundledName(identifier) {
            return bundled
        }

        let dir = Self.customScriptsDirectoryURL()
        let directURL = dir.appendingPathComponent(identifier, isDirectory: false)
        let withExtURL = identifier.lowercased().hasSuffix(".js")
            ? directURL
            : dir.appendingPathComponent(identifier + ".js", isDirectory: false)

        for candidate in [directURL, withExtURL] {
            if let text = try? String(contentsOf: candidate, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .customSource(name: candidate.lastPathComponent, source: text)
            }
        }

        return .universal
    }

    // MARK: - DDI Operations

    func refreshDDIStatus(
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemory else { return }
        guard !isBusyWithDDI else { return }

        let pairing: JITPairingSource
        do {
            pairing = try pairingSource(from: pairingStore)
        } catch {
            ddiStatus = .unreachable("Pair this device in Settings → Remote Pairing first.")
            return
        }

        let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
        ddiStatus = .checking

        let result: Result<(isMounted: Bool, variant: DDIImageVariant), Error> = await runBlocking {
            try DDIManager.checkMountStatus(pairingSource: pairing, configuration: config)
        }

        switch result {
        case .success(let info):
            ddiStatus = info.isMounted
                ? .mounted(method: info.variant.method)
                : .notMounted(method: info.variant.method)
        case .failure(let error):
            ddiStatus = .unreachable(error.localizedDescription)
        }
    }

    func prepareDDI(
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemory, !isBusyWithDDI else { return }

        let pairing: JITPairingSource
        do {
            pairing = try pairingSource(from: pairingStore)
        } catch {
            lastErrorMessage = error.localizedDescription
            ddiStatus = .failed(error.localizedDescription)
            return
        }

        let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
        let cachePaths = Self.ddiCachePaths()
        isBusyWithDDI = true
        lastErrorMessage = nil
        ddiStatus = .checking

        let result: Result<DDIImageVariant, Error> = await runBlocking { [weak self] in
            try DDIManager.ensureMounted(
                pairingSource: pairing,
                configuration: config,
                cachePaths: cachePaths,
                onStage: { stage in
                    Task { @MainActor [weak self] in
                        self?.applyDDIMountStage(stage)
                    }
                }
            )
        }

        isBusyWithDDI = false
        switch result {
        case .success(let variant):
            ddiStatus = .mounted(method: variant.method)
            lastStatusMessage = "\(variant.method.displayName) is mounted and ready."
        case .failure(let error):
            ddiStatus = .failed(error.localizedDescription)
            lastErrorMessage = error.localizedDescription
        }
    }

    func resetDDICache() {
        do {
            try DDIManager.resetCache(at: Self.ddiCachePaths())
            lastStatusMessage = "Cleared cached Developer Disk Image files."
        } catch {
            lastErrorMessage = "Could not clear DDI cache: \(error.localizedDescription)"
        }
    }

    // MARK: - Target App & Process Discovery

    func refreshDebuggableApps(
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemory, !isLoadingApps else { return }

        let pairing: JITPairingSource
        do {
            pairing = try pairingSource(from: pairingStore)
        } catch {
            debuggableApps = []
            return
        }

        let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
        isLoadingApps = true

        let result: Result<[JITDebuggableApp], Error> = await runBlocking {
            try JITDebugSession.fetchDebuggableApps(
                pairingSource: pairing,
                configuration: config,
                includeIcons: true
            )
        }

        isLoadingApps = false
        switch result {
        case .success(let apps):
            let ownBundleID = Bundle.main.bundleIdentifier
            let filtered = apps.filter { $0.bundleIdentifier != ownBundleID }
            debuggableApps = filtered
            Task.detached(priority: .utility) {
                JITAppShortcutCache.save(apps: filtered)
            }
            SideCoveAppShortcutsProvider.refreshRegisteredParameters()
        case .failure(let error):
            lastErrorMessage = error.localizedDescription
        }
    }

    func refreshRunningProcesses(
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemory, !isLoadingProcesses else { return }

        let pairing: JITPairingSource
        do {
            pairing = try pairingSource(from: pairingStore)
        } catch {
            lastErrorMessage = error.localizedDescription
            return
        }

        let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
        isLoadingProcesses = true

        let result: Result<[JITRunningProcess], Error> = await runBlocking {
            try JITDebugSession.fetchRunningProcesses(
                pairingSource: pairing,
                configuration: config
            )
        }

        isLoadingProcesses = false
        switch result {
        case .success(let processes):
            runningProcesses = processes.sorted {
                $0.processName.localizedStandardCompare($1.processName) == .orderedAscending
            }
        case .failure(let error):
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Mode 1 External JIT Activation

    func enableJIT(
        for app: JITDebuggableApp,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore,
        scriptOverride: JITScriptSelection? = nil
    ) {
        let script = scriptOverride ?? resolveScriptSelection(bundleID: app.bundleIdentifier)
        startExternalJITSession(
            target: .bundleID(app.bundleIdentifier),
            displayName: app.displayName,
            bundleID: app.bundleIdentifier,
            initialPID: nil,
            script: script,
            tunnelVPNMonitor: tunnelVPNMonitor,
            pairingStore: pairingStore
        )
    }

    func enableJIT(
        pid: Int32,
        displayName: String? = nil,
        bundleID: String? = nil,
        scriptOverride: JITScriptSelection? = nil,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) {
        let script = scriptOverride ?? resolveScriptSelection(bundleID: bundleID)
        startExternalJITSession(
            target: .pid(pid, bundleID: bundleID),
            displayName: displayName ?? bundleID ?? "PID \(pid)",
            bundleID: bundleID,
            initialPID: pid,
            script: script,
            tunnelVPNMonitor: tunnelVPNMonitor,
            pairingStore: pairingStore
        )
    }

    /// Launches and attaches JIT for `bundleID` on behalf of the "Enable JIT" App Intent,
    /// suspending until JIT is active (attached/running TXM script or Pre-TXM completed)
    /// so long-lived TXM debugger sessions keep running in the background without blocking Shortcuts.
    func enableJITForShortcut(
        bundleID: String,
        displayName: String,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore,
        onStage: (@MainActor (JITExecutionStage) -> Void)? = nil
    ) async throws -> JITShortcutActivationResult {
        guard !inMemory else {
            throw JITError.cancelled
        }

        tunnelVPNMonitor.refresh()
        guard tunnelVPNMonitor.status.hasAnyTunnelInterface else {
            throw AppInstallError.vpnNotConnected
        }

        _ = try pairingSource(from: pairingStore)

        let script = resolveScriptSelection(bundleID: bundleID)

        if let existingWaiter = shortcutActivationWaiter {
            shortcutActivationWaiter = nil
            existingWaiter.continuation.resume(throwing: JITError.cancelled)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard let sessionID = startExternalJITSession(
                    target: .bundleID(bundleID),
                    displayName: displayName,
                    bundleID: bundleID,
                    initialPID: nil,
                    script: script,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                ) else {
                    continuation.resume(throwing: JITError.missingPairingFile)
                    return
                }

                shortcutActivationWaiter = (
                    sessionID: sessionID,
                    targetName: displayName,
                    continuation: continuation,
                    onStage: onStage
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stopActiveSession()
            }
        }
    }

    func stopActiveSession() {
        activeCancellationToken?.cancel()
        appendLog("Stopping active JIT session…")
    }

    func clearFinishedSession() {
        guard activeSession?.isRunning != true else { return }
        activeSession = nil
    }

    func launchAppWithoutJIT(
        bundleID: String,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemory else { return }
        do {
            let pairing = try pairingSource(from: pairingStore)
            let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
            let result: Result<Int32, Error> = await runBlocking {
                try JITDebugSession.launchApp(
                    bundleID: bundleID,
                    pairingSource: pairing,
                    configuration: config,
                    killExisting: false
                )
            }
            switch result {
            case .success(let pid):
                lastStatusMessage = "Launched \(bundleID) (PID \(pid))."
            case .failure(let error):
                lastErrorMessage = error.localizedDescription
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func killProcess(
        target: JITRequestSignal.KillTarget,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) async {
        guard !inMemory else { return }
        do {
            let pairing = try pairingSource(from: pairingStore)
            let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
            let result: Result<Void, Error> = await runBlocking {
                try JITDebugSession.killProcess(
                    target: target,
                    pairingSource: pairing,
                    configuration: config
                )
            }
            switch result {
            case .success:
                lastStatusMessage = "Terminated \(target.description)."
            case .failure(let error):
                lastErrorMessage = error.localizedDescription
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - External URL Signal Handling (stikdebug://, stikjit://, sidecove://)

    /// Returns `true` if `url` was recognized as a JIT / debugger command signal.
    @discardableResult
    func handleIncomingURL(
        _ url: URL,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) -> Bool {
        guard let signal = JITRequestSignal.parse(url: url) else {
            return false
        }

        shouldSwitchToJITTab = true
        lastErrorMessage = nil

        if confirmExternalRequests {
            pendingExternalSignal = signal
        } else {
            performExternalSignal(
                signal,
                tunnelVPNMonitor: tunnelVPNMonitor,
                pairingStore: pairingStore
            )
        }
        return true
    }

    func approvePendingExternalSignal(
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) {
        guard let signal = pendingExternalSignal else { return }
        pendingExternalSignal = nil
        performExternalSignal(
            signal,
            tunnelVPNMonitor: tunnelVPNMonitor,
            pairingStore: pairingStore
        )
    }

    func dismissPendingExternalSignal() {
        pendingExternalSignal = nil
    }

    func performExternalSignal(
        _ signal: JITRequestSignal,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) {
        switch signal {
        case .enableJIT(let payload):
            let script = resolveScriptSelection(
                bundleID: payload.bundleID,
                explicitName: payload.scriptName,
                explicitData: payload.scriptData
            )
            let matchedApp = payload.bundleID.flatMap { id in
                debuggableApps.first(where: { $0.bundleIdentifier == id })
            }
            let displayName = matchedApp?.displayName ?? payload.targetDescription

            if let pid = payload.pid {
                startExternalJITSession(
                    target: .pid(pid, bundleID: payload.bundleID),
                    displayName: displayName,
                    bundleID: payload.bundleID,
                    initialPID: pid,
                    script: script,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                )
            } else if let bundleID = payload.bundleID {
                startExternalJITSession(
                    target: .bundleID(bundleID),
                    displayName: displayName,
                    bundleID: bundleID,
                    initialPID: nil,
                    script: script,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                )
            }

        case .launchApp(_, let bundleID, _):
            Task {
                await launchAppWithoutJIT(
                    bundleID: bundleID,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                )
            }

        case .killProcess(_, let target, _):
            Task {
                await killProcess(
                    target: target,
                    tunnelVPNMonitor: tunnelVPNMonitor,
                    pairingStore: pairingStore
                )
            }
        }
    }

    // MARK: - Private Session Execution

    @discardableResult
    private func startExternalJITSession(
        target: JITTarget,
        displayName: String,
        bundleID: String?,
        initialPID: Int32?,
        script: JITScriptSelection,
        tunnelVPNMonitor: TunnelVPNMonitor,
        pairingStore: RPPairingStore
    ) -> UUID? {
        guard !inMemory else { return nil }

        // Cancel any previously running external debugger session so debugserver detaches cleanly.
        if let existingToken = activeCancellationToken {
            existingToken.cancel()
            activeCancellationToken = nil
        }

        let pairing: JITPairingSource
        do {
            pairing = try pairingSource(from: pairingStore)
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }

        let config = endpointConfiguration(tunnelVPNMonitor: tunnelVPNMonitor, pairingStore: pairingStore)
        let cachePaths = Self.ddiCachePaths()
        let overrideMode = txmOverride
        let shouldUseAudioKeepAlive = keepAliveAudioEnabled
        let sessionID = UUID()
        let cancellation = JITSessionCancellationToken()
        activeCancellationToken = cancellation

        lastErrorMessage = nil
        lastStatusMessage = nil
        activeSession = JITActiveSession(
            id: sessionID,
            targetName: displayName,
            bundleID: bundleID,
            pid: initialPID,
            scriptName: TXMDetector.shouldUseTXMScript(override: overrideMode)
                ? script.displayName
                : "Pre-TXM Attach & Detach",
            stage: .resolvingEndpoint,
            startedAt: Date(),
            logs: ["Starting JIT session for \(displayName)…"],
            isRunning: true
        )

        keepAliveController.start(useSilentAudio: shouldUseAudioKeepAlive)

        workerQueue.async { [weak self] in
            do {
                let result = try JITDebugSession.enableJIT(
                    target: target,
                    pairingSource: pairing,
                    configuration: config,
                    ddiCachePaths: cachePaths,
                    script: script,
                    txmOverride: overrideMode,
                    enableHeartbeat: true,
                    cancellation: cancellation,
                    onStage: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            self?.handleSessionStage(stage, sessionID: sessionID)
                        }
                    },
                    onLog: { [weak self] line in
                        Task { @MainActor [weak self] in
                            self?.appendLog(line, sessionID: sessionID)
                        }
                    }
                )

                Task { @MainActor [weak self] in
                    self?.finishSession(sessionID: sessionID, result: .success(result))
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.finishSession(sessionID: sessionID, result: .failure(error))
                }
            }
        }
        return sessionID
    }

    private func handleSessionStage(_ stage: JITExecutionStage, sessionID: UUID) {
        applyDDIMountStage(stage)
        guard activeSession?.id == sessionID else { return }
        activeSession?.stage = stage

        switch stage {
        case .attached(let pid, _), .runningScript(_, let pid), .completed(let pid, _):
            activeSession?.pid = pid
        case .cancelled(let pid):
            if let pid {
                activeSession?.pid = pid
            }
        default:
            break
        }

        if let waiter = shortcutActivationWaiter, waiter.sessionID == sessionID {
            waiter.onStage?(stage)
            switch stage {
            case .runningScript(_, let pid):
                shortcutActivationWaiter = nil
                waiter.continuation.resume(
                    returning: JITShortcutActivationResult(
                        pid: pid,
                        targetName: waiter.targetName,
                        isLongLivedTXMSession: true
                    )
                )
            case .completed(let pid, _):
                shortcutActivationWaiter = nil
                waiter.continuation.resume(
                    returning: JITShortcutActivationResult(
                        pid: pid,
                        targetName: waiter.targetName,
                        isLongLivedTXMSession: false
                    )
                )
            default:
                break
            }
        }
    }

    private func applyDDIMountStage(_ stage: JITExecutionStage) {
        switch stage {
        case .checkingDDI:
            ddiStatus = .checking
        case .downloadingDDI(let progress, let detail):
            ddiStatus = .downloading(progress: progress, detail: detail)
        case .mountingDDI(let progress, let detail):
            ddiStatus = .mounting(progress: progress, detail: detail)
        case .launchingTarget, .connectingDebugProxy, .attached, .runningScript:
            if !ddiStatus.isMounted {
                ddiStatus = .mounted(method: .currentLocalOS)
            }
        default:
            break
        }
    }

    private func appendLog(_ message: String, sessionID: UUID? = nil) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let sessionID, activeSession?.id != sessionID {
            return
        }
        guard activeSession != nil else { return }
        activeSession?.logs.append(trimmed)
        if let count = activeSession?.logs.count, count > 120 {
            activeSession?.logs.removeFirst(count - 120)
        }
    }

    private func finishSession(sessionID: UUID, result: Result<JITEnableResult, Error>) {
        guard activeSession?.id == sessionID else { return }

        activeSession?.isRunning = false
        activeCancellationToken = nil
        keepAliveController.stop()

        switch result {
        case .success(let outcome):
            activeSession?.pid = outcome.pid
            if outcome.wasCancelled {
                activeSession?.stage = .cancelled(pid: outcome.pid)
                appendLog("Session stopped cleanly (detached: \(outcome.detachedCleanly)).", sessionID: sessionID)
                lastStatusMessage = "Stopped JIT session for PID \(outcome.pid)."
                if let waiter = shortcutActivationWaiter, waiter.sessionID == sessionID {
                    shortcutActivationWaiter = nil
                    waiter.continuation.resume(throwing: JITError.cancelled)
                }
            } else {
                activeSession?.stage = .completed(pid: outcome.pid, detachedCleanly: outcome.detachedCleanly)
                appendLog("Completed JIT activation for PID \(outcome.pid).", sessionID: sessionID)
                lastStatusMessage = "JIT enabled for \(activeSession?.targetName ?? "PID \(outcome.pid)")."
                if let waiter = shortcutActivationWaiter, waiter.sessionID == sessionID {
                    shortcutActivationWaiter = nil
                    waiter.continuation.resume(
                        returning: JITShortcutActivationResult(
                            pid: outcome.pid,
                            targetName: waiter.targetName,
                            isLongLivedTXMSession: false
                        )
                    )
                }
            }

        case .failure(let error):
            if case JITError.cancelled = error {
                activeSession?.stage = .cancelled(pid: activeSession?.pid)
                appendLog("Session cancelled.", sessionID: sessionID)
            } else {
                appendLog("Error: \(error.localizedDescription)", sessionID: sessionID)
                lastErrorMessage = error.localizedDescription
            }
            if let waiter = shortcutActivationWaiter, waiter.sessionID == sessionID {
                shortcutActivationWaiter = nil
                waiter.continuation.resume(throwing: error)
            }
        }
    }

    private func runBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async -> Result<T, Error> {
        await withCheckedContinuation { continuation in
            workerQueue.async {
                do {
                    continuation.resume(returning: .success(try operation()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
    }
}
