import Foundation

/// Pure file-partial & sequence-deduplication helpers for gapless BLE / Wi-Fi breakpoint resume.
enum AudioPartialResume {
    static let partialsFolderName = "Partials"
    static let bytesPerOpusFrame = OfflineFileEntry.payloadBytesPerFrame // 160B

    static func partialsDirectory(in recordingsDirectory: URL) -> URL {
        recordingsDirectory.appendingPathComponent(partialsFolderName, isDirectory: true)
    }

    static func partialURL(in recordingsDirectory: URL, fileId: UInt32) -> URL {
        partialsDirectory(in: recordingsDirectory).appendingPathComponent("\(fileId).opus.part")
    }

    static func partialHighlightsURL(in recordingsDirectory: URL, fileId: UInt32) -> URL {
        partialsDirectory(in: recordingsDirectory).appendingPathComponent("\(fileId).highlights.json")
    }

    /// Converts complete saved Opus frame count into D3200 flash transport byte offset (`frames * 166`, matching `1A/07` & `TransportSliceParser`).
    static func transportOffsetBytes(forFrames frames: Int) -> UInt32 {
        UInt32(clamping: max(0, frames) * OfflineFileEntry.transportBytesPerFrame)
    }

    static func loadPartialHighlights(in recordingsDirectory: URL, fileId: UInt32) -> [Int] {
        let url = partialHighlightsURL(in: recordingsDirectory, fileId: fileId)
        guard let data = try? Data(contentsOf: url),
              let pins = try? JSONDecoder().decode([Int].self, from: data) else { return [] }
        return Array(Set(pins)).sorted()
    }

    static func savePartialHighlights(_ highlights: [Int], in recordingsDirectory: URL, fileId: UInt32) {
        let cleaned = Array(Set(highlights)).sorted()
        guard !cleaned.isEmpty else { return }
        let url = partialHighlightsURL(in: recordingsDirectory, fileId: fileId)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(cleaned) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Returns complete 160-byte Opus frames persisted on disk (truncating any incomplete trailing bytes).
    static func alignedPartialFrameCount(at url: URL) -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0 else { return 0 }
        let frames = size / bytesPerOpusFrame
        let alignedBytes = UInt64(frames * bytesPerOpusFrame)
        if UInt64(size) != alignedBytes, let h = try? FileHandle(forUpdating: url) {
            try? h.truncate(atOffset: alignedBytes)
            try? h.close()
        }
        return frames
    }

    static func prepareAppendHandle(at url: URL) throws -> (handle: FileHandle, existingFrames: Int) {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let existingFrames = alignedPartialFrameCount(at: url)
        let handle = try FileHandle(forUpdating: url)
        try handle.seekToEnd()
        return (handle, existingFrames)
    }

