import Darwin
import Foundation
import IDevice
import Network
import os

// MARK: - FFI Error & Plist Helpers

public enum IdeviceFFIUtil {
    /// Consumes and frees an `IdeviceFfiError` into a human-readable string plus numeric code.
    public static func consumeError(
        _ error: UnsafeMutablePointer<IdeviceFfiError>,
        fallback: String = "Unknown idevice error"
    ) -> (code: Int32, message: String) {
        let code = error.pointee.code
        let message: String
        if let msgPtr = error.pointee.message {
            let decoded = String(cString: msgPtr)
            message = decoded.isEmpty ? "\(fallback) (code \(code))" : decoded
        } else {
            message = "\(fallback) (code \(code))"
        }
        idevice_error_free(error)
        return (code, message)
    }

    /// Converts a libplist `plist_t` node into a Foundation property list value (`[String: Any]`, `String`, etc.).
    public static func decodePlist(_ node: plist_t?) -> Any? {
        guard let node else { return nil }
        var xmlPtr: UnsafeMutablePointer<CChar>?
        var xmlLen: UInt32 = 0
        let err = plist_to_xml(node, &xmlPtr, &xmlLen)
        guard err == PLIST_ERR_SUCCESS, let xmlPtr, xmlLen > 0 else {
            if let xmlPtr {
                plist_mem_free(xmlPtr)
            }
            return nil
        }
        defer { plist_mem_free(xmlPtr) }
        let data = Data(bytes: xmlPtr, count: Int(xmlLen))
        return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }

    public static func decodeString(_ node: plist_t?) -> String? {
        guard let node else { return nil }
        var cStr: UnsafeMutablePointer<CChar>?
        plist_get_string_val(node, &cStr)
        guard let cStr else { return nil }
        defer { plist_mem_free(cStr) }
        return String(cString: cStr)
    }

    public static func decodeUInt64(_ node: plist_t?) -> UInt64? {
        guard let node else { return nil }
        var val: UInt64 = 0
        plist_get_uint_val(node, &val)
        return val
    }
}

// MARK: - Bonjour Remote Pairing Port Discovery

/// Discovers the active `_remotepairing._tcp` port advertised by `remotepairingd` on the loopback interface.
public enum RemotePairingPortResolver {
    private static let serviceType = "_remotepairing._tcp"

    /// Resolves the port to use for `configuration`, preferring Bonjour on loopback (`lo*`) when auto-discovery is enabled.
    public static func resolvePort(
        for configuration: JITEndpointConfiguration,
        discoveryTimeoutSeconds: Double = 2.0
    ) -> UInt16 {
        guard configuration.automaticallyDiscoverRSDPort else {
            return configuration.rsdPort
        }
        if let discovered = discoverPortViaBonjour(timeoutSeconds: discoveryTimeoutSeconds) {
            return discovered
        }
        return configuration.rsdPort
    }

    private static func discoverPortViaBonjour(timeoutSeconds: Double) -> UInt16? {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: parameters)
        let queue = DispatchQueue(label: "com.bertonicsoftwares.SideCove.jit.portDiscovery")
        let semaphore = DispatchSemaphore(value: 0)

        struct State {
            var resolvedPort: UInt16?
            var fallbackPort: UInt16?
            var signaled = false
            var activeConnections: [NWConnection] = []
        }

        let state = OSAllocatedUnfairLock(initialState: State())

        func finish(with port: UInt16?) {
            let shouldSignal = state.withLock { s -> Bool in
                if let port {
                    s.resolvedPort = port
                }
                guard !s.signaled else { return false }
                s.signaled = true
                for conn in s.activeConnections {
                    conn.cancel()
                }
                s.activeConnections.removeAll()
                return true
            }
            if shouldSignal {
                browser.cancel()
                semaphore.signal()
            }
        }

