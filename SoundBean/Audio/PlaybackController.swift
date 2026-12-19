import AVFoundation
import Foundation
import MediaPlayer
import Observation

/// Dual-platform (`AVAudioPlayer` local `.caf`/`.wav`/`.m4a` + `AVPlayer` remote presigned URL) playback engine
/// with variable speed (`0.75x ... 2.0x`), highlight pin seeking, interruption safety, and Now Playing integration.
@MainActor
@Observable
final class PlaybackController: NSObject, AVAudioPlayerDelegate {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private(set) var activeRecordingId: String?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var currentTimeMs = 0
    private(set) var durationMs = 0
    private(set) var rate: Float = 1.0
    var onPlaybackFailed: (@MainActor (String) -> Void)?

    private var localPlayer: AVAudioPlayer?
    private var remotePlayer: AVPlayer?
    private var remoteEndObserver: NSObjectProtocol?
    private var remoteFailObserver: NSObjectProtocol?
    private var remoteStatusObserver: NSKeyValueObservation?
    private var remoteTimeControlObserver: NSKeyValueObservation?
    private var remotePlayStartedAt: Date = .distantPast
    private var tickTask: Task<Void, Never>?
    private var activeTitle: String = "安克录音豆"
    private var commandsInstalled = false

    var progressFraction: Double {
        guard durationMs > 0 else { return 0 }
        return min(1.0, max(0.0, Double(currentTimeMs) / Double(durationMs)))
    }

    func loadAndPlay(
        recordingId: String,
        title: String,
        localURL: URL?,
        remoteURL: URL?,
        fallbackDurationMs: Int = 0,
        initialSeekMs: Int = 0,
        autoPlay: Bool = true
    ) throws {
        if activeRecordingId == recordingId, localPlayer != nil || remotePlayer != nil {
            if initialSeekMs > 0 { seek(toMs: initialSeekMs) }
            if autoPlay { togglePlayPause() }
            return
        }
        stop()
        configureAudioSessionIfNeeded()
        installRemoteCommandsIfNeeded()

        do {
            activeRecordingId = recordingId
            activeTitle = title
            if let localURL, FileManager.default.fileExists(atPath: localURL.path) {
                let playableURL = try OpusCodec.ensurePlayableURL(for: localURL)
                // `.mp4` video containers with audio tracks play via AVPlayer; pure audio containers use low-overhead AVAudioPlayer.
                if playableURL.pathExtension.lowercased() == "mp4", let player = try? AVAudioPlayer(contentsOf: playableURL) {
                    startLocalAVAudioPlayer(player, fallbackDurationMs: fallbackDurationMs, initialSeekMs: initialSeekMs, autoPlay: autoPlay)
                    return
                } else if playableURL.pathExtension.lowercased() == "mp4" {
                    startAVPlayer(url: playableURL, fallbackDurationMs: fallbackDurationMs, initialSeekMs: initialSeekMs, autoPlay: autoPlay)
                    return
                }
                let player = try AVAudioPlayer(contentsOf: playableURL)
                startLocalAVAudioPlayer(player, fallbackDurationMs: fallbackDurationMs, initialSeekMs: initialSeekMs, autoPlay: autoPlay)
                return
            }

            if let remoteURL {
                startAVPlayer(url: remoteURL, fallbackDurationMs: fallbackDurationMs, initialSeekMs: initialSeekMs, autoPlay: autoPlay)
                return
            }

            throw OpusCodecError.emptyInput
        } catch {
            stop()
            throw error
        }
    }

    private func startLocalAVAudioPlayer(_ player: AVAudioPlayer, fallbackDurationMs: Int, initialSeekMs: Int, autoPlay: Bool) {
        player.delegate = self
        player.enableRate = true
        player.rate = rate
        player.prepareToPlay()
        localPlayer = player
        let detectedMs = Int(player.duration * 1000)
        durationMs = detectedMs > 0 ? detectedMs : fallbackDurationMs
        let clampedMs = max(0, durationMs > 0 ? min(initialSeekMs, durationMs) : initialSeekMs)
        currentTimeMs = clampedMs
        if clampedMs > 0 {
            player.currentTime = Double(clampedMs) / 1000.0
        }
        isBuffering = false
        if autoPlay {
            isPlaying = player.play()
            if isPlaying { startTicker() }
        }
        updateNowPlaying()
    }

