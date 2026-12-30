//
//  ContainerRuntime.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Darwin
import Foundation
import MachO
import SideCoveJITCore
import Zsign

// MARK: - Launch Guard & Crash-Loop Prevention

/// Persists pending launch tickets and startup crash telemetry so a crashing guest app
/// never traps SideCove in an infinite boot loop (a key reliability upgrade over LiveContainer).
nonisolated enum ContainerCrashGuard {
    private static let guardFileName = "container-launch-guard.json"
    private static let crashDiagFileName = "container-crash-diag.txt"
    private static let stageFileName = "container-launch-stage.txt"
    static let maxConsecutiveStartupFailures = 2

    struct GuardState: Codable, Sendable {
        var pendingTicket: ContainerLaunchTicket?
        var consecutiveFailuresByApp: [UUID: Int] = [:]
        var recentCrashes: [ContainerCrashRecord] = []
        var pendingAlertTitle: String?
        var pendingAlertMessage: String?
    }

    private static var guardFileURL: URL? {
        ContainerStorage.internalRootURL?.appendingPathComponent(guardFileName)
    }

    private static var crashDiagFileURL: URL? {
        ContainerStorage.internalRootURL?.appendingPathComponent(crashDiagFileName)
    }

    private static var stageFileURL: URL? {
        ContainerStorage.internalRootURL?.appendingPathComponent(stageFileName)
    }

    static func armCrashDiagnostics(for ticket: ContainerLaunchTicket) {
        guard let root = ContainerStorage.internalRootURL,
              let diagURL = crashDiagFileURL,
              let stageURL = stageFileURL else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: diagURL)
        try? FileManager.default.removeItem(at: stageURL)
        Zsign.installContainerCrashDiagnostics(
            diagFilePath: diagURL.path,
            stageFilePath: stageURL.path,
            launchID: ticket.launchID.uuidString,
            appName: ticket.appName
        )
    }

    static func setBootstrapStage(_ stage: String) {
        Zsign.setContainerBootstrapStage(stage)
    }

    static func disarmCrashDiagnostics() {
        Zsign.disarmContainerCrashDiagnostics()
        if let stageURL = stageFileURL {
            try? FileManager.default.removeItem(at: stageURL)
        }
    }

    static func loadState() -> GuardState {
        guard let url = guardFileURL,
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(GuardState.self, from: data) else {
            return GuardState()
        }
        return state
    }

    static func saveState(_ state: GuardState) {
        guard let url = guardFileURL else { return }
        do {
            let parentDir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            // Write atomically via a sibling temp file + POSIX rename() instead of `options: .atomic`
            // so Foundation never touches `.itemReplacementDirectory` / `NSHomeDirectory()` before `setenv`.
            let tempURL = parentDir.appendingPathComponent(".guard-tmp-\(UUID().uuidString)")
            try data.write(to: tempURL, options: [])
            if rename(tempURL.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: tempURL)
                try data.write(to: url, options: [])
            }
        } catch {
            // Best-effort guard persistence
        }
    }

    /// Arms a ticket for the next launch (used for restart-into-guest handoff).
    static func armNextLaunch(_ ticket: ContainerLaunchTicket) {
        var state = loadState()
        state.pendingTicket = ticket
        state.pendingAlertTitle = nil
        state.pendingAlertMessage = nil
        saveState(state)
    }

    /// Marks the currently pending ticket as actively executing so a crash during bootstrap can be detected on next boot.
    static func markExecutionStarted(launchID: UUID) {
        var state = loadState()
        if var ticket = state.pendingTicket, ticket.launchID == launchID {
            ticket.didStartExecution = true
            state.pendingTicket = ticket
            saveState(state)
        }
    }

    /// Marks guest bootstrap complete and resets consecutive crash counters for that app.
    static func markBootstrapCompleted(launchID: UUID) {
        disarmCrashDiagnostics()
        var state = loadState()
        if let ticket = state.pendingTicket, ticket.launchID == launchID {
            state.consecutiveFailuresByApp[ticket.appID] = 0
            state.pendingTicket = nil
            saveState(state)
        }
    }

    /// Consumes a pending launch ticket on cold start. If the previous launch started executing
    /// without completing bootstrap, trips the crash guard instead of looping.
    static func consumePendingLaunchIfSafe() -> (ticket: ContainerLaunchTicket?, detectedCrash: ContainerCrashRecord?) {
        var state = loadState()
        guard let ticket = state.pendingTicket else {
            return (nil, nil)
        }

        if ticket.didStartExecution && !ticket.didCompleteBootstrap {
            let failures = (state.consecutiveFailuresByApp[ticket.appID] ?? 0) + 1
            state.consecutiveFailuresByApp[ticket.appID] = failures
            let detailedReason = consumeDiagnosticReason(for: ticket)
                ?? "Guest terminated before completing runtime bootstrap."
            let crash = ContainerCrashRecord(
                id: UUID(),
                appID: ticket.appID,
                appName: ticket.appName,
                bundleIdentifier: ticket.bundleIdentifier,
                occurredAt: Date(),
                reason: detailedReason,
                consecutiveFailures: failures
            )
            state.recentCrashes.insert(crash, at: 0)
            if state.recentCrashes.count > 25 {
                state.recentCrashes = Array(state.recentCrashes.prefix(25))
            }
            state.pendingTicket = nil
            saveState(state)
            return (nil, crash)
        }

        return (ticket, nil)
    }

    private static func consumeDiagnosticReason(for ticket: ContainerLaunchTicket) -> String? {
        let launchIDString = ticket.launchID.uuidString
        defer {
            if let diagURL = crashDiagFileURL {
                try? FileManager.default.removeItem(at: diagURL)
            }
            if let stageURL = stageFileURL {
                try? FileManager.default.removeItem(at: stageURL)
            }
        }

        var recordedStage: String?
        if let stageURL = stageFileURL,
           let stageText = try? String(contentsOf: stageURL, encoding: .utf8) {
            let lines = stageText
                .split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            if lines.count >= 2, lines[0] == launchIDString, !lines[1].isEmpty {
                recordedStage = lines[1]
            }
        }

        if let diagURL = crashDiagFileURL,
           let diagText = try? String(contentsOf: diagURL, encoding: .utf8) {
            var kv: [String: String] = [:]
            var frames: [String] = []
            var crashInfos: [String] = []
            for rawLine in diagText.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                if line.hasPrefix("frame=") {
                    frames.append(String(line.dropFirst("frame=".count)))
                } else if line.hasPrefix("crash_info=") {
                    let infoVal = String(line.dropFirst("crash_info=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !infoVal.isEmpty {
                        crashInfos.append(infoVal)
                    }
                } else if let eqIdx = line.firstIndex(of: "=") {
                    let key = String(line[..<eqIdx])
                    let val = String(line[line.index(after: eqIdx)...])
                    kv[key] = val
                }
            }

            if kv["launch_id"] == launchIDString {
                let kind = kv["kind"] ?? "CRASH"
                let stage = kv["stage"] ?? recordedStage ?? "unknown"
                var summaryParts: [String] = []
                if let sig = kv["signal"], !sig.isEmpty {
                    summaryParts.append("\(kind) \(sig)")
                } else {
                    summaryParts.append(kind)
                }
                summaryParts.append("at stage '\(stage)'")
                if let mainThread = kv["main_thread"] {
                    if mainThread == "1" {
                        summaryParts.append("(main thread)")
                    } else if mainThread == "0" {
                        summaryParts.append("(background thread)")
                    }
                }
                if let detail = kv["detail"], !detail.isEmpty {
                    summaryParts.append("(\(detail))")
                }
                var message = summaryParts.joined(separator: " ") + "."
                if let faultSymbol = kv["fault_symbol"], !faultSymbol.isEmpty {
                    message += "\nFault: \(faultSymbol)"
                }
                if let faultLRSymbol = kv["fault_lr_symbol"], !faultLRSymbol.isEmpty {
                    message += "\nLR: \(faultLRSymbol)"
                }
                if !crashInfos.isEmpty {
                    message += "\nCrash Info:\n" + crashInfos.prefix(6).joined(separator: "\n")
                }
                if let metalError = kv["metal_error"], !metalError.isEmpty {
                    message += "\nMetal Error:\n\(metalError)"
                }
                let relevantFrames = frames.prefix(16)
                if !relevantFrames.isEmpty {
                    message += "\nFrames:\n" + relevantFrames.joined(separator: "\n")
                } else if let rawFrames = kv["raw_frames"], !rawFrames.isEmpty {
                    message += "\nRaw frames: \(rawFrames)"
                }
                return message
            }
        }

        if let recordedStage {
            return "Guest terminated at stage '\(recordedStage)' before completing bootstrap (no signal captured — possible SIGKILL, AMFI/sandbox kill, or _exit)."
        }

        return nil
    }

    static func clearPendingLaunch() {
        var state = loadState()
        state.pendingTicket = nil
        saveState(state)
    }

    static func resetFailureCount(for appID: UUID) {
        var state = loadState()
        state.consecutiveFailuresByApp.removeValue(forKey: appID)
        saveState(state)
    }

    static func recordBootstrapFailure(ticket: ContainerLaunchTicket, reason: String) {
        var state = loadState()
        let failures = (state.consecutiveFailuresByApp[ticket.appID] ?? 0) + 1
        state.consecutiveFailuresByApp[ticket.appID] = failures
        let crash = ContainerCrashRecord(
            id: UUID(),
            appID: ticket.appID,
            appName: ticket.appName,
            bundleIdentifier: ticket.bundleIdentifier,
            occurredAt: Date(),
            reason: reason,
            consecutiveFailures: failures
        )
        state.recentCrashes.insert(crash, at: 0)
        if state.recentCrashes.count > 25 {
            state.recentCrashes = Array(state.recentCrashes.prefix(25))
        }
        state.pendingTicket = nil
        state.pendingAlertTitle = "Failed to Run \(ticket.appName)"
        state.pendingAlertMessage = reason
        saveState(state)
    }

    /// Captures an uncaught Objective-C `NSException` thrown while a guest app is still in
    /// startup bootstrap so the next SideCove launch reports the real exception name and reason.
    static func recordUncaughtStartupException(
        ticket: ContainerLaunchTicket,
        name: String,
        reason: String
    ) {
        let state = loadState()
        guard state.pendingTicket?.launchID == ticket.launchID else { return }
        recordBootstrapFailure(ticket: ticket, reason: "\(name): \(reason)")
    }

    static func recordCrashGuardAlert(for crash: ContainerCrashRecord) {
        var state = loadState()
        state.pendingAlertTitle = "Crash Guard Triggered"
        state.pendingAlertMessage = "'\(crash.appName)' terminated during startup (\(crash.consecutiveFailures)x). \(crash.reason) SideCove returned to the container dashboard to prevent a boot loop."
        saveState(state)
    }

    static func consumePendingAlert() -> (title: String, message: String)? {
        var state = loadState()
        guard let title = state.pendingAlertTitle, let message = state.pendingAlertMessage else {
            return nil
        }
        state.pendingAlertTitle = nil
        state.pendingAlertMessage = nil
        saveState(state)
        return (title, message)
    }
}

