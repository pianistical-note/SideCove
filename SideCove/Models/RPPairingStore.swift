//
//  RPPairingStore.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Foundation
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Persistent Record & State Models

nonisolated enum RPPairingSource: String, Codable, Equatable, Sendable {
    case onDevice
    case imported

    var displayName: String {
        switch self {
        case .onDevice: return "On-Device Pairing"
        case .imported: return "Imported File"
        }
    }
}

nonisolated struct RPPairingRecord: Codable, Equatable, Sendable {
    var hostName: String
    var hostAltIRK: Data
    var pairingFile: RpPairingFile
    var peerDevice: PairedPeerDevice?
    var pairedAt: Date
    var source: RPPairingSource
}

enum RPPairingSessionState: Equatable {
    case idle
    case starting
    case advertising(hostName: String, port: UInt16)
    case awaitingPIN(pin: String, peerEndpoint: String)
    case finalizing
    case failed(String)

    var isActive: Bool {
        switch self {
        case .starting, .advertising, .awaitingPIN, .finalizing:
            return true
        case .idle, .failed:
            return false
        }
    }
}

enum RPPairingVerifyState: Equatable {
    case idle
    case verifying
    case verified(info: RPPairingVerificationInfo, checkedAt: Date)
    case failed(String)
}

enum RPPairingBadgeStatus: Equatable {
    case paired
    case awaitingPIN
    case pairing
    case unpaired

    var shortLabel: String {
        switch self {
        case .paired: return "Paired"
        case .awaitingPIN: return "Enter PIN"
        case .pairing: return "Pairing..."
        case .unpaired: return "Not Paired"
        }
    }
}

// MARK: - SwiftUI FileDocument for Exporting rp_pairing_file.plist

nonisolated struct RPPairingFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.propertyList, .xml]

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw RPPairingError.invalidPairingFile("Selected file is empty.")
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - RPPairingStore

@Observable
final class RPPairingStore {
    static let defaultHostName = "SideCove"
    static let pairingFileName = "rp_pairing_file.plist"

    private static let hostNameKey = "com.bertonicsoftwares.SideCove.RPPairingHostName"
    private static let pinNotificationID = "com.bertonicsoftwares.SideCove.RPPairingPIN"
    private static let completedNotificationID = "com.bertonicsoftwares.SideCove.RPPairingDone"

    var record: RPPairingRecord?
    var sessionState: RPPairingSessionState = .idle
    var verifyState: RPPairingVerifyState = .idle
    var notificationsAuthorized: Bool = false

    var hostName: String {
        didSet {
            if !inMemory {
                UserDefaults.standard.set(hostName, forKey: Self.hostNameKey)
            }
        }
    }

