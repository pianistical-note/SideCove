import Foundation

// MARK: - Shared XPC Constants

public enum SideCoveJITHelperConstants {
    public static let helperBundleFolderName = "SideCoveJITHelper.appex"
    public static let endpointUserInfoKey = "SideCoveJITListenerEndpoint"
    public static let sessionTokenUserInfoKey = "SideCoveJITSessionToken"
}

// MARK: - XPC Request & Event Payloads

/// Payload transmitted over anonymous XPC from `SideCove.app` to `SideCoveJITHelper.appex`
/// so the helper needs no App Group entitlement to access `rp_pairing_file.plist`.
public struct JITHelperEnableRequest: Codable, Sendable {
    public let sessionID: UUID
    public let targetPID: Int32
    public let targetBundleID: String?
    public let pairingFileData: Data
    public let endpointConfiguration: JITEndpointConfiguration
    public let scriptSelection: JITScriptSelection
    public let txmOverride: TXMOverrideMode
    public let enableHeartbeat: Bool

    public init(
        sessionID: UUID = UUID(),
        targetPID: Int32,
        targetBundleID: String?,
        pairingFileData: Data,
        endpointConfiguration: JITEndpointConfiguration,
        scriptSelection: JITScriptSelection = .universal,
        txmOverride: TXMOverrideMode = .automatic,
        enableHeartbeat: Bool = true
    ) {
        self.sessionID = sessionID
        self.targetPID = targetPID
        self.targetBundleID = targetBundleID
        self.pairingFileData = pairingFileData
        self.endpointConfiguration = endpointConfiguration
        self.scriptSelection = scriptSelection
        self.txmOverride = txmOverride
        self.enableHeartbeat = enableHeartbeat
    }
}

/// Progress and lifecycle events streamed from `SideCoveJITHelper.appex` back to `SideCove.app`.
public struct JITHelperEvent: Codable, Sendable {
    public enum Kind: Codable, Sendable {
        case stage(JITExecutionStage)
        case log(String)
        case completed(JITEnableResult)
        case failed(String)
    }

    public let sessionID: UUID
    public let kind: Kind

    public init(sessionID: UUID, kind: Kind) {
        self.sessionID = sessionID
        self.kind = kind
    }
}

// MARK: - Bidirectional XPC Protocols

/// Exported by `SideCoveJITHelper.appex` and invoked by `SideCove.app`.
@objc(SideCoveJITHelperXPCProtocol)
public protocol SideCoveJITHelperXPCProtocol {
    func startJITSession(requestJSON: Data)
    func cancelJITSession(sessionID: String)
}

/// Exported by `SideCove.app` and invoked by `SideCoveJITHelper.appex`.
@objc(SideCoveJITHostXPCProtocol)
public protocol SideCoveJITHostXPCProtocol {
    func helperDidConnect(sessionToken: String)
    func helperDidEmitEvent(eventJSON: Data)
}
