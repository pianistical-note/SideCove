import Foundation
import IDevice
import os

/// Runs a dedicated `heartbeat_connect_rsd` Marco/Polo loop on a separate RSD tunnel
/// while a TXM JIT debug session is active so iOS does not tear down the RSD connection.
public final class JITHeartbeatLoop: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "com.bertonicsoftwares.SideCove.jit.heartbeat",
        qos: .utility
    )
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let tunnelBox = OSAllocatedUnfairLock<RSDTunnelSession?>(initialState: nil)

    public init() {}

    deinit {
        stop()
    }

    public func start(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        resolvedPort: UInt16? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        stopped.withLock { $0 = false }
        queue.async { [weak self] in
            guard let self else { return }
            self.runLoop(
                pairingSource: pairingSource,
                configuration: configuration,
                resolvedPort: resolvedPort,
                onLog: onLog
            )
        }
    }

    public func stop() {
        let shouldClose = stopped.withLock { alreadyStopped -> Bool in
            if alreadyStopped { return false }
            alreadyStopped = true
            return true
        }
        guard shouldClose else { return }

        // Closing the dedicated tunnel interrupts any blocking `heartbeat_get_marco` wait.
        let tunnel = tunnelBox.withLock { current -> RSDTunnelSession? in
            let existing = current
            current = nil
            return existing
        }
        tunnel?.close()
    }

    private func isStopped() -> Bool {
        stopped.withLock { $0 }
    }

    private func runLoop(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        resolvedPort: UInt16?,
        onLog: (@Sendable (String) -> Void)?
    ) {
        guard !isStopped() else { return }

        let tunnel: RSDTunnelSession
        do {
            tunnel = try RSDTunnelSession.open(
                pairingSource: pairingSource,
                configuration: configuration,
                resolvedPort: resolvedPort
            )
        } catch {
            onLog?("[Heartbeat] Could not open heartbeat tunnel: \(error.localizedDescription)")
            return
        }

        if isStopped() {
            tunnel.close()
            return
        }

        tunnelBox.withLock { $0 = tunnel }
        defer {
            let existing = tunnelBox.withLock { current -> RSDTunnelSession? in
                let value = current
                current = nil
                return value
            }
            existing?.close()
        }

        var client: OpaquePointer?
        if let err = heartbeat_connect_rsd(tunnel.adapter, tunnel.handshake, &client) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "heartbeat connect failed").message
            onLog?("[Heartbeat] \(detail)")
            return
        }
        guard let heartbeatClient = client else { return }
        defer { heartbeat_client_free(heartbeatClient) }

        var interval: UInt64 = 15
        while !isStopped() {
            var nextInterval: UInt64 = 0
            if let marcoErr = heartbeat_get_marco(heartbeatClient, interval, &nextInterval) {
                let detail = IdeviceFFIUtil.consumeError(marcoErr, fallback: "heartbeat stopped").message
                if !isStopped() {
                    onLog?("[Heartbeat] Ended: \(detail)")
                }
                break
            }
            if nextInterval > 0 {
                interval = nextInterval
            }
            guard !isStopped() else { break }

            if let poloErr = heartbeat_send_polo(heartbeatClient) {
                let detail = IdeviceFFIUtil.consumeError(poloErr, fallback: "heartbeat polo failed").message
                if !isStopped() {
                    onLog?("[Heartbeat] Polo error: \(detail)")
                }
                break
            }
        }
    }
}
