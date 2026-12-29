import Foundation

// MARK: - Pairing & Endpoint Configuration

/// Describes how the JIT core reads Remote Pairing credentials.
public enum JITPairingSource: Sendable {
    case fileURL(URL)
    case plistData(Data)
}

/// Network endpoint configuration for connecting to `remotepairingd` over the loopback VPN.
public struct JITEndpointConfiguration: Codable, Equatable, Hashable, Sendable {
    public static let defaultDeviceAddress = "10.7.0.1"
    public static let defaultRSDPort: UInt16 = 49152
    public static let defaultHostName = "SideCove"

    public var deviceAddress: String
    public var rsdPort: UInt16
    public var automaticallyDiscoverRSDPort: Bool
    public var hostName: String
    public var connectionTimeoutSeconds: Double

    public init(
        deviceAddress: String = Self.defaultDeviceAddress,
        rsdPort: UInt16 = Self.defaultRSDPort,
        automaticallyDiscoverRSDPort: Bool = true,
        hostName: String = Self.defaultHostName,
        connectionTimeoutSeconds: Double = 5.0
    ) {
        self.deviceAddress = deviceAddress
        self.rsdPort = rsdPort
        self.automaticallyDiscoverRSDPort = automaticallyDiscoverRSDPort
        self.hostName = hostName.isEmpty ? Self.defaultHostName : hostName
        self.connectionTimeoutSeconds = max(1.0, connectionTimeoutSeconds)
    }
}

// MARK: - TXM Detection & Script Selection

/// Hardware/OS Trusted Execution Monitor (TXM / SPTM) detection result.
public enum TXMStatus: String, Codable, Equatable, Sendable {
    case present
    case absent
    case unknown

    public var displayName: String {
        switch self {
        case .present: "Present"
        case .absent: "Not Present"
        case .unknown: "Unknown"
        }
    }
}

/// Controls whether TXM script execution is decided automatically or forced.
public enum TXMOverrideMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case automatic = "automatic"
    case forceTXM = "forceTXM"
    case forcePreTXM = "forcePreTXM"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .forceTXM: "Force Script (TXM)"
        case .forcePreTXM: "Attach & Detach (Pre-TXM)"
        }
    }
}

/// Identifies which JavaScript breakpoint-RPC script to execute when TXM is active.
public enum JITScriptSelection: Codable, Equatable, Hashable, Sendable {
    case universal
    case legacy
    case customSource(name: String, source: String)
    case customBase64(name: String, base64: String)

    public var displayName: String {
        switch self {
        case .universal:
            return "universal.js"
        case .legacy:
            return "legacy.js"
        case .customSource(let name, _), .customBase64(let name, _):
            return name.isEmpty ? "custom.js" : name
        }
    }

    public var isBundled: Bool {
        switch self {
        case .universal, .legacy:
            return true
        case .customSource, .customBase64:
            return false
        }
    }

    public func resolveSource() throws -> String {
        switch self {
        case .universal:
            return JITBundledScripts.universal
        case .legacy:
            return JITBundledScripts.legacy
        case .customSource(_, let source):
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw JITError.invalidScript("Custom script source is empty.")
            }
            return source
        case .customBase64(let name, let base64):
            guard let data = JITBase64Decoder.decode(base64),
                  let text = String(data: data, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw JITError.invalidScript("Could not decode base64 UTF-8 script '\(name)'.")
            }
            return text
        }
    }

    public static func fromBundledName(_ name: String) -> JITScriptSelection? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "universal", "universal.js":
            return .universal
        case "legacy", "legacy.js":
            return .legacy
        default:
            return nil
        }
    }
}

// MARK: - DDI Models

/// Developer Disk Image format required by the target iOS/tvOS version.
public enum DDIMountMethod: String, Codable, Equatable, Sendable {
    /// iOS/tvOS 26.4+ 5-file Cryptex1 DDI mounted via `cryptexd`.
    case cryptex
    /// iOS/tvOS 17.0–26.3 3-file Personalized DDI mounted via `mobile_image_mounter`.
    case personalized

    public static func forVersion(major: Int, minor: Int) -> DDIMountMethod {
        (major > 26 || (major == 26 && minor >= 4)) ? .cryptex : .personalized
    }

    public static var currentLocalOS: DDIMountMethod {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return forVersion(major: v.majorVersion, minor: v.minorVersion)
    }

    public var displayName: String {
        switch self {
        case .cryptex: "Cryptex DDI (iOS 26.4+)"
        case .personalized: "Personalized DDI"
        }
    }
}