// MARK: - Prepared & Loaded Guest Handles

nonisolated struct ContainerPreparedLaunch: Sendable {
    let ticket: ContainerLaunchTicket
    let context: ContainerSandboxContext
    let updatedPatchReport: ContainerPatchReport?
    let updatedSigningStamp: ContainerSigningStamp?
    let resignedTweakPaths: [String]
}

nonisolated struct ContainerTweakLoadResult: Identifiable, Sendable {
    let id = UUID()
    let tweakURL: URL
    let succeeded: Bool
    let errorMessage: String?
}

nonisolated struct ContainerLoadedGuest: @unchecked Sendable {
    let ticket: ContainerLaunchTicket
    let context: ContainerSandboxContext
    let dlopenHandle: UnsafeMutableRawPointer
    let imageHeaderAddress: UInt64
    let entryPointOffset: UInt64
    let entryPointAddress: UnsafeMutableRawPointer
    let tweakResults: [ContainerTweakLoadResult]

    /// Invokes the guest binary's C `main(argc, argv, envp)` entry point resolved from `LC_MAIN`.
    /// Note: For standard UIKit apps, `main` calls `UIApplicationMain` and does not return.
    @discardableResult
    func invokeEntryPoint(arguments: [String]? = nil) -> Int32 {
        let argvStrings = arguments ?? ([context.guestExecutableURL.path] + Array(CommandLine.arguments.dropFirst()))
        var cStrings: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil {
                free(ptr)
            }
        }

        let launchID = ticket.launchID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            ContainerCrashGuard.markBootstrapCompleted(launchID: launchID)
        }

        return cStrings.withUnsafeMutableBufferPointer { buffer in
            Zsign.invokeGuestMainEntryPoint(
                entryPointAddress,
                argc: Int32(argvStrings.count),
                argv: buffer.baseAddress
            )
        }
    }
}

