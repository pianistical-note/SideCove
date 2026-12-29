//
//  ContainerJITLauncher.swift
//  SideCove
//

import Darwin
import Foundation
import ObjectiveC
import SideCoveJITCore

/// Represents a live Mode 2 JIT attachment maintained by `SideCoveJITHelper.appex`
/// for a containerized guest app running inside SideCove's process.
///
/// Retain this object for the duration of the guest's lifetime so TXM sessions
/// keep their XPC connection and helper extension alive until detach or exit.
nonisolated final class ContainerJITAttachment: @unchecked Sendable {
    private let sessionID: UUID
    private let sessionToken: String
    private let extensionObject: AnyObject
    private let requestIdentifier: AnyObject?
    private let listener: NSXPCListener
    private let lock = NSLock()

    private var connection: NSXPCConnection?
    private var bridge: AnyObject?
    private var isStopped = false
    private var latestStage: JITExecutionStage = .resolvingEndpoint
    private var isCompleted = false

    init(
        sessionID: UUID,
        sessionToken: String,
        extensionObject: AnyObject,
        requestIdentifier: AnyObject?,
        listener: NSXPCListener,
        bridge: AnyObject
    ) {
        self.sessionID = sessionID
        self.sessionToken = sessionToken
        self.extensionObject = extensionObject
        self.requestIdentifier = requestIdentifier
        self.listener = listener
        self.bridge = bridge
    }

    func setConnection(_ newConnection: NSXPCConnection) {
        lock.lock()
        connection = newConnection
        lock.unlock()
    }

    func markStage(_ stage: JITExecutionStage) {
        lock.lock()
        latestStage = stage
        lock.unlock()
    }

    func markCompleted() {
        lock.lock()
        isCompleted = true
        lock.unlock()
    }

    /// Cleanly cancels the helper's debug session, invalidates XPC, and terminates the helper `.appex`.
    func stop() {
        lock.lock()
        let shouldStop = !isStopped
        let currentConnection = connection
        if shouldStop {
            isStopped = true
            connection = nil
            bridge = nil
        }
        lock.unlock()

        guard shouldStop else { return }

        if let proxy = currentConnection?.remoteObjectProxy as? SideCoveJITHelperXPCProtocol {
            proxy.cancelJITSession(sessionID: sessionID.uuidString)
        }
        currentConnection?.invalidate()
        listener.invalidate()

        if let requestIdentifier {
            NSExtensionBridge.cancelExtensionRequest(extensionObject, identifier: requestIdentifier)
        }
        NSExtensionBridge.killExtension(extensionObject, signal: SIGKILL)
    }

    deinit {
        stop()
    }
}