    static func finalizePartial(_ partURL: URL, to opusURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: opusURL.path) {
            try fm.removeItem(at: opusURL)
        }
        try fm.moveItem(at: partURL, to: opusURL)
    }

    static func clearPartial(in recordingsDirectory: URL, fileId: UInt32) {
        try? FileManager.default.removeItem(at: partialURL(in: recordingsDirectory, fileId: fileId))
        try? FileManager.default.removeItem(at: partialHighlightsURL(in: recordingsDirectory, fileId: fileId))
    }

    static func listPartials(in recordingsDirectory: URL) -> [UInt32: Int] {
        let dir = partialsDirectory(in: recordingsDirectory)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var map: [UInt32: Int] = [:]
        for url in urls where url.lastPathComponent.hasSuffix(".opus.part") {
            let base = url.lastPathComponent.replacingOccurrences(of: ".opus.part", with: "")
            guard let fid = UInt32(base) else { continue }
            let frames = alignedPartialFrameCount(at: url)
            if frames > 0 {
                map[fid] = frames * bytesPerOpusFrame
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return map
    }

    /// Deduplicates overlapping resume frames (`sequence < expectedNextFrame`) and detects unexpected forward gaps
    /// when resuming from a non-zero breakpoint so resumed `.opus.part` files stay mathematically gapless & duplicate-free.
    static func filterResumableSlices(
        _ slices: [TransportSliceParser.DecodedSlice],
        expectedNextFrame: inout Int,
        resumeSynced: inout Bool
    ) -> (accepted: [TransportSliceParser.DecodedSlice], gapDetected: Bool) {
        var accepted: [TransportSliceParser.DecodedSlice] = []
        accepted.reserveCapacity(slices.count)
        for slice in slices {
            let seq = Int(slice.sequence)
            if !resumeSynced {
                if seq < expectedNextFrame {
                    continue
                }
                if seq == expectedNextFrame {
                    resumeSynced = true
                    accepted.append(slice)
                    expectedNextFrame = seq + 1
                } else {
                    // Firmware jumped ahead of our saved partial offset — caller must reset and pull from 0 cleanly.
                    return ([], true)
                }
            } else {
                if seq < expectedNextFrame {
                    continue
                }
                accepted.append(slice)
                expectedNextFrame = seq + 1
            }
        }
        return (accepted, false)
    }
}

enum BlePullError: LocalizedError {
    case cancelled
    case rejectedByDevice
    case decryptionKeyUnavailable
    case mismatchedHead(expected: UInt32, actual: UInt32)
    case incompleteTransfer(received: Int, expected: Int)
    case emptyAudio(fileId: UInt32)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "已暂停蓝牙同步（进度已保留，可随时续传）"
        case .rejectedByDevice:
            return "录音豆拒绝导出请求（请确认已完成 0B/8B 绑定鉴权）"
        case .decryptionKeyUnavailable:
            return "文件加密会话密钥（2E/01）未就绪，已中止拉取以避免保存乱码音频，请重连录音豆后重试。"
        case .mismatchedHead(let expected, let actual):
            return "录音豆返回了其他文件（\(actual)）而非 \(expected)，请在录音结束后重试。"
        case .incompleteTransfer(let received, let expected):
            return "蓝牙同步中断（已缓存 \(received) / \(expected) 字节），重连后将自动从断点续传。"
        case .emptyAudio(let fileId):
            return "未收到文件 \(fileId) 的音频分片，请保持蓝牙连接后重试。"
        }
    }
}

struct PulledAudioResult: Sendable {
    let fileId: UInt32
    let opusURL: URL
    let oggURL: URL
    let playableURL: URL
    let bytesReceived: Int
    let highlightsMs: [Int]
}

/// Pulls one completed offline recording over BLE (`1A/07` `realtime: false` -> `1A/08` slices -> `1A/0A` done)
/// with persistent `.opus.part` breakpoint resume across disconnects, pauses, and Wi-Fi handoff.
@MainActor
final class BleFilePuller {
    private let transport: BleTransport
    private let crypto: DeviceCrypto
    private let recordingsDirectory: URL
    private var cancelled = false
    private var activeFileId: UInt32?

    init(transport: BleTransport, crypto: DeviceCrypto, recordingsDirectory: URL) {
        self.transport = transport
        self.crypto = crypto
        self.recordingsDirectory = recordingsDirectory
    }

    func cancel(fileId: UInt32? = nil) {
        if let fileId, let activeFileId, activeFileId != fileId {
            return
        }
        cancelled = true
    }

