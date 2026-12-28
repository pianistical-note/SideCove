//
//  AppInstallerEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Darwin
import Foundation
import IDevice

// MARK: - Installer Progress & Errors

nonisolated enum AppInstallStageProgress: Sendable {
    case connectingTunnel
    case uploading(Double)
    case installing(Double)
    case completed
}

nonisolated enum AppInstallError: LocalizedError, Sendable {
    case missingPairingFile
    case vpnNotConnected
    case invalidPeerAddress(String)
    case tunnelFailed(String)
    case afcFailed(String)
    case misagentFailed(String)
    case installationFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingPairingFile:
            return "No Remote Pairing file found. Pair this device in Settings → Remote Pairing first."
        case .vpnNotConnected:
            return "Loopback VPN is not connected. Enable LocalDevVPN or StosVPN before installing."
        case .invalidPeerAddress(let host):
            return "Invalid loopback VPN peer IP address: \(host)."
        case .tunnelFailed(let detail):
            return Self.friendlyTunnelMessage(from: detail)
        case .afcFailed(let detail):
            return "Failed uploading signed IPA to device staging: \(detail)"
        case .misagentFailed(let detail):
            return Self.friendlyMisagentMessage(from: detail)
        case .installationFailed(let detail):
            return Self.friendlyInstallationMessage(from: detail)
        }
    }

    /// Returns true when a `misagent` failure is specific to provisioning profile handling or service
    /// availability (not a broken VPN/tunnel, invalid pairing, or Apple team ban), meaning falling back
    /// to a full re-sign + `installation_proxy` install can rescue the refresh.
    var isFallbackEligibleForFullReSign: Bool {
        switch self {
        case .misagentFailed(let detail):
            return Self.isFallbackEligibleMisagentDetail(detail)
        default:
            return false
        }
    }

    static func isFallbackEligibleMisagentDetail(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        let nonFallbackSignals = [
            "0xe8008024",
            "banned",
            "invalidhostid",
            "brokenpipe",
            "broken pipe",
            "unexpectedeof",
            "eof",
            "connection refused",
            "timed out",
            "timeout",
            "network is unreachable",
            "host is down",
            "no route to host"
        ]
        return !nonFallbackSignals.contains(where: { lower.contains($0) })
    }

    private static func friendlyTunnelMessage(from raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("connection refused") || lower.contains("os error 61") {
            return "Remote Pairing refused the connection (\(raw)). On Cellular without Wi-Fi, iOS blocks loopback connections until Airplane Mode is ON (turning off Cellular Data alone isn't enough) with LocalDevVPN, StosVPN, or a loopback proxy active."
        }
        if lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("no route to host")
            || lower.contains("network is unreachable")
            || lower.contains("host is down") {
            return "Could not reach the Remote Pairing tunnel (\(raw)). Make sure LocalDevVPN or StosVPN is active. If you are on Cellular without Wi-Fi, enable Allow Over Cellular Data in Settings → Loopback VPN."
        }
        return "Could not open Remote Pairing RSD tunnel: \(raw)"
    }

    private static func friendlyMisagentMessage(from raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("0xe8008024") || lower.contains("banned") {
            return "iOS rejected the provisioning profile as banned (\(raw))."
        }
        if lower.contains("invalidhostid") {
            return "Device pairing is no longer trusted (\(raw)). Re-pair this device in Settings → Remote Pairing."
        }
        if lower.contains("brokenpipe") || lower.contains("broken pipe") || lower.contains("unexpectedeof") {
            return "Provisioning profile connection dropped (\(raw)). Make sure your loopback VPN is active and try again."
        }
        return "Failed installing provisioning profile via misagent: \(raw)"
    }

    private static func friendlyInstallationMessage(from raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("applicationverificationfailed") || lower.contains("0xe8008015") {
            return "iOS rejected the code signature (\(raw)). Check that your certificate or provisioning profile matches this device and requested entitlements."
        }
        if lower.contains("mismatchedapplicationidentifierentitlement") || lower.contains("0xe8008016") {
            return "Entitlements mismatch (\(raw)). One of the requested special entitlements or bundle IDs is not authorized by your provisioning profile."
        }
        if lower.contains("0xe800801c") || lower.contains("maximum number of installed apps") {
            return "Free Apple ID active app limit reached (3 apps). Deactivate or remove an installed app before installing another."
        }
        if lower.contains("devicenotprovisioned") || lower.contains("0xe8008019") {
            return "This device UDID is not included in the selected provisioning profile (\(raw))."
        }
        return "Device installation failed: \(raw)"
    }
}