/// Target DDI image catalog matching `doronz88/DeveloperDiskImage`.
public enum DDIImageVariant: String, Codable, Equatable, Sendable {
    case iOSPersonalized = "Xcode_iOS_DDI_Personalized"
    case iOSCryptex = "Xcode_iOS_DDI_Cryptex"
    case tvOSPersonalized = "Xcode_tvOS_DDI_Personalized"
    case tvOSCryptex = "Xcode_tvOS_DDI_Cryptex"

    public var method: DDIMountMethod {
        switch self {
        case .iOSCryptex, .tvOSCryptex: .cryptex
        case .iOSPersonalized, .tvOSPersonalized: .personalized
        }
    }

    public var requiredFilenames: [String] {
        let common = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
        switch method {
        case .cryptex:
            return common + ["Image.dmg.cryptex_info", "Image.dmg.root_hash"]
        case .personalized:
            return common
        }
    }

    public static func resolve(productType: String?, majorVersion: Int, minorVersion: Int) -> DDIImageVariant {
        let method = DDIMountMethod.forVersion(major: majorVersion, minor: minorVersion)
        if let productType, productType.hasPrefix("AppleTV") {
            return method == .cryptex ? .tvOSCryptex : .tvOSPersonalized
        }
        return method == .cryptex ? .iOSCryptex : .iOSPersonalized
    }

    public static var currentLocalOS: DDIImageVariant {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(tvOS)
        return resolve(productType: "AppleTV", majorVersion: v.majorVersion, minorVersion: v.minorVersion)
        #else
        return resolve(productType: "iPhone", majorVersion: v.majorVersion, minorVersion: v.minorVersion)
        #endif
    }
}

/// On-disk cache directory for DDI payloads.
public struct DDICachePaths: Codable, Equatable, Sendable {
    public let rootDirectory: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    public func directory(for variant: DDIImageVariant) -> URL {
        rootDirectory.appendingPathComponent(variant.rawValue, isDirectory: true)
    }

    public func allFilesUsable(for variant: DDIImageVariant) -> Bool {
        let fm = FileManager.default
        let dir = directory(for: variant)
        return variant.requiredFilenames.allSatisfy { filename in
            let path = dir.appendingPathComponent(filename).path
            guard fm.isReadableFile(atPath: path),
                  let attrs = try? fm.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber else {
                return false
            }
            return size.int64Value > 0
        }
    }

    public func removeAllCachedFiles() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return }
        try fm.removeItem(at: rootDirectory)
    }
}

/// Current DDI preparation/mount state reported to callers and UI.
public enum DDIMountStatus: Equatable, Sendable {
    case unknown
    case checking
    case notMounted(method: DDIMountMethod)
    case downloading(progress: Double, detail: String)
    case mounting(progress: Double, detail: String)
    case mounted(method: DDIMountMethod)
    case unreachable(String)
    case failed(String)

    public var isMounted: Bool {
        if case .mounted = self { return true }
        return false
    }

    public var shortLabel: String {
        switch self {
        case .unknown: "Unknown"
        case .checking: "Checking…"
        case .notMounted: "Not Mounted"
        case .downloading(let progress, _): "Downloading \(Int((progress * 100).rounded()))%"
        case .mounting(let progress, _):
            progress > 0 ? "Mounting \(Int((progress * 100).rounded()))%" : "Mounting…"
        case .mounted(let method):
            method == .cryptex ? "Mounted (Cryptex)" : "Mounted"
        case .unreachable: "Unreachable"
        case .failed: "Failed"
        }
    }
}

// MARK: - Device Apps & Processes

/// Installed app with `get-task-allow == true` discovered via `installation_proxy`.
public struct JITDebuggableApp: Identifiable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let displayName: String
    public let version: String
    public let executableName: String?
    public let bundlePath: String?
    public let iconPNGData: Data?

    public var id: String { bundleIdentifier }

    public init(
        bundleIdentifier: String,
        displayName: String,
        version: String,
        executableName: String? = nil,
        bundlePath: String? = nil,
        iconPNGData: Data? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.version = version
        self.executableName = executableName
        self.bundlePath = bundlePath
        self.iconPNGData = iconPNGData
    }
}

/// Running process reported by `app_service_list_processes`.
public struct JITRunningProcess: Identifiable, Hashable, Sendable {
    public let pid: Int32
    public let executablePath: String
    public let processName: String

    public var id: Int32 { pid }

    public init(pid: Int32, executablePath: String) {
        self.pid = pid
        self.executablePath = executablePath
        self.processName = (executablePath as NSString).lastPathComponent
    }
}

// MARK: - Session Progress & Results

