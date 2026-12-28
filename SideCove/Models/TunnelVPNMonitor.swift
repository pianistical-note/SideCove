//
//  TunnelVPNMonitor.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Darwin
import Foundation
import Network
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

/// Describes an active IPv4 `utun` virtual tunnel interface discovered via `getifaddrs()`.
struct TunnelInterfaceInfo: Identifiable, Hashable, Sendable {
    let name: String
    let ipv4Address: String
    let netmask: String?
    let prefixLength: Int?
    let isPointToPoint: Bool
    let ipv6Addresses: [String]
    let matchesLoopbackRange: Bool

    var id: String { "\(name)-\(ipv4Address)" }

    var cidrDisplay: String {
        if let prefixLength {
            return "\(ipv4Address)/\(prefixLength)"
        }
        return ipv4Address
    }

    /// Best-effort label inferred from well-known loopback tunnel IP conventions.
    var inferredProfileName: String {
        switch ipv4Address {
        case "10.7.1.1":
            return "LocalDevVPN (v1.3+)"
        case "10.7.0.0":
            return "LocalDevVPN / StosVPN"
        case "10.7.0.2":
            return "LocalDevVPN (/30)"
        default:
            if ipv4Address.hasPrefix("10.7.") {
                return "Loopback VPN (10.7.x.x)"
            }
            if ipv4Address.hasPrefix("198.18.") || ipv4Address.hasPrefix("198.19.") {
                return "TUN Proxy (Fake-IP)"
            }
            if matchesLoopbackRange {
                return "Custom Loopback Tunnel"
            }
            return "Tunnel VPN"
        }
    }

    /// LocalDevVPN v1.3+ defaults to `10.7.1.1/32` with peer `10.7.0.1/32`, which can hit
    /// iOS `configd` off-link routing issues unless configured with a `/30` or `/24` tunnel mask.
    var usesLegacySlash32LocalDevLayout: Bool {
        ipv4Address == "10.7.1.1" && prefixLength == 32
    }
}

/// High-level tunnel VPN detection state exposed across SideCove's UI.
enum TunnelVPNStatus: Equatable, Sendable {
    /// Active loopback VPN interface detected (e.g. LocalDevVPN, StosVPN, or WireGuard loopback).
    case connected(TunnelInterfaceInfo)
    /// An active IPv4 `utun` tunnel interface exists outside the loopback subnet
    /// (e.g. Clash Mi, Surge, or a general-purpose VPN).
    case otherVPNActive(TunnelInterfaceInfo)
    /// No active IPv4 `utun` tunnel interface detected.
    case disconnected

    var isLoopbackConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var hasAnyTunnelInterface: Bool {
        switch self {
        case .connected, .otherVPNActive:
            return true
        case .disconnected:
            return false
        }
    }

    var activeInterface: TunnelInterfaceInfo? {
        switch self {
        case .connected(let info), .otherVPNActive(let info):
            return info
        case .disconnected:
            return nil
        }
    }

    var shortLabel: String {
        switch self {
        case .connected:
            return "Connected"
        case .otherVPNActive:
            return "Other VPN"
        case .disconnected:
            return "Disconnected"
        }
    }
}

/// Result of an explicit TCP reachability probe against the loopback peer endpoint (e.g. `10.7.0.1:49152`).
enum TunnelProbeResult: Equatable, Sendable {
    case idle
    case probing
    case reachable(host: String, port: UInt16, latencyMs: Int)
    /// TCP received `ECONNREFUSED`, proving packets were reflected back to this device even though
    /// the target port is not currently listening (for instance, `remotepairingd` moved ports).
    case tunnelReflectedPortClosed(host: String, port: UInt16, latencyMs: Int)
    case unreachable(host: String, port: UInt16, reason: String)
}

/// Known external loopback VPN companion apps that support URL-scheme launch detection.
enum CompanionTunnelApp: String, CaseIterable, Identifiable, Sendable {
    case localDevVPN
    case stosVPN

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localDevVPN: "LocalDevVPN"
        case .stosVPN: "StosVPN"
        }
    }

    func enableURL(returnScheme: String) -> URL? {
        switch self {
        case .localDevVPN:
            URL(string: "localdevvpn://enable?scheme=\(returnScheme)")
        case .stosVPN:
            URL(string: "stosvpn://")
        }
    }
}

/// Snapshot produced by `TunnelInterfaceScanner.scan(peerHost:)`.
struct TunnelScanSnapshot: Equatable, Sendable {
    let status: TunnelVPNStatus
    let activeTunnels: [TunnelInterfaceInfo]
    let hasActiveWiFi: Bool
    let hasActiveCellularInterface: Bool
}

/// How SideCove temporarily switches into Airplane Mode on stock iOS so `remotepairingdeviced`
/// accepts connections over the local loopback VPN (`10.7.0.1:49152`).
enum CellularHandoffMode: String, CaseIterable, Identifiable, Sendable {
    case manualPrompt
    case shortcuts

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .manualPrompt: "Manual Airplane Mode (Recommended)"
        case .shortcuts: "Apple Shortcuts (Automatic)"
        }
    }

    var shortLabel: String {
        switch self {
        case .manualPrompt: "Manual"
        case .shortcuts: "Shortcuts"
        }
    }
}

/// Interactive prompt displayed when SideCove needs the user to turn on Airplane Mode
/// via Control Center (either in Manual mode or as a graceful fallback if a Shortcut fails).
struct ManualCellularPrompt: Identifiable, Equatable, Sendable {
    let id = UUID()
    let appName: String?
    let fallbackNote: String?
}

/// Tracks whether SideCove switched into Airplane Mode for an active loopback install/refresh
/// so cellular connectivity can be reliably restored once local transfer finishes.
struct CellularLoopbackLease: Sendable {
    let didDisableCellular: Bool
    let usedShortcut: Bool

    static let none = CellularLoopbackLease(didDisableCellular: false, usedShortcut: false)
}

enum CellularLoopbackError: LocalizedError, Sendable {
    case vpnNotConnected
    case otherVPNUnreachable(interfaceIP: String, peerHost: String, peerPort: UInt16)
    case cellularSideloadingDisabled
    case requiresForegroundForShortcut(shortcutName: String)
    case loopbackStillUnreachable(peerHost: String, peerPort: UInt16, cellularStillActive: Bool)
    case internetNotRestored

    var errorDescription: String? {
        switch self {
        case .vpnNotConnected:
            return "Loopback VPN is not connected. Enable LocalDevVPN, StosVPN, or a loopback proxy before installing or refreshing."
        case .otherVPNUnreachable(let interfaceIP, let peerHost, let peerPort):
            return "Another VPN is active (\(interfaceIP)), and \(peerHost):\(peerPort) did not reflect back to this device. Enable LocalDevVPN or StosVPN, or verify your proxy reflector rule."
        case .cellularSideloadingDisabled:
            return "Wi-Fi is disconnected and Cellular Sideloading is turned off. Connect to Wi-Fi or enable Allow Over Cellular Data in Settings → Loopback VPN."
        case .requiresForegroundForShortcut(let shortcutName):
            return "SideCove must be open in the foreground to run the \"\(shortcutName)\" Shortcut for Airplane Mode handoff."
        case .loopbackStillUnreachable(let peerHost, let peerPort, let cellularStillActive):
            if cellularStillActive {
                return "Cellular radio is still active, so iOS refused \(peerHost):\(peerPort). Turn ON Airplane Mode (turning off Cellular Data alone isn't enough) and try again."
            }
            return "Loopback endpoint \(peerHost):\(peerPort) is still unreachable. Make sure Airplane Mode is ON and your Loopback VPN is connected, then try again."
        case .internetNotRestored:
            return "Network did not reconnect in time to contact Apple servers. Turn off Airplane Mode (or connect to Wi-Fi) and retry."
        }
    }
}