/// Host-side orchestrator for Mode 2 (containerized guest JIT).
///
/// Spawns `SideCoveJITHelper.appex` over an anonymous `NSXPCListener`, sends the host's
/// `rp_pairing_file.plist` bytes over XPC (zero App Group required), and waits until
/// `debugserver` attaches and sets `CS_DEBUGGED` on SideCove's process before guest code runs.
nonisolated enum ContainerJITLauncher {
    /// Launches `SideCoveJITHelper.appex`, attaches to `getpid()`, and blocks until `CS_DEBUGGED`
    /// is active (or throws on error/timeout).
    static func startAndWaitForAttach(
        hostSnapshot: ContainerHostSnapshot,
        targetBundleID: String,
        pairingFileData: Data,
        endpointConfiguration: JITEndpointConfiguration,
        scriptSelection: JITScriptSelection,
        txmOverride: TXMOverrideMode,
        timeoutSeconds: Double = 45.0,
        onStage: (@Sendable (JITExecutionStage) -> Void)? = nil
    ) throws -> ContainerJITAttachment {
        #if targetEnvironment(simulator)
        throw JITError.simulatorUnsupported
        #else
        // 1. Verify get-task-allow inside SideCove.app (never inside the helper extension).
        guard JITProcessSecurity.currentProcessHasGetTaskAllow() else {
            throw JITError.missingGetTaskAllow
        }

        // 2. If the process is already debugged (e.g. launched from Xcode), we can proceed
        //    on pre-TXM without spawning the helper. On TXM, we still need the breakpoint RPC loop.
        let needsTXMScript = TXMDetector.shouldUseTXMScript(override: txmOverride)
        if !needsTXMScript && JITProcessSecurity.isCurrentProcessDebugged() {
            throw AlreadyDebuggedPreTXMNotice()
        }

        // 3. Dynamically read the helper `.appex` bundle ID at runtime (sideloaders append team IDs).
        let helperBundleID = try resolveHelperBundleIdentifier(hostBundleURL: hostSnapshot.hostBundleURL)

        let sessionID = UUID()
        let sessionToken = UUID().uuidString
        let request = JITHelperEnableRequest(
            sessionID: sessionID,
            targetPID: getpid(),
            targetBundleID: targetBundleID,
            pairingFileData: pairingFileData,
            endpointConfiguration: endpointConfiguration,
            scriptSelection: scriptSelection,
            txmOverride: txmOverride,
            enableHeartbeat: true
        )
        let requestJSON = try JSONEncoder().encode(request)

        // 4. Create anonymous XPC listener & coordinator delegate.
        let listener = NSXPCListener.anonymous()
        let bridge = HostXPCBridge(
            sessionID: sessionID,
            expectedToken: sessionToken,
            requestJSON: requestJSON,
            onStage: onStage
        )
        listener.delegate = bridge
        listener.resume()

        // 5. Spawn SideCoveJITHelper.appex passing listener.endpoint via NSExtensionItem.userInfo.
        let extObject: AnyObject
        let requestIdentifier: AnyObject?
        do {
            extObject = try NSExtensionBridge.extensionWithIdentifier(helperBundleID)
            let item = NSExtensionItem()
            item.userInfo = [
                SideCoveJITHelperConstants.endpointUserInfoKey: listener.endpoint,
                SideCoveJITHelperConstants.sessionTokenUserInfoKey: sessionToken
            ]
            requestIdentifier = try NSExtensionBridge.beginExtensionRequest(extObject, inputItems: [item])
        } catch {
            listener.invalidate()
            throw error
        }

        let attachment = ContainerJITAttachment(
            sessionID: sessionID,
            sessionToken: sessionToken,
            extensionObject: extObject,
            requestIdentifier: requestIdentifier,
            listener: listener,
            bridge: bridge
        )
        bridge.attachment = attachment

        // 6. Wait for helper to attach (or fail/timeout).
        let waitOutcome = bridge.waitForAttach(timeoutSeconds: timeoutSeconds)
        switch waitOutcome {
        case .attached(let usesScript):
            // Confirm kernel CS_DEBUGGED flag is live before handing off to guest binary.
            let debugged = JITProcessSecurity.waitUntilDebugged(timeoutSeconds: 3.0)
            if !debugged && !usesScript {
                attachment.stop()
                throw JITError.attachFailed("debugserver reported attach, but CS_DEBUGGED was not set on this process.")
            }
            return attachment

        case .failed(let message):
            attachment.stop()
            throw JITError.attachFailed(message)

        case .timedOut:
            attachment.stop()
            throw JITError.attachFailed(
                "Timed out waiting for SideCoveJITHelper to attach. Make sure LocalDevVPN/StosVPN is active, Remote Pairing is configured, and App Extensions were preserved when sideloading."
            )
        }
        #endif
    }

    /// Reads the runtime `CFBundleIdentifier` from `SideCove.app/PlugIns/SideCoveJITHelper.appex/Info.plist`.
    static func resolveHelperBundleIdentifier(hostBundleURL: URL) throws -> String {
        let helperURL = hostBundleURL
            .appendingPathComponent("PlugIns", isDirectory: true)
            .appendingPathComponent(SideCoveJITHelperConstants.helperBundleFolderName, isDirectory: true)
        let plistURL = helperURL.appendingPathComponent("Info.plist", isDirectory: false)

        guard FileManager.default.fileExists(atPath: plistURL.path),
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            throw JITError.serviceUnavailable(
                "SideCoveJITHelper.appex is missing from PlugIns. Reinstall SideCove with App Extensions enabled."
            )
        }
        return bundleID
    }
}

/// Internal sentinel used when pre-TXM process is already debugged (e.g., under Xcode).
nonisolated struct AlreadyDebuggedPreTXMNotice: Error {}

// MARK: - Host Anonymous XPC Bridge

