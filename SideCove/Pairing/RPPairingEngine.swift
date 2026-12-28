//
//  RPPairingEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import CryptoKit
import Foundation
import Network
import os

// MARK: - Errors

nonisolated enum RPPairingError: LocalizedError, Equatable, Sendable {
    case invalidPairingFile(String)
    case invalidFrameMagic
    case unexpectedMessage(String)
    case pairingRejected(String)
    case srpAuthenticationFailed
    case pairVerifyFailed
    case encryptionFailed(String)
    case connectionFailed(String)
    case listenerFailed(String)
    case cancelled
    case timeout

    var errorDescription: String? {
        switch self {
        case .invalidPairingFile(let detail):
            return "Invalid pairing file: \(detail)"
        case .invalidFrameMagic:
            return "Received an invalid RemotePairing packet header."
        case .unexpectedMessage(let detail):
            return "Unexpected RemotePairing message: \(detail)"
        case .pairingRejected(let reason):
            return reason.isEmpty ? "Pairing was rejected by the device." : "Pairing rejected: \(reason)"
        case .srpAuthenticationFailed:
            return "Authentication failed. Make sure the 6-digit PIN matches exactly."
        case .pairVerifyFailed:
            return "Device rejected this pairing record. Try pairing this device again."
        case .encryptionFailed(let detail):
            return "Pairing cryptography failed: \(detail)"
        case .connectionFailed(let detail):
            return "Connection failed: \(detail)"
        case .listenerFailed(let detail):
            return "Could not start on-device pairing listener: \(detail)"
        case .cancelled:
            return "Pairing was cancelled."
        case .timeout:
            return "Timed out waiting for a RemotePairing response."
        }
    }
}

// MARK: - RpPairingFile (idevice / Zag Store Compatible XML Plist)