// MARK: - Guest Loader & Runtime Orchestrator

/// Prepares, verifies, signs, sandboxes, and loads a containerized guest app inside the host process.
enum ContainerGuestLoader {
    typealias EntryPointResolution = (headerAddress: UInt64, entryOffset: UInt64, entryPointer: UnsafeMutableRawPointer)

    /// Runs the full pre-flight pipeline: Mach-O patch check, sandbox directory bootstrap,
    /// incremental JIT-less Zsign re-signing, and `ContainerSandboxContext` construction.
    @MainActor
    static func prepareLaunch(
        app: ContainerAppRecord,
        profile: ContainerDataProfile,
        applicableTweaks: [ContainerTweakItem],
        signingStore: SigningStore,
        pairingStore: RPPairingStore? = nil,
        tunnelVPNMonitor: TunnelVPNMonitor? = nil,
        jitCoordinator: JITCoordinator? = nil,
        preferredSigningIdentity: SigningIdentityChoice? = nil,
        launchURL: URL? = nil,
        overrideEnableJIT: Bool? = nil,
        forceResign: Bool = false,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)? = nil
    ) async throws -> ContainerPreparedLaunch {
        guard let appBundleURL = app.bundleURL,
              let executableURL = app.executableURL,
              FileManager.default.fileExists(atPath: executableURL.path) else {
            throw ContainerError.missingExecutable(app.executableName)
        }

        guard let profileRootURL = profile.rootURL else {
            throw ContainerError.workspaceUnavailable
        }

        // 1. Ensure guest sandbox & App Group directories exist
        onProgress?(ContainerOperationProgress(
            stage: "Preparing Sandbox",
            detail: "Initializing isolated data container '\(profile.name)'…",
            fractionCompleted: 0.1
        ))
        try ContainerStorage.ensureDataProfileSandbox(at: profileRootURL)

        var groupDirs: [String: URL] = [:]
        for groupID in app.appGroupIdentifiers {
            groupDirs[groupID] = try ContainerStorage.ensureAppGroupSandbox(groupIdentifier: groupID)
        }

        // 2. Verify or apply Mach-O executable & framework patches
        onProgress?(ContainerOperationProgress(
            stage: "Inspecting Mach-O",
            detail: "Verifying \(app.executableName) is patched for container execution…",
            fractionCompleted: 0.25
        ))

        let updatedPatchReport: ContainerPatchReport? = try await Task.detached(priority: .userInitiated) {
            let inspection = try ContainerMachOPatcher.inspect(binaryURL: executableURL)
            if inspection.isEncrypted {
                throw ContainerError.encryptedBinary(app.executableName)
            }
            #if targetEnvironment(simulator)
            if let platform = inspection.platform, platform != UInt32(PLATFORM_IOSSIMULATOR) {
                throw ContainerError.simulatorDeviceBinaryUnsupported(app.displayName)
            }
            #endif
            if !inspection.isAlreadyContainerPatched || app.patchReport == nil {
                return try ContainerMachOPatcher.patchAppBundle(
                    at: appBundleURL,
                    executableName: app.executableName
                )
            }
            return nil
        }.value

        var workingApp = app
        if let updatedPatchReport {
            workingApp.patchReport = updatedPatchReport
        }

        // 3. JIT-less signing (TXM-compatible) if enabled
        var updatedSigningStamp: ContainerSigningStamp?
        var resignedTweakPaths: [String] = []

        if workingApp.configuration.signingMode == .jitlessZsign {
            let signingChoice = preferredSigningIdentity ?? workingApp.configuration.effectivePreferredSigningIdentity
            let identity = try await ContainerSigningEngine.resolveSigningIdentity(
                from: signingStore,
                pairingStore: pairingStore,
                preferredChoice: signingChoice,
                onProgress: onProgress
            )

            let signingOutcome: ContainerSigningOutcome
            do {
                defer { identity.cleanupTemporaryAssets() }
                signingOutcome = try await ContainerSigningEngine.signAppAndTweaksIfNeeded(
                    app: workingApp,
                    tweaks: applicableTweaks,
                    identity: identity,
                    forceResign: forceResign || updatedPatchReport != nil,
                    onProgress: onProgress
                )
            } catch let error as ContainerError {
                // If a cached Apple ID certificate/profile was rejected by iOS AMFI/TXM
                // (e.g. superseded/revoked since it was cached), purge the cache and retry once online.
                if case .signingCertificateInvalid = error,
                   identity.isFromAppleIDCache,
                   case .appleID(let accountID) = identity.choice {
                    ContainerSigningEngine.invalidateCachedAppleIDIdentity(for: accountID)
                    onProgress?(ContainerOperationProgress(
                        stage: "Refreshing Signing Certificate",
                        detail: "Cached certificate was rejected by iOS; fetching a fresh certificate…",
                        fractionCompleted: 0.35
                    ))
                    let freshIdentity = try await ContainerSigningEngine.resolveSigningIdentity(
                        from: signingStore,
                        pairingStore: pairingStore,
                        preferredChoice: .appleID(accountID),
                        bypassAppleIDCache: true,
                        onProgress: onProgress
                    )
                    defer { freshIdentity.cleanupTemporaryAssets() }
                    signingOutcome = try await ContainerSigningEngine.signAppAndTweaksIfNeeded(
                        app: workingApp,
                        tweaks: applicableTweaks,
                        identity: freshIdentity,
                        forceResign: true,
                        onProgress: onProgress
                    )
                } else {
                    throw error
                }
            }
            updatedSigningStamp = signingOutcome.stamp
            resignedTweakPaths = signingOutcome.resignedTweakPaths
        }

        // 3b. Re-verify on-disk Mach-O headers after patching & signing before arming cold-boot handoff
        let postSignInspection = try await Task.detached(priority: .userInitiated) {
            try ContainerMachOPatcher.inspect(binaryURL: executableURL)
        }.value
        guard postSignInspection.isAlreadyContainerPatched && postSignInspection.hasIdDylib else {
            throw ContainerError.patchFailed(
                "Post-sign Mach-O verification failed for '\(app.executableName)' (\(postSignInspection.diagnosticSummary))."
            )
        }

        // 4. Construct guest Bundle & SandboxContext
        guard let guestBundle = Zsign.createGuestMainBundle(path: appBundleURL.path) ?? Bundle(url: appBundleURL) else {
            throw ContainerError.invalidAppBundle("Foundation could not open bundle at \(appBundleURL.lastPathComponent).")
        }

        let tweakURLs: [URL] = workingApp.configuration.enableTweakInjection
            ? applicableTweaks.filter(\.isEnabled).compactMap(\.fileURL)
            : []

        let hostSnapshot = ContainerHostSnapshot.capture()
        let context = ContainerSandboxContext(
            app: workingApp,
            profile: profile,
            guestBundleURL: appBundleURL,
            guestExecutableURL: executableURL,
            guestBundle: guestBundle,
            guestDataRootURL: profileRootURL,
            appGroupDirectories: groupDirs,
            tweakURLs: tweakURLs,
            hostSnapshot: hostSnapshot,
            guestSDKVersion: postSignInspection.sdkVersion ?? 0,
            guestMinOSVersion: postSignInspection.minOSVersion ?? 0
        )

        let shouldEnableJIT = overrideEnableJIT
            ?? (workingApp.configuration.enableJITOnLaunch || workingApp.configuration.signingMode == .jitBypass)

        var jitScriptName: String? = workingApp.configuration.jitScriptName
        var jitScriptSource: String? = nil
        var jitTXMOverride: TXMOverrideMode? = workingApp.configuration.jitTXMOverride
        if shouldEnableJIT {
            let resolvedSelection: JITScriptSelection
            if let jitCoordinator {
                resolvedSelection = jitCoordinator.resolveScriptSelection(
                    bundleID: workingApp.bundleIdentifier,
                    explicitName: workingApp.configuration.jitScriptName
                )
                if jitTXMOverride == nil {
                    jitTXMOverride = jitCoordinator.txmOverride
                }
            } else if let name = workingApp.configuration.jitScriptName,
                      let bundled = JITScriptSelection.fromBundledName(name) {
                resolvedSelection = bundled
            } else {
                resolvedSelection = .universal
            }
            jitScriptName = resolvedSelection.displayName
            if case .customSource(_, let source) = resolvedSelection {
                jitScriptSource = source
            }
        }

        let resolvedDeviceAddress = tunnelVPNMonitor?.peerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let ticket = ContainerLaunchTicket(
            launchID: UUID(),
            appID: workingApp.id,
            appName: workingApp.displayName,
            appFolderName: workingApp.folderName,
            bundleIdentifier: workingApp.bundleIdentifier,
            dataProfileID: profile.id,
            dataProfileFolderName: profile.folderName,
            requestedAt: Date(),
            launchURLString: launchURL?.absoluteString,
            didStartExecution: false,
            didCompleteBootstrap: false,
            enableJIT: shouldEnableJIT ? true : nil,
            jitScriptName: shouldEnableJIT ? jitScriptName : nil,
            jitScriptSource: shouldEnableJIT ? jitScriptSource : nil,
            jitTXMOverride: shouldEnableJIT ? jitTXMOverride : nil,
            jitDeviceAddress: shouldEnableJIT && (resolvedDeviceAddress?.isEmpty == false) ? resolvedDeviceAddress : nil,
            jitRSDPort: shouldEnableJIT ? tunnelVPNMonitor?.peerPort : nil,
            jitHostName: shouldEnableJIT ? pairingStore?.effectiveHostName : nil,
            guestSDKVersion: postSignInspection.sdkVersion,
            guestMinOSVersion: postSignInspection.minOSVersion
        )

        return ContainerPreparedLaunch(
            ticket: ticket,
            context: context,
            updatedPatchReport: updatedPatchReport,
            updatedSigningStamp: updatedSigningStamp,
            resignedTweakPaths: resignedTweakPaths
        )
    }

    /// Activates runtime virtualization hooks, loads the patched guest Mach-O image & tweaks via `dlopen`,
    /// and resolves the guest's `LC_MAIN` entry point ready for handoff.
    nonisolated static func loadInProcess(
        prepared: ContainerPreparedLaunch,
        lowLevelHooks: (any ContainerLowLevelHookProvider)? = nil,
        onProgress: (@Sendable (ContainerOperationProgress) -> Void)? = nil
    ) throws -> ContainerLoadedGuest {
        let context = prepared.context

        // 1. Arm crash-loop guard
        ContainerCrashGuard.armNextLaunch(prepared.ticket)
        ContainerCrashGuard.markExecutionStarted(launchID: prepared.ticket.launchID)

        // 2. Snapshot & apply POSIX environment variables (restored cleanly on any load failure so
        //    falling back into SideCove's own UI never reads from the guest's empty data directory).
        let managedKeys = Array(
            Set(
                [
                    "HOME",
                    "CFFIXED_USER_HOME",
                    "TMPDIR",
                    "SIDECOVE_GUEST_BUNDLE_ID",
                    "SIDECOVE_DATA_PROFILE_ID"
                ] + Array(context.app.configuration.customEnvironment.keys)
            )
        )
        let savedEnvironment: [String: String?] = Dictionary(
            uniqueKeysWithValues: managedKeys.map { key in
                (key, getenv(key).map { String(cString: $0) })
            }
        )

        var didSucceed = false
        defer {
            if !didSucceed {
                ContainerRuntimeHooks.deactivate()
                lowLevelHooks?.uninstallHooks()
                for (key, originalValue) in savedEnvironment {
                    if let originalValue {
                        setenv(key, originalValue, 1)
                    } else {
                        unsetenv(key)
                    }
                }
                ContainerCrashGuard.clearPendingLaunch()
            }
        }

        if context.app.configuration.dataIsolationMode == .strictContainer {
            let canonicalGuestHome = ContainerStorage.canonicalPath(context.guestDataRootURL.path)
            // Keep host TMPDIR intact (short path required for AF_UNIX sockets, WebKit, and CFNetwork)
            // and symlink <guestHome>/tmp -> host TMPDIR just like LiveContainer.
            if let hostTmp = getenv("TMPDIR").map({ String(cString: $0) }), !hostTmp.isEmpty {
                try? FileManager.default.createDirectory(atPath: hostTmp, withIntermediateDirectories: true)
                let guestTmpPath = (canonicalGuestHome as NSString).appendingPathComponent("tmp")
                var st = stat()
                if lstat(guestTmpPath, &st) == 0 {
                    if (st.st_mode & S_IFMT) == S_IFLNK {
                        unlink(guestTmpPath)
                    } else {
                        try? FileManager.default.removeItem(atPath: guestTmpPath)
                    }
                }
                symlink(hostTmp, guestTmpPath)
            }
            setenv("HOME", canonicalGuestHome, 1)
            setenv("CFFIXED_USER_HOME", canonicalGuestHome, 1)
        }
        setenv("SIDECOVE_GUEST_BUNDLE_ID", context.app.bundleIdentifier, 1)
        setenv("SIDECOVE_DATA_PROFILE_ID", context.profile.id.uuidString, 1)
        for (key, value) in context.app.configuration.customEnvironment {
            setenv(key, value, 1)
        }

        // 3. Activate Foundation & optional low-level C/dyld hooks
        onProgress?(ContainerOperationProgress(
            stage: "Activating Sandbox",
            detail: "Redirecting bundle, filesystem, preferences, and Keychain for \(context.app.displayName)…",
            fractionCompleted: 0.3
        ))
        ContainerCrashGuard.setBootstrapStage("activate-hooks")
        ContainerRuntimeHooks.activate(context: context)
        if let lowLevelHooks {
            try lowLevelHooks.installHooks(for: context)
        }

        // 4. dlopen guest binary
        onProgress?(ContainerOperationProgress(
            stage: "Loading Binary",
            detail: "Mapping \(context.app.executableName) via dyld…",
            fractionCompleted: 0.6
        ))
        ContainerCrashGuard.setBootstrapStage("dlopen-main")

        let execPath = ContainerStorage.canonicalPath(context.guestExecutableURL.path)
        guard let handle = dlopen(execPath, RTLD_GLOBAL | RTLD_LAZY | RTLD_FIRST) else {
            let dlErr = dlerror().map { String(cString: $0) } ?? "Unknown dlopen error."
            let machODiag = ContainerMachOPatcher.diagnosticSummary(binaryURL: context.guestExecutableURL)
            throw ContainerError.dlopenFailed(path: execPath, reason: "[Mach-O: \(machODiag)]\n\(dlErr)")
        }

        // 4b. Resolve guest LC_MAIN entry point and register the loaded guest main image
        //     before tweak loading / post-load finalization so dyld/dlsym hooks resolve it.
        onProgress?(ContainerOperationProgress(
            stage: "Resolving Entry Point",
            detail: "Locating LC_MAIN entry offset…",
            fractionCompleted: 0.72
        ))
        ContainerCrashGuard.setBootstrapStage("resolve-entry")
        let entry = try resolveLoadedEntryPoint(executableURL: context.guestExecutableURL)
        Zsign.registerLoadedGuestMainImage(
            dlopenHandle: handle,
            imageHeaderAddress: entry.headerAddress
        )

        // 5. Load enabled tweaks (isolated per tweak so one bad dylib reports diagnostics clearly).
        // Load ElleKit first whenever present so substrate-dependent tweaks resolve its symbols.
        var tweakResults: [ContainerTweakLoadResult] = []
        if !context.tweakURLs.isEmpty {
            ContainerCrashGuard.setBootstrapStage("dlopen-tweaks")
            let orderedTweakURLs = context.tweakURLs.filter { TweakInjectionEngine.isElleKitFileName($0.lastPathComponent) }
                + context.tweakURLs.filter { !TweakInjectionEngine.isElleKitFileName($0.lastPathComponent) }
            onProgress?(ContainerOperationProgress(
                stage: "Loading Tweaks",
                detail: "Injecting \(orderedTweakURLs.count) tweak(s)…",
                fractionCompleted: 0.85
            ))
            for tweakURL in orderedTweakURLs {
                let binaryPath = resolveTweakBinaryPath(for: tweakURL)
                if dlopen(binaryPath, RTLD_GLOBAL | RTLD_NOW) != nil {
                    tweakResults.append(ContainerTweakLoadResult(
                        tweakURL: tweakURL,
                        succeeded: true,
                        errorMessage: nil
                    ))
                } else {
                    let err = dlerror().map { String(cString: $0) } ?? "dlopen failed."
                    tweakResults.append(ContainerTweakLoadResult(
                        tweakURL: tweakURL,
                        succeeded: false,
                        errorMessage: err
                    ))
                }
            }
        }

        // 5b. Re-assert SideCove's sandbox hooks (in case bundled sideload-fix dylibs overwrote
        //     NSFileManager/NSUserDefaults/SecItem during dlopen) and run post-dlopen ObjC runtime
        //     finalization (guest +[NSUserDefaults initialize] categories, processName, bundle state).
        ContainerCrashGuard.setBootstrapStage("finalize-runtime")
        ContainerRuntimeHooks.reassertPostLoadHooks()
        Zsign.finalizeGuestRuntimeAfterLoad(context.guestBundle)
        Zsign.installGuestLegacyUIKitFallbackIfNeeded(
            guestBundle: context.guestBundle,
            guestSDKVersion: context.guestSDKVersion,
            forceWindowSceneFallback: context.app.configuration.fixBlackScreen
        )

        didSucceed = true

        return ContainerLoadedGuest(
            ticket: prepared.ticket,
            context: context,
            dlopenHandle: handle,
            imageHeaderAddress: entry.headerAddress,
            entryPointOffset: entry.entryOffset,
            entryPointAddress: entry.entryPointer,
            tweakResults: tweakResults
        )
    }

    // MARK: - Private dyld Resolution Helpers

    private nonisolated static func resolveLoadedEntryPoint(
        executableURL: URL
    ) throws -> EntryPointResolution {
        let inspection = try ContainerMachOPatcher.inspect(binaryURL: executableURL)
        guard let entryOffset = inspection.mainEntryOffset else {
            throw ContainerError.entryPointNotFound(executableURL.lastPathComponent)
        }

        let targetStandardized = executableURL.standardizedFileURL.path
        let targetResolved = executableURL.resolvingSymlinksInPath().path
        let imageCount = _dyld_image_count()

        for index in 0..<imageCount {
            guard let cName = _dyld_get_image_name(index) else { continue }
            let imagePath = String(cString: cName)
            let matches = imagePath == targetStandardized
                || imagePath == targetResolved
                || URL(fileURLWithPath: imagePath).resolvingSymlinksInPath().path == targetResolved
            guard matches, let header = _dyld_get_image_header(index) else { continue }

            let headerAddress = UInt64(UInt(bitPattern: header))
            let rawEntry = headerAddress &+ entryOffset
            guard let entryPointer = UnsafeMutableRawPointer(bitPattern: UInt(rawEntry)) else {
                throw ContainerError.entryPointNotFound(executableURL.lastPathComponent)
            }
            return (headerAddress, entryOffset, entryPointer)
        }

        throw ContainerError.entryPointNotFound(
            "\(executableURL.lastPathComponent) was loaded by dlopen but could not be matched in dyld's image list."
        )
    }

    private nonisolated static func resolveTweakBinaryPath(for tweakURL: URL) -> String {
        if tweakURL.pathExtension.lowercased() == "framework" {
            let frameworkName = tweakURL.deletingPathExtension().lastPathComponent
            let candidate = tweakURL.appendingPathComponent(frameworkName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.path
            }
        }
        return tweakURL.path
    }
}