        browser.browseResultsChangedHandler = { results, _ in
            let sorted = results.sorted { lhs, rhs in
                let lhsLoopback = lhs.interfaces.contains { $0.type == .loopback || $0.name.hasPrefix("lo") }
                let rhsLoopback = rhs.interfaces.contains { $0.type == .loopback || $0.name.hasPrefix("lo") }
                if lhsLoopback != rhsLoopback {
                    return lhsLoopback
                }
                return false
            }

            for result in sorted {
                let prefersLoopback = result.interfaces.contains {
                    $0.type == .loopback || $0.name.hasPrefix("lo")
                }
                let conn = NWConnection(to: result.endpoint, using: .tcp)
                state.withLock { $0.activeConnections.append(conn) }

                conn.stateUpdateHandler = { connState in
                    switch connState {
                    case .ready, .preparing:
                        if let remote = conn.currentPath?.remoteEndpoint,
                           case .hostPort(_, let port) = remote,
                           port.rawValue > 0 {
                            conn.cancel()
                            if prefersLoopback {
                                finish(with: port.rawValue)
                            } else {
                                state.withLock {
                                    if $0.fallbackPort == nil {
                                        $0.fallbackPort = port.rawValue
                                    }
                                }
                            }
                        }
                    case .failed, .cancelled:
                        break
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        }

        browser.stateUpdateHandler = { browserState in
            if case .failed = browserState {
                finish(with: nil)
            }
        }

        browser.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + max(0.3, timeoutSeconds))
        browser.cancel()

        return state.withLock { s in
            for conn in s.activeConnections {
                conn.cancel()
            }
            s.activeConnections.removeAll()
            return s.resolvedPort ?? s.fallbackPort
        }
    }
}

// MARK: - TCP Reachability Probe

public enum JITEndpointProbeResult: Equatable, Sendable {
    case reachable(host: String, port: UInt16)
    case connectionRefused(host: String, port: UInt16)
    case unreachable(host: String, port: UInt16, reason: String)
}

public enum JITEndpointProbe {
    /// Synchronously probes TCP reachability to `host:port` (safe to call on a dedicated background queue).
    public static func probe(
        host: String,
        port: UInt16,
        timeoutSeconds: Double = 3.0
    ) -> JITEndpointProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return .unreachable(host: host, port: port, reason: "Invalid port \(port).")
        }

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "com.bertonicsoftwares.SideCove.jit.endpointProbe")
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = OSAllocatedUnfairLock<JITEndpointProbeResult?>(initialState: nil)

        func settle(_ value: JITEndpointProbeResult) {
            let shouldSignal = resultBox.withLock { current -> Bool in
                guard current == nil else { return false }
                current = value
                return true
            }
            guard shouldSignal else { return }
            connection.stateUpdateHandler = nil
            connection.cancel()
            semaphore.signal()
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                settle(.reachable(host: host, port: port))
            case .waiting(let error), .failed(let error):
                if case .posix(let code) = error, code == .ECONNREFUSED {
                    settle(.connectionRefused(host: host, port: port))
                } else if case .failed = state {
                    settle(.unreachable(host: host, port: port, reason: error.localizedDescription))
                }
            case .cancelled:
                settle(.unreachable(host: host, port: port, reason: "Probe cancelled."))
            default:
                break
            }
        }

        connection.start(queue: queue)
        let waitResult = semaphore.wait(timeout: .now() + max(0.5, timeoutSeconds))
        if waitResult == .timedOut {
            settle(.unreachable(
                host: host,
                port: port,
                reason: "Timed out connecting to \(host):\(port). Ensure LocalDevVPN or StosVPN is active."
            ))
        }

        return resultBox.withLock {
            $0 ?? .unreachable(host: host, port: port, reason: "Endpoint probe did not complete.")
        }
    }
}

// MARK: - RAII Remote Pairing RSD Tunnel Session

/// Owns a fresh `RpPairingFileHandle`, `AdapterHandle`, and `RsdHandshakeHandle`.
/// Always closes handles in reverse acquisition order when freed or deallocated.
public final class RSDTunnelSession: @unchecked Sendable {
    public let endpointHost: String
    public let endpointPort: UInt16
    public let pairingFile: OpaquePointer
    public let adapter: OpaquePointer
    public let handshake: OpaquePointer