    func pullFile(
        _ file: OfflineFileEntry,
        inactivityTimeout: Duration = .seconds(30),
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async throws -> PulledAudioResult {
        do {
            return try await pullFileAttempt(
                file,
                allowResume: true,
                inactivityTimeout: inactivityTimeout,
                onProgress: onProgress
            )
        } catch PullInternalError.resumeGap {
            AudioPartialResume.clearPartial(in: recordingsDirectory, fileId: file.fileId)
            return try await pullFileAttempt(
                file,
                allowResume: false,
                inactivityTimeout: inactivityTimeout,
                onProgress: onProgress
            )
        }
    }

    private enum PullInternalError: Error {
        case resumeGap
    }

    private func pullFileAttempt(
        _ file: OfflineFileEntry,
        allowResume: Bool,
        inactivityTimeout: Duration,
        onProgress: (@MainActor (Int, Int) -> Void)?
    ) async throws -> PulledAudioResult {
        cancelled = false
        activeFileId = file.fileId
        defer {
            if activeFileId == file.fileId { activeFileId = nil }
        }

        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let partURL = AudioPartialResume.partialURL(in: recordingsDirectory, fileId: file.fileId)
        if !allowResume {
            AudioPartialResume.clearPartial(in: recordingsDirectory, fileId: file.fileId)
        }
        let (handle, existingFrames) = try AudioPartialResume.prepareAppendHandle(at: partURL)
        let resumeBytes = existingFrames * AudioPartialResume.bytesPerOpusFrame

        let fileIdStr = "\(file.fileId)"
        var received = resumeBytes
        var expected = max(file.payloadBytes, resumeBytes)
        var expectedNextFrame = existingFrames
        var resumeSynced = (existingFrames == 0)
        var resumeGapDetected = false
        var decryptOn = false
        var highlights: [Int] = existingFrames > 0
            ? AudioPartialResume.loadPartialHighlights(in: recordingsDirectory, fileId: file.fileId)
            : []
        var mismatchedId: UInt32?
        var rejected = false
        var missingDecryptKey = false
        var headArrived = false
        var doneArrived = false
        var lastActivity = ContinuousClock.Instant.now

        if received > 0 && expected > 0 {
            onProgress?(received, expected)
        }

        let subId = transport.subscribePackets { pkt in
            guard pkt.cmdType == RxCmd.transportType || pkt.cmdType == RxCmd.transportTypeAlt else { return }
            guard mismatchedId == nil && !rejected && !resumeGapDetected else { return }

            if pkt.cmdId == RxCmd.fileHeadId {
                lastActivity = .now
                if pkt.isRejected {
                    rejected = true
                    headArrived = true
                    return
                }
                if let secret = AudioFileSecretKey.parseFrame(pkt.raw) {
                    if secret.fileId != file.fileId {
                        mismatchedId = secret.fileId
                        headArrived = true
                        return
                    }
                    if secret.fileSize > 0 {
                        expected = max(OfflineFileEntry.payloadBytesForHeadSize(Int(secret.fileSize)), received)
                    }
                    decryptOn = self.crypto.initFileDecrypt(
                        fileId: fileIdStr,
                        encryptedFileKey: secret.encryptedFileKey,
                        sessionNonce: secret.sessionNonce,
                        nonce: secret.nonce
                    )
                    if secret.hasEncryptedKeyMaterial && !decryptOn {
                        missingDecryptKey = true
                    }
                }
                headArrived = true
                return
            }

            // Ignore leftover in-flight slices or done packets from any prior request until this file's `1A/07` head arrives.
            guard headArrived else { return }

            if pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId {
                lastActivity = .now
                let slices = TransportSliceParser.parseSlices(
                    rawPacket: pkt.raw,
                    fileId: fileIdStr,
                    decryptEnabled: decryptOn,
                    crypto: self.crypto,
                    firstFrameIndex: expectedNextFrame
                )
                guard !slices.isEmpty else { return }
                let filtered = AudioPartialResume.filterResumableSlices(
                    slices,
                    expectedNextFrame: &expectedNextFrame,
                    resumeSynced: &resumeSynced
                )
                if filtered.gapDetected {
                    resumeGapDetected = true
                    return
                }
                guard !filtered.accepted.isEmpty else { return }
                var chunkBatch = Data(capacity: filtered.accepted.count * 160)
                for s in filtered.accepted {
                    chunkBatch.append(s.opusFrame)
                    if s.flags == 0x01 {
                        let pinMs = Int(s.sequence) * OfflineFileEntry.frameDurationMs
                        if !highlights.contains(pinMs) {
                            highlights.append(pinMs)
                        }
                    }
                }
                try? handle.write(contentsOf: chunkBatch)
                received += chunkBatch.count
                onProgress?(received, expected)
                return
            }

            if pkt.cmdId == RxCmd.fileDoneId {
                lastActivity = .now
                doneArrived = true
            }
        }

        var preservePartialOnError = false
        do {
            try await transport.writeFrame(
                DeviceCommands.startTransportAudioFile(
                    fileId: file.fileId,
                    alreadyTransferred: AudioPartialResume.transportOffsetBytes(forFrames: existingFrames),
                    realtime: false
                )
            )

            // Wait up to 15s for file head (`1A/07`)
            let headDeadline = ContinuousClock.Instant.now + .seconds(15)
            while !cancelled && transport.isConnected && !headArrived && !resumeGapDetected && ContinuousClock.Instant.now < headDeadline {
                try await Task.sleep(for: .milliseconds(60))
            }
            if cancelled {
                preservePartialOnError = (received > 0)
                throw BlePullError.cancelled
            }
            if resumeGapDetected { throw PullInternalError.resumeGap }
            if rejected {
                preservePartialOnError = (resumeBytes > 0)
                throw BlePullError.rejectedByDevice
            }
            if missingDecryptKey {
                preservePartialOnError = (resumeBytes > 0)
                throw BlePullError.decryptionKeyUnavailable
            }
            if let bad = mismatchedId {
                preservePartialOnError = (resumeBytes > 0)
                throw BlePullError.mismatchedHead(expected: file.fileId, actual: bad)
            }
            if !headArrived {
                preservePartialOnError = (resumeBytes > 0)
                if !transport.isConnected && received > 0 {
                    throw BlePullError.incompleteTransfer(received: received, expected: expected)
                }
                throw BlePullError.emptyAudio(fileId: file.fileId)
            }

            while !cancelled && transport.isConnected && lastActivity.duration(to: .now) < inactivityTimeout {
                if rejected || missingDecryptKey || mismatchedId != nil || resumeGapDetected || doneArrived { break }
                if expected > 0 && received >= expected { break }
                try await Task.sleep(for: .milliseconds(75))
            }

            if cancelled {
                preservePartialOnError = (received > 0)
                throw BlePullError.cancelled
            }
            if resumeGapDetected { throw PullInternalError.resumeGap }
            if rejected {
                preservePartialOnError = (received > 0)
                throw BlePullError.rejectedByDevice
            }
            if missingDecryptKey {
                preservePartialOnError = (received > 0)
                throw BlePullError.decryptionKeyUnavailable
            }
            if let bad = mismatchedId {
                preservePartialOnError = (received > 0)
                throw BlePullError.mismatchedHead(expected: file.fileId, actual: bad)
            }
            if received == 0 {
                throw BlePullError.emptyAudio(fileId: file.fileId)
            }
            if !doneArrived && expected > 0 && ((!transport.isConnected && received < expected) || Double(received) < Double(expected) * 0.95) {
                preservePartialOnError = true
                throw BlePullError.incompleteTransfer(received: received, expected: expected)
            }

            transport.unsubscribePackets(subId)
            try? handle.synchronize()
            try? handle.close()
            crypto.clearFile(fileIdStr)

            let opusURL = recordingsDirectory.appendingPathComponent("\(file.fileId).opus")
            try AudioPartialResume.finalizePartial(partURL, to: opusURL)
            try? FileManager.default.removeItem(at: AudioPartialResume.partialHighlightsURL(in: recordingsDirectory, fileId: file.fileId))
            let oggURL = try OpusCodec.ensureOggURL(for: opusURL)
            let playableURL = try OpusCodec.ensurePlayableURL(for: oggURL)
            // Keep `.ogg` + `.caf` cache and drop intermediate raw `.opus` to save storage.
            try? FileManager.default.removeItem(at: opusURL)
            return PulledAudioResult(
                fileId: file.fileId,
                opusURL: opusURL,
                oggURL: oggURL,
                playableURL: playableURL,
                bytesReceived: received,
                highlightsMs: highlights.sorted()
            )
        } catch {
            transport.unsubscribePackets(subId)
            try? handle.synchronize()
            try? handle.close()
            let shouldKeep = preservePartialOnError
                || ((error is CancellationError || cancelled || !transport.isConnected) && received > 0)
            if shouldKeep {
                AudioPartialResume.savePartialHighlights(highlights, in: recordingsDirectory, fileId: file.fileId)
            } else {
                AudioPartialResume.clearPartial(in: recordingsDirectory, fileId: file.fileId)
            }
            crypto.clearFile(fileIdStr)
            if error is CancellationError {
                throw BlePullError.cancelled
            }
            throw error
        }
    }
}