/// Stages reported during device preparation and JIT enablement.
public enum JITExecutionStage: Codable, Equatable, Sendable {
    case resolvingEndpoint
    case checkingDDI
    case downloadingDDI(progress: Double, detail: String)
    case mountingDDI(progress: Double, detail: String)
    case launchingTarget(bundleID: String)
    case connectingDebugProxy
    case attached(pid: Int32, usesScript: Bool)
    case runningScript(name: String, pid: Int32)
    case completed(pid: Int32, detachedCleanly: Bool)
    case cancelled(pid: Int32?)

    public var displayText: String {
        switch self {
        case .resolvingEndpoint:
            return "Resolving Remote Pairing endpoint…"
        case .checkingDDI:
            return "Checking Developer Disk Image…"
        case .downloadingDDI(_, let detail):
            return detail
        case .mountingDDI(_, let detail):
            return detail
        case .launchingTarget(let bundleID):
            return "Launching \(bundleID)…"
        case .connectingDebugProxy:
            return "Connecting to debugserver…"
        case .attached(let pid, let usesScript):
            return usesScript
                ? "Attached to PID \(pid) (TXM active)…"
                : "Attached to PID \(pid)…"
        case .runningScript(let name, let pid):
            return "Running \(name) on PID \(pid)…"
        case .completed(let pid, _):
            return "JIT enabled for PID \(pid)."
        case .cancelled:
            return "JIT session stopped."
        }
    }
}

/// Summary returned after `JITDebugSession.enableJIT` finishes.
public struct JITEnableResult: Codable, Equatable, Sendable {
    public let pid: Int32
    public let usedTXMScript: Bool
    public let scriptName: String?
    public let detachedCleanly: Bool
    public let wasCancelled: Bool

    public init(
        pid: Int32,
        usedTXMScript: Bool,
        scriptName: String?,
        detachedCleanly: Bool,
        wasCancelled: Bool
    ) {
        self.pid = pid
        self.usedTXMScript = usedTXMScript
        self.scriptName = scriptName
        self.detachedCleanly = detachedCleanly
        self.wasCancelled = wasCancelled
    }
}

// MARK: - StikDebug / StikJIT / SideCove External Request Signals

/// Normalized external request parsed from `stikdebug://`, `stikjit://`, or `sidecove://` URLs.
public enum JITRequestSignal: Equatable, Sendable {
    public struct EnableJITPayload: Equatable, Sendable {
        public let scheme: String
        public let bundleID: String?
        public let pid: Int32?
        public let scriptName: String?
        public let scriptData: Data?
        public let rawURL: URL

        public init(
            scheme: String,
            bundleID: String?,
            pid: Int32?,
            scriptName: String?,
            scriptData: Data?,
            rawURL: URL
        ) {
            self.scheme = scheme
            self.bundleID = bundleID
            self.pid = pid
            self.scriptName = scriptName
            self.scriptData = scriptData
            self.rawURL = rawURL
        }

        public var targetDescription: String {
            if let bundleID, let pid {
                return "\(bundleID) (PID \(pid))"
            }
            if let bundleID {
                return bundleID
            }
            if let pid {
                return "PID \(pid)"
            }
            return "the requested app"
        }

        public var hasCustomScriptData: Bool {
            scriptData != nil
        }
    }

    public enum KillTarget: Equatable, Sendable {
        case pid(Int32)
        case name(String)

        public var description: String {
            switch self {
            case .pid(let pid): "PID \(pid)"
            case .name(let name): name
            }
        }
    }

    case enableJIT(EnableJITPayload)
    case launchApp(scheme: String, bundleID: String, rawURL: URL)
    case killProcess(scheme: String, target: KillTarget, rawURL: URL)

    public static let supportedSchemes: Set<String> = ["stikdebug", "stikjit", "sidecove"]

    /// Maximum accepted decoded `script-data` size (512 KiB).
    public static let maxExternalScriptBytes = 512 * 1024

