//
//  SideCoveJITHelperPrincipal.swift
//  SideCoveJITHelper
//

import Foundation
import os
import SideCoveJITCore

/// Principal class for `SideCoveJITHelper.appex`.
///
/// Receives the host's anonymous `NSXPCListenerEndpoint` inside `NSExtensionItem.userInfo`,
/// opens a bidirectional XPC connection back to `SideCove.app`, and executes
/// `SideCoveJITCore.JITDebugSession.enableJIT` against the host PID.
@objc(SideCoveJITHelperPrincipal)
final class SideCoveJITHelperPrincipal: NSObject, NSExtensionRequestHandling, SideCoveJITHelperXPCProtocol, @unchecked Sendable {
    private static let activePrincipalLock = NSLock()
    private nonisolated(unsafe) static var activePrincipal: SideCoveJITHelperPrincipal?

    private let workerQueue = DispatchQueue(
        label: "com.bertonicsoftwares.SideCoveJITHelper.worker",
        qos: .userInitiated
    )
    private let stateLock = NSLock()
    private var extensionContext: NSExtensionContext?
    private var xpcConnection: NSXPCConnection?
    private var activeSessionID: UUID?
    private var cancellationToken: JITSessionCancellationToken?
    private var didCompleteContext = false

    // MARK: - NSExtensionRequestHandling

    func beginRequest(with context: NSExtensionContext) {
        Self.setActivePrincipal(self)

        guard let item = context.inputItems.first as? NSExtensionItem,
              let userInfo = item.userInfo,
              let endpoint = userInfo[SideCoveJITHelperConstants.endpointUserInfoKey] as? NSXPCListenerEndpoint,
              let sessionToken = userInfo[SideCoveJITHelperConstants.sessionTokenUserInfoKey] as? String else {
            context.completeRequest(returningItems: nil, completionHandler: nil)
            Self.clearActivePrincipalIfMatching(self)
            return
        }

        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: SideCoveJITHostXPCProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: SideCoveJITHelperXPCProtocol.self)
        connection.exportedObject = self

        connection.interruptionHandler = { [weak self] in
            self?.handleConnectionClosed()
        }
        connection.invalidationHandler = { [weak self] in
            self?.handleConnectionClosed()
        }

        stateLock.lock()
        extensionContext = context
        xpcConnection = connection
        didCompleteContext = false
        stateLock.unlock()

        connection.resume()

        if let hostProxy = connection.remoteObjectProxy as? SideCoveJITHostXPCProtocol {
            hostProxy.helperDidConnect(sessionToken: sessionToken)
        }
    }

    // MARK: - SideCoveJITHelperXPCProtocol

    func startJITSession(requestJSON: Data) {
        let request: JITHelperEnableRequest
        do {
            request = try JSONDecoder().decode(JITHelperEnableRequest.self, from: requestJSON)
        } catch {
            emitEvent(JITHelperEvent(
                sessionID: UUID(),
                kind: .failed("Helper failed to decode JIT request: \(error.localizedDescription)")
            ))
            finishExtension(afterDelaySeconds: 0.2)
            return
        }

        let cancellation = JITSessionCancellationToken()
        stateLock.lock()
        let previousToken = cancellationToken
        activeSessionID = request.sessionID
        cancellationToken = cancellation
        stateLock.unlock()
        previousToken?.cancel()

        let cachePaths = Self.helperDDICachePaths()
        let sessionID = request.sessionID

        workerQueue.async { [weak self] in
            guard let self else { return }
            do {
                let result = try JITDebugSession.enableJIT(
                    target: .pid(request.targetPID, bundleID: request.targetBundleID),
                    pairingSource: .plistData(request.pairingFileData),
                    configuration: request.endpointConfiguration,
                    ddiCachePaths: cachePaths,
                    script: request.scriptSelection,
                    txmOverride: request.txmOverride,
                    enableHeartbeat: request.enableHeartbeat,
                    cancellation: cancellation,
                    onStage: { [weak self] stage in
                        self?.emitEvent(JITHelperEvent(sessionID: sessionID, kind: .stage(stage)))
                    },
                    onLog: { [weak self] line in
                        self?.emitEvent(JITHelperEvent(sessionID: sessionID, kind: .log(line)))
                    }
                )
                self.emitEvent(JITHelperEvent(sessionID: sessionID, kind: .completed(result)))
            } catch {
                self.emitEvent(JITHelperEvent(sessionID: sessionID, kind: .failed(error.localizedDescription)))
            }

            self.finishExtension(afterDelaySeconds: 0.25)
        }
    }

    func cancelJITSession(sessionID: String) {
        stateLock.lock()
        let token: JITSessionCancellationToken? = (activeSessionID?.uuidString == sessionID || sessionID.isEmpty)
            ? cancellationToken
            : nil
        stateLock.unlock()
        token?.cancel()
    }

    // MARK: - Private Helpers

    private func emitEvent(_ event: JITHelperEvent) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        stateLock.lock()
        let connection = xpcConnection
        stateLock.unlock()
        guard let proxy = connection?.remoteObjectProxy as? SideCoveJITHostXPCProtocol else {
            return
        }
        proxy.helperDidEmitEvent(eventJSON: data)
    }

    private func handleConnectionClosed() {
        stateLock.lock()
        let token = cancellationToken
        stateLock.unlock()
        token?.cancel()
        finishExtension(afterDelaySeconds: 0.0)
    }

    private func finishExtension(afterDelaySeconds delay: Double) {
        let work = { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldComplete = !self.didCompleteContext
            var ctx: NSExtensionContext?
            var conn: NSXPCConnection?
            if shouldComplete {
                self.didCompleteContext = true
                ctx = self.extensionContext
                conn = self.xpcConnection
                self.extensionContext = nil
                self.xpcConnection = nil
                self.cancellationToken = nil
            }
            self.stateLock.unlock()

            guard shouldComplete else { return }
            conn?.invalidate()
            ctx?.completeRequest(returningItems: nil, completionHandler: nil)
            Self.clearActivePrincipalIfMatching(self)
        }

        if delay > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            work()
        }
    }

    private static func setActivePrincipal(_ principal: SideCoveJITHelperPrincipal) {
        activePrincipalLock.lock()
        activePrincipal = principal
        activePrincipalLock.unlock()
    }

    private static func clearActivePrincipalIfMatching(_ principal: SideCoveJITHelperPrincipal) {
        activePrincipalLock.lock()
        if activePrincipal === principal {
            activePrincipal = nil
        }
        activePrincipalLock.unlock()
    }

    private static func helperDDICachePaths() -> DDICachePaths {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        let root = base
            .appendingPathComponent("SideCoveJIT", isDirectory: true)
            .appendingPathComponent("DDI", isDirectory: true)
        return DDICachePaths(rootDirectory: root)
    }
}