// MARK: - Fast Profile-Only Refresh Models (misagent)

nonisolated struct MisagentProfileBatchItem: Sendable {
    let appID: UUID
    let appName: String
    let profiles: [Data]
}

nonisolated struct MisagentProfileBatchOutcome: Sendable {
    let appID: UUID
    let errorMessage: String?

    var succeeded: Bool { errorMessage == nil }
}

nonisolated enum MisagentBatchProgress: Sendable {
    case connectingTunnel
    case installing(appID: UUID, fraction: Double)
    case completed
}

// MARK: - On-Device RPPairing + RSD + AFC + InstallationProxy + Misagent Installer

nonisolated enum AppInstallerEngine {
    /// Installs one or more provisioning profiles directly via `com.apple.misagent` over RSD
    /// without unpacking, re-signing, uploading an IPA, or invoking `installation_proxy`.
    static func installProvisioningProfiles(
        _ profiles: [Data],
        appID: UUID,
        appName: String,
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16,
        onProgress: @escaping @Sendable (MisagentBatchProgress) -> Void
    ) async throws {
        let outcomes = try await installProvisioningProfileBatch(
            [MisagentProfileBatchItem(appID: appID, appName: appName, profiles: profiles)],
            pairingFileURL: pairingFileURL,
            hostName: hostName,
            peerHost: peerHost,
            peerPort: peerPort,
            onProgress: onProgress
        )
        if let firstError = outcomes.first?.errorMessage {
            throw AppInstallError.misagentFailed(firstError)
        }
    }

    /// Opens a single Remote Pairing RSD tunnel and sequentially installs provisioning profiles
    /// for one or more apps through `com.apple.misagent`, avoiding overlapping `misagent` channels
    /// and duplicate RSD handshakes during Refresh All.
    static func installProvisioningProfileBatch(
        _ items: [MisagentProfileBatchItem],
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16,
        onProgress: @escaping @Sendable (MisagentBatchProgress) -> Void
    ) async throws -> [MisagentProfileBatchOutcome] {
        guard !items.isEmpty else { return [] }
        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            throw AppInstallError.missingPairingFile
        }

        return try await Task.detached(priority: .userInitiated) {
            onProgress(.connectingTunnel)

            var tunnel: RSDTunnelHandles? = try openRSDTunnel(
                pairingFileURL: pairingFileURL,
                hostName: hostName,
                peerHost: peerHost,
                peerPort: peerPort
            )
            var misagentClient: OpaquePointer?

            func closeTunnel() {
                if let existing = misagentClient {
                    misagent_client_free(existing)
                    misagentClient = nil
                }
                if let activeTunnel = tunnel {
                    rsd_handshake_free(activeTunnel.handshake)
                    adapter_free(activeTunnel.adapter)
                    rp_pairing_file_free(activeTunnel.pairingFile)
                    tunnel = nil
                }
            }

            defer {
                closeTunnel()
            }

            func connectMisagent(reopenTunnel: Bool = false) throws -> OpaquePointer {
                if reopenTunnel {
                    closeTunnel()
                    tunnel = try openRSDTunnel(
                        pairingFileURL: pairingFileURL,
                        hostName: hostName,
                        peerHost: peerHost,
                        peerPort: peerPort
                    )
                } else if let existing = misagentClient {
                    misagent_client_free(existing)
                    misagentClient = nil
                }
                guard let activeTunnel = tunnel else {
                    throw AppInstallError.tunnelFailed("RSD tunnel is not open.")
                }
                var client: OpaquePointer?
                if let err = misagent_connect_rsd(activeTunnel.adapter, activeTunnel.handshake, &client) {
                    throw AppInstallError.misagentFailed(consumeError(err))
                }
                guard let client else {
                    throw AppInstallError.misagentFailed("Could not open misagent session over RSD.")
                }
                misagentClient = client
                return client
            }

            func isTransientTransportError(_ message: String) -> Bool {
                let lower = message.lowercased()
                return lower.contains("broken")
                    || lower.contains("eof")
                    || lower.contains("closed")
                    || lower.contains("reset")
                    || lower.contains("timeout")
                    || lower.contains("socket")
            }

            var activeClient: OpaquePointer
            do {
                activeClient = try connectMisagent()
            } catch let error as AppInstallError {
                if case .misagentFailed(let detail) = error, isTransientTransportError(detail) {
                    activeClient = try connectMisagent(reopenTunnel: true)
                } else {
                    throw error
                }
            }

            var outcomes: [MisagentProfileBatchOutcome] = []
            outcomes.reserveCapacity(items.count)

            for item in items {
                guard !item.profiles.isEmpty else {
                    outcomes.append(MisagentProfileBatchOutcome(appID: item.appID, errorMessage: nil))
                    continue
                }

                onProgress(.installing(appID: item.appID, fraction: 0.05))
                var itemError: String?

                for (profileIndex, profileData) in item.profiles.enumerated() {
                    let installOnce: (OpaquePointer) -> String? = { client in
                        let err: UnsafeMutablePointer<IdeviceFfiError>? = profileData.withUnsafeBytes { rawBuf in
                            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                                return nil
                            }
                            return misagent_install(client, basePtr, profileData.count)
                        }
                        return err.map { consumeError($0) }
                    }

                    if let firstErr = installOnce(activeClient) {
                        if isTransientTransportError(firstErr) {
                            // First retry by reopening misagent on the active RSD tunnel; if that fails,
                            // rebuild the RSD tunnel once before surfacing the error.
                            var recovered = false
                            if let reconnected = try? connectMisagent(reopenTunnel: false) {
                                activeClient = reconnected
                                if installOnce(activeClient) == nil {
                                    recovered = true
                                }
                            }
                            if !recovered,
                               let freshClient = try? connectMisagent(reopenTunnel: true) {
                                activeClient = freshClient
                                if let finalErr = installOnce(activeClient) {
                                    itemError = finalErr
                                    break
                                }
                                recovered = true
                            }
                            if !recovered {
                                itemError = firstErr
                                break
                            }
                        } else {
                            itemError = firstErr
                            break
                        }
                    }

                    let fraction = Double(profileIndex + 1) / Double(item.profiles.count)
                    onProgress(.installing(appID: item.appID, fraction: fraction))
                }

                outcomes.append(MisagentProfileBatchOutcome(appID: item.appID, errorMessage: itemError))
            }

            onProgress(.completed)
            return outcomes
        }.value
    }

    private struct RSDTunnelHandles {
        let pairingFile: OpaquePointer
        let adapter: OpaquePointer
        let handshake: OpaquePointer
    }

    private static func openRSDTunnel(
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16
    ) throws -> RSDTunnelHandles {
        var pairingFile: OpaquePointer?
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?

        var succeeded = false
        defer {
            if !succeeded {
                if let handshake {
                    rsd_handshake_free(handshake)
                }
                if let adapter {
                    adapter_free(adapter)
                }
                if let pairingFile {
                    rp_pairing_file_free(pairingFile)
                }
            }
        }

        // 1. Load RpPairingFile plist generated by SideCove's RPPairingEngine
        if let err = rp_pairing_file_read(pairingFileURL.path, &pairingFile) {
            throw AppInstallError.tunnelFailed(consumeError(err))
        }
        guard let pairingFile else {
            throw AppInstallError.missingPairingFile
        }

        // 2. Establish Remote Pairing -> CDTunnel -> RSD handshake over loopback VPN
        var addr = sockaddr_in()
        memset(&addr, 0, MemoryLayout.size(ofValue: addr))
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = peerPort.bigEndian

        guard inet_pton(AF_INET, peerHost, &addr.sin_addr) == 1 else {
            throw AppInstallError.invalidPeerAddress(peerHost)
        }

        let resolvedHostName = hostName.isEmpty ? "SideCove" : hostName
        let tunnelErr: UnsafeMutablePointer<IdeviceFfiError>? = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { sockPtr in
                tunnel_create_rppairing(
                    sockPtr,
                    idevice_socklen_t(MemoryLayout<sockaddr_in>.size),
                    resolvedHostName,
                    pairingFile,
                    nil,
                    nil,
                    &adapter,
                    &handshake
                )
            }
        }
        if let tunnelErr {
            throw AppInstallError.tunnelFailed(consumeError(tunnelErr))
        }
        guard let adapter, let handshake else {
            throw AppInstallError.tunnelFailed("RSD handshake completed without an active tunnel handle.")
        }

        succeeded = true
        return RSDTunnelHandles(pairingFile: pairingFile, adapter: adapter, handshake: handshake)
    }

    static func installSignedIPA(
        ipaURL: URL,
        pairingFileURL: URL,
        hostName: String,
        peerHost: String,
        peerPort: UInt16,
        useUpgrade: Bool = false,
        isHostSelfInstall: Bool = false,
        onUploadFinished: (@Sendable () -> Void)? = nil,
        onProgress: @escaping @Sendable (AppInstallStageProgress) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            throw AppInstallError.afcFailed("Signed IPA file is missing from staging.")
        }
        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            throw AppInstallError.missingPairingFile
        }

        try await Task.detached(priority: .userInitiated) {
            onProgress(.connectingTunnel)

            let tunnel = try openRSDTunnel(
                pairingFileURL: pairingFileURL,
                hostName: hostName,
                peerHost: peerHost,
                peerPort: peerPort
            )
            var afcClient: OpaquePointer?
            var afcFile: OpaquePointer?
            var installProxy: OpaquePointer?

            defer {
                if let afcFile {
                    _ = afc_file_close(afcFile)
                }
                if let afcClient {
                    afc_client_free(afcClient)
                }
                if let installProxy {
                    installation_proxy_client_free(installProxy)
                }
                rsd_handshake_free(tunnel.handshake)
                adapter_free(tunnel.adapter)
                rp_pairing_file_free(tunnel.pairingFile)
            }

            // 3. Connect to AFC over RSD and upload signed IPA to /PublicStaging/<uuid>.ipa
            if let err = afc_client_connect_rsd(tunnel.adapter, tunnel.handshake, &afcClient) {
                throw AppInstallError.afcFailed(consumeError(err))
            }
            guard let openedAFC = afcClient else {
                throw AppInstallError.afcFailed("Could not open AFC session.")
            }

            let stagingDir = "PublicStaging"
            if let mkErr = afc_make_directory(openedAFC, stagingDir) {
                // PublicStaging may already exist; free error and proceed to open file
                idevice_error_free(mkErr)
            }

            let remotePath = "/\(stagingDir)/SideCove-\(UUID().uuidString).ipa"
            if let err = afc_file_open(openedAFC, remotePath, AfcWrOnly, &afcFile) {
                throw AppInstallError.afcFailed(consumeError(err))
            }
            guard let openedFile = afcFile else {
                throw AppInstallError.afcFailed("AFC did not return a writable file handle.")
            }

            onProgress(.uploading(0))

            let fileHandle = try FileHandle(forReadingFrom: ipaURL)
            defer { try? fileHandle.close() }

            let totalBytes = (try? FileManager.default.attributesOfItem(atPath: ipaURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            let chunkSize = 4 * 1024 * 1024 // 4 MB chunks for low memory footprint on iOS
            var totalSent: Int64 = 0

            while true {
                let chunk = try fileHandle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }

                let writeErr: UnsafeMutablePointer<IdeviceFfiError>? = chunk.withUnsafeBytes { rawBuf in
                    guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return nil
                    }
                    return afc_file_write(openedFile, basePtr, chunk.count)
                }
                if let writeErr {
                    throw AppInstallError.afcFailed(consumeError(writeErr))
                }

                totalSent += Int64(chunk.count)
                if totalBytes > 0 {
                    onProgress(.uploading(min(Double(totalSent) / Double(totalBytes), 1.0)))
                }
            }

            if let closeErr = afc_file_close(openedFile) {
                afcFile = nil
                throw AppInstallError.afcFailed(consumeError(closeErr))
            }
            afcFile = nil
            try? fileHandle.close()
            afc_client_free(openedAFC)
            // Release AFC client before installd takes over (keeps resources minimal during self-upgrade).
            // Resetting outer pointer avoids double-free in defer.
            afcClient = nil
            onProgress(.uploading(1.0))
            onUploadFinished?()

            // 4. Connect to installation_proxy over RSD and install/upgrade staged IPA
            onProgress(.installing(0))
            if let err = installation_proxy_connect_rsd(tunnel.adapter, tunnel.handshake, &installProxy) {
                throw AppInstallError.installationFailed(consumeError(err))
            }
            guard let openedProxy = installProxy else {
                throw AppInstallError.installationFailed("Could not open installation_proxy session.")
            }

            let progressBox = ProgressCallbackBox(onProgress: onProgress)
            let context = Unmanaged.passUnretained(progressBox).toOpaque()

            var installErr: UnsafeMutablePointer<IdeviceFfiError>? = remotePath.withCString { cPath in
                if useUpgrade {
                    return installation_proxy_upgrade_with_callback(
                        openedProxy,
                        cPath,
                        nil,
                        installProgressTrampoline,
                        context
                    )
                }
                return installation_proxy_install_with_callback(
                    openedProxy,
                    cPath,
                    nil,
                    installProgressTrampoline,
                    context
                )
            }

            // If Upgrade failed because iOS expects an Install command, retry once with Install.
            if useUpgrade, let firstErr = installErr {
                let detail = consumeError(firstErr)
                installErr = nil
                let lower = detail.lowercased()
                let shouldRetryWithInstall = lower.contains("not installed")
                    || lower.contains("upgrade")
                    || lower.contains("applicationnotfound")
                if shouldRetryWithInstall {
                    installation_proxy_client_free(openedProxy)
                    installProxy = nil
                    var retryProxy: OpaquePointer?
                    if let connErr = installation_proxy_connect_rsd(tunnel.adapter, tunnel.handshake, &retryProxy) {
                        throw AppInstallError.installationFailed(consumeError(connErr))
                    }
                    installProxy = retryProxy
                    guard let retryProxy else {
                        throw AppInstallError.installationFailed("Could not reopen installation_proxy session.")
                    }
                    installErr = remotePath.withCString { cPath in
                        installation_proxy_install_with_callback(
                            retryProxy,
                            cPath,
                            nil,
                            installProgressTrampoline,
                            context
                        )
                    }
                } else {
                    withExtendedLifetime(progressBox) { }
                    let isSelfKillDisconnect = isHostSelfInstall
                        && progressBox.highestInstallFraction >= 0.6
                        && (lower.contains("broken") || lower.contains("eof") || lower.contains("closed") || lower.contains("reset"))
                    if !isSelfKillDisconnect {
                        throw AppInstallError.installationFailed(detail)
                    }
                }
            }

            withExtendedLifetime(progressBox) { }

            if let installErr {
                let detail = consumeError(installErr)
                let lower = detail.lowercased()
                let isSelfKillDisconnect = isHostSelfInstall
                    && progressBox.highestInstallFraction >= 0.6
                    && (lower.contains("broken") || lower.contains("eof") || lower.contains("closed") || lower.contains("reset"))
                if !isSelfKillDisconnect {
                    throw AppInstallError.installationFailed(detail)
                }
            }

            onProgress(.completed)
        }.value
    }

    private final class ProgressCallbackBox: @unchecked Sendable {
        let onProgress: @Sendable (AppInstallStageProgress) -> Void
        private let lock = NSLock()
        private var maxFraction: Double = 0

        init(onProgress: @escaping @Sendable (AppInstallStageProgress) -> Void) {
            self.onProgress = onProgress
        }

        var highestInstallFraction: Double {
            lock.lock()
            defer { lock.unlock() }
            return maxFraction
        }

        func recordInstallFraction(_ fraction: Double) {
            lock.lock()
            if fraction > maxFraction {
                maxFraction = fraction
            }
            lock.unlock()
            onProgress(.installing(fraction))
        }
    }

    private static let installProgressTrampoline: @convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void = { percent, context in
        guard let context else { return }
        let box = Unmanaged<ProgressCallbackBox>.fromOpaque(context).takeUnretainedValue()
        let fraction = min(max(Double(percent) / 100.0, 0), 1)
        box.recordInstallFraction(fraction)
    }

    private static func consumeError(_ err: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let code = err.pointee.code
        let message: String
        if let msgPtr = err.pointee.message {
            message = String(cString: msgPtr)
        } else {
            message = "Error code \(code)"
        }
        idevice_error_free(err)
        return message
    }
}
