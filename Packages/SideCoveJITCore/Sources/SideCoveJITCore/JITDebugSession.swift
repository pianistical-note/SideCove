import Darwin
import Foundation
import IDevice
import JavaScriptCore
import os

// MARK: - GDB-Remote Packet Encoder (TXM 16 KiB Page Blessing)

/// Encodes GDB-remote memory write packets for fast TXM page blessing.
public enum JITGDBPacketEncoder {
    /// ARM64 iOS page size (16 KiB).
    public static let pageSize: UInt64 = 16_384
    /// Maximum pipelined packets written in a single `debug_proxy_send_raw` call.
    public static let defaultBatchSize = 128

    /// Encodes a single GDB-remote packet writing byte `0x69` to `address`:
    /// `$M<hex_addr>,1:69#<2-hex-checksum>`.
    public static func makeBlessPagePacket(address: UInt64) -> [UInt8] {
        let payload = "M\(String(address, radix: 16)),1:69"
        let payloadBytes = Array(payload.utf8)
        var checksum: UInt8 = 0
        for b in payloadBytes {
            checksum &+= b
        }
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var packet: [UInt8] = []
        packet.reserveCapacity(payloadBytes.count + 4)
        packet.append(UInt8(ascii: "$"))
        packet.append(contentsOf: payloadBytes)
        packet.append(UInt8(ascii: "#"))
        packet.append(hexDigits[Int((checksum >> 4) & 0x0F)])
        packet.append(hexDigits[Int(checksum & 0x0F)])
        return packet
    }

    /// Computes page-aligned addresses covering `[address, address + length)`.
    public static func pageAddresses(startingAt address: UInt64, length: UInt64) -> [UInt64] {
        guard length > 0 else { return [] }
        let startPage = address & ~(pageSize - 1)
        let endAddress = address &+ length
        let count = Int(((endAddress &- startPage) &+ (pageSize - 1)) / pageSize)
        guard count > 0, count <= 1_048_576 else { return [] }

        var pages: [UInt64] = []
        pages.reserveCapacity(count)
        var current = startPage
        for _ in 0..<count {
            pages.append(current)
            current &+= pageSize
        }
        return pages
    }
}

// MARK: - Cancellation Token

/// Thread-safe cancellation handle that safely interrupts a blocking `JITDebugSession`.
public final class JITSessionCancellationToken: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    private let onCancelHandlers = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])

    public init() {}

    public var isCancelled: Bool {
        state.withLock { $0 }
    }

    public func register(_ handler: @escaping @Sendable () -> Void) {
        let alreadyCancelled = state.withLock { $0 }
        if alreadyCancelled {
            handler()
            return
        }
        onCancelHandlers.withLock { $0.append(handler) }
    }

    public func clearHandlers() {
        onCancelHandlers.withLock { $0.removeAll() }
    }

    public func cancel() {
        let didTransition = state.withLock { cancelled -> Bool in
            if cancelled { return false }
            cancelled = true
            return true
        }
        guard didTransition else { return }

        let handlers = onCancelHandlers.withLock { list -> [@Sendable () -> Void] in
            let copy = list
            list.removeAll()
            return copy
        }
        for handler in handlers {
            handler()
        }
    }
}

// MARK: - Debug Target Specification

public enum JITTarget: Sendable {
    case bundleID(String)
    case pid(Int32, bundleID: String? = nil)
}

// MARK: - Debug Session & Device Queries

/// Clean-room JIT debugger engine shared by both `SideCove.app` (external apps)
/// and `SideCoveJITHelper.appex` (containerized apps).
///
/// All methods are synchronous and blocking; execute them on a dedicated serial background
/// `DispatchQueue`, never on `@MainActor` or Swift's cooperative thread pool.
public enum JITDebugSession {
    // MARK: - Primary Enablement Entry Point