private nonisolated final class HostXPCBridge: NSObject, NSXPCListenerDelegate, SideCoveJITHostXPCProtocol, @unchecked Sendable {
    enum AttachOutcome {
        case attached(usesScript: Bool)
        case failed(String)
        case timedOut
    }

    private let sessionID: UUID
    private let expectedToken: String
    private let requestJSON: Data
    private let onStage: (@Sendable (JITExecutionStage) -> Void)?
    private let attachSemaphore = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()

    private var resolvedOutcome: AttachOutcome?
    private var activeConnection: NSXPCConnection?
    private var didSendStart = false

    weak var attachment: ContainerJITAttachment?

    init(
        sessionID: UUID,
        expectedToken: String,
        requestJSON: Data,
        onStage: (@Sendable (JITExecutionStage) -> Void)?
    ) {
        self.sessionID = sessionID
        self.expectedToken = expectedToken
        self.requestJSON = requestJSON
        self.onStage = onStage
    }

    func waitForAttach(timeoutSeconds: Double) -> AttachOutcome {
        let result = attachSemaphore.wait(timeout: .now() + max(1.0, timeoutSeconds))
        if result == .timedOut {
            return .timedOut
        }
        stateLock.lock()
        let outcome = resolvedOutcome
        stateLock.unlock()
        return outcome ?? .timedOut
    }

    private func resolveIfNeeded(_ outcome: AttachOutcome) {
        stateLock.lock()
        let shouldSignal = (resolvedOutcome == nil)
        if shouldSignal {
            resolvedOutcome = outcome
        }
        stateLock.unlock()

        if shouldSignal {
            attachSemaphore.signal()
        }
    }

    // MARK: - NSXPCListenerDelegate

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: SideCoveJITHostXPCProtocol.self)
        newConnection.exportedObject = self
        newConnection.remoteObjectInterface = NSXPCInterface(with: SideCoveJITHelperXPCProtocol.self)

        newConnection.invalidationHandler = { [weak self] in
            self?.resolveIfNeeded(.failed("Connection to SideCoveJITHelper closed before debugger attached."))
        }
        newConnection.interruptionHandler = { [weak self] in
            self?.resolveIfNeeded(.failed("SideCoveJITHelper was interrupted before debugger attached."))
        }

        stateLock.lock()
        activeConnection = newConnection
        stateLock.unlock()

        attachment?.setConnection(newConnection)
        newConnection.resume()
        return true
    }

    // MARK: - SideCoveJITHostXPCProtocol

    func helperDidConnect(sessionToken: String) {
        guard sessionToken == expectedToken else {
            resolveIfNeeded(.failed("SideCoveJITHelper session token mismatch."))
            return
        }

        stateLock.lock()
        let connectionToUse: NSXPCConnection?
        if didSendStart {
            connectionToUse = nil
        } else {
            didSendStart = true
            connectionToUse = activeConnection
        }
        stateLock.unlock()

        guard let proxy = connectionToUse?.remoteObjectProxy as? SideCoveJITHelperXPCProtocol else {
            resolveIfNeeded(.failed("Could not acquire XPC proxy for SideCoveJITHelper."))
            return
        }
        proxy.startJITSession(requestJSON: requestJSON)
    }

    func helperDidEmitEvent(eventJSON: Data) {
        guard let event = try? JSONDecoder().decode(JITHelperEvent.self, from: eventJSON),
              event.sessionID == sessionID else {
            return
        }

        switch event.kind {
        case .stage(let stage):
            attachment?.markStage(stage)
            onStage?(stage)
            switch stage {
            case .attached(_, let usesScript):
                resolveIfNeeded(.attached(usesScript: usesScript))
            case .completed:
                attachment?.markCompleted()
                resolveIfNeeded(.attached(usesScript: false))
            case .cancelled:
                resolveIfNeeded(.failed("SideCoveJITHelper session was cancelled."))
            default:
                break
            }

        case .log:
            break

        case .completed(let result):
            attachment?.markCompleted()
            resolveIfNeeded(.attached(usesScript: result.usedTXMScript))

        case .failed(let message):
            resolveIfNeeded(.failed(message))
        }
    }
}

// MARK: - Clean-Room Dynamic NSExtension Bridge (No Private Headers)

private nonisolated enum NSExtensionBridge {
    private static func extensionClass() throws -> AnyClass {
        guard let cls = NSClassFromString("NSExtension") else {
            throw JITError.serviceUnavailable("Foundation NSExtension runtime class is unavailable.")
        }
        return cls
    }

    static func extensionWithIdentifier(_ identifier: String) throws -> AnyObject {
        let cls: AnyClass = try extensionClass()
        let selector = NSSelectorFromString("extensionWithIdentifier:error:")
        guard let method = class_getClassMethod(cls, selector) else {
            throw JITError.serviceUnavailable("NSExtension +extensionWithIdentifier:error: is unavailable.")
        }
        typealias Fn = @convention(c) (AnyClass, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>?) -> AnyObject?
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)

        var nsError: NSError?
        guard let ext = fn(cls, selector, identifier as NSString, &nsError) else {
            throw JITError.serviceUnavailable(
                nsError?.localizedDescription ?? "Could not instantiate SideCoveJITHelper extension (\(identifier))."
            )
        }
        return ext
    }

    static func beginExtensionRequest(_ extensionObject: AnyObject, inputItems: [NSExtensionItem]) throws -> AnyObject? {
        let selector = NSSelectorFromString("beginExtensionRequestWithInputItems:error:")
        guard let cls = object_getClass(extensionObject),
              let method = class_getInstanceMethod(cls, selector) else {
            throw JITError.serviceUnavailable("NSExtension -beginExtensionRequestWithInputItems:error: is unavailable.")
        }
        typealias Fn = @convention(c) (AnyObject, Selector, NSArray, AutoreleasingUnsafeMutablePointer<NSError?>?) -> AnyObject?
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)

        var nsError: NSError?
        let identifier = fn(extensionObject, selector, inputItems as NSArray, &nsError)
        if let nsError {
            throw JITError.serviceUnavailable("Failed to launch SideCoveJITHelper: \(nsError.localizedDescription)")
        }
        return identifier
    }

    static func cancelExtensionRequest(_ extensionObject: AnyObject, identifier: AnyObject) {
        let selector = NSSelectorFromString("cancelExtensionRequestWithIdentifier:")
        guard let cls = object_getClass(extensionObject),
              let method = class_getInstanceMethod(cls, selector) else {
            return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(extensionObject, selector, identifier)
    }

    static func killExtension(_ extensionObject: AnyObject, signal: Int32) {
        let selector = NSSelectorFromString("_kill:")
        guard let cls = object_getClass(extensionObject),
              let method = class_getInstanceMethod(cls, selector) else {
            return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, Int32) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(extensionObject, selector, signal)
    }
}