    private func startAVPlayer(url: URL, fallbackDurationMs: Int, initialSeekMs: Int, autoPlay: Bool) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        remotePlayer = player
        durationMs = fallbackDurationMs
        let clampedMs = max(0, durationMs > 0 ? min(initialSeekMs, durationMs) : initialSeekMs)
        currentTimeMs = clampedMs
        if clampedMs > 0 {
            item.seek(
                to: CMTime(seconds: Double(clampedMs) / 1000.0, preferredTimescale: 1000),
                toleranceBefore: .zero,
                toleranceAfter: .zero,
                completionHandler: nil
            )
        }
        remoteStatusObserver = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let message = observedItem.error?.localizedDescription ?? "音频流加载失败"
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stop()
                self.onPlaybackFailed?(message)
            }
        }
        remoteTimeControlObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observedPlayer, _ in
            let status = observedPlayer.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.remotePlayer === observedPlayer else { return }
                switch status {
                case .playing:
                    self.isBuffering = false
                case .waitingToPlayAtSpecifiedRate:
                    if self.isPlaying { self.isBuffering = true }
                case .paused:
                    self.isBuffering = false
                @unknown default:
                    self.isBuffering = false
                }
            }
        }
        remoteEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEnded()
            }
        }
        remoteFailObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = err ?? item.error?.localizedDescription ?? "音频流传输中断"
                self.stop()
                self.onPlaybackFailed?(msg)
            }
        }
        if autoPlay {
            remotePlayStartedAt = .now
            isBuffering = true
            player.playImmediately(atRate: rate)
            isPlaying = true
            startTicker()
        }
        updateNowPlaying()
    }

    func rekeyActiveRecording(from oldId: String, to newId: String) {
        if activeRecordingId?.caseInsensitiveCompare(oldId) == .orderedSame {
            activeRecordingId = newId.lowercased()
        }
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        localPlayer?.pause()
        remotePlayer?.pause()
        isPlaying = false
        isBuffering = false
        stopTicker()
        updateNowPlaying()
    }

    func resume() {
        configureAudioSessionIfNeeded()
        if let lp = localPlayer {
            if durationMs > 0 && currentTimeMs >= max(100, durationMs - 80) {
                lp.currentTime = 0
                currentTimeMs = 0
            }
            lp.rate = rate
            isPlaying = lp.play()
            if isPlaying { startTicker() }
            updateNowPlaying()
        } else if let rp = remotePlayer {
            if durationMs > 0 && currentTimeMs >= max(100, durationMs - 80) {
                rp.seek(to: .zero)
                currentTimeMs = 0
            }
            remotePlayStartedAt = .now
            rp.playImmediately(atRate: rate)
            isPlaying = true
            startTicker()
            updateNowPlaying()
        }
    }

    func seek(toMs targetMs: Int) {
        let clamped = max(0, durationMs > 0 ? min(targetMs, durationMs) : targetMs)
        currentTimeMs = clamped
        let seconds = Double(clamped) / 1000.0
        if let lp = localPlayer {
            lp.currentTime = seconds
        } else if let rp = remotePlayer {
            rp.seek(to: CMTime(seconds: seconds, preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        updateNowPlaying()
    }

    func skip(deltaMs: Int) {
        seek(toMs: currentTimeMs + deltaMs)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        if let lp = localPlayer {
            lp.rate = newRate
        } else if let rp = remotePlayer, isPlaying {
            rp.rate = newRate
        }
        updateNowPlaying()
    }

    func cycleRate() {
        if let idx = Self.supportedRates.firstIndex(of: rate) {
            setRate(Self.supportedRates[(idx + 1) % Self.supportedRates.count])
        } else {
            setRate(1.0)
        }
    }

    func stop() {
        stopTicker()
        localPlayer?.delegate = nil
        localPlayer?.stop()
        localPlayer = nil
        remoteStatusObserver?.invalidate()
        remoteStatusObserver = nil
        remoteTimeControlObserver?.invalidate()
        remoteTimeControlObserver = nil
        remotePlayer?.pause()
        if let obs = remoteEndObserver {
            NotificationCenter.default.removeObserver(obs)
            remoteEndObserver = nil
        }
        if let failObs = remoteFailObserver {
            NotificationCenter.default.removeObserver(failObs)
            remoteFailObserver = nil
        }
        remotePlayer = nil
        isPlaying = false
        isBuffering = false
        currentTimeMs = 0
        durationMs = 0
        activeRecordingId = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.handleEnded()
        }
    }

    private func handleEnded() {
        isPlaying = false
        currentTimeMs = durationMs
        stopTicker()
        updateNowPlaying()
    }

    private func startTicker() {
        stopTicker()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self else { return }
                if let lp = self.localPlayer {
                    self.currentTimeMs = Int(lp.currentTime * 1000)
                    if !lp.isPlaying && self.isPlaying {
                        // External audio interruption paused playback mid-file; preserve currentTimeMs!
                        self.isPlaying = false
                        self.stopTicker()
                        self.updateNowPlaying()
                        return
                    }
                } else if let rp = self.remotePlayer {
                    let secs = rp.currentTime().seconds
                    if secs.isFinite && secs >= 0 {
                        self.currentTimeMs = Int(secs * 1000)
                    }
                    if let itemDur = rp.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
                        self.durationMs = Int(itemDur * 1000)
                    }
                    if rp.currentItem?.status == .failed {
                        let msg = rp.currentItem?.error?.localizedDescription ?? "音频流加载失败"
                        self.stop()
                        self.onPlaybackFailed?(msg)
                        return
                    }
                    if self.isPlaying,
                       Date.now.timeIntervalSince(self.remotePlayStartedAt) > 0.35,
                       rp.timeControlStatus == .paused,
                       rp.reasonForWaitingToPlay == nil {
                        self.isPlaying = false
                        self.stopTicker()
                        self.updateNowPlaying()
                        return
                    }
                }
            }
        }
    }

    private func stopTicker() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func configureAudioSessionIfNeeded() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? session.setActive(true)
        #endif
    }

    private func installRemoteCommandsIfNeeded() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(deltaMs: 15_000) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(deltaMs: -15_000) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard activeRecordingId != nil else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: activeTitle,
            MPMediaItemPropertyArtist: "安克录音豆",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(currentTimeMs) / 1000.0,
            MPMediaItemPropertyPlaybackDuration: Double(durationMs) / 1000.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
        ]
        if durationMs <= 0 {
            info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