/// Outcome of invoking an Apple Shortcut via `shortcuts://x-callback-url/run-shortcut`.
enum ShortcutRunOutcome: Equatable, Sendable {
    case succeeded
    case cancelled
    case failed(String)
    case couldNotOpen
}

/// Low-level BSD `getifaddrs()` scanner for active `utun*` IPv4 tunnel interfaces.
///
/// Inspects `AF_INET` entries directly without discarding interfaces that also carry iOS-assigned
/// link-local `fe80::` IPv6 addresses.
nonisolated enum TunnelInterfaceScanner {
    private struct RawInterfaceAccumulator {
        var isPointToPoint: Bool = false
        var ipv4Entries: [(address: String, netmask: String?, prefixLength: Int?)] = []
        var ipv6Addresses: [String] = []
    }

    static func scan(peerHost: String) -> TunnelScanSnapshot {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return TunnelScanSnapshot(
                status: .disconnected,
                activeTunnels: [],
                hasActiveWiFi: false,
                hasActiveCellularInterface: false
            )
        }
        defer { freeifaddrs(ifaddrPointer) }

        var utunMap: [String: RawInterfaceAccumulator] = [:]
        var hasActiveWiFi = false
        var hasActiveCellularInterface = false

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            let isUpAndRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            guard isUpAndRunning, let addr = current.pointee.ifa_addr else { continue }

            let name = String(cString: current.pointee.ifa_name)
            let family = Int32(addr.pointee.sa_family)

            // Match any Wi-Fi / LAN interface (`en0`, `en2`, etc.) with a non-link-local IPv4 address.
            if isLANInterfaceName(name),
               family == AF_INET,
               let ip = numericAddress(from: addr),
               !isLinkLocalOrLoopbackIPv4(ip) {
                hasActiveWiFi = true
            }

            // Match ANY active cellular PDP context (`pdp_ip0`, `pdp_ip1`, `pdp_ip2`, …).
            // Turning off Cellular Data alone leaves VoLTE/IMS `pdp_ip1+` interfaces up, which still
            // causes iOS `remotepairingdeviced` to refuse loopback connections (os error 61).
            // Only Airplane Mode brings all `pdp_ip*` interfaces down.
            if isCellularInterfaceName(name) {
                if family == AF_INET,
                   let ip = numericAddress(from: addr),
                   !isLinkLocalOrLoopbackIPv4(ip) {
                    hasActiveCellularInterface = true
                } else if family == AF_INET6,
                          let ip6 = numericAddress(from: addr),
                          !ip6.lowercased().hasPrefix("fe80:") {
                    hasActiveCellularInterface = true
                }
            }

            guard name.hasPrefix("utun") || name.hasPrefix("ipsec") else { continue }

            var accumulator = utunMap[name] ?? RawInterfaceAccumulator()
            if (flags & IFF_POINTOPOINT) != 0 {
                accumulator.isPointToPoint = true
            }

            switch family {
            case AF_INET:
                if let ip = numericAddress(from: addr) {
                    let netmaskString = current.pointee.ifa_netmask.flatMap { maskPtr -> String? in
                        guard Int32(maskPtr.pointee.sa_family) == AF_INET else { return nil }
                        return numericAddress(from: maskPtr)
                    }
                    let prefix = netmaskString.flatMap(prefixLength(forNetmask:))
                    if !accumulator.ipv4Entries.contains(where: { $0.address == ip }) {
                        accumulator.ipv4Entries.append((ip, netmaskString, prefix))
                    }
                }
            case AF_INET6:
                if let ip6 = numericAddress(from: addr), !accumulator.ipv6Addresses.contains(ip6) {
                    accumulator.ipv6Addresses.append(ip6)
                }
            default:
                break
            }

            utunMap[name] = accumulator
        }

        // Convert interfaces with at least one active IPv4 address into TunnelInterfaceInfo entries.
        // System-internal utun interfaces with only link-local IPv6 (fe80::) are intentionally ignored.
        var tunnels: [TunnelInterfaceInfo] = []
        for (name, acc) in utunMap {
            for entry in acc.ipv4Entries {
                let matchesLoopback = isLoopbackTunnelAddress(
                    entry.address,
                    netmask: entry.netmask,
                    prefixLength: entry.prefixLength,
                    peerHost: peerHost
                )
                tunnels.append(
                    TunnelInterfaceInfo(
                        name: name,
                        ipv4Address: entry.address,
                        netmask: entry.netmask,
                        prefixLength: entry.prefixLength,
                        isPointToPoint: acc.isPointToPoint,
                        ipv6Addresses: acc.ipv6Addresses,
                        matchesLoopbackRange: matchesLoopback
                    )
                )
            }
        }

        tunnels.sort { lhs, rhs in
            let lhsRank = interfaceSortRank(lhs)
            let rhsRank = interfaceSortRank(rhs)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let status: TunnelVPNStatus
        if let loopbackMatch = tunnels.first(where: \.matchesLoopbackRange) {
            status = .connected(loopbackMatch)
        } else if let otherTunnel = tunnels.first {
            status = .otherVPNActive(otherTunnel)
        } else {
            status = .disconnected
        }

        return TunnelScanSnapshot(
            status: status,
            activeTunnels: tunnels,
            hasActiveWiFi: hasActiveWiFi,
            hasActiveCellularInterface: hasActiveCellularInterface
        )
    }

    nonisolated static func isLoopbackTunnelAddress(
        _ ipv4: String,
        netmask: String?,
        prefixLength: Int?,
        peerHost: String
    ) -> Bool {
        guard let ipValue = parseIPv4(ipv4) else { return false }

        // Standard LocalDevVPN / StosVPN / WireGuard loopback range: 10.7.0.0/16
        // Covers 10.7.1.1 (v1.3+), 10.7.0.0 (legacy), 10.7.0.2 (/30), 10.7.0.10 (WireGuard), etc.
        let topTwoOctets = ipValue >> 16
        if topTwoOctets == (10 << 8) | 7 {
            return true
        }

        // If the user configured a custom non-10.7.x.x peer IP, also match a tunnel interface
        // in the same /24 subnet or whose configured CIDR subnet contains the peer IP.
        guard let peerValue = parseIPv4(peerHost) else { return false }
        let peerTopTwoOctets = peerValue >> 16
        guard peerTopTwoOctets != ((10 << 8) | 7) else { return false }

        if (ipValue >> 8) == (peerValue >> 8) {
            return true
        }

        if let netmask,
           let maskValue = parseIPv4(netmask),
           let prefixLength,
           prefixLength >= 16 && prefixLength <= 30 {
            return (ipValue & maskValue) == (peerValue & maskValue)
        }

        return false
    }

    nonisolated private static func interfaceSortRank(_ info: TunnelInterfaceInfo) -> Int {
        switch info.ipv4Address {
        case "10.7.1.1", "10.7.0.0", "10.7.0.2":
            return 0
        default:
            if info.matchesLoopbackRange {
                return 1
            }
            if info.ipv4Address.hasPrefix("198.18.") || info.ipv4Address.hasPrefix("198.19.") {
                return 2
            }
            return 3
        }
    }

    nonisolated private static func numericAddress(from addr: UnsafePointer<sockaddr>) -> String? {
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = getnameinfo(
            addr,
            socklen_t(addr.pointee.sa_len),
            &hostBuffer,
            socklen_t(hostBuffer.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        guard result == 0 else { return nil }
        let raw = String(cString: hostBuffer)
        // Strip IPv6 scope ID suffix (e.g. "fe80::1%utun4") for cleaner display.
        if let percentIndex = raw.firstIndex(of: "%") {
            return String(raw[..<percentIndex])
        }
        return raw
    }

    nonisolated static func parseIPv4(_ address: String) -> UInt32? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var inAddr = in_addr()
        guard trimmed.withCString({ inet_pton(AF_INET, $0, &inAddr) }) == 1 else {
            return nil
        }
        return UInt32(bigEndian: inAddr.s_addr)
    }

    nonisolated private static func isLANInterfaceName(_ name: String) -> Bool {
        guard name.hasPrefix("en"), name.count > 2 else { return false }
        return name.dropFirst(2).allSatisfy(\.isNumber)
    }

    nonisolated private static func isCellularInterfaceName(_ name: String) -> Bool {
        guard name.hasPrefix("pdp_ip"), name.count > 6 else { return false }
        return name.dropFirst(6).allSatisfy(\.isNumber)
    }

    nonisolated private static func isLinkLocalOrLoopbackIPv4(_ ip: String) -> Bool {
        ip.hasPrefix("169.254.") || ip.hasPrefix("127.") || ip == "0.0.0.0"
    }

    nonisolated private static func prefixLength(forNetmask netmask: String) -> Int? {
        guard let mask = parseIPv4(netmask) else { return nil }
        // Verify contiguous leading 1-bits (inverted mask + 1 is a power of two or zero).
        let inverted = ~mask
        guard (inverted & (inverted &+ 1)) == 0 else { return nil }
        return mask.nonzeroBitCount
    }
}

