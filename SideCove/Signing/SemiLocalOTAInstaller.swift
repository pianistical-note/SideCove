//
//  SemiLocalOTAInstaller.swift
//  SideCove
//
//  Created by Berton Yang on 12/28/26.
//

import Foundation
import Network
import UIKit

nonisolated enum SemiLocalOTAError: LocalizedError, Sendable {
    case missingManifestEndpoint
    case invalidManifestEndpoint(String)
    case listenerFailed(String)
    case unableToOpenInstallPrompt
    case ipaMissing
    case cancelled

    var errorDescription: String? {
        switch self {
        case .missingManifestEndpoint:
            return "Semi-Local OTA Fallback needs an HTTPS manifest relay URL. Configure it in Settings → Device Transport → Semi-Local OTA Fallback."
        case .invalidManifestEndpoint(let raw):
            return "'\(raw)' is not a valid https:// manifest relay URL. iOS requires an HTTPS manifest URL for itms-services installs."
        case .listenerFailed(let detail):
            return "Could not start the local OTA HTTP server: \(detail)"
        case .unableToOpenInstallPrompt:
            return "iOS declined to open the itms-services:// install prompt."
        case .ipaMissing:
            return "Signed IPA file is missing and cannot be served over OTA."
        case .cancelled:
            return "OTA installation was cancelled."
        }
    }
}

nonisolated enum SemiLocalOTAStage: Sendable {
    case startingServer
    case awaitingUserPrompt(manifestURL: URL)
    case servingIPA(Double)
    case completed
}