    private var isClosed = false
    private let closeLock = NSLock()

    private init(
        endpointHost: String,
        endpointPort: UInt16,
        pairingFile: OpaquePointer,
        adapter: OpaquePointer,
        handshake: OpaquePointer
    ) {
        self.endpointHost = endpointHost
        self.endpointPort = endpointPort
        self.pairingFile = pairingFile
        self.adapter = adapter
        self.handshake = handshake
    }

    deinit {
        close()
    }

    public func close() {
        closeLock.lock()
        guard !isClosed else {
            closeLock.unlock()
            return
        }
        isClosed = true
        closeLock.unlock()

        rsd_handshake_free(handshake)
        adapter_free(adapter)
        rp_pairing_file_free(pairingFile)
    }

    /// Opens a fresh Remote Pairing RSD tunnel using either an on-disk plist URL or raw plist bytes.
    public static func open(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        resolvedPort: UInt16? = nil
    ) throws -> RSDTunnelSession {
        #if targetEnvironment(simulator)
        throw JITError.simulatorUnsupported
        #else
        var pairingHandle: OpaquePointer?
        switch pairingSource {
        case .fileURL(let url):
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw JITError.missingPairingFile
            }
            if let err = url.path.withCString({ rp_pairing_file_read($0, &pairingHandle) }) {
                let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to read pairing file").message
                throw JITError.tunnelFailed(detail)
            }
        case .plistData(let data):
            guard !data.isEmpty else {
                throw JITError.missingPairingFile
            }
            let err: UnsafeMutablePointer<IdeviceFfiError>? = data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return nil
                }
                return rp_pairing_file_from_bytes(base, UInt(data.count), &pairingHandle)
            }
            if let err {
                let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to parse pairing file data").message
                throw JITError.tunnelFailed(detail)
            }
        }

        guard let pairingFile = pairingHandle else {
            throw JITError.missingPairingFile
        }

        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        var succeeded = false
        defer {
            if !succeeded {
                if let handshake { rsd_handshake_free(handshake) }
                if let adapter { adapter_free(adapter) }
                rp_pairing_file_free(pairingFile)
            }
        }

        let targetPort = resolvedPort ?? RemotePairingPortResolver.resolvePort(for: configuration)

        var addr = sockaddr_in()
        memset(&addr, 0, MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = targetPort.bigEndian

        let validIP = configuration.deviceAddress.withCString { cHost in
            inet_pton(AF_INET, cHost, &addr.sin_addr) == 1
        }
        guard validIP else {
            throw JITError.invalidEndpoint("Invalid IPv4 address '\(configuration.deviceAddress)'.")
        }

        let hostName = configuration.hostName.isEmpty
            ? JITEndpointConfiguration.defaultHostName
            : configuration.hostName

        let tunnelErr: UnsafeMutablePointer<IdeviceFfiError>? = hostName.withCString { cHostName in
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { sockPtr in
                    tunnel_create_rppairing(
                        sockPtr,
                        idevice_socklen_t(MemoryLayout<sockaddr_in>.size),
                        cHostName,
                        pairingFile,
                        nil,
                        nil,
                        &adapter,
                        &handshake
                    )
                }
            }
        }

        if let tunnelErr {
            let detail = IdeviceFFIUtil.consumeError(tunnelErr, fallback: "RSD tunnel handshake failed").message
            throw JITError.tunnelFailed(detail)
        }

        guard let openedAdapter = adapter, let openedHandshake = handshake else {
            throw JITError.tunnelFailed("RSD tunnel returned empty handles.")
        }

        succeeded = true
        return RSDTunnelSession(
            endpointHost: configuration.deviceAddress,
            endpointPort: targetPort,
            pairingFile: pairingFile,
            adapter: openedAdapter,
            handshake: openedHandshake
        )
        #endif
    }
}