// MARK: - Cold-Boot Guest Entry Point Bootstrap

/// Invoked from `main.swift` before `SideCoveApp.main()` starts `UIApplicationMain`.
/// If a pending guest launch ticket was armed, activates the container sandbox, loads the
/// guest binary via `dlopen`, and hands process execution to the guest's `LC_MAIN` entry point.
nonisolated enum ContainerBootstrap {
    private struct PersistedTweaksSnapshot: Decodable {
        var tweaks: [ContainerTweakItem]?
    }

    private nonisolated(unsafe) static var activeGuestTicket: ContainerLaunchTicket?
    private nonisolated(unsafe) static var activeJITAttachment: ContainerJITAttachment?

    private static let guestUncaughtExceptionHandler: @convention(c) (NSException) -> Void = { exception in
        if let ticket = ContainerBootstrap.activeGuestTicket {
            ContainerCrashGuard.disarmCrashDiagnostics()
            let reason = exception.reason ?? "No reason provided."
            let topFrames = exception.callStackSymbols.prefix(6).joined(separator: "\n")
            let fullReason = topFrames.isEmpty ? reason : "\(reason)\n\(topFrames)"
            ContainerCrashGuard.recordUncaughtStartupException(
                ticket: ticket,
                name: exception.name.rawValue,
                reason: fullReason
            )
        }
    }

    static func launchPendingGuestIfNeeded() {
        ContainerStorage.ensureDirectoryStructure()

        let (maybeTicket, detectedCrash) = ContainerCrashGuard.consumePendingLaunchIfSafe()
        if let detectedCrash {
            ContainerStorage.restoreHostCookiesIfNeeded()
            ContainerCrashGuard.recordCrashGuardAlert(for: detectedCrash)
            return
        }

        guard let ticket = maybeTicket else {
            ContainerStorage.restoreHostCookiesIfNeeded()
            return
        }

        do {
            guard let rawAppBundleURL = ContainerStorage.appBundleURL(folderName: ticket.appFolderName),
                  let rawProfileRootURL = ContainerStorage.dataProfileURL(folderName: ticket.dataProfileFolderName) else {
                throw ContainerError.workspaceUnavailable
            }

            let appBundleURL = ContainerStorage.canonicalURL(for: rawAppBundleURL, isDirectory: true)
            let profileRootURL = ContainerStorage.canonicalURL(for: rawProfileRootURL, isDirectory: true)

            guard let app = ContainerInstaller.buildRecordFromAppBundle(
                at: appBundleURL,
                existing: nil,
                cacheIcon: false
            ) else {
                throw ContainerError.invalidAppBundle("Could not read bundle metadata for \(ticket.appName).")
            }

            guard let rawExecutableURL = app.executableURL,
                  FileManager.default.fileExists(atPath: rawExecutableURL.path) else {
                throw ContainerError.missingExecutable(app.executableName)
            }
            let executableURL = ContainerStorage.canonicalURL(for: rawExecutableURL, isDirectory: false)

            var guestSDKVersion = ticket.guestSDKVersion ?? 0
            var guestMinOSVersion = ticket.guestMinOSVersion ?? 0
            if guestSDKVersion == 0 || guestMinOSVersion == 0,
               let inspection = try? ContainerMachOPatcher.inspect(binaryURL: executableURL) {
                if guestSDKVersion == 0 {
                    guestSDKVersion = inspection.sdkVersion ?? 0
                }
                if guestMinOSVersion == 0 {
                    guestMinOSVersion = inspection.minOSVersion ?? 0
                }
            }

            guard let guestBundle = Zsign.createGuestMainBundle(path: appBundleURL.path) ?? Bundle(url: appBundleURL) else {
                throw ContainerError.invalidAppBundle("Foundation could not open bundle at \(appBundleURL.lastPathComponent).")
            }

            try ContainerStorage.ensureDataProfileSandbox(at: profileRootURL)
            var groupDirs: [String: URL] = [:]
            for groupID in app.appGroupIdentifiers {
                groupDirs[groupID] = try ContainerStorage.ensureAppGroupSandbox(groupIdentifier: groupID)
            }

            let profile: ContainerDataProfile = app.dataProfiles.first {
                $0.id == ticket.dataProfileID || $0.folderName == ticket.dataProfileFolderName
            } ?? ContainerDataProfile(
                id: ticket.dataProfileID,
                name: "Default",
                folderName: ticket.dataProfileFolderName,
                createdAt: Date(),
                lastUsedAt: Date(),
                keychainNamespace: "sc.profile.\(ticket.dataProfileID.uuidString.prefix(12).lowercased())",
                keychainGroupSlot: nil
            )

            let tweakURLs = resolveEnabledTweakURLs(for: app)
            let hostSnapshot = ContainerHostSnapshot.capture()
            let context = ContainerSandboxContext(
                app: app,
                profile: profile,
                guestBundleURL: appBundleURL,
                guestExecutableURL: executableURL,
                guestBundle: guestBundle,
                guestDataRootURL: profileRootURL,
                appGroupDirectories: groupDirs,
                tweakURLs: tweakURLs,
                hostSnapshot: hostSnapshot,
                guestSDKVersion: guestSDKVersion,
                guestMinOSVersion: guestMinOSVersion
            )

            let prepared = ContainerPreparedLaunch(
                ticket: ticket,
                context: context,
                updatedPatchReport: nil,
                updatedSigningStamp: nil,
                resignedTweakPaths: []
            )

            // Install exception & native crash diagnostics BEFORE loadInProcess so crashes
            // during hooks, dlopen (+load / C++ initializers), tweaks, or UIApplicationMain are captured.
            activeGuestTicket = ticket
            NSSetUncaughtExceptionHandler(guestUncaughtExceptionHandler)
            ContainerCrashGuard.armCrashDiagnostics(for: ticket)

            // Mode 2 JIT: If JIT is enabled for this containerized launch, attach SideCoveJITHelper.appex
            // and wait for CS_DEBUGGED BEFORE activating guest hooks or loading the guest Mach-O binary.
            let shouldEnableJIT = (ticket.enableJIT == true)
                || app.configuration.enableJITOnLaunch
                || (app.configuration.signingMode == .jitBypass)
            if shouldEnableJIT {
                ContainerCrashGuard.setBootstrapStage("jit-attach")
                try attachContainerJITIfNeeded(
                    ticket: ticket,
                    app: app,
                    hostSnapshot: hostSnapshot
                )
            }

            let loaded = try ContainerGuestLoader.loadInProcess(prepared: prepared)
            Zsign.rearmContainerCrashSignalHandlers()
            ContainerCrashGuard.setBootstrapStage("invoke-main")
            let exitCode = loaded.invokeEntryPoint()

            // If main() returned early before bootstrap completed, record the exit code cleanly.
            let postMainState = ContainerCrashGuard.loadState()
            if postMainState.pendingTicket?.launchID == ticket.launchID {
                ContainerCrashGuard.disarmCrashDiagnostics()
                ContainerCrashGuard.recordBootstrapFailure(
                    ticket: ticket,
                    reason: "Guest main() exited early with code \(exitCode)."
                )
            } else {
                ContainerCrashGuard.disarmCrashDiagnostics()
            }
            Darwin.exit(exitCode)
        } catch {
            activeJITAttachment?.stop()
            activeJITAttachment = nil
            ContainerCrashGuard.disarmCrashDiagnostics()
            activeGuestTicket = nil
            ContainerRuntimeHooks.deactivate()
            ContainerCrashGuard.recordBootstrapFailure(
                ticket: ticket,
                reason: error.localizedDescription
            )
        }
    }

    private static func attachContainerJITIfNeeded(
        ticket: ContainerLaunchTicket,
        app: ContainerAppRecord,
        hostSnapshot: ContainerHostSnapshot
    ) throws {
        guard let appSupportURL = hostSnapshot.hostAppSupportURL else {
            throw JITError.missingPairingFile
        }
        let pairingURL = appSupportURL
            .appendingPathComponent("SideCove", isDirectory: true)
            .appendingPathComponent("rp_pairing_file.plist", isDirectory: false)
        guard FileManager.default.fileExists(atPath: pairingURL.path),
              let pairingData = try? Data(contentsOf: pairingURL),
              !pairingData.isEmpty else {
            throw JITError.missingPairingFile
        }

        let endpointConfig = JITEndpointConfiguration(
            deviceAddress: ticket.jitDeviceAddress ?? JITEndpointConfiguration.defaultDeviceAddress,
            rsdPort: ticket.jitRSDPort ?? JITEndpointConfiguration.defaultRSDPort,
            automaticallyDiscoverRSDPort: true,
            hostName: ticket.jitHostName ?? JITEndpointConfiguration.defaultHostName,
            connectionTimeoutSeconds: 5.0
        )

        let scriptSelection: JITScriptSelection
        if let customSource = ticket.jitScriptSource, !customSource.isEmpty {
            scriptSelection = .customSource(name: ticket.jitScriptName ?? "custom.js", source: customSource)
        } else if let scriptName = ticket.jitScriptName ?? app.configuration.jitScriptName,
                  let bundled = JITScriptSelection.fromBundledName(scriptName) {
            scriptSelection = bundled
        } else if let scriptName = ticket.jitScriptName ?? app.configuration.jitScriptName {
            let scriptFile = appSupportURL
                .appendingPathComponent("SideCove", isDirectory: true)
                .appendingPathComponent("JITScripts", isDirectory: true)
                .appendingPathComponent(scriptName, isDirectory: false)
            if let source = try? String(contentsOf: scriptFile, encoding: .utf8),
               !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scriptSelection = .customSource(name: scriptName, source: source)
            } else {
                scriptSelection = .universal
            }
        } else {
            scriptSelection = .universal
        }

        let txmOverride = ticket.jitTXMOverride ?? app.configuration.jitTXMOverride ?? .automatic

        do {
            let attachment = try ContainerJITLauncher.startAndWaitForAttach(
                hostSnapshot: hostSnapshot,
                targetBundleID: ticket.bundleIdentifier,
                pairingFileData: pairingData,
                endpointConfiguration: endpointConfig,
                scriptSelection: scriptSelection,
                txmOverride: txmOverride
            )
            activeJITAttachment = attachment
        } catch is AlreadyDebuggedPreTXMNotice {
            // Process is already debugged on pre-TXM (e.g., running from Xcode).
        }
    }

    private static func resolveEnabledTweakURLs(for app: ContainerAppRecord) -> [URL] {
        guard app.configuration.enableTweakInjection else { return [] }

        var persistedTweaks: [ContainerTweakItem] = []
        if let stateURL = ContainerStorage.stateFileURL,
           let data = try? Data(contentsOf: stateURL),
           let snapshot = try? JSONDecoder().decode(PersistedTweaksSnapshot.self, from: data),
           let tweaks = snapshot.tweaks {
            persistedTweaks = tweaks
        }

        let discovered = ContainerInstaller.discoverTweaksOnDisk(existingTweaks: persistedTweaks)
        return discovered.filter { tweak in
            guard tweak.isEnabled else { return false }
            if app.configuration.loadGlobalTweaks && tweak.isGlobal {
                return true
            }
            if let folder = app.configuration.tweakFolderName, !folder.isEmpty {
                return tweak.folderName.caseInsensitiveCompare(folder) == .orderedSame
            }
            return tweak.folderName.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame
        }.compactMap(\.fileURL)
    }
}