nonisolated struct RpPairingFile: Codable, Equatable, Sendable {
    var publicKey: Data
    var privateKey: Data
    var identifier: String
    var altIRK: Data?

    enum CodingKeys: String, CodingKey {
        case publicKey = "public_key"
        case privateKey = "private_key"
        case identifier
        case altIRK = "alt_irk"
    }

    init(publicKey: Data, privateKey: Data, identifier: String, altIRK: Data? = nil) {
        self.publicKey = publicKey
        self.privateKey = privateKey
        self.identifier = identifier
        self.altIRK = altIRK
    }

    /// Generates a fresh Ed25519 identity and deterministic UUIDv3 DNS identifier matching `RpPairingFile::generate`.
    static func generate(sendingHost: String) -> RpPairingFile {
        let signingKey = Curve25519.Signing.PrivateKey()
        let identifier = RPPairingUUIDv3.fromDNSName(sendingHost)
        return RpPairingFile(
            publicKey: signingKey.publicKey.rawRepresentation,
            privateKey: signingKey.rawRepresentation,
            identifier: identifier,
            altIRK: nil
        )
    }

    /// Parses an XML or binary plist containing `public_key`, `private_key`, `identifier`, and optional `alt_irk`.
    init(plistData: Data) throws {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        } catch {
            throw RPPairingError.invalidPairingFile("Could not parse property list (\(error.localizedDescription)).")
        }

        guard let dict = object as? [String: Any] else {
            throw RPPairingError.invalidPairingFile("Root property list object must be a dictionary.")
        }

        guard let privateKey = dict["private_key"] as? Data, privateKey.count == 32 else {
            throw RPPairingError.invalidPairingFile("Missing or invalid 32-byte 'private_key'.")
        }

        guard let publicKey = dict["public_key"] as? Data, publicKey.count == 32 else {
            throw RPPairingError.invalidPairingFile("Missing or invalid 32-byte 'public_key'.")
        }

        guard let identifier = dict["identifier"] as? String, !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RPPairingError.invalidPairingFile("Missing or empty 'identifier'.")
        }

        let signingKey: Curve25519.Signing.PrivateKey
        do {
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        } catch {
            throw RPPairingError.invalidPairingFile("Invalid Ed25519 private key bytes.")
        }

        guard signingKey.publicKey.rawRepresentation == publicKey else {
            throw RPPairingError.invalidPairingFile("'public_key' does not match 'private_key'.")
        }

        let altIRK: Data?
        if let rawIRK = dict["alt_irk"] as? Data {
            guard rawIRK.count == 16 else {
                throw RPPairingError.invalidPairingFile("'alt_irk' must be exactly 16 bytes.")
            }
            altIRK = rawIRK
        } else {
            altIRK = nil
        }

        self.publicKey = publicKey
        self.privateKey = privateKey
        self.identifier = identifier
        self.altIRK = altIRK
    }

    /// Serializes to standard XML plist format matching `idevice::remote_pairing::RpPairingFile::as_bytes`.
    func toXMLPlistData() throws -> Data {
        var dict: [String: Any] = [
            "public_key": publicKey,
            "private_key": privateKey,
            "identifier": identifier,
        ]
        if let altIRK {
            dict["alt_irk"] = altIRK
        }
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    func signingKey() throws -> Curve25519.Signing.PrivateKey {
        do {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        } catch {
            throw RPPairingError.invalidPairingFile("Corrupted Ed25519 private key.")
        }
    }

    var publicKeyFingerprint: String {
        let digest = SHA256.hash(data: publicKey)
        return digest.prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

// MARK: - Paired Peer Device Metadata

nonisolated struct PairedPeerDevice: Codable, Equatable, Sendable {
    let accountID: String
    let altIRK: Data
    let model: String
    let name: String
    let udid: String

    static func parse(fromTLV entries: [RPPairingTLV8.Entry]) throws -> PairedPeerDevice {
        let infoData = RPPairingTLV8.collect(.info, from: entries)
        guard !infoData.isEmpty else {
            throw RPPairingError.unexpectedMessage("Device identity TLV is missing the OPACK Info component.")
        }

        let opackValue = try RPPairingOPack.decode(infoData)
        guard let altIRK = opackValue["altIRK"]?.dataValue, altIRK.count == 16 else {
            throw RPPairingError.unexpectedMessage("Device OPACK Info is missing a valid 16-byte altIRK.")
        }

        return PairedPeerDevice(
            accountID: opackValue["accountID"]?.stringValue ?? "",
            altIRK: altIRK,
            model: opackValue["model"]?.stringValue ?? "",
            name: opackValue["name"]?.stringValue ?? "",
            udid: opackValue["remotepairing_udid"]?.stringValue ?? ""
        )
    }
}

// MARK: - Pairable Host Configuration & Bonjour TXT Record

nonisolated struct PairableHostConfiguration: Sendable {
    static let serviceType = "_remotepairing-pairable-host._tcp"
    static let defaultModel = "Mac17,7"
    static let wireProtocolVersion: UInt8 = 26

    let name: String
    let model: String
    let udid: String
    let identifier: String
    let wireProtocolVersion: UInt8
    let altIRK: Data
    let allowsPinlessPairing: Bool

    init(
        name: String,
        model: String = PairableHostConfiguration.defaultModel,
        udid: String = "",
        identifier: String = "",
        wireProtocolVersion: UInt8 = PairableHostConfiguration.wireProtocolVersion,
        altIRK: Data = RPPairingRandom.bytes(count: 16),
        allowsPinlessPairing: Bool = false
    ) {
        self.name = name
        self.model = model
        self.udid = udid
        self.identifier = identifier
        self.wireProtocolVersion = wireProtocolVersion
        self.altIRK = altIRK.count == 16 ? altIRK : RPPairingRandom.bytes(count: 16)
        self.allowsPinlessPairing = allowsPinlessPairing
    }

    func txtRecordDictionary(serviceIdentifier: String) -> [String: String] {
        let authTag = RPPairingAuthTag.base64String(altIRK: altIRK, serviceIdentifier: serviceIdentifier)
        return [
            "name": name,
            "identifier": serviceIdentifier,
            "authTag": authTag,
            "model": model,
            "flags": "1",
            "ver": String(wireProtocolVersion),
            "minVer": "17",
        ]
    }

    func nwTXTRecord(serviceIdentifier: String) -> NWTXTRecord {
        let pairs = txtRecordDictionary(serviceIdentifier: serviceIdentifier)
        var record = NWTXTRecord()
        for (key, value) in pairs {
            record[key] = value
        }
        return record
    }
}

// MARK: - RPPairing Framed Socket over NWConnection

actor RPPairingFrameSocket {
    private static let magic = Data("RPPairing".utf8)

    private let connection: NWConnection
    private let originatedBy: String
    private var readBuffer = Data()
    private var isClosed = false

    init(connection: NWConnection, originatedBy: String) {
        self.connection = connection
        self.originatedBy = originatedBy
    }

    func start(on queue: DispatchQueue, timeoutSeconds: Double = 10) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.waitForReady(on: queue)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                throw RPPairingError.timeout
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func waitForReady(on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ result: Result<Void, Error>) {
                let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    finish(.failure(RPPairingError.connectionFailed(error.localizedDescription)))
                case .cancelled:
                    finish(.failure(RPPairingError.cancelled))
                case .waiting(let error):
                    finish(.failure(RPPairingError.connectionFailed(error.localizedDescription)))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func sendPlain(_ payload: [String: Any], sequenceNumber: Int) async throws {
        let envelope: [String: Any] = [
            "message": [
                "plain": [
                    "_0": payload,
                ],
            ],
            "originatedBy": originatedBy,
            "sequenceNumber": sequenceNumber,
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        guard jsonData.count <= Int(UInt16.max) else {
            throw RPPairingError.unexpectedMessage("Outgoing RemotePairing JSON frame exceeds 65535 bytes.")
        }

        var frame = Data(capacity: Self.magic.count + 2 + jsonData.count)
        frame.append(Self.magic)
        var lengthBE = UInt16(jsonData.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(jsonData)

        try await sendAll(frame)
    }

    func receivePlain() async throws -> [String: Any] {
        let magicBytes = try await readExact(Self.magic.count)
        guard magicBytes == Self.magic else {
            throw RPPairingError.invalidFrameMagic
        }

        let lengthBytes = Array(try await readExact(2))
        let packetLength = Int((UInt16(lengthBytes[0]) << 8) | UInt16(lengthBytes[1]))
        let jsonData = try await readExact(packetLength)

        let parsed = try JSONSerialization.jsonObject(with: jsonData, options: [])
        guard let envelope = parsed as? [String: Any] else {
            throw RPPairingError.unexpectedMessage("RemotePairing frame JSON root is not a dictionary.")
        }

        if let message = envelope["message"] as? [String: Any],
           let plain = message["plain"] as? [String: Any],
           let inner = plain["_0"] as? [String: Any] {
            return inner
        }

        return envelope
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: RPPairingError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    private func readExact(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }

        while readBuffer.count < count {
            let chunk = try await receiveChunk(maxLength: max(4096, count - readBuffer.count))
            readBuffer.append(chunk)
        }

        let result = Data(readBuffer.prefix(count))
        readBuffer.removeFirst(count)
        return result
    }

    private func receiveChunk(maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: RPPairingError.connectionFailed(error.localizedDescription))
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(throwing: RPPairingError.connectionFailed("Peer closed the RemotePairing connection."))
                } else {
                    continuation.resume(throwing: RPPairingError.connectionFailed("Empty read from RemotePairing socket."))
                }
            }
        }
    }
}

// MARK: - Device-Initiated Pairing Responder (PairableHost)

nonisolated struct RPPairingCompletion: Sendable {
    let pairingFile: RpPairingFile
    let peerDevice: PairedPeerDevice
}

nonisolated enum RPPairingSessionEvent: Sendable {
    case advertising(port: UInt16)
    case peerConnected(endpoint: String)
    case pinGenerated(pin: String)
    case finalizing
    case completed(RPPairingCompletion)
}

nonisolated struct PairableHostResponder: Sendable {
    let hostInfo: PairableHostConfiguration

    func accept(
        socket: RPPairingFrameSocket,
        pairingFile initialPairingFile: RpPairingFile,
        onPIN: @Sendable (String) async -> Void,
        onFinalizing: @Sendable () async -> Void
    ) async throws -> RPPairingCompletion {
        var sequenceNumber = 0

        // 1. Handshake
        let handshakeRequest = try await socket.receivePlain()
        guard let request = handshakeRequest["request"] as? [String: Any],
              let req0 = request["_0"] as? [String: Any],
              let handshake = req0["handshake"] as? [String: Any],
              let hs0 = handshake["_0"] as? [String: Any] else {
            throw RPPairingError.unexpectedMessage("Missing request._0.handshake._0 in device handshake.")
        }

        if let hostOptions = hs0["hostOptions"] as? [String: Any],
           let attemptVerify = hostOptions["attemptPairVerify"] as? Bool,
           attemptVerify {
            throw RPPairingError.unexpectedMessage("Device requested pair-verify instead of pair-setup.")
        }

        let handshakeResponse: [String: Any] = [
            "response": [
                "forRequestIdentifier": 0,
                "_1": [
                    "handshake": [
                        "_0": [
                            "wireProtocolVersion": Int(hostInfo.wireProtocolVersion),
                            "minimumSupportedWireProtocolVersion": 8,
                            "deviceOptions": [
                                "allowsPairSetup": true,
                                "allowsPinlessPairing": hostInfo.allowsPinlessPairing,
                                "allowsIncomingTunnelConnections": false,
                                "allowsUpgradeOfLockdownPairings": false,
                                "allowsSharingSensitiveInfo": false,
                            ],
                            "peerDeviceInfo": [
                                "udid": hostInfo.udid,
                                "deviceKVSIncludesSensitiveInfo": false,
                                "identifier": hostInfo.identifier,
                                "name": hostInfo.name,
                                "model": hostInfo.model,
                            ],
                        ],
                    ],
                ],
            ],
        ]
        try await socket.sendPlain(handshakeResponse, sequenceNumber: sequenceNumber)
        sequenceNumber += 1

        // 2. Pair-Setup M1 -> M2
        let m1Entries = try await receivePairingTLV(from: socket)
        try ensureNoError(in: m1Entries)
        try expectState(1, in: m1Entries)

        let pin = hostInfo.allowsPinlessPairing ? "000000" : RPPairingRandom.sixDigitPIN()
        let srpSession = SRP3072ServerSession.create(pin: pin)

        await onPIN(pin)

        let m2Entries: [RPPairingTLV8.Entry] = [
            RPPairingTLV8.Entry(type: .state, data: Data([0x02])),
            RPPairingTLV8.Entry(type: .salt, data: srpSession.salt),
            RPPairingTLV8.Entry(type: .publicKey, data: srpSession.bPublicBytes),
        ]
        try await sendPairingTLV(m2Entries, over: socket, sequenceNumber: &sequenceNumber)

        // 3. Pair-Setup M3 -> M4
        let m3Entries = try await receivePairingTLV(from: socket)
        try ensureNoError(in: m3Entries)
        try expectState(3, in: m3Entries)

        let aPublicData = RPPairingTLV8.collect(.publicKey, from: m3Entries)
        let clientProof = RPPairingTLV8.collect(.proof, from: m3Entries)
        guard !aPublicData.isEmpty, !clientProof.isEmpty else {
            throw RPPairingError.unexpectedMessage("Pair-setup M3 missing public key or client proof.")
        }

        guard let srpResult = srpSession.verifyClient(aPublicData: aPublicData, clientProof: clientProof) else {
            // Inform iOS that authentication failed (kTLVError_Authentication = 0x02).
            let authErrorEntries: [RPPairingTLV8.Entry] = [
                RPPairingTLV8.Entry(type: .state, data: Data([0x04])),
                RPPairingTLV8.Entry(type: .errorResponse, data: Data([0x02])),
            ]
            try? await sendPairingTLV(authErrorEntries, over: socket, sequenceNumber: &sequenceNumber)
            throw RPPairingError.srpAuthenticationFailed
        }

        let m4Entries: [RPPairingTLV8.Entry] = [
            RPPairingTLV8.Entry(type: .state, data: Data([0x04])),
            RPPairingTLV8.Entry(type: .proof, data: srpResult.serverProof),
        ]
        try await sendPairingTLV(m4Entries, over: socket, sequenceNumber: &sequenceNumber)

        await onFinalizing()

        // 4. Pair-Setup M5 -> M6 (Encrypted Identity Exchange)
        let setupKey = RPPairingCipher.deriveKey(
            ikm: srpResult.sessionKey,
            salt: "Pair-Setup-Encrypt-Salt",
            info: "Pair-Setup-Encrypt-Info",
            length: 32
        )

        let m5Entries = try await receivePairingTLV(from: socket)
        try ensureNoError(in: m5Entries)
        try expectState(5, in: m5Entries)

        let m5Ciphertext = RPPairingTLV8.collect(.encryptedData, from: m5Entries)
        let m5Plaintext: Data
        do {
            m5Plaintext = try RPPairingCipher.decrypt(
                ciphertextWithTag: m5Ciphertext,
                key: setupKey,
                nonceString: "PS-Msg05"
            )
        } catch {
            throw RPPairingError.encryptionFailed("Failed to decrypt pair-setup M5 (\(error.localizedDescription)).")
        }

        let deviceIdentityTLV = try RPPairingTLV8.decode(m5Plaintext)
        let peerDevice = try PairedPeerDevice.parse(fromTLV: deviceIdentityTLV)

        var updatedPairingFile = initialPairingFile
        let m6Plaintext = try buildAccessoryIdentityTLV(
            pairingFile: updatedPairingFile,
            sessionKey: srpResult.sessionKey
        )
        let m6Ciphertext: Data
        do {
            m6Ciphertext = try RPPairingCipher.encrypt(
                plaintext: m6Plaintext,
                key: setupKey,
                nonceString: "PS-Msg06"
            )
        } catch {
            throw RPPairingError.encryptionFailed("Failed to encrypt pair-setup M6 (\(error.localizedDescription)).")
        }

        let m6Entries: [RPPairingTLV8.Entry] = [
            RPPairingTLV8.Entry(type: .encryptedData, data: m6Ciphertext),
            RPPairingTLV8.Entry(type: .state, data: Data([0x06])),
        ]
        try await sendPairingTLV(m6Entries, over: socket, sequenceNumber: &sequenceNumber)

        // Store the peer device's altIRK in the pairing file so future tunnel/discovery sessions recognize it.
        updatedPairingFile.altIRK = peerDevice.altIRK

        // Allow iOS a brief moment to read M6 before tearing down the socket.
        try? await Task.sleep(for: .milliseconds(250))

        return RPPairingCompletion(
            pairingFile: updatedPairingFile,
            peerDevice: peerDevice
        )
    }

    private func buildAccessoryIdentityTLV(pairingFile: RpPairingFile, sessionKey: Data) throws -> Data {
        let accessoryXKey = RPPairingCipher.deriveKey(
            ikm: sessionKey,
            salt: "Pair-Setup-Accessory-Sign-Salt",
            info: "Pair-Setup-Accessory-Sign-Info",
            length: 32
        )
        let accessoryX = accessoryXKey.withUnsafeBytes { Data($0) }

        var signBuffer = Data(capacity: 32 + pairingFile.identifier.utf8.count + 32)
        signBuffer.append(accessoryX)
        signBuffer.append(Data(pairingFile.identifier.utf8))
        signBuffer.append(pairingFile.publicKey)

        let signingKey = try pairingFile.signingKey()
        let signature = try signingKey.signature(for: signBuffer)

        let infoOPack = RPPairingOPack.encode(.dictionary([
            .init(key: "altIRK", value: .data(hostInfo.altIRK)),
            .init(key: "btAddr", value: .string("11:22:33:44:55:66")),
            .init(key: "mac", value: .data(Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66]))),
            .init(key: "remotepairing_serial_number", value: .string("AAAAAAAAAAAA")),
            .init(key: "accountID", value: .string(pairingFile.identifier)),
            .init(key: "remotepairing_udid", value: .string(hostInfo.udid)),
            .init(key: "model", value: .string(hostInfo.model)),
            .init(key: "name", value: .string(hostInfo.name)),
        ]))

        return RPPairingTLV8.encode([
            RPPairingTLV8.Entry(type: .identifier, data: Data(pairingFile.identifier.utf8)),
            RPPairingTLV8.Entry(type: .publicKey, data: pairingFile.publicKey),
            RPPairingTLV8.Entry(type: .signature, data: signature),
            RPPairingTLV8.Entry(type: .info, data: infoOPack),
        ])
    }

    private func sendPairingTLV(
        _ entries: [RPPairingTLV8.Entry],
        over socket: RPPairingFrameSocket,
        sequenceNumber: inout Int
    ) async throws {
        let encoded = RPPairingTLV8.encode(entries).base64EncodedString()
        let payload: [String: Any] = [
            "event": [
                "_0": [
                    "pairingData": [
                        "_0": [
                            "data": encoded,
                            "startNewSession": false,
                            "kind": "setupManualPairing",
                        ],
                    ],
                ],
            ],
        ]
        try await socket.sendPlain(payload, sequenceNumber: sequenceNumber)
        sequenceNumber += 1
    }

    private func receivePairingTLV(from socket: RPPairingFrameSocket) async throws -> [RPPairingTLV8.Entry] {
        let message = try await socket.receivePlain()
        guard let event = message["event"] as? [String: Any],
              let event0 = event["_0"] as? [String: Any] else {
            throw RPPairingError.unexpectedMessage("Missing event._0 in pairing message.")
        }

        if let rejected = event0["pairingRejectedWithError"] as? [String: Any] {
            let reason = ((rejected["wrappedError"] as? [String: Any])?["userInfo"] as? [String: Any])?["NSLocalizedDescription"] as? String ?? ""
            throw RPPairingError.pairingRejected(reason)
        }

        guard let pairingData = event0["pairingData"] as? [String: Any],
              let pd0 = pairingData["_0"] as? [String: Any],
              let base64String = pd0["data"] as? String,
              let rawData = Data(base64Encoded: base64String) else {
            throw RPPairingError.unexpectedMessage("Missing or invalid base64 pairingData payload.")
        }

        return try RPPairingTLV8.decode(rawData)
    }

    private func ensureNoError(in entries: [RPPairingTLV8.Entry]) throws {
        if let err = entries.first(where: { $0.type == RPPairingTLV8.ComponentType.errorResponse.rawValue }) {
            let hex = err.data.map { String(format: "0x%02x", $0) }.joined(separator: ", ")
            throw RPPairingError.pairingRejected("Device returned TLV error [\(hex)].")
        }
    }

    private func expectState(_ expected: UInt8, in entries: [RPPairingTLV8.Entry]) throws {
        let actual = RPPairingTLV8.firstByte(.state, from: entries)
        guard actual == expected else {
            throw RPPairingError.unexpectedMessage("Expected pair-setup state \(expected), received \(actual.map(String.init) ?? "none").")
        }
    }
}