/// Live `@Observable` monitor for LocalDevVPN and compatible local loopback tunnel VPNs,
/// plus cellular-data handoff orchestration for sideloading and refreshing without Wi-Fi.
@Observable
final class TunnelVPNMonitor {
    static let defaultPeerHost = "10.7.0.1"
    static let defaultPeerPort: UInt16 = 49152
    static let callbackURLScheme = "sidecove"
    static let defaultTurnOffDataShortcut = "AirplaneOn"
    static let defaultTurnOnDataShortcut = "AirplaneOff"

    private enum DefaultsKeys {
        static let peerHost = "SideCove.TunnelVPN.peerHost"
        static let peerPort = "SideCove.TunnelVPN.peerPort"
        static let allowCellularSideloading = "SideCove.TunnelVPN.allowCellularSideloading"
        static let cellularHandoffMode = "SideCove.TunnelVPN.cellularHandoffModeV2"
        static let turnOffDataShortcutName = "SideCove.TunnelVPN.airplaneOnShortcutName"
        static let turnOnDataShortcutName = "SideCove.TunnelVPN.airplaneOffShortcutName"
        static let hasPendingCellularRestore = "SideCove.TunnelVPN.hasPendingCellularRestore"
        static let pendingCellularRestoreUsedShortcut = "SideCove.TunnelVPN.pendingCellularRestoreUsedShortcut"
    }

    private(set) var status: TunnelVPNStatus = .disconnected
    private(set) var activeTunnels: [TunnelInterfaceInfo] = []
    private(set) var hasActiveWiFi: Bool = false
    private(set) var hasActiveCellular: Bool = false
    private(set) var hasInternetPath: Bool = true
    private(set) var networkPathSummary: String = "Checking…"
    private(set) var lastCheckedAt: Date = Date()
    private(set) var probeResult: TunnelProbeResult = .idle

    /// Active manual handoff prompt when waiting for the user to toggle Cellular Data off in Control Center.
    private(set) var pendingManualCellularPrompt: ManualCellularPrompt?

    /// Non-blocking reminder shown after a manual offline install/refresh until Cellular Data or Wi-Fi returns.
    private(set) var cellularRestoreReminderActive: Bool = false

    /// True when the device is on Cellular Data without an active Wi-Fi interface.
    var isCellularOnly: Bool {
        !hasActiveWiFi && hasActiveCellular
    }

    /// True when both Wi-Fi and Cellular Data are off (the offline state where stock iOS allows local loopback).
    var isOfflineForLoopback: Bool {
        !hasActiveWiFi && !hasActiveCellular
    }

    var peerHost: String {
        didSet {
            if !inMemoryOnly {
                UserDefaults.standard.set(peerHost, forKey: DefaultsKeys.peerHost)
            }
            refresh()
        }
    }

    var peerPort: UInt16 {
        didSet {
            if !inMemoryOnly {
                UserDefaults.standard.set(Int(peerPort), forKey: DefaultsKeys.peerPort)
            }
        }
    }

    var allowCellularSideloading: Bool {
        didSet {
            if !inMemoryOnly {
                UserDefaults.standard.set(allowCellularSideloading, forKey: DefaultsKeys.allowCellularSideloading)
            }
        }
    }

    var cellularHandoffMode: CellularHandoffMode {
        didSet {
            if !inMemoryOnly {
                UserDefaults.standard.set(cellularHandoffMode.rawValue, forKey: DefaultsKeys.cellularHandoffMode)
            }
        }
    }

    var turnOffDataShortcutName: String {
        didSet {
            if !inMemoryOnly {
                UserDefaults.standard.set(turnOffDataShortcutName, forKey: DefaultsKeys.turnOffDataShortcutName)
            }
        }
    }

    var turnOnDataShortcutName: String {
        didSet {
            if !inMemoryOnly {
                UserDefaults.standard.set(turnOnDataShortcutName, forKey: DefaultsKeys.turnOnDataShortcutName)
            }
        }
    }

    var effectiveTurnOffDataShortcutName: String {
        let trimmed = turnOffDataShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultTurnOffDataShortcut : trimmed
    }

    var effectiveTurnOnDataShortcutName: String {
        let trimmed = turnOnDataShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultTurnOnDataShortcut : trimmed
    }

    private enum ManualPromptResolution {
        case autoDetectedOffline
        case userContinued
        case cancelled
    }

    private let inMemoryOnly: Bool
    private var isMonitoring = false
    private var hasReceivedPathUpdate = false
    private var pathUsesWiFi = false
    private var pathUsesCellular = false
    private var pathIsSatisfied = true
    private var probeTask: Task<TunnelProbeResult, Never>?
    private let monitorQueue = DispatchQueue(
        label: "com.bertonicsoftwares.SideCove.tunnelVPNMonitor",
        qos: .utility
    )
    private let pathMonitorLock = OSAllocatedUnfairLock<NWPathMonitor?>(initialState: nil)

    // Shortcut x-callback / foreground return coordination
    private var shortcutContinuation: CheckedContinuation<ShortcutRunOutcome, Never>?
    private var shortcutExpectedAction: String?
    private var didLeaveForegroundDuringShortcut = false
    private var shortcutSceneResumeTask: Task<Void, Never>?
    private var shortcutTimeoutTask: Task<Void, Never>?

    // Manual Control Center prompt coordination
    private var manualPromptContinuation: CheckedContinuation<ManualPromptResolution, Never>?
    private var manualPromptAutoProbeTask: Task<Void, Never>?

