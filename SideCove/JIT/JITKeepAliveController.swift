//
//  JITKeepAliveController.swift
//  SideCove
//

import AVFAudio
import Foundation
import UIKit

/// Keeps `SideCove` alive in the background while an external TXM debugger session
/// is attached to another sideloaded app.
///
/// Uses a silent looping `AVAudioPlayer` mixed with other audio (`.playback` + `.mixWithOthers`)
/// plus a standard `UIBackgroundTaskIdentifier` lease. Stopped immediately when the session
/// detaches, finishes, or is cancelled.
@MainActor
final class JITKeepAliveController {
    private var audioPlayer: AVAudioPlayer?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var healthCheckTask: Task<Void, Never>?
    private var resumptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var isActive = false
    private var audioEnabled = true

    deinit {
        if let observer = resumptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = mediaResetObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func start(useSilentAudio: Bool) {
        audioEnabled = useSilentAudio
        isActive = true
        beginBackgroundTask()

        guard useSilentAudio else {
            stopAudioPlayer()
            return
        }

        installObserversIfNeeded()
        startAudioPlayerIfNeeded()
        startHealthCheckLoop()
    }

    func stop() {
        isActive = false
        healthCheckTask?.cancel()
        healthCheckTask = nil
        stopAudioPlayer()
        removeObservers()
        endBackgroundTask()
    }

    // MARK: - Background Task

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "SideCoveJITSession") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Silent Audio Loop

    private func startAudioPlayerIfNeeded() {
        guard isActive, audioEnabled else { return }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])

            if audioPlayer == nil {
                let player = try AVAudioPlayer(data: Self.silentWAVData)
                player.numberOfLoops = -1
                player.volume = 0.0
                player.prepareToPlay()
                audioPlayer = player
            }

            if audioPlayer?.isPlaying != true {
                audioPlayer?.play()
            }
        } catch {
            // Best-effort keep-alive: never fail the JIT session if audio session cannot activate.
        }
    }

    private func stopAudioPlayer() {
        audioPlayer?.stop()
        audioPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func startHealthCheckLoop() {
        healthCheckTask?.cancel()
        healthCheckTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, self.isActive, self.audioEnabled else { break }
                if self.audioPlayer?.isPlaying != true {
                    self.startAudioPlayerIfNeeded()
                }
            }
        }
    }

    // MARK: - Audio Session Notifications

    private func installObserversIfNeeded() {
        let session = AVAudioSession.sharedInstance()

        if resumptionObserver == nil {
            resumptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.resumptionRecommendationNotification,
                object: session,
                queue: .main
            ) { [weak self] notification in
                let shouldResume: Bool
                if let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                    as? AVAudioSession.ResumptionContext {
                    shouldResume = (context.recommendation == .shouldResume)
                } else {
                    shouldResume = true
                }

                Task { @MainActor [weak self] in
                    guard let self, self.isActive, self.audioEnabled, shouldResume else { return }
                    self.startAudioPlayerIfNeeded()
                }
            }
        }

        if mediaResetObserver == nil {
            mediaResetObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: session,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive, self.audioEnabled else { return }
                    self.stopAudioPlayer()
                    self.startAudioPlayerIfNeeded()
                }
            }
        }
    }

    private func removeObservers() {
        if let observer = resumptionObserver {
            NotificationCenter.default.removeObserver(observer)
            resumptionObserver = nil
        }
        if let observer = mediaResetObserver {
            NotificationCenter.default.removeObserver(observer)
            mediaResetObserver = nil
        }
    }

    /// Generates a minimal 1-second 8 kHz 16-bit mono PCM silent WAV payload in memory.
    private static let silentWAVData: Data = {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataBytes: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataBytes
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var data = Data()
        data.reserveCapacity(Int(44 + dataBytes))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataBytes)
        data.append(Data(count: Int(dataBytes)))
        return data
    }()
}