// MARK: - Bonjour Pairable Host Listener

nonisolated final class PairableHostListener: Sendable {
    private struct MutableState {
        var listener: NWListener?
        var activeTask: Task<Void, Never>?
        var isHandlingConnection = false
        var isCancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: MutableState())
    private let queue = DispatchQueue(label: "com.bertonicsoftwares.SideCove.RPPairingListener")

    func start(
        hostInfo: PairableHostConfiguration,
        pairingFile: RpPairingFile
    ) -> AsyncThrowingStream<RPPairingSessionEvent, Error> {
        AsyncThrowingStream { continuation in
            do {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.enableKeepalive = true
                tcpOptions.noDelay = true

                let parameters = NWParameters(tls: nil, tcp: tcpOptions)
                parameters.allowLocalEndpointReuse = true
                parameters.includePeerToPeer = true

                let listener = try NWListener(using: parameters, on: .any)
                let txtRecord = hostInfo.nwTXTRecord(serviceIdentifier: pairingFile.identifier)
                listener.service = NWListener.Service(
                    name: pairingFile.identifier,
                    type: PairableHostConfiguration.serviceType,
                    domain: "local.",
                    txtRecord: txtRecord
                )

                state.withLock { $0.listener = listener }

                listener.stateUpdateHandler = { [weak self] listenerState in
                    guard let self else { return }
                    switch listenerState {
                    case .ready:
                        let port = listener.port?.rawValue ?? 0
                        continuation.yield(.advertising(port: port))
                    case .failed(let error):
                        self.cancel()
                        continuation.finish(throwing: RPPairingError.listenerFailed(error.localizedDescription))
                    case .cancelled:
                        let wasCancelled = self.state.withLock { $0.isCancelled }
                        if wasCancelled {
                            continuation.finish()
                        }
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else {
                        connection.cancel()
                        return
                    }

                    let shouldAccept = self.state.withLock { s -> Bool in
                        if s.isCancelled || s.isHandlingConnection {
                            return false
                        }
                        s.isHandlingConnection = true
                        return true
                    }

                    guard shouldAccept else {
                        connection.cancel()
                        return
                    }

                    let endpointDescription = "\(connection.endpoint)"
                    continuation.yield(.peerConnected(endpoint: endpointDescription))

                    let task = Task {
                        let socket = RPPairingFrameSocket(connection: connection, originatedBy: "device")
                        defer {
                            Task { await socket.close() }
                        }

                        do {
                            try await socket.start(on: self.queue, timeoutSeconds: 15)
                            let responder = PairableHostResponder(hostInfo: hostInfo)
                            let completion = try await responder.accept(
                                socket: socket,
                                pairingFile: pairingFile,
                                onPIN: { pin in
                                    continuation.yield(.pinGenerated(pin: pin))
                                },
                                onFinalizing: {
                                    continuation.yield(.finalizing)
                                }
                            )
                            continuation.yield(.completed(completion))
                            self.cancel()
                            continuation.finish()
                        } catch {
                            let cancelled = self.state.withLock { s -> Bool in
                                s.isHandlingConnection = false
                                return s.isCancelled
                            }
                            if cancelled || Task.isCancelled {
                                continuation.finish()
                            } else {
                                self.cancel()
                                continuation.finish(throwing: error)
                            }
                        }
                    }

                    self.state.withLock { $0.activeTask = task }
                }

                continuation.onTermination = { [weak self] _ in
                    self?.cancel()
                }

                listener.start(queue: queue)
            } catch {
                continuation.finish(throwing: RPPairingError.listenerFailed(error.localizedDescription))
            }
        }
    }

    func cancel() {
        let (listener, activeTask) = state.withLock { s -> (NWListener?, Task<Void, Never>?) in
            s.isCancelled = true
            let l = s.listener
            let t = s.activeTask
            s.listener = nil
            s.activeTask = nil
            return (l, t)
        }
        activeTask?.cancel()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
    }
}

// MARK: - Pair-Verify Client (Validates Existing Pairing Over Loopback VPN)

nonisolated struct RPPairingVerificationInfo: Equatable, Sendable {
    let deviceName: String?
    let deviceModel: String?
    let udid: String?
    let wireProtocolVersion: Int?
}

nonisolated enum RPPairingVerifier {
    static func verify(
        pairingFile: RpPairingFile,
        host: String,
        port: UInt16,
        timeoutSeconds: Double = 6.0
    ) async throws -> RPPairingVerificationInfo {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RPPairingError.connectionFailed("Invalid port \(port).")
        }

        let queue = DispatchQueue(label: "com.bertonicsoftwares.SideCove.RPPairVerify")
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = []

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        let socket = RPPairingFrameSocket(connection: connection, originatedBy: "host")
        defer {
            Task { await socket.close() }
        }

        return try await withThrowingTaskGroup(of: RPPairingVerificationInfo.self) { group in
            group.addTask {
                try await performPairVerify(
                    socket: socket,
                    pairingFile: pairingFile,
                    queue: queue,
                    timeoutSeconds: timeoutSeconds
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                throw RPPairingError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw RPPairingError.timeout
            }
            return result
        }
    }

    private static func performPairVerify(
        socket: RPPairingFrameSocket,
        pairingFile: RpPairingFile,
        queue: DispatchQueue,
        timeoutSeconds: Double
    ) async throws -> RPPairingVerificationInfo {
        try await socket.start(on: queue, timeoutSeconds: timeoutSeconds)
        var sequenceNumber = 0

        // 1. Handshake with attemptPairVerify = true
        let handshakeRequest: [String: Any] = [
            "request": [
                "_0": [
                    "handshake": [
                        "_0": [
                            "hostOptions": [
                                "attemptPairVerify": true,
                            ],
                            "wireProtocolVersion": Int(PairableHostConfiguration.wireProtocolVersion),
                        ],
                    ],
                ],
            ],
        ]
        try await socket.sendPlain(handshakeRequest, sequenceNumber: sequenceNumber)
        sequenceNumber += 1

        let handshakeResp = try await socket.receivePlain()
        let hs0 = (((handshakeResp["response"] as? [String: Any])?["_1"] as? [String: Any])?["handshake"] as? [String: Any])?["_0"] as? [String: Any]
        guard let hs0 else {
            throw RPPairingError.unexpectedMessage("Missing handshake response during Pair-Verify.")
        }

        let peerInfo = hs0["peerDeviceInfo"] as? [String: Any]
        let verificationInfo = RPPairingVerificationInfo(
            deviceName: peerInfo?["name"] as? String,
            deviceModel: peerInfo?["model"] as? String,
            udid: peerInfo?["udid"] as? String,
            wireProtocolVersion: hs0["wireProtocolVersion"] as? Int
        )

        // 2. Pair-Verify M1 (Client Ephemeral X25519 Public Key)
        let ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        let ephemeralPublicKey = ephemeralPrivateKey.publicKey.rawRepresentation

        let m1TLV = RPPairingTLV8.encode([
            RPPairingTLV8.Entry(type: .state, data: Data([0x01])),
            RPPairingTLV8.Entry(type: .publicKey, data: ephemeralPublicKey),
        ])
        try await sendVerifyPairingData(
            m1TLV,
            startNewSession: true,
            socket: socket,
            sequenceNumber: &sequenceNumber
        )

        // 3. Pair-Verify M2 (Device Ephemeral X25519 Public Key)
        let m2Entries = try await receiveVerifyPairingTLV(from: socket)
        if m2Entries.contains(where: { $0.type == RPPairingTLV8.ComponentType.errorResponse.rawValue }) {
            try? await sendPairVerifyFailed(over: socket, sequenceNumber: &sequenceNumber)
            throw RPPairingError.pairVerifyFailed
        }

        let devicePubBytes = RPPairingTLV8.collect(.publicKey, from: m2Entries)
        guard devicePubBytes.count == 32 else {
            throw RPPairingError.unexpectedMessage("Missing or invalid 32-byte device public key in Pair-Verify M2.")
        }

        let deviceXPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: devicePubBytes)
        let sharedSecret = try ephemeralPrivateKey.sharedSecretFromKeyAgreement(with: deviceXPublicKey)
        let sharedSecretData = sharedSecret.withUnsafeBytes { Data($0) }

        let verifyKey = RPPairingCipher.deriveKey(
            ikm: sharedSecretData,
            salt: "Pair-Verify-Encrypt-Salt",
            info: "Pair-Verify-Encrypt-Info",
            length: 32
        )

        // 4. Pair-Verify M3 (Encrypted Host Identifier + Ed25519 Signature)
        var signBuf = Data(capacity: 32 + pairingFile.identifier.utf8.count + 32)
        signBuf.append(ephemeralPublicKey)
        signBuf.append(Data(pairingFile.identifier.utf8))
        signBuf.append(devicePubBytes)

        let signingKey = try pairingFile.signingKey()
        let signature = try signingKey.signature(for: signBuf)

        let m3Plaintext = RPPairingTLV8.encode([
            RPPairingTLV8.Entry(type: .identifier, data: Data(pairingFile.identifier.utf8)),
            RPPairingTLV8.Entry(type: .signature, data: signature),
        ])
        let m3Ciphertext = try RPPairingCipher.encrypt(
            plaintext: m3Plaintext,
            key: verifyKey,
            nonceString: "PV-Msg03"
        )

        let m3TLV = RPPairingTLV8.encode([
            RPPairingTLV8.Entry(type: .state, data: Data([0x03])),
            RPPairingTLV8.Entry(type: .encryptedData, data: m3Ciphertext),
        ])
        try await sendVerifyPairingData(
            m3TLV,
            startNewSession: false,
            socket: socket,
            sequenceNumber: &sequenceNumber
        )

        // 5. Pair-Verify M4 (Verify Device Accepted Credentials)
        let m4Entries = try await receiveVerifyPairingTLV(from: socket)
        if m4Entries.contains(where: { $0.type == RPPairingTLV8.ComponentType.errorResponse.rawValue }) {
            try? await sendPairVerifyFailed(over: socket, sequenceNumber: &sequenceNumber)
            throw RPPairingError.pairVerifyFailed
        }

        return verificationInfo
    }

    private static func sendVerifyPairingData(
        _ tlvData: Data,
        startNewSession: Bool,
        socket: RPPairingFrameSocket,
        sequenceNumber: inout Int
    ) async throws {
        let payload: [String: Any] = [
            "event": [
                "_0": [
                    "pairingData": [
                        "_0": [
                            "data": tlvData.base64EncodedString(),
                            "kind": "verifyManualPairing",
                            "startNewSession": startNewSession,
                        ],
                    ],
                ],
            ],
        ]
        try await socket.sendPlain(payload, sequenceNumber: sequenceNumber)
        sequenceNumber += 1
    }

    private static func receiveVerifyPairingTLV(from socket: RPPairingFrameSocket) async throws -> [RPPairingTLV8.Entry] {
        let msg = try await socket.receivePlain()
        guard let event = msg["event"] as? [String: Any],
              let event0 = event["_0"] as? [String: Any],
              let pairingData = event0["pairingData"] as? [String: Any],
              let pd0 = pairingData["_0"] as? [String: Any],
              let b64 = pd0["data"] as? String,
              let raw = Data(base64Encoded: b64) else {
            throw RPPairingError.unexpectedMessage("Missing pairingData in Pair-Verify response.")
        }
        return try RPPairingTLV8.decode(raw)
    }

    private static func sendPairVerifyFailed(
        over socket: RPPairingFrameSocket,
        sequenceNumber: inout Int
    ) async throws {
        let payload: [String: Any] = [
            "event": [
                "_0": [
                    "pairVerifyFailed": [:] as [String: Any],
                ],
            ],
        ]
        try await socket.sendPlain(payload, sequenceNumber: sequenceNumber)
        sequenceNumber += 1
    }
}