    /// Prepares the Developer Disk Image if needed, launches/attaches to `target`,
    /// and runs either Pre-TXM attach+detach or TXM JavaScriptCore breakpoint-RPC.
    public static func enableJIT(
        target: JITTarget,
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        ddiCachePaths: DDICachePaths,
        script: JITScriptSelection = .universal,
        txmOverride: TXMOverrideMode = .automatic,
        enableHeartbeat: Bool = true,
        cancellation: JITSessionCancellationToken = JITSessionCancellationToken(),
        onStage: (@Sendable (JITExecutionStage) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) throws -> JITEnableResult {
        #if targetEnvironment(simulator)
        throw JITError.simulatorUnsupported
        #else
        if cancellation.isCancelled {
            throw JITError.cancelled
        }

        // 1. Resolve Bonjour port & verify loopback VPN reachability before blocking FFI
        onStage?(.resolvingEndpoint)
        let resolvedPort = RemotePairingPortResolver.resolvePort(for: configuration)
        let probe = JITEndpointProbe.probe(
            host: configuration.deviceAddress,
            port: resolvedPort,
            timeoutSeconds: configuration.connectionTimeoutSeconds
        )
        switch probe {
        case .reachable:
            break
        case .connectionRefused(let host, let port):
            throw JITError.endpointUnreachable(
                "Remote Pairing port \(host):\(port) refused connection. On Cellular without Wi-Fi, turn on Airplane Mode with LocalDevVPN or StosVPN active."
            )
        case .unreachable(_, _, let reason):
            throw JITError.endpointUnreachable(reason)
        }

        if cancellation.isCancelled {
            throw JITError.cancelled
        }

        // 2. Ensure Developer Disk Image (Cryptex on iOS 26.4+, Personalized on < 26.4) is mounted
        _ = try DDIManager.ensureMounted(
            pairingSource: pairingSource,
            configuration: configuration,
            cachePaths: ddiCachePaths,
            resolvedPort: resolvedPort,
            onStage: onStage
        )

        if cancellation.isCancelled {
            throw JITError.cancelled
        }

        // 3. Open a fresh dedicated RSD tunnel for debugserver + DVT process_control
        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration,
            resolvedPort: resolvedPort
        )
        defer { tunnel.close() }

        // Connect DVT RemoteServer (needed for process_control launch/foreground and stable debugserver session)
        var remoteServer: OpaquePointer?
        if let err = remote_server_connect_rsd(tunnel.adapter, tunnel.handshake, &remoteServer) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to DVT remote server").message
            throw JITError.debugProxyFailed(detail)
        }
        guard let openedRemoteServer = remoteServer else {
            throw JITError.serviceUnavailable("DVT remote server handle was not created.")
        }
        defer { remote_server_free(openedRemoteServer) }