/// Hosts a signed `.ipa` on an ephemeral `127.0.0.1` HTTP/1.1 server (`Network.framework`)
/// and invokes `itms-services://?action=download-manifest&url=<https-relay>` so iOS's `appstored`
/// downloads the IPA directly from loopback when RPPairing / Loopback VPN is unavailable.
nonisolated final class SemiLocalOTAInstaller: @unchecked Sendable {
    static let recommendedRelayPreset =
        "https://api.palera.in/genPlist?bundleid={bundleId}&name={name}&version={version}&fetchurl={url}"

    private let queue = DispatchQueue(label: "com.bertonicsoftwares.SideCove.otaServer", qos: .userInitiated)
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var isStopped = false

    private var ipaURL: URL?
    private var ipaSize: Int64 = 0
    private var iconData: Data?
    private var token: String = ""

    private var maxBytesServed: Int64 = 0
    private var didCompleteFullTransfer = false
    private var completionContinuation: CheckedContinuation<Void, Error>?
    private var graceWorkItem: DispatchWorkItem?
    private var onProgress: (@Sendable (SemiLocalOTAStage) -> Void)?

    // MARK: - Endpoint Validation & Manifest URL Construction

    static func validateManifestEndpoint(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Replace template placeholders with harmless values for URL structure validation.
        let probe = trimmed
            .replacingOccurrences(of: "{url}", with: "http://127.0.0.1:8080/app.ipa")
            .replacingOccurrences(of: "{bundleId}", with: "com.example.app")
            .replacingOccurrences(of: "{name}", with: "App")
            .replacingOccurrences(of: "{version}", with: "1.0")
        guard let url = URL(string: probe),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    static func buildManifestURL(
        endpointTemplate: String,
        ipaLoopbackURL: URL,
        bundleID: String,
        appName: String,
        version: String
    ) throws -> URL {
        let trimmed = endpointTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SemiLocalOTAError.missingManifestEndpoint
        }
        guard validateManifestEndpoint(trimmed) != nil else {
            throw SemiLocalOTAError.invalidManifestEndpoint(trimmed)
        }

        let queryAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? value
        }

        if trimmed.contains("{url}") || trimmed.contains("{bundleId}") || trimmed.contains("{name}") || trimmed.contains("{version}") {
            let expanded = trimmed
                .replacingOccurrences(of: "{url}", with: encode(ipaLoopbackURL.absoluteString))
                .replacingOccurrences(of: "{bundleId}", with: encode(bundleID))
                .replacingOccurrences(of: "{name}", with: encode(appName))
                .replacingOccurrences(of: "{version}", with: encode(version))
            guard let finalURL = URL(string: expanded) else {
                throw SemiLocalOTAError.invalidManifestEndpoint(trimmed)
            }
            return finalURL
        }

        guard var components = URLComponents(string: trimmed) else {
            throw SemiLocalOTAError.invalidManifestEndpoint(trimmed)
        }
        var items = components.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "bundleid", value: bundleID),
            URLQueryItem(name: "name", value: appName),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "fetchurl", value: ipaLoopbackURL.absoluteString)
        ])
        components.queryItems = items
        guard let finalURL = components.url else {
            throw SemiLocalOTAError.invalidManifestEndpoint(trimmed)
        }
        return finalURL
    }

    // MARK: - Install Lifecycle

    func install(
        ipaURL: URL,
        bundleID: String,
        appName: String,
        version: String,
        iconData: Data?,
        manifestEndpoint: String,
        onStage: @escaping @Sendable (SemiLocalOTAStage) -> Void
    ) async throws {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: ipaURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            throw SemiLocalOTAError.ipaMissing
        }

        let endpointTrimmed = manifestEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpointTrimmed.isEmpty else {
            throw SemiLocalOTAError.missingManifestEndpoint
        }
        guard Self.validateManifestEndpoint(endpointTrimmed) != nil else {
            throw SemiLocalOTAError.invalidManifestEndpoint(endpointTrimmed)
        }

        onStage(.startingServer)
        let port = try await startLocalHTTPServer(
            ipaURL: ipaURL,
            ipaSize: fileSize,
            iconData: iconData,
            onStage: onStage
        )

        let ipaLoopbackURL = URL(string: "http://127.0.0.1:\(port)/\(token)/app.ipa")!
        let manifestURL = try Self.buildManifestURL(
            endpointTemplate: endpointTrimmed,
            ipaLoopbackURL: ipaLoopbackURL,
            bundleID: bundleID,
            appName: appName,
            version: version
        )

        let allowedForITMS = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))
        let encodedManifest = manifestURL.absoluteString
            .addingPercentEncoding(withAllowedCharacters: allowedForITMS) ?? manifestURL.absoluteString
        guard let itmsURL = URL(string: "itms-services://?action=download-manifest&url=\(encodedManifest)") else {
            stop()
            throw SemiLocalOTAError.invalidManifestEndpoint(endpointTrimmed)
        }

        let opened = await Task { @MainActor in
            await UIApplication.shared.open(itmsURL)
        }.value
        guard opened else {
            stop()
            throw SemiLocalOTAError.unableToOpenInstallPrompt
        }

        onStage(.awaitingUserPrompt(manifestURL: manifestURL))

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: SemiLocalOTAError.cancelled)
                        return
                    }
                    if self.isStopped {
                        continuation.resume(throwing: SemiLocalOTAError.cancelled)
                    } else if self.didCompleteFullTransfer {
                        continuation.resume()
                    } else {
                        self.completionContinuation = continuation
                    }
                }
            }
        } onCancel: {
            self.stop()
        }

        onStage(.completed)
        stop()
    }

    /// Completes the OTA wait gracefully if the user confirms iOS has started installing on the Home Screen.
    func finishNow() {
        queue.async { [weak self] in
            guard let self else { return }
            self.didCompleteFullTransfer = true
            self.graceWorkItem?.cancel()
            self.graceWorkItem = nil
            if let cont = self.completionContinuation {
                self.completionContinuation = nil
                cont.resume()
            }
            self.tearDownListenerLocked()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.graceWorkItem?.cancel()
            self.graceWorkItem = nil
            if let cont = self.completionContinuation {
                self.completionContinuation = nil
                cont.resume(throwing: SemiLocalOTAError.cancelled)
            }
            self.tearDownListenerLocked()
        }
    }

    // MARK: - Local Loopback HTTP/1.1 Server

    private func startLocalHTTPServer(
        ipaURL: URL,
        ipaSize: Int64,
        iconData: Data?,
        onStage: @escaping @Sendable (SemiLocalOTAStage) -> Void
    ) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: SemiLocalOTAError.cancelled)
                    return
                }

                self.isStopped = false
                self.ipaURL = ipaURL
                self.ipaSize = ipaSize
                self.iconData = iconData
                self.token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                self.maxBytesServed = 0
                self.didCompleteFullTransfer = false
                self.onProgress = onStage

                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: NWEndpoint.Host("127.0.0.1"),
                    port: .any
                )

                let nwListener: NWListener
                do {
                    nwListener = try NWListener(using: parameters)
                } catch {
                    continuation.resume(throwing: SemiLocalOTAError.listenerFailed(error.localizedDescription))
                    return
                }

                var didResumeStart = false
                nwListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if !didResumeStart {
                            didResumeStart = true
                            if let port = nwListener.port?.rawValue, port > 0 {
                                continuation.resume(returning: port)
                            } else {
                                continuation.resume(throwing: SemiLocalOTAError.listenerFailed("No ephemeral port assigned."))
                            }
                        }
                    case .failed(let error):
                        if !didResumeStart {
                            didResumeStart = true
                            continuation.resume(throwing: SemiLocalOTAError.listenerFailed(error.localizedDescription))
                        } else if let cont = self.completionContinuation {
                            self.completionContinuation = nil
                            cont.resume(throwing: SemiLocalOTAError.listenerFailed(error.localizedDescription))
                        }
                    case .cancelled:
                        if !didResumeStart {
                            didResumeStart = true
                            continuation.resume(throwing: SemiLocalOTAError.cancelled)
                        }
                    default:
                        break
                    }
                }

                nwListener.newConnectionHandler = { [weak self] connection in
                    self?.handleNewConnection(connection)
                }

                self.listener = nwListener
                nwListener.start(queue: self.queue)
            }
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.activeConnections.removeValue(forKey: key)
            } else if case .failed = state {
                self?.activeConnections.removeValue(forKey: key)
            }
        }
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            let delimiter = Data("\r\n\r\n".utf8)
            if let headerEnd = accumulated.range(of: delimiter) {
                let headerData = accumulated.subdata(in: accumulated.startIndex..<headerEnd.lowerBound)
                self.dispatchHTTPRequest(headerData: headerData, on: connection)
            } else if isComplete || accumulated.count > 65_536 {
                connection.cancel()
            } else {
                self.receiveRequest(on: connection, buffer: accumulated)
            }
        }
    }

    private func dispatchHTTPRequest(headerData: Data, on connection: NWConnection) {
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
            return
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
            return
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).split(separator: "?").first.map(String.init) ?? String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }

        let expectedIPAPath = "/\(token)/app.ipa"
        let expectedIconPath = "/\(token)/icon.png"

        if rawPath == expectedIconPath, let iconData {
            let headOnly = (method == "HEAD")
            let responseHeader =
                "HTTP/1.1 200 OK\r\n" +
                "Content-Type: image/png\r\n" +
                "Content-Length: \(iconData.count)\r\n" +
                "Connection: close\r\n\r\n"
            var payload = Data(responseHeader.utf8)
            if !headOnly {
                payload.append(iconData)
            }
            connection.send(content: payload, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        guard rawPath == expectedIPAPath, let ipaURL else {
            sendSimpleResponse(status: "404 Not Found", body: Data("Not Found".utf8), on: connection)
            return
        }

        guard method == "GET" || method == "HEAD" else {
            sendSimpleResponse(status: "405 Method Not Allowed", body: Data(), on: connection)
            return
        }

        let totalSize = ipaSize
        var startOffset: Int64 = 0
        var endOffset: Int64 = totalSize - 1
        var isRangeRequest = false

        if let rangeHeader = headers["range"],
           let parsed = parseByteRange(rangeHeader, totalSize: totalSize) {
            startOffset = parsed.lowerBound
            endOffset = parsed.upperBound
            isRangeRequest = true
        }

        let contentLength = max(0, endOffset - startOffset + 1)
        var headerLines: [String] = []
        if isRangeRequest {
            headerLines.append("HTTP/1.1 206 Partial Content")
            headerLines.append("Content-Range: bytes \(startOffset)-\(endOffset)/\(totalSize)")
        } else {
            headerLines.append("HTTP/1.1 200 OK")
        }
        headerLines.append("Content-Type: application/octet-stream")
        headerLines.append("Accept-Ranges: bytes")
        headerLines.append("Content-Length: \(contentLength)")
        headerLines.append("Connection: close")

        let headerBytes = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        if method == "HEAD" {
            connection.send(content: headerBytes, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        guard let fileHandle = try? FileHandle(forReadingFrom: ipaURL) else {
            sendSimpleResponse(status: "500 Internal Server Error", body: Data(), on: connection)
            return
        }

        do {
            try fileHandle.seek(toOffset: UInt64(startOffset))
        } catch {
            try? fileHandle.close()
            sendSimpleResponse(status: "500 Internal Server Error", body: Data(), on: connection)
            return
        }

        connection.send(content: headerBytes, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? fileHandle.close()
                return
            }
            if error != nil {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            self.streamFile(
                handle: fileHandle,
                on: connection,
                currentOffset: startOffset,
                remaining: contentLength,
                totalSize: totalSize
            )
        })
    }

    private func streamFile(
        handle: FileHandle,
        on connection: NWConnection,
        currentOffset: Int64,
        remaining: Int64,
        totalSize: Int64
    ) {
        if isStopped || remaining <= 0 {
            try? handle.close()
            connection.cancel()
            if !isStopped && currentOffset >= totalSize {
                scheduleTransferCompletionGrace()
            }
            return
        }

        let chunkSize = Int(min(remaining, 262_144))
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: chunkSize) ?? Data()
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }

        if chunk.isEmpty {
            try? handle.close()
            connection.cancel()
            return
        }

        let nextOffset = currentOffset + Int64(chunk.count)
        let nextRemaining = remaining - Int64(chunk.count)

        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }

            if nextOffset > self.maxBytesServed {
                self.maxBytesServed = nextOffset
                let fraction = min(1.0, max(0.0, Double(nextOffset) / Double(max(1, totalSize))))
                self.onProgress?(.servingIPA(fraction))
            }

            self.streamFile(
                handle: handle,
                on: connection,
                currentOffset: nextOffset,
                remaining: nextRemaining,
                totalSize: totalSize
            )
        })
    }

    private func scheduleTransferCompletionGrace() {
        graceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.didCompleteFullTransfer = true
            if let cont = self.completionContinuation {
                self.completionContinuation = nil
                cont.resume()
            }
            self.tearDownListenerLocked()
        }
        graceWorkItem = work
        // Keep server alive briefly in case appstored performs a trailing verification range read.
        queue.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func parseByteRange(_ header: String, totalSize: Int64) -> ClosedRange<Int64>? {
        let trimmed = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasPrefix("bytes="), totalSize > 0 else { return nil }
        let spec = String(trimmed.dropFirst("bytes=".count)).split(separator: ",").first.map(String.init) ?? ""
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }

        let startStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
        let endStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty, let suffixLength = Int64(endStr), suffixLength > 0 {
            let start = max(0, totalSize - suffixLength)
            return start...(totalSize - 1)
        }

        guard let start = Int64(startStr), start >= 0, start < totalSize else {
            return nil
        }

        let end: Int64
        if endStr.isEmpty {
            end = totalSize - 1
        } else if let parsedEnd = Int64(endStr) {
            end = min(parsedEnd, totalSize - 1)
        } else {
            return nil
        }

        guard start <= end else { return nil }
        return start...end
    }

    private func sendSimpleResponse(status: String, body: Data, on connection: NWConnection) {
        let header =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: text/plain\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func tearDownListenerLocked() {
        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        listener?.cancel()
        listener = nil
    }
}