    private let inMemory: Bool
    private var activeListener: PairableHostListener?
    private var sessionTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    init(inMemory: Bool = false) {
        self.inMemory = inMemory
        if inMemory {
            self.hostName = Self.defaultHostName
        } else {
            let saved = UserDefaults.standard.string(forKey: Self.hostNameKey)
            self.hostName = (saved?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? (saved ?? Self.defaultHostName)
                : Self.defaultHostName
            loadFromDisk()
        }
    }

    deinit {
        sessionTask?.cancel()
        activeListener?.cancel()
    }

    // MARK: - Derived Properties

    var isPaired: Bool {
        record != nil
    }

    var badgeStatus: RPPairingBadgeStatus {
        switch sessionState {
        case .awaitingPIN:
            return .awaitingPIN
        case .starting, .advertising, .finalizing:
            return .pairing
        case .idle, .failed:
            return isPaired ? .paired : .unpaired
        }
    }

    var effectiveHostName: String {
        let trimmed = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultHostName : trimmed
    }

    var pairingFileURL: URL? {
        guard !inMemory, isPaired, let url = try? Self.pairingPlistURL(),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    static func formattedPIN(_ pin: String) -> String {
        guard pin.count == 6 else { return pin }
        let idx = pin.index(pin.startIndex, offsetBy: 3)
        return "\(pin[..<idx]) \(pin[idx...])"
    }

    // MARK: - Notifications

    func refreshNotificationStatus() async {
        guard !inMemory else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationsAuthorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    func requestNotificationPermission() async {
        guard !inMemory else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            notificationsAuthorized = granted
        } else {
            notificationsAuthorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        }
    }

    // MARK: - On-Device Pairing Lifecycle

    func startOnDevicePairing() {
        cancelPairing(resetToIdle: false)

        let advertisedName = effectiveHostName
        let hostAltIRK = record?.hostAltIRK.count == 16 ? (record?.hostAltIRK ?? RPPairingRandom.bytes(count: 16)) : RPPairingRandom.bytes(count: 16)
        let hostInfo = PairableHostConfiguration(
            name: advertisedName,
            model: PairableHostConfiguration.defaultModel,
            altIRK: hostAltIRK,
            allowsPinlessPairing: false
        )
        let freshPairingFile = RpPairingFile.generate(sendingHost: advertisedName)

        sessionState = .starting
        verifyState = .idle
        beginBackgroundKeepAlive()

        if !inMemory {
            Task {
                await requestNotificationPermission()
            }
        }

        let listener = PairableHostListener()
        activeListener = listener

        sessionTask = Task { [weak self] in
            guard let self else { return }
            var currentPeer = ""

            do {
                let stream = listener.start(hostInfo: hostInfo, pairingFile: freshPairingFile)
                for try await event in stream {
                    guard !Task.isCancelled else { break }

                    switch event {
                    case .advertising(let port):
                        self.sessionState = .advertising(hostName: advertisedName, port: port)

                    case .peerConnected(let endpoint):
                        currentPeer = endpoint

                    case .pinGenerated(let pin):
                        self.sessionState = .awaitingPIN(pin: pin, peerEndpoint: currentPeer)
                        self.postPINNotification(pin: pin, hostName: advertisedName)

                    case .finalizing:
                        self.sessionState = .finalizing

                    case .completed(let completion):
                        let newRecord = RPPairingRecord(
                            hostName: advertisedName,
                            hostAltIRK: hostAltIRK,
                            pairingFile: completion.pairingFile,
                            peerDevice: completion.peerDevice,
                            pairedAt: Date(),
                            source: .onDevice
                        )
                        try self.saveRecord(newRecord)
                        self.record = newRecord
                        self.sessionState = .idle
                        self.verifyState = .idle
                        self.clearPINNotification()
                        self.postCompletionNotificationIfBackgrounded(deviceName: completion.peerDevice.name)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    self.clearPINNotification()
                    self.sessionState = .failed(error.localizedDescription)
                }
            }

            self.activeListener = nil
            self.sessionTask = nil
            self.endBackgroundKeepAlive()
        }
    }

    func cancelPairing(resetToIdle: Bool = true) {
        sessionTask?.cancel()
        sessionTask = nil
        activeListener?.cancel()
        activeListener = nil
        clearPINNotification()
        endBackgroundKeepAlive()
        if resetToIdle {
            sessionState = .idle
        }
    }

    // MARK: - Pair-Verify Over Loopback VPN

    func verifyPairing(host: String, port: UInt16) async {
        guard let pairingFile = record?.pairingFile else {
            verifyState = .failed("No pairing record is saved yet.")
            return
        }

        verifyState = .verifying
        do {
            let info = try await RPPairingVerifier.verify(
                pairingFile: pairingFile,
                host: host,
                port: port
            )
            verifyState = .verified(info: info, checkedAt: Date())
        } catch {
            verifyState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Import / Export / Unpair

    func importPairingFile(from url: URL) throws {
        let didStartScope = url.startAccessingSecurityScopedResource()
        defer {
            if didStartScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let pairingFile = try RpPairingFile(plistData: data)

        cancelPairing()

        let importedRecord = RPPairingRecord(
            hostName: effectiveHostName,
            hostAltIRK: RPPairingRandom.bytes(count: 16),
            pairingFile: pairingFile,
            peerDevice: nil,
            pairedAt: Date(),
            source: .imported
        )
        try saveRecord(importedRecord)
        record = importedRecord
        verifyState = .idle
        sessionState = .idle
    }

    func makeExportDocument() throws -> RPPairingFileDocument {
        guard let pairingFile = record?.pairingFile else {
            throw RPPairingError.invalidPairingFile("No pairing data available to export.")
        }
        let xmlData = try pairingFile.toXMLPlistData()
        return RPPairingFileDocument(data: xmlData)
    }

    func unpair() {
        cancelPairing()
        record = nil
        verifyState = .idle

        guard !inMemory else { return }
        if let plistURL = try? Self.pairingPlistURL() {
            try? FileManager.default.removeItem(at: plistURL)
        }
        if let metaURL = try? Self.metadataURL() {
            try? FileManager.default.removeItem(at: metaURL)
        }
    }

    // MARK: - Background Keep-Alive & Notifications

    private func beginBackgroundKeepAlive() {
        guard !inMemory else { return }
        endBackgroundKeepAlive()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "SideCoveRPPairing") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.sessionState.isActive {
                    self.cancelPairing(resetToIdle: false)
                    self.sessionState = .failed("Background pairing session expired. Open SideCove and start pairing again.")
                } else {
                    self.endBackgroundKeepAlive()
                }
            }
        }
    }

    private func endBackgroundKeepAlive() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func postPINNotification(pin: String, hostName: String) {
        guard !inMemory else { return }
        let content = UNMutableNotificationContent()
        content.title = "SideCove Pairing Code"
        content.body = "Enter \(Self.formattedPIN(pin)) to pair with \(hostName)."
        content.sound = .default
        content.interruptionLevel = .active

        let request = UNNotificationRequest(
            identifier: Self.pinNotificationID,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func clearPINNotification() {
        guard !inMemory else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.pinNotificationID])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.pinNotificationID])
    }

    private func postCompletionNotificationIfBackgrounded(deviceName: String) {
        guard !inMemory, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "On-Device Pairing Complete"
        let displayTarget = deviceName.isEmpty ? "This device" : deviceName
        content.body = "\(displayTarget) is now paired with SideCove. Return to SideCove to verify over Loopback VPN."
        content.sound = .default
        content.interruptionLevel = .active

        let request = UNNotificationRequest(
            identifier: Self.completedNotificationID,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Disk Persistence

    private struct StoredMetadata: Codable {
        let hostName: String
        let hostAltIRK: Data
        let peerDevice: PairedPeerDevice?
        let pairedAt: Date
        let source: RPPairingSource
    }

    private static func storageDirectoryURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = base.appendingPathComponent("SideCove", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static func pairingPlistURL() throws -> URL {
        try storageDirectoryURL().appendingPathComponent(pairingFileName, isDirectory: false)
    }

    private static func metadataURL() throws -> URL {
        try storageDirectoryURL().appendingPathComponent("rp_pairing_metadata.json", isDirectory: false)
    }

    private func saveRecord(_ newRecord: RPPairingRecord) throws {
        guard !inMemory else { return }

        let plistData = try newRecord.pairingFile.toXMLPlistData()
        let plistURL = try Self.pairingPlistURL()
        try plistData.write(to: plistURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        let metadata = StoredMetadata(
            hostName: newRecord.hostName,
            hostAltIRK: newRecord.hostAltIRK,
            peerDevice: newRecord.peerDevice,
            pairedAt: newRecord.pairedAt,
            source: newRecord.source
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let metaData = try encoder.encode(metadata)
        let metaURL = try Self.metadataURL()
        try metaData.write(to: metaURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func loadFromDisk() {
        guard let plistURL = try? Self.pairingPlistURL(),
              FileManager.default.fileExists(atPath: plistURL.path),
              let plistData = try? Data(contentsOf: plistURL),
              let pairingFile = try? RpPairingFile(plistData: plistData) else {
            record = nil
            return
        }

        if let metaURL = try? Self.metadataURL(),
           let metaData = try? Data(contentsOf: metaURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let metadata = try? decoder.decode(StoredMetadata.self, from: metaData) {
                record = RPPairingRecord(
                    hostName: metadata.hostName,
                    hostAltIRK: metadata.hostAltIRK,
                    pairingFile: pairingFile,
                    peerDevice: metadata.peerDevice,
                    pairedAt: metadata.pairedAt,
                    source: metadata.source
                )
                return
            }
        }

        // Fallback if only rp_pairing_file.plist exists on disk.
        record = RPPairingRecord(
            hostName: effectiveHostName,
            hostAltIRK: RPPairingRandom.bytes(count: 16),
            pairingFile: pairingFile,
            peerDevice: nil,
            pairedAt: (try? FileManager.default.attributesOfItem(atPath: plistURL.path)[.modificationDate] as? Date) ?? Date(),
            source: .imported
        )
    }
}