        var processControl: OpaquePointer?
        if let err = process_control_new(openedRemoteServer, &processControl) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to open DVT process_control").message
            throw JITError.debugProxyFailed(detail)
        }
        guard let openedProcessControl = processControl else {
            throw JITError.serviceUnavailable("DVT process_control handle was not created.")
        }
        defer { process_control_free(openedProcessControl) }

        // 4. Resolve or launch target PID
        let targetPID: Int32
        let targetBundleID: String?
        switch target {
        case .pid(let pid, let bundleID):
            targetPID = pid
            targetBundleID = bundleID
        case .bundleID(let bundleID):
            onStage?(.launchingTarget(bundleID: bundleID))
            targetPID = try launchAppViaProcessControl(
                openedProcessControl,
                bundleID: bundleID,
                startSuspended: true,
                killExisting: false
            )
            targetBundleID = bundleID
            onLog?("Launched \(bundleID) suspended with PID \(targetPID)")
        }

        if cancellation.isCancelled {
            onStage?(.cancelled(pid: targetPID))
            throw JITError.cancelled
        }

        // 5. Connect debugserver proxy over the same fresh RSD tunnel
        onStage?(.connectingDebugProxy)
        var debugProxy: OpaquePointer?
        if let err = debug_proxy_connect_rsd(tunnel.adapter, tunnel.handshake, &debugProxy) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to debugserver").message
            throw JITError.debugProxyFailed(detail)
        }
        guard let proxy = debugProxy else {
            throw JITError.serviceUnavailable("debugserver proxy handle was not created.")
        }
        defer { debug_proxy_free(proxy) }

        // Switch debugserver to NoAckMode for high-throughput TXM page blessing
        _ = debug_proxy_send_ack(proxy)
        _ = try sendDebugCommand(proxy: proxy, rawCommand: "QStartNoAckMode")
        debug_proxy_set_ack_mode(proxy, 0)

        let useTXMScript = TXMDetector.shouldUseTXMScript(override: txmOverride)
        if !useTXMScript {
            // Pre-TXM fast path: attach -> detach sets CS_DEBUGGED
            let attachResp = try sendDebugCommand(proxy: proxy, rawCommand: "vAttach;\(String(targetPID, radix: 16))")
            guard isValidAttachResponse(attachResp) else {
                throw JITError.attachFailed("Unexpected vAttach response: '\(attachResp)'")
            }
            onStage?(.attached(pid: targetPID, usesScript: false))
            onLog?("Attached to PID \(targetPID) (pre-TXM): \(attachResp)")

            let detachResp = try sendDebugCommand(proxy: proxy, rawCommand: "D")
            let detachedCleanly = detachResp == "OK" || detachResp.isEmpty
            onLog?("Detached from PID \(targetPID): \(detachResp)")
            onStage?(.completed(pid: targetPID, detachedCleanly: detachedCleanly))
            return JITEnableResult(
                pid: targetPID,
                usedTXMScript: false,
                scriptName: nil,
                detachedCleanly: detachedCleanly,
                wasCancelled: false
            )
        }

        // TXM path: execute JavaScriptCore breakpoint-RPC loop with parallel heartbeat tunnel
        let scriptSource = try script.resolveSource()
        let scriptDisplayName = script.displayName
        onStage?(.runningScript(name: scriptDisplayName, pid: targetPID))

        let heartbeat = JITHeartbeatLoop()
        if enableHeartbeat {
            heartbeat.start(
                pairingSource: pairingSource,
                configuration: configuration,
                resolvedPort: resolvedPort,
                onLog: onLog
            )
        }
        defer { heartbeat.stop() }

        // If cancelled while `send_command('c')` is blocked inside `debug_proxy`,
        // send raw Ctrl-C (0x03) to wake debugserver so the script loop can exit & detach cleanly.
        let proxyAddress = UInt(bitPattern: proxy)
        cancellation.register {
            guard let liveProxy = OpaquePointer(bitPattern: proxyAddress) else { return }
            var ctrlC: UInt8 = 0x03
            _ = debug_proxy_send_raw(liveProxy, &ctrlC, 1)
        }
        defer { cancellation.clearHandlers() }

        let scriptOutcome = try runTXMScript(
            source: scriptSource,
            pid: targetPID,
            bundleID: targetBundleID,
            proxy: proxy,
            processControl: openedProcessControl,
            txmPresent: true,
            cancellation: cancellation,
            onAttached: {
                onStage?(.attached(pid: targetPID, usesScript: true))
            },
            onLog: onLog
        )

        // Ensure target is never left frozen if the script ended early or was cancelled
        var detachedCleanly = scriptOutcome.didConfirmDetach
        if !detachedCleanly {
            onLog?("Script exited without confirmed detach; sending Ctrl-C + Detach…")
            var ctrlC: UInt8 = 0x03
            _ = debug_proxy_send_raw(proxy, &ctrlC, 1)
            usleep(500)
            if let detachResp = try? sendDebugCommand(proxy: proxy, rawCommand: "D") {
                detachedCleanly = (detachResp == "OK" || detachResp.isEmpty)
                onLog?("Cleanup detach response: \(detachResp)")
            }
        }

        if cancellation.isCancelled {
            onStage?(.cancelled(pid: targetPID))
            return JITEnableResult(
                pid: targetPID,
                usedTXMScript: true,
                scriptName: scriptDisplayName,
                detachedCleanly: detachedCleanly,
                wasCancelled: true
            )
        }

        if let scriptError = scriptOutcome.errorMessage {
            throw JITError.scriptExecutionFailed(scriptError)
        }

        onStage?(.completed(pid: targetPID, detachedCleanly: detachedCleanly))
        return JITEnableResult(
            pid: targetPID,
            usedTXMScript: true,
            scriptName: scriptDisplayName,
            detachedCleanly: detachedCleanly,
            wasCancelled: false
        )
        #endif
    }

    // MARK: - Device Queries (Installed Apps, Icons, Processes, Launch, Kill)

    /// Lists all user-installed apps on the device that have `Entitlements["get-task-allow"] == true`.
    public static func fetchDebuggableApps(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        includeIcons: Bool = true
    ) throws -> [JITDebuggableApp] {
        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration
        )
        defer { tunnel.close() }

        var proxyClient: OpaquePointer?
        if let err = installation_proxy_connect_rsd(tunnel.adapter, tunnel.handshake, &proxyClient) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to installation_proxy").message
            throw JITError.serviceUnavailable(detail)
        }
        guard let proxy = proxyClient else {
            throw JITError.serviceUnavailable("installation_proxy client was not created.")
        }
        defer { installation_proxy_client_free(proxy) }

        var rawApps: UnsafeMutableRawPointer?
        var count: Int = 0
        if let err = "User".withCString({ installation_proxy_get_apps(proxy, $0, nil, 0, &rawApps, &count) }) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to enumerate installed apps").message
            throw JITError.serviceUnavailable(detail)
        }

        guard let rawApps, count > 0 else { return [] }
        let plistArray = rawApps.assumingMemoryBound(to: plist_t?.self)
        defer {
            for idx in 0..<count {
                plist_free(plistArray[idx])
            }
            idevice_data_free(
                rawApps.assumingMemoryBound(to: UInt8.self),
                UInt(count * MemoryLayout<plist_t?>.stride)
            )
        }

        var springboard: OpaquePointer?
        if includeIcons {
            if let sbErr = springboard_services_connect_rsd(tunnel.adapter, tunnel.handshake, &springboard) {
                idevice_error_free(sbErr)
                springboard = nil
            }
        }
        defer {
            if let springboard {
                springboard_services_free(springboard)
            }
        }

        var results: [JITDebuggableApp] = []
        for idx in 0..<count {
            guard let dict = IdeviceFFIUtil.decodePlist(plistArray[idx]) as? [String: Any],
                  let bundleID = dict["CFBundleIdentifier"] as? String,
                  !bundleID.isEmpty else {
                continue
            }

            let entitlements = dict["Entitlements"] as? [String: Any]
            let hasGetTaskAllow = (entitlements?["get-task-allow"] as? Bool) == true
                || (entitlements?["get-task-allow"] as? NSNumber)?.boolValue == true
            guard hasGetTaskAllow else { continue }

            let displayName = (dict["CFBundleDisplayName"] as? String)
                ?? (dict["CFBundleName"] as? String)
                ?? bundleID
            let version = (dict["CFBundleShortVersionString"] as? String)
                ?? (dict["CFBundleVersion"] as? String)
                ?? ""
            let executable = dict["CFBundleExecutable"] as? String
            let path = dict["Path"] as? String

            var iconData: Data?
            if let springboard {
                iconData = fetchAppIcon(client: springboard, bundleID: bundleID)
            }

            results.append(JITDebuggableApp(
                bundleIdentifier: bundleID,
                displayName: displayName,
                version: version,
                executableName: executable,
                bundlePath: path,
                iconPNGData: iconData
            ))
        }

        return results.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    /// Lists currently running processes on the device via `app_service_list_processes`.
    public static func fetchRunningProcesses(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration
    ) throws -> [JITRunningProcess] {
        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration
        )
        defer { tunnel.close() }

        var appService: OpaquePointer?
        if let err = app_service_connect_rsd(tunnel.adapter, tunnel.handshake, &appService) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to app_service").message
            throw JITError.serviceUnavailable(detail)
        }
        guard let service = appService else {
            throw JITError.serviceUnavailable("app_service handle was not created.")
        }
        defer { app_service_free(service) }

        var processes: UnsafeMutablePointer<ProcessTokenC>?
        var count: UInt = 0
        if let err = app_service_list_processes(service, &processes, &count) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to list running processes").message
            throw JITError.serviceUnavailable(detail)
        }
        guard let processes, count > 0 else { return [] }
        defer { app_service_free_process_list(processes, count) }

        var list: [JITRunningProcess] = []
        list.reserveCapacity(Int(count))
        for idx in 0..<Int(count) {
            let entry = processes[idx]
            let path = entry.executable_url.map { String(cString: $0) } ?? ""
            if entry.pid > 0, entry.pid <= UInt32(Int32.max) {
                list.append(JITRunningProcess(pid: Int32(entry.pid), executablePath: path))
            }
        }
        return list
    }

    /// Launches (or foregrounds) an installed app without attaching a debugger.
    @discardableResult
    public static func launchApp(
        bundleID: String,
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        killExisting: Bool = false
    ) throws -> Int32 {
        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration
        )
        defer { tunnel.close() }

        var remoteServer: OpaquePointer?
        if let err = remote_server_connect_rsd(tunnel.adapter, tunnel.handshake, &remoteServer) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to DVT remote server").message
            throw JITError.launchFailed(detail)
        }
        guard let server = remoteServer else {
            throw JITError.launchFailed("DVT remote server handle was not created.")
        }
        defer { remote_server_free(server) }

        var processControl: OpaquePointer?
        if let err = process_control_new(server, &processControl) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to open process_control").message
            throw JITError.launchFailed(detail)
        }
        guard let pc = processControl else {
            throw JITError.launchFailed("process_control handle was not created.")
        }
        defer { process_control_free(pc) }

        return try launchAppViaProcessControl(
            pc,
            bundleID: bundleID,
            startSuspended: false,
            killExisting: killExisting
        )
    }

    /// Kills a process by PID or executable/process name via DVT `process_control_kill_app`.
    public static func killProcess(
        target: JITRequestSignal.KillTarget,
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration
    ) throws {
        let pidsToKill: [Int32]
        switch target {
        case .pid(let pid):
            pidsToKill = [pid]
        case .name(let name):
            let running = try fetchRunningProcesses(
                pairingSource: pairingSource,
                configuration: configuration
            )
            pidsToKill = running
                .filter {
                    $0.processName.caseInsensitiveCompare(name) == .orderedSame
                        || $0.executablePath.localizedCaseInsensitiveContains(name)
                }
                .map(\.pid)
            guard !pidsToKill.isEmpty else {
                throw JITError.serviceUnavailable("No running process matched '\(name)'.")
            }
        }

        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration
        )
        defer { tunnel.close() }

        var remoteServer: OpaquePointer?
        if let err = remote_server_connect_rsd(tunnel.adapter, tunnel.handshake, &remoteServer) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to DVT remote server").message
            throw JITError.serviceUnavailable(detail)
        }
        guard let server = remoteServer else {
            throw JITError.serviceUnavailable("DVT remote server handle was not created.")
        }
        defer { remote_server_free(server) }

        var processControl: OpaquePointer?
        if let err = process_control_new(server, &processControl) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to open process_control").message
            throw JITError.serviceUnavailable(detail)
        }
        guard let pc = processControl else {
            throw JITError.serviceUnavailable("process_control handle was not created.")
        }
        defer { process_control_free(pc) }

        for pid in pidsToKill {
            if let err = process_control_kill_app(pc, UInt64(pid)) {
                let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to kill PID \(pid)").message
                throw JITError.serviceUnavailable(detail)
            }
        }
    }

    // MARK: - Private JavaScriptCore Execution

    private struct ScriptExecutionOutcome {
        let didConfirmDetach: Bool
        let errorMessage: String?
    }

    private static func runTXMScript(
        source: String,
        pid: Int32,
        bundleID: String?,
        proxy: OpaquePointer,
        processControl: OpaquePointer,
        txmPresent: Bool,
        cancellation: JITSessionCancellationToken,
        onAttached: @escaping () -> Void,
        onLog: (@Sendable (String) -> Void)?
    ) throws -> ScriptExecutionOutcome {
        guard let jsContext = JSContext() else {
            throw JITError.scriptExecutionFailed("Could not initialize JavaScriptCore context.")
        }

        var jsExceptionMessage: String?
        jsContext.exceptionHandler = { _, exception in
            let message = exception?.toString() ?? "Unknown JavaScript exception"
            jsExceptionMessage = message
            onLog?("[JS Exception] \(message)")
        }

        var didConfirmDetach = false
        var didNotifyAttached = false

        let getPIDBlock: @convention(block) () -> Int32 = { pid }
        let hasTXMBlock: @convention(block) () -> Bool = { txmPresent }

        let logBlock: @convention(block) (JSValue?) -> Void = { value in
            let text = value?.toString() ?? ""
            onLog?(text)
        }

        let sendCommandBlock: @convention(block) (String) -> String = { command in
            if cancellation.isCancelled {
                return ""
            }
            do {
                let response = try sendDebugCommand(proxy: proxy, rawCommand: command)
                if command.hasPrefix("vAttach;"), isValidAttachResponse(response), !didNotifyAttached {
                    didNotifyAttached = true
                    onAttached()
                }
                if command == "D" && (response == "OK" || response.isEmpty) {
                    didConfirmDetach = true
                }
                return response
            } catch {
                onLog?("[debug_proxy] \(command) failed: \(error.localizedDescription)")
                return ""
            }
        }

        let prepareRegionBlock: @convention(block) (JSValue?, JSValue?) -> Bool = { addrVal, lenVal in
            if cancellation.isCancelled {
                return false
            }
            guard let address = parseJSUInt64(addrVal),
                  let length = parseJSUInt64(lenVal),
                  length > 0 else {
                onLog?("[prepare_memory_region] Invalid address or length")
                return false
            }
            return prepareMemoryRegionPipelined(
                proxy: proxy,
                address: address,
                length: length,
                cancellation: cancellation,
                onLog: onLog
            )
        }

        let resumeAppBlock: @convention(block) () -> Bool = {
            guard let bundleID, !bundleID.isEmpty else { return false }
            do {
                _ = try launchAppViaProcessControl(
                    processControl,
                    bundleID: bundleID,
                    startSuspended: false,
                    killExisting: false
                )
                return true
            } catch {
                onLog?("[resume_app] Failed to foreground \(bundleID): \(error.localizedDescription)")
                return false
            }
        }

        jsContext.setObject(getPIDBlock, forKeyedSubscript: "get_pid" as NSString)
        jsContext.setObject(hasTXMBlock, forKeyedSubscript: "hasTXM" as NSString)
        jsContext.setObject(logBlock, forKeyedSubscript: "log" as NSString)
        jsContext.setObject(sendCommandBlock, forKeyedSubscript: "send_command" as NSString)
        jsContext.setObject(prepareRegionBlock, forKeyedSubscript: "prepare_memory_region" as NSString)
        jsContext.setObject(resumeAppBlock, forKeyedSubscript: "resume_app" as NSString)

        _ = jsContext.evaluateScript(source)

        return ScriptExecutionOutcome(
            didConfirmDetach: didConfirmDetach,
            errorMessage: jsExceptionMessage
        )
    }

    /// Pipelined 16 KiB page blessing: sends batches of 128 GDB-remote `$M<addr>,1:69#<cs>`
    /// packets in a single `debug_proxy_send_raw` write and drains 128 responses per batch.
    private static func prepareMemoryRegionPipelined(
        proxy: OpaquePointer,
        address: UInt64,
        length: UInt64,
        cancellation: JITSessionCancellationToken,
        onLog: (@Sendable (String) -> Void)?
    ) -> Bool {
        let pages = JITGDBPacketEncoder.pageAddresses(startingAt: address, length: length)
        guard !pages.isEmpty else { return false }

        let batchSize = JITGDBPacketEncoder.defaultBatchSize
        var index = 0
        var batchBuffer: [UInt8] = []
        batchBuffer.reserveCapacity(batchSize * 24)

        while index < pages.count {
            if cancellation.isCancelled {
                return false
            }

            let batchEnd = min(index + batchSize, pages.count)
            let batchCount = batchEnd - index
            batchBuffer.removeAll(keepingCapacity: true)

            for pageIdx in index..<batchEnd {
                batchBuffer.append(contentsOf: JITGDBPacketEncoder.makeBlessPagePacket(address: pages[pageIdx]))
            }

            let sendErr: UnsafeMutablePointer<IdeviceFfiError>? = batchBuffer.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return nil }
                return debug_proxy_send_raw(proxy, base, UInt(buf.count))
            }
            if let sendErr {
                let detail = IdeviceFFIUtil.consumeError(sendErr, fallback: "debug_proxy_send_raw failed").message
                onLog?("[prepare_memory_region] \(detail)")
                return false
            }

            for _ in 0..<batchCount {
                var respPtr: UnsafeMutablePointer<CChar>?
                if let readErr = debug_proxy_read_response(proxy, &respPtr) {
                    let detail = IdeviceFFIUtil.consumeError(readErr, fallback: "debug_proxy_read_response failed").message
                    onLog?("[prepare_memory_region] \(detail)")
                    return false
                }
                if let respPtr {
                    let reply = String(cString: respPtr)
                    idevice_string_free(respPtr)
                    if reply.hasPrefix("E") {
                        onLog?("[prepare_memory_region] debugserver error: \(reply)")
                        return false
                    }
                }
            }

            index = batchEnd
        }

        return true
    }

    // MARK: - Low-Level FFI Wrappers

    private static func sendDebugCommand(proxy: OpaquePointer, rawCommand: String) throws -> String {
        guard let cmdHandle = rawCommand.withCString({ debugserver_command_new($0, nil, 0) }) else {
            throw JITError.debugProxyFailed("Could not allocate debugserver command '\(rawCommand)'.")
        }
        defer { debugserver_command_free(cmdHandle) }

        var responsePtr: UnsafeMutablePointer<CChar>?
        if let err = debug_proxy_send_command(proxy, cmdHandle, &responsePtr) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "debug_proxy_send_command failed").message
            throw JITError.debugProxyFailed(detail)
        }
        guard let responsePtr else { return "" }
        defer { idevice_string_free(responsePtr) }
        return String(cString: responsePtr)
    }

    private static func launchAppViaProcessControl(
        _ processControl: OpaquePointer,
        bundleID: String,
        startSuspended: Bool,
        killExisting: Bool
    ) throws -> Int32 {
        var pid64: UInt64 = 0
        if let err = bundleID.withCString({ cBundleID in
            process_control_launch_app(
                processControl,
                cBundleID,
                nil,
                0,
                nil,
                0,
                startSuspended,
                killExisting,
                &pid64
            )
        }) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "process_control_launch_app failed").message
            throw JITError.launchFailed(detail)
        }
        guard pid64 > 0, pid64 <= UInt64(Int32.max) else {
            throw JITError.launchFailed("Invalid PID \(pid64) returned for \(bundleID).")
        }
        return Int32(pid64)
    }

    private static func fetchAppIcon(client: OpaquePointer, bundleID: String) -> Data? {
        var outPtr: UnsafeMutableRawPointer?
        var outLen: Int = 0
        let err = bundleID.withCString { cBundleID in
            springboard_services_get_icon(client, cBundleID, &outPtr, &outLen)
        }
        if let err {
            idevice_error_free(err)
            return nil
        }
        guard let outPtr, outLen > 0 else { return nil }
        defer {
            idevice_data_free(outPtr.assumingMemoryBound(to: UInt8.self), UInt(outLen))
        }
        return Data(bytes: outPtr, count: outLen)
    }

    private static func isValidAttachResponse(_ response: String) -> Bool {
        response == "OK" || response.hasPrefix("T") || response.hasPrefix("S")
    }

    /// Parses JavaScript `Number` or `BigInt` (which `JSValue.toString()` converts to decimal digits)
    /// into an unsigned 64-bit integer without losing precision above 2^53.
    private static func parseJSUInt64(_ value: JSValue?) -> UInt64? {
        guard let value, !value.isNull, !value.isUndefined else { return nil }
        if let text = value.toString()?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            if text.hasPrefix("0x") || text.hasPrefix("0X") {
                return UInt64(text.dropFirst(2), radix: 16)
            }
            if let parsed = UInt64(text, radix: 10) {
                return parsed
            }
        }
        if value.isNumber {
            let dbl = value.toDouble()
            if dbl.isFinite && dbl >= 0 {
                return UInt64(dbl)
            }
        }
        return nil
    }
}