    /// Parses any StikDebug, StikJIT, or SideCove JIT request URL.
    public static func parse(url: URL) -> JITRequestSignal? {
        guard let rawScheme = url.scheme?.lowercased(),
              supportedSchemes.contains(rawScheme) else {
            return nil
        }

        let host = (url.host ?? "").lowercased()
        let pathCommand = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        let action = host.isEmpty ? pathCommand : host

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        func queryValue(_ names: [String]) -> String? {
            guard let items = components?.queryItems else { return nil }
            for name in names {
                if let value = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value {
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                }
            }
            return nil
        }

        switch action {
        case "enable-jit", "enablejit", "jit":
            let bundleID = queryValue(["bundle-id", "bundleID", "bundle_id", "bundleId", "bundle"])
            let pid: Int32? = queryValue(["pid"]).flatMap { raw -> Int32? in
                guard let parsed = Int32(raw), parsed > 0 else { return nil }
                return parsed
            }
            let scriptName = queryValue(["script-name", "scriptName", "script_name", "script"])
            var scriptData: Data?
            if let encoded = queryValue(["script-data", "scriptData", "script_data"]) {
                let decodedString = encoded.removingPercentEncoding ?? encoded
                if let rawData = JITBase64Decoder.decode(decodedString),
                   !rawData.isEmpty,
                   rawData.count <= maxExternalScriptBytes {
                    scriptData = rawData
                }
            }

            guard bundleID != nil || pid != nil else {
                return nil
            }

            return .enableJIT(EnableJITPayload(
                scheme: rawScheme,
                bundleID: bundleID,
                pid: pid,
                scriptName: scriptName,
                scriptData: scriptData,
                rawURL: url
            ))

        case "launch-app", "launchapp":
            guard let bundleID = queryValue(["bundle-id", "bundleID", "bundle_id", "bundleId"]) else {
                return nil
            }
            return .launchApp(scheme: rawScheme, bundleID: bundleID, rawURL: url)

        case "kill-process", "killprocess":
            if let pidStr = queryValue(["pid"]), let pid = Int32(pidStr), pid > 0 {
                return .killProcess(scheme: rawScheme, target: .pid(pid), rawURL: url)
            }
            if let name = queryValue(["name", "process-name", "processName", "process_name"]) {
                return .killProcess(scheme: rawScheme, target: .name(name), rawURL: url)
            }
            return nil

        default:
            return nil
        }
    }
}

// MARK: - Base64 / Base64URL Helper

public enum JITBase64Decoder {
    public static func decode(_ input: String) -> Data? {
        let cleaned = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = cleaned.count % 4
        let padded = remainder == 0
            ? cleaned
            : cleaned + String(repeating: "=", count: 4 - remainder)
        return Data(base64Encoded: padded, options: [.ignoreUnknownCharacters])
    }
}

// MARK: - Errors

public enum JITError: LocalizedError, Sendable {
    case missingPairingFile
    case invalidEndpoint(String)
    case endpointUnreachable(String)
    case missingGetTaskAllow
    case tunnelFailed(String)
    case ddiDownloadFailed(String)
    case ddiFilesMissing(String)
    case ddiMountFailed(String)
    case serviceUnavailable(String)
    case launchFailed(String)
    case debugProxyFailed(String)
    case attachFailed(String)
    case detachFailed(String)
    case invalidScript(String)
    case scriptExecutionFailed(String)
    case simulatorUnsupported
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .missingPairingFile:
            return "No Remote Pairing file is configured. Pair this device in Settings → Remote Pairing first."
        case .invalidEndpoint(let detail):
            return "Invalid Remote Pairing endpoint: \(detail)"
        case .endpointUnreachable(let detail):
            return detail
        case .missingGetTaskAllow:
            return "This installation is missing the get-task-allow entitlement. Reinstall with a signing method that preserves get-task-allow."
        case .tunnelFailed(let detail):
            return Self.friendlyTunnelMessage(from: detail)
        case .ddiDownloadFailed(let detail):
            return "Failed to download Developer Disk Image: \(detail)"
        case .ddiFilesMissing(let detail):
            return "Developer Disk Image files missing: \(detail)"
        case .ddiMountFailed(let detail):
            return "Failed to mount Developer Disk Image: \(detail)"
        case .serviceUnavailable(let detail):
            return detail
        case .launchFailed(let detail):
            return "Failed to launch target app: \(detail)"
        case .debugProxyFailed(let detail):
            return "Debug proxy error: \(detail)"
        case .attachFailed(let detail):
            return "Failed to attach debugger: \(detail)"
        case .detachFailed(let detail):
            return "Failed to detach debugger cleanly: \(detail)"
        case .invalidScript(let detail):
            return detail
        case .scriptExecutionFailed(let detail):
            return "JIT script failed: \(detail)"
        case .simulatorUnsupported:
            return "On-device JIT enablement requires a real iOS device with a loopback VPN and Remote Pairing."
        case .cancelled:
            return "JIT session was cancelled."
        }
    }

    private static func friendlyTunnelMessage(from raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("connection refused") || lower.contains("os error 61") {
            return "Remote Pairing refused the connection (\(raw)). On Cellular without Wi-Fi, enable Airplane Mode with LocalDevVPN or StosVPN active."
        }
        if lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("no route to host")
            || lower.contains("network is unreachable")
            || lower.contains("host is down") {
            return "Could not reach the Remote Pairing tunnel (\(raw)). Make sure LocalDevVPN or StosVPN is connected."
        }
        return "Could not open Remote Pairing RSD tunnel: \(raw)"
    }
}