    init(
        autoStart: Bool = true,
        inMemory: Bool = false,
        initialStatus: TunnelVPNStatus? = nil
    ) {
        self.inMemoryOnly = inMemory

        if inMemory {
            self.peerHost = Self.defaultPeerHost
            self.peerPort = Self.defaultPeerPort
            self.allowCellularSideloading = true
            self.cellularHandoffMode = .manualPrompt
            self.turnOffDataShortcutName = Self.defaultTurnOffDataShortcut
            self.turnOnDataShortcutName = Self.defaultTurnOnDataShortcut
            if let initialStatus {
                self.status = initialStatus
                if let iface = initialStatus.activeInterface {
                    self.activeTunnels = [iface]
                }
            }
            self.hasActiveWiFi = true
            self.hasActiveCellular = false
            self.networkPathSummary = "Wi-Fi"
            return
        }

        let defaults = UserDefaults.standard
        let storedHost = defaults.string(forKey: DefaultsKeys.peerHost)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.peerHost = (storedHost?.isEmpty == false ? storedHost : nil) ?? Self.defaultPeerHost

        let storedPort = defaults.integer(forKey: DefaultsKeys.peerPort)
        if storedPort > 0 && storedPort <= Int(UInt16.max) {
            self.peerPort = UInt16(storedPort)
        } else {
            self.peerPort = Self.defaultPeerPort
        }

        if defaults.object(forKey: DefaultsKeys.allowCellularSideloading) != nil {
            self.allowCellularSideloading = defaults.bool(forKey: DefaultsKeys.allowCellularSideloading)
        } else {
            self.allowCellularSideloading = true
        }

        if let rawMode = defaults.string(forKey: DefaultsKeys.cellularHandoffMode),
           let parsedMode = CellularHandoffMode(rawValue: rawMode) {
            self.cellularHandoffMode = parsedMode
        } else {
            self.cellularHandoffMode = .manualPrompt
        }

        let storedOffName = defaults.string(forKey: DefaultsKeys.turnOffDataShortcutName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.turnOffDataShortcutName = (storedOffName?.isEmpty == false ? storedOffName : nil) ?? Self.defaultTurnOffDataShortcut

        let storedOnName = defaults.string(forKey: DefaultsKeys.turnOnDataShortcutName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.turnOnDataShortcutName = (storedOnName?.isEmpty == false ? storedOnName : nil) ?? Self.defaultTurnOnDataShortcut

        if autoStart {
            startMonitoring()
        } else {
            refresh()
        }
    }

    deinit {
        let monitor = pathMonitorLock.withLock { current -> NWPathMonitor? in
            let existing = current
            current = nil
            return existing
        }
        monitor?.cancel()
    }

    func startMonitoring() {
        guard !isMonitoring, !inMemoryOnly else { return }
        isMonitoring = true

        refresh()

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let usesWiFi = path.usesInterfaceType(.wifi)
            let usesCellular = path.usesInterfaceType(.cellular)
            let usesWiredEthernet = path.usesInterfaceType(.wiredEthernet)
            let usesOther = path.usesInterfaceType(.other)
            let isSatisfied = path.status == .satisfied
            let summary = Self.describeNetworkPath(
                status: path.status,
                usesWiFi: usesWiFi,
                usesCellular: usesCellular,
                usesWiredEthernet: usesWiredEthernet,
                usesOther: usesOther
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasReceivedPathUpdate = true
                self.pathUsesWiFi = usesWiFi
                self.pathUsesCellular = usesCellular
                self.pathIsSatisfied = isSatisfied
                self.networkPathSummary = summary
                self.refresh()
            }
        }
        pathMonitorLock.withLock { $0 = monitor }
        monitor.start(queue: monitorQueue)
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false
        let monitor = pathMonitorLock.withLock { current -> NWPathMonitor? in
            let existing = current
            current = nil
            return existing
        }
        monitor?.cancel()
    }

    /// Re-scans active `utun`, Wi-Fi, and cellular interfaces via `getifaddrs()` and `NWPathMonitor`.
    func refresh() {
        let previousStatus = status
        let snapshot = TunnelInterfaceScanner.scan(peerHost: peerHost)

        status = snapshot.status
        activeTunnels = snapshot.activeTunnels
        hasActiveWiFi = snapshot.hasActiveWiFi || (hasReceivedPathUpdate && pathUsesWiFi)
        // Treat cellular as active whenever ANY `pdp_ip*` interface is up (including IMS/VoLTE `pdp_ip1+`)
        // OR `NWPathMonitor` reports cellular. `hasActiveCellular` only becomes false once Airplane Mode
        // brings all cellular radio interfaces down.
        hasActiveCellular = snapshot.hasActiveCellularInterface || (hasReceivedPathUpdate && pathUsesCellular)
        if hasReceivedPathUpdate {
            hasInternetPath = hasActiveWiFi || (pathIsSatisfied && (pathUsesWiFi || pathUsesCellular))
        } else {
            hasInternetPath = snapshot.hasActiveWiFi || snapshot.hasActiveCellularInterface
        }
        lastCheckedAt = Date()

        if networkPathSummary == "Checking…" {
            if hasActiveWiFi {
                networkPathSummary = "Wi-Fi"
            } else if hasActiveCellular {
                networkPathSummary = "Cellular"
            } else {
                networkPathSummary = "Offline (Airplane Mode)"
            }
        }

        if previousStatus != status && probeResult != .probing {
            probeResult = .idle
        }

        // Automatically dismiss the restore reminder once Cellular or Wi-Fi returns.
        if cellularRestoreReminderActive && (hasActiveCellular || hasActiveWiFi) {
            cellularRestoreReminderActive = false
        }

        // Automatically continue if we are showing the Airplane Mode prompt and all cellular radios
        // just dropped (Airplane Mode ON) OR Wi-Fi connected.
        if pendingManualCellularPrompt != nil && (!hasActiveCellular || hasActiveWiFi) {
            resolveManualPrompt(.autoDetectedOffline)
        }

        // If waiting for AirplaneOn shortcut and cellular radios dropped while staying in-app,
        // let the awaiting shortcut finish promptly.
        if shortcutContinuation != nil && shortcutExpectedAction == "off" && (!hasActiveCellular || hasActiveWiFi) {
            resolveShortcutContinuation(.succeeded)
        }
    }

    func resetEndpointDefaults() {
        peerHost = Self.defaultPeerHost
        peerPort = Self.defaultPeerPort
        probeResult = .idle
    }

    func resetCellularShortcutDefaults() {
        turnOffDataShortcutName = Self.defaultTurnOffDataShortcut
        turnOnDataShortcutName = Self.defaultTurnOnDataShortcut
    }

    /// Runs a short TCP reachability check against `<peerHost>:<peerPort>` to confirm
    /// packets reflect back to this device through the tunnel.
    func probePeerEndpoint() async {
        probeTask?.cancel()

        let host = peerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = peerPort
        guard !host.isEmpty else {
            probeResult = .unreachable(host: host, port: port, reason: "Peer IP is empty.")
            return
        }

        probeResult = .probing

        let task = Task { () -> TunnelProbeResult in
            await Self.runTCPProbe(host: host, port: port, timeoutSeconds: 2.0)
        }
        probeTask = task

        let result = await task.value
        guard !Task.isCancelled else { return }
        probeResult = result
        refresh()
    }

    /// Attempts to open a companion loopback VPN app (e.g. `localdevvpn://enable?scheme=sidecove`).
    /// Returns `true` if iOS handed the URL off to the app, or `false` if unavailable.
    @discardableResult
    func openCompanionApp(_ app: CompanionTunnelApp) async -> Bool {
        #if canImport(UIKit)
        guard let url = app.enableURL(returnScheme: Self.callbackURLScheme) else { return false }
        return await UIApplication.shared.open(url)
        #else
        return false
        #endif
    }

    /// Opens the built-in Apple Shortcuts app so the user can create or edit TurnOffData / TurnOnData.
    @discardableResult
    func openShortcutsApp() async -> Bool {
        #if canImport(UIKit)
        guard let url = URL(string: "shortcuts://") else { return false }
        return await UIApplication.shared.open(url)
        #else
        return false
        #endif
    }

    // MARK: - URL Callback & Scene Lifecycle Hooks

    /// Handles incoming `sidecove://` callback URLs (including `x-callback-url` returns from Shortcuts).
    func handleIncomingURL(_ url: URL) {
        refresh()

        guard url.scheme?.caseInsensitiveCompare(Self.callbackURLScheme) == .orderedSame,
              url.host?.caseInsensitiveCompare("cellular-handoff") == .orderedSame else {
            return
        }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        let action = queryItems.first(where: { $0.name == "action" })?.value
        let result = queryItems.first(where: { $0.name == "result" })?.value
        let errorMessage = queryItems.first(where: { $0.name == "errorMessage" })?.value

        if let expected = shortcutExpectedAction, let action, expected != action {
            return
        }

        switch result {
        case "success":
            resolveShortcutContinuation(.succeeded)
        case "cancel":
            resolveShortcutContinuation(.cancelled)
        case "error":
            resolveShortcutContinuation(.failed(errorMessage ?? "Shortcut not found or failed to run."))
        default:
            resolveShortcutContinuation(.succeeded)
        }
    }

    /// Called from `SideCoveApp` when `scenePhase` leaves `.active`.
    func handleSceneDidLeaveForeground() {
        if shortcutContinuation != nil {
            didLeaveForegroundDuringShortcut = true
        }
    }

    /// Called from `SideCoveApp` when `scenePhase` becomes `.active`.
    func handleSceneDidBecomeActive() {
        refresh()

        // If we launched a Shortcut and returned to foreground (e.g., via an "Open App → SideCove"
        // action inside an existing SideStore shortcut), give `onOpenURL` a brief 350ms grace window
        // so `x-error` / `x-cancel` takes precedence if Shortcuts also sent a callback URL.
        if shortcutContinuation != nil && didLeaveForegroundDuringShortcut {
            shortcutSceneResumeTask?.cancel()
            shortcutSceneResumeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled, self.shortcutContinuation != nil else { return }
                self.resolveShortcutContinuation(.succeeded)
            }
        }

        // Check if SideCove was terminated mid-host-self-upgrade while Cellular Data was turned off.
        if !inMemoryOnly && UserDefaults.standard.bool(forKey: DefaultsKeys.hasPendingCellularRestore) {
            let usedShortcut = UserDefaults.standard.bool(forKey: DefaultsKeys.pendingCellularRestoreUsedShortcut)
            clearPendingCellularRestore()

            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self else { return }
                self.refresh()
                guard !self.hasActiveCellular && !self.hasActiveWiFi else { return }
                if usedShortcut {
                    let outcome = await self.runCellularShortcut(
                        named: self.effectiveTurnOnDataShortcutName,
                        action: "on"
                    )
                    if outcome != .succeeded {
                        self.cellularRestoreReminderActive = true
                    }
                } else {
                    self.cellularRestoreReminderActive = true
                }
            }
        }
    }

    func markPendingCellularRestore(usedShortcut: Bool) {
        guard !inMemoryOnly else { return }
        UserDefaults.standard.set(true, forKey: DefaultsKeys.hasPendingCellularRestore)
        UserDefaults.standard.set(usedShortcut, forKey: DefaultsKeys.pendingCellularRestoreUsedShortcut)
    }

    func clearPendingCellularRestore() {
        guard !inMemoryOnly else { return }
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.hasPendingCellularRestore)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.pendingCellularRestoreUsedShortcut)
    }

    // MARK: - Manual Cellular Prompt & Restore Banner Controls

    func confirmManualCellularPrompt() {
        resolveManualPrompt(.userContinued)
    }

    func cancelManualCellularPrompt() {
        resolveManualPrompt(.cancelled)
    }

    func dismissCellularRestoreReminder() {
        cellularRestoreReminderActive = false
    }

    // MARK: - Cellular Loopback Handoff Orchestration

    private enum LoopbackReadinessOutcome {
        case ready
        case cellularStillActive
        case vpnDidNotReconnect
        case endpointRefused(String)
    }

    /// Prepares the local loopback tunnel (`10.7.0.1:49152`) right before AFC / `installation_proxy`
    /// or `misagent` runs, after all online Apple Portal / Anisette / IPA signing steps have finished.
    ///
    /// - On Wi-Fi or already in Airplane Mode: returns `.none` immediately with zero overhead.
    /// - On Cellular without Wi-Fi: stock iOS `remotepairingdeviced` refuses connections on `10.7.0.1:49152`
    ///   (`ECONNREFUSED` / `os error 61`) while any cellular `pdp_ip*` radio interface is active.
    ///   SideCove switches briefly into Airplane Mode (either via Manual Control Center prompt or
    ///   optional `AirplaneOn` / `AirplaneOff` Shortcuts), waits for the loopback VPN to reconnect
    ///   using a real TCP loopback echo test, and confirms `10.7.0.1:49152` accepts connections
    ///   before handing off to `idevice`.
    func prepareLoopbackForLocalTransfer(
        appName: String?,
        onStatus: @escaping (String) -> Void
    ) async throws -> CellularLoopbackLease {
        refresh()

        switch status {
        case .disconnected:
            throw CellularLoopbackError.vpnNotConnected

        case .otherVPNActive(let info):
            // Third-party TUN proxies like Clash Mi (fake-IP 198.18.0.1) or Shadowrocket can reflect
            // `10.7.0.1` back to this device. First test if the endpoint is already reachable; if not,
            // verify real loopback reflection via TCP echo so we can enter the same Airplane Mode
            // handoff as LocalDevVPN / StosVPN.
            onStatus("Checking tunnel endpoint \(peerHost):\(peerPort)…")
            let directProbe = await Self.runTCPProbe(host: peerHost, port: peerPort, timeoutSeconds: 1.2)
            if case .reachable = directProbe {
                probeResult = directProbe
                return .none
            }
            let echoed = await Self.runLoopbackEchoCheck(host: peerHost, timeoutSeconds: 0.9)
            guard echoed else {
                probeResult = directProbe
                throw CellularLoopbackError.otherVPNUnreachable(
                    interfaceIP: info.ipv4Address,
                    peerHost: peerHost,
                    peerPort: peerPort
                )
            }
            // Loopback reflection works! Continue below (handles Wi-Fi fast-path or Cellular -> Airplane Mode).

        case .connected:
            break
        }

        // Fast path: Wi-Fi is active or Airplane Mode is already on — no toggle needed!
        guard isCellularOnly else {
            return .none
        }

        // Probe directly first in case the endpoint already accepts connections on this iOS build.
        onStatus("Testing loopback tunnel over Cellular…")
        let directProbe = await Self.runTCPProbe(host: peerHost, port: peerPort, timeoutSeconds: 1.2)
        if case .reachable = directProbe {
            probeResult = directProbe
            return .none
        }

        guard allowCellularSideloading else {
            throw CellularLoopbackError.cellularSideloadingDisabled
        }

        var fallbackNote: String?

        if cellularHandoffMode == .shortcuts {
            let shortcutName = effectiveTurnOffDataShortcutName
            onStatus("Enabling Airplane Mode via \"\(shortcutName)\"…")

            let outcome = await runCellularShortcut(named: shortcutName, action: "off")
            try Task.checkCancellation()

            switch outcome {
            case .succeeded:
                let readiness = await waitForLoopbackReadyAfterAirplaneMode(onStatus: onStatus)
                try Task.checkCancellation()
                switch readiness {
                case .ready:
                    return CellularLoopbackLease(didDisableCellular: !hasActiveWiFi, usedShortcut: true)
                case .cellularStillActive:
                    fallbackNote = "\"\(shortcutName)\" ran, but cellular radio is still active. Make sure the shortcut uses Set Airplane Mode → Turn On (turning off Cellular Data alone isn't enough), or turn on Airplane Mode in Control Center now."
                case .vpnDidNotReconnect:
                    fallbackNote = "Airplane Mode is on, but your Loopback VPN did not reconnect yet. Keep LocalDevVPN / StosVPN enabled and tap Check Again."
                case .endpointRefused(let detail):
                    fallbackNote = "Remote Pairing (\(peerHost):\(peerPort)) is still refusing connections (\(detail)). Verify Airplane Mode is ON and your Loopback VPN is active, then tap Check Again."
                }

            case .cancelled:
                throw CancellationError()

            case .failed(let reason):
                fallbackNote = "Shortcut \"\(shortcutName)\" failed (\(reason)). Turn ON Airplane Mode in Control Center to continue, or set up the shortcut in Settings → Loopback VPN."

            case .couldNotOpen:
                #if canImport(UIKit)
                if UIApplication.shared.applicationState != .active {
                    throw CellularLoopbackError.requiresForegroundForShortcut(shortcutName: shortcutName)
                }
                #endif
                fallbackNote = "Could not open Apple Shortcuts for \"\(shortcutName)\". Turn ON Airplane Mode in Control Center to continue."
            }
        }

        // Interactive Manual Airplane Mode Prompt Loop (never discards the already-signed IPA on a premature tap).
        while true {
            onStatus("Waiting for Airplane Mode…")
            let promptResult = await presentManualCellularPrompt(
                appName: appName,
                fallbackNote: fallbackNote
            )
            try Task.checkCancellation()

            switch promptResult {
            case .cancelled:
                throw CancellationError()

            case .autoDetectedOffline, .userContinued:
                let readiness = await waitForLoopbackReadyAfterAirplaneMode(onStatus: onStatus)
                try Task.checkCancellation()
                switch readiness {
                case .ready:
                    return CellularLoopbackLease(didDisableCellular: !hasActiveWiFi, usedShortcut: false)
                case .cellularStillActive:
                    fallbackNote = "Cellular radio is still active, so iOS refused \(peerHost):\(peerPort) (os error 61). Turn ON Airplane Mode in Control Center (turning off Cellular Data alone isn't enough) and keep your Loopback VPN on."
                case .vpnDidNotReconnect:
                    fallbackNote = "Airplane Mode is on, but your Loopback VPN hasn't reconnected yet. Wait a moment or open LocalDevVPN / StosVPN, then tap Check Again."
                case .endpointRefused(let detail):
                    fallbackNote = "Remote Pairing (\(peerHost):\(peerPort)) is still refusing connections (\(detail)). Make sure Airplane Mode is ON and your Loopback VPN is connected, then tap Check Again."
                }
            }
        }
    }

    /// Restores cellular connectivity (turns off Airplane Mode) after local loopback transfer finishes,
    /// whenever SideCove switched into Airplane Mode for the transfer.
    func finishLoopbackTransfer(
        _ lease: CellularLoopbackLease,
        onStatus: ((String) -> Void)? = nil
    ) async {
        clearPendingCellularRestore()
        guard lease.didDisableCellular else { return }

        refresh()
        if hasActiveCellular || hasActiveWiFi {
            cellularRestoreReminderActive = false
            return
        }

        if lease.usedShortcut {
            let shortcutName = effectiveTurnOnDataShortcutName
            onStatus?("Turning off Airplane Mode via \"\(shortcutName)\"…")
            let outcome = await runCellularShortcut(named: shortcutName, action: "on")
            refresh()
            if outcome != .succeeded && !hasActiveCellular && !hasActiveWiFi {
                cellularRestoreReminderActive = true
            }
        } else {
            cellularRestoreReminderActive = true
        }
    }

    /// Waits for Cellular or Wi-Fi connectivity to return (used if `misagent` falls back to
    /// an online full re-sign after Airplane Mode was briefly enabled).
    func waitForInternetConnectivity(
        timeoutSeconds: Double = 18,
        onStatus: ((String) -> Void)? = nil
    ) async throws {
        refresh()
        if hasActiveWiFi || hasActiveCellular {
            return
        }

        onStatus?("Waiting for network to reconnect (turn off Airplane Mode)…")
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            refresh()
            if hasActiveWiFi || hasActiveCellular {
                // Brief settle so DNS/routing tables finish updating after radios come back up.
                try? await Task.sleep(for: .milliseconds(600))
                return
            }
            try await Task.sleep(for: .milliseconds(350))
        }

        refresh()
        if hasActiveWiFi || hasActiveCellular {
            return
        }
        throw CellularLoopbackError.internetNotRestored
    }

    /// Runs `TurnOffData` or `TurnOnData` from Settings so the user can test their Shortcut setup.
    func testCellularShortcut(turnOn: Bool) async -> String {
        let name = turnOn ? effectiveTurnOnDataShortcutName : effectiveTurnOffDataShortcutName
        let outcome = await runCellularShortcut(named: name, action: turnOn ? "on" : "off")
        refresh()
        switch outcome {
        case .succeeded:
            return "\"\(name)\" completed successfully."
        case .cancelled:
            return "\"\(name)\" was cancelled."
        case .failed(let reason):
            return "\"\(name)\" failed: \(reason)"
        case .couldNotOpen:
            return "Could not launch Shortcuts for \"\(name)\". Make sure Apple Shortcuts is installed."
        }
    }

    /// Invokes an Apple Shortcut via `shortcuts://x-callback-url/run-shortcut` and waits for callback
    /// return, foreground return, cellular-drop detection, or timeout.
    func runCellularShortcut(named name: String, action: String) async -> ShortcutRunOutcome {
        #if canImport(UIKit)
        guard let url = Self.makeShortcutXCallbackURL(shortcutName: name, action: action) else {
            return .couldNotOpen
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ShortcutRunOutcome, Never>) in
                // Clean up any stale waiter before registering the new one.
                if shortcutContinuation != nil {
                    resolveShortcutContinuation(.cancelled)
                }

                shortcutContinuation = continuation
                shortcutExpectedAction = action
                didLeaveForegroundDuringShortcut = false

                shortcutTimeoutTask?.cancel()
                shortcutTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(18))
                    guard let self, !Task.isCancelled, self.shortcutContinuation != nil else { return }
                    self.refresh()
                    if action == "off" && (!self.hasActiveCellular || self.hasActiveWiFi) {
                        self.resolveShortcutContinuation(.succeeded)
                    } else if action == "on" && (self.hasActiveCellular || self.hasActiveWiFi) {
                        self.resolveShortcutContinuation(.succeeded)
                    } else {
                        self.resolveShortcutContinuation(.failed("Timed out waiting for Shortcuts to return."))
                    }
                }

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let opened = await UIApplication.shared.open(url)
                    if !opened {
                        self.resolveShortcutContinuation(.couldNotOpen)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveShortcutContinuation(.cancelled)
            }
        }
        #else
        return .couldNotOpen
        #endif
    }

    // MARK: - Private Handoff Helpers

    private func resolveShortcutContinuation(_ outcome: ShortcutRunOutcome) {
        shortcutSceneResumeTask?.cancel()
        shortcutSceneResumeTask = nil
        shortcutTimeoutTask?.cancel()
        shortcutTimeoutTask = nil
        shortcutExpectedAction = nil
        didLeaveForegroundDuringShortcut = false

        guard let continuation = shortcutContinuation else { return }
        shortcutContinuation = nil
        continuation.resume(returning: outcome)
    }

    private func presentManualCellularPrompt(
        appName: String?,
        fallbackNote: String?
    ) async -> ManualPromptResolution {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ManualPromptResolution, Never>) in
                if manualPromptContinuation != nil {
                    resolveManualPrompt(.cancelled)
                }

                manualPromptContinuation = continuation
                pendingManualCellularPrompt = ManualCellularPrompt(
                    appName: appName,
                    fallbackNote: fallbackNote
                )

                // Poll periodically while prompt is shown so Airplane Mode engaging, Wi-Fi joining,
                // OR loopback becoming directly reachable automatically advances without an extra tap.
                manualPromptAutoProbeTask?.cancel()
                manualPromptAutoProbeTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(700))
                        guard let self, !Task.isCancelled, self.pendingManualCellularPrompt != nil else {
                            return
                        }
                        self.refresh()
                        if !self.hasActiveCellular || self.hasActiveWiFi {
                            self.resolveManualPrompt(.autoDetectedOffline)
                            return
                        }
                        let probe = await Self.runTCPProbe(
                            host: self.peerHost,
                            port: self.peerPort,
                            timeoutSeconds: 0.9
                        )
                        if case .reachable = probe {
                            self.probeResult = probe
                            self.resolveManualPrompt(.autoDetectedOffline)
                            return
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveManualPrompt(.cancelled)
            }
        }
    }

    private func resolveManualPrompt(_ resolution: ManualPromptResolution) {
        manualPromptAutoProbeTask?.cancel()
        manualPromptAutoProbeTask = nil
        pendingManualCellularPrompt = nil

        guard let continuation = manualPromptContinuation else { return }
        manualPromptContinuation = nil
        continuation.resume(returning: resolution)
    }

    /// Waits after Airplane Mode turns on for:
    /// 1. All `pdp_ip*` cellular interfaces to drop (confirming Airplane Mode, not just Cellular Data off).
    /// 2. The loopback VPN (LocalDevVPN / StosVPN / Clash Mi) to reconnect (up to 15s, verified via real TCP echo).
    /// 3. `remotepairingdeviced` at `<peerHost>:<peerPort>` to accept a real TCP connection (`.reachable`).
    ///
    /// IMPORTANT: Never treats `.tunnelReflectedPortClosed` (`ECONNREFUSED` / `os error 61`) as ready.
    private func waitForLoopbackReadyAfterAirplaneMode(
        onStatus: (String) -> Void
    ) async -> LoopbackReadinessOutcome {
        // Step 1: Confirm cellular radio interfaces (`pdp_ip*`) have dropped (or Wi-Fi joined).
        // Give a short 3.5s grace window in case Airplane Mode was just tapped in Control Center.
        let radioDeadline = ContinuousClock.now + .seconds(3.5)
        while hasActiveCellular && !hasActiveWiFi && ContinuousClock.now < radioDeadline {
            if Task.isCancelled { return .cellularStillActive }
            refresh()
            if !hasActiveCellular || hasActiveWiFi {
                break
            }
            let directProbe = await Self.runTCPProbe(host: peerHost, port: peerPort, timeoutSeconds: 0.8)
            if case .reachable = directProbe {
                probeResult = directProbe
                return .ready
            }
            try? await Task.sleep(for: .milliseconds(300))
        }

        refresh()
        if hasActiveCellular && !hasActiveWiFi {
            let finalDirect = await Self.runTCPProbe(host: peerHost, port: peerPort, timeoutSeconds: 0.8)
            if case .reachable = finalDirect {
                probeResult = finalDirect
                return .ready
            }
            probeResult = finalDirect
            return .cellularStillActive
        }

        // Step 2: Wait up to 15s for the loopback VPN to come back after Airplane Mode toggle
        // (iOS briefly drops and reconnects NEPacketTunnelProvider tunnels when radios change).
        onStatus(
            hasActiveWiFi
                ? "Wi-Fi connected — connecting to loopback tunnel…"
                : "Airplane Mode active — waiting for Loopback VPN…"
        )
        let vpnDeadline = ContinuousClock.now + .seconds(15)
        var vpnReflected = false

        while ContinuousClock.now < vpnDeadline {
            if Task.isCancelled { return .vpnDidNotReconnect }
            refresh()

            // Fast path: if Remote Pairing is already accepting TCP connections, we're ready!
            let probe = await Self.runTCPProbe(host: peerHost, port: peerPort, timeoutSeconds: 1.0)
            if case .reachable = probe {
                probeResult = probe
                return .ready
            }

            // Otherwise verify loopback VPN reflection via real TCP echo (works for LocalDevVPN, StosVPN, Clash Mi, etc.).
            if await Self.runLoopbackEchoCheck(host: peerHost, timeoutSeconds: 0.7) {
                vpnReflected = true
                break
            }

            try? await Task.sleep(for: .milliseconds(350))
        }

        guard vpnReflected else {
            return .vpnDidNotReconnect
        }

        // Step 3: Loopback VPN is reflecting — wait up to 12s for `remotepairingdeviced` to accept TCP on peerPort.
        onStatus("Loopback VPN connected — waiting for Remote Pairing…")
        let rsdDeadline = ContinuousClock.now + .seconds(12)
        var lastReason = "Connection refused (os error 61)"

        while ContinuousClock.now < rsdDeadline {
            if Task.isCancelled { return .endpointRefused("Cancelled") }
            refresh()

            let probe = await Self.runTCPProbe(host: peerHost, port: peerPort, timeoutSeconds: 1.2)
            probeResult = probe
            switch probe {
            case .reachable:
                return .ready
            case .tunnelReflectedPortClosed:
                lastReason = "Connection refused (os error 61)"
            case .unreachable(_, _, let reason):
                lastReason = reason
            case .idle, .probing:
                break
            }

            try? await Task.sleep(for: .milliseconds(400))
        }

        return .endpointRefused(lastReason)
    }

    /// Real BSD TCP loopback echo check (matching BariStore's `tcp_echo`):
    /// binds an ephemeral local TCP listener on `0.0.0.0:0`, connects a client socket to `<host>:<boundPort>`,
    /// writes a short probe token, and verifies our own listener accepts and receives the exact token back.
    /// Proves the active loopback VPN (LocalDevVPN, StosVPN, Clash Mi, Shadowrocket, etc.) is truly reflecting
    /// packets back to this device even if port `49152` hasn't reopened yet.
    nonisolated static func runLoopbackEchoCheck(
        host: String,
        timeoutSeconds: Double = 0.8
    ) async -> Bool {
        await Task.detached(priority: .utility) {
            var targetAddr = in_addr()
            guard host.withCString({ inet_pton(AF_INET, $0, &targetAddr) }) == 1 else {
                return false
            }

            let listenFD = socket(AF_INET, SOCK_STREAM, 0)
            guard listenFD >= 0 else { return false }
            defer { close(listenFD) }

            var reuseAddr: Int32 = 1
            _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL, 0) | O_NONBLOCK)

            var bindAddr = sockaddr_in()
            memset(&bindAddr, 0, MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = 0
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

            let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0, Darwin.listen(listenFD, 4) == 0 else { return false }

            var boundAddr = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    getsockname(listenFD, sockPtr, &boundLen)
                }
            }
            guard nameResult == 0 else { return false }
            let boundPort = UInt16(bigEndian: boundAddr.sin_port)
            guard boundPort > 0 else { return false }

            let clientFD = socket(AF_INET, SOCK_STREAM, 0)
            guard clientFD >= 0 else { return false }
            defer { close(clientFD) }

            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(clientFD, F_SETFL, fcntl(clientFD, F_GETFL, 0) | O_NONBLOCK)

            var dstAddr = sockaddr_in()
            memset(&dstAddr, 0, MemoryLayout<sockaddr_in>.size)
            dstAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dstAddr.sin_family = sa_family_t(AF_INET)
            dstAddr.sin_port = boundPort.bigEndian
            dstAddr.sin_addr = targetAddr

            let connectResult = withUnsafePointer(to: &dstAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(clientFD, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connectResult != 0 && errno != EINPROGRESS {
                return false
            }

            let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
            let token: [UInt8] = Array("SC-ECHO".utf8)
            var acceptedFD: Int32 = -1
            defer {
                if acceptedFD >= 0 {
                    close(acceptedFD)
                }
            }
            var sentToken = false

            while ContinuousClock.now < deadline {
                var pfd = pollfd(fd: acceptedFD >= 0 ? acceptedFD : listenFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 60)

                if acceptedFD < 0 {
                    if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                        var peer = sockaddr_in()
                        var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                        acceptedFD = withUnsafeMutablePointer(to: &peer) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                                Darwin.accept(listenFD, sockPtr, &peerLen)
                            }
                        }
                        if acceptedFD >= 0 {
                            _ = fcntl(acceptedFD, F_SETFL, fcntl(acceptedFD, F_GETFL, 0) | O_NONBLOCK)
                        }
                    }
                }

                if acceptedFD >= 0 && !sentToken {
                    let written = token.withUnsafeBytes { buf -> Int in
                        guard let base = buf.baseAddress else { return -1 }
                        return Darwin.send(clientFD, base, token.count, 0)
                    }
                    if written == token.count {
                        sentToken = true
                    }
                }

                if acceptedFD >= 0 && sentToken {
                    var recvBuf = [UInt8](repeating: 0, count: token.count)
                    let readCount = recvBuf.withUnsafeMutableBytes { buf -> Int in
                        guard let base = buf.baseAddress else { return -1 }
                        return Darwin.recv(acceptedFD, base, token.count, 0)
                    }
                    if readCount == token.count && recvBuf == token {
                        return true
                    }
                }
            }

            return false
        }.value
    }

    private static func makeShortcutXCallbackURL(shortcutName: String, action: String) -> URL? {
        var successComponents = URLComponents()
        successComponents.scheme = callbackURLScheme
        successComponents.host = "cellular-handoff"
        successComponents.queryItems = [
            URLQueryItem(name: "action", value: action),
            URLQueryItem(name: "result", value: "success")
        ]

        var cancelComponents = URLComponents()
        cancelComponents.scheme = callbackURLScheme
        cancelComponents.host = "cellular-handoff"
        cancelComponents.queryItems = [
            URLQueryItem(name: "action", value: action),
            URLQueryItem(name: "result", value: "cancel")
        ]

        var errorComponents = URLComponents()
        errorComponents.scheme = callbackURLScheme
        errorComponents.host = "cellular-handoff"
        errorComponents.queryItems = [
            URLQueryItem(name: "action", value: action),
            URLQueryItem(name: "result", value: "error")
        ]

        guard let successURL = successComponents.string,
              let cancelURL = cancelComponents.string,
              let errorURL = errorComponents.string else {
            return nil
        }

        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "x-callback-url"
        components.path = "/run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: shortcutName),
            URLQueryItem(name: "x-source", value: "SideCove"),
            URLQueryItem(name: "x-success", value: successURL),
            URLQueryItem(name: "x-cancel", value: cancelURL),
            URLQueryItem(name: "x-error", value: errorURL)
        ]
        return components.url
    }

    nonisolated private static func describeNetworkPath(
        status: NWPath.Status,
        usesWiFi: Bool,
        usesCellular: Bool,
        usesWiredEthernet: Bool,
        usesOther: Bool
    ) -> String {
        guard status == .satisfied else {
            return "Offline"
        }
        var parts: [String] = []
        if usesWiFi { parts.append("Wi-Fi") }
        if usesCellular { parts.append("Cellular") }
        if usesWiredEthernet { parts.append("Ethernet") }
        if usesOther { parts.append("Tunnel") }
        return parts.isEmpty ? "Connected" : parts.joined(separator: " + ")
    }

    nonisolated static func runTCPProbe(
        host: String,
        port: UInt16,
        timeoutSeconds: Double
    ) async -> TunnelProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return .unreachable(host: host, port: port, reason: "Invalid port \(port).")
        }

        let start = ContinuousClock.now
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: nwPort,
            using: .tcp
        )
        let queue = DispatchQueue(label: "com.bertonicsoftwares.SideCove.tunnelProbe")

        return await withCheckedContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ result: TunnelProbeResult) {
                let shouldResume = settled.withLock { alreadySettled -> Bool in
                    if alreadySettled { return false }
                    alreadySettled = true
                    return true
                }
                guard shouldResume else { return }
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: result)
            }

            @Sendable func elapsedMs() -> Int {
                let elapsed = start.duration(to: .now)
                let seconds = Double(elapsed.components.seconds)
                let attoseconds = Double(elapsed.components.attoseconds) / 1e18
                return max(1, Int(((seconds + attoseconds) * 1000.0).rounded()))
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.reachable(host: host, port: port, latencyMs: elapsedMs()))
                case .waiting(let error):
                    if case .posix(let code) = error, code == .ECONNREFUSED {
                        finish(.tunnelReflectedPortClosed(host: host, port: port, latencyMs: elapsedMs()))
                    }
                case .failed(let error):
                    if case .posix(let code) = error, code == .ECONNREFUSED {
                        finish(.tunnelReflectedPortClosed(host: host, port: port, latencyMs: elapsedMs()))
                    } else {
                        finish(.unreachable(host: host, port: port, reason: error.localizedDescription))
                    }
                case .cancelled:
                    finish(.unreachable(host: host, port: port, reason: "Probe cancelled."))
                default:
                    break
                }
            }

            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(
                    .unreachable(
                        host: host,
                        port: port,
                        reason: "Timed out after \(Int(timeoutSeconds))s."
                    )
                )
            }
        }
    }
}
