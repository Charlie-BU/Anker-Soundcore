import Foundation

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
            return "已取消蓝牙导出"
        case .rejectedByDevice:
            return "录音豆拒绝导出请求（请确认已完成 0B/8B 绑定鉴权）"
        case .decryptionKeyUnavailable:
            return "文件加密会话密钥（2E/01）未就绪，已中止拉取以避免保存乱码音频，请重连录音豆后重试。"
        case .mismatchedHead(let expected, let actual):
            return "录音豆返回了其他文件（\(actual)）而非 \(expected)，请在录音结束后重试。"
        case .incompleteTransfer(let received, let expected):
            return "蓝牙导出未完成（\(received) / \(expected) 字节），请靠近录音豆后重试。"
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

/// Pulls one completed offline recording over BLE (`1A/07` `realtime: false` -> `1A/08` slices -> `1A/0A` done).
@MainActor
final class BleFilePuller {
    private let transport: BleTransport
    private let crypto: DeviceCrypto
    private let recordingsDirectory: URL
    private var cancelled = false

    init(transport: BleTransport, crypto: DeviceCrypto, recordingsDirectory: URL) {
        self.transport = transport
        self.crypto = crypto
        self.recordingsDirectory = recordingsDirectory
    }

    func cancel() {
        cancelled = true
    }

    func pullFile(
        _ file: OfflineFileEntry,
        inactivityTimeout: Duration = .seconds(90),
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async throws -> PulledAudioResult {
        cancelled = false
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let opusURL = recordingsDirectory.appendingPathComponent("\(file.fileId).opus")
        FileManager.default.createFile(atPath: opusURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: opusURL)

        let fileIdStr = "\(file.fileId)"
        var received = 0
        var expected = file.payloadBytes
        var decryptOn = false
        var highlights: [Int] = []
        var mismatchedId: UInt32?
        var rejected = false
        var missingDecryptKey = false
        var headArrived = false
        var doneArrived = false
        var lastActivity = ContinuousClock.Instant.now

        let subId = transport.subscribePackets { pkt in
            guard pkt.cmdType == RxCmd.transportType || pkt.cmdType == RxCmd.transportTypeAlt else { return }
            guard mismatchedId == nil && !rejected else { return }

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
                        expected = OfflineFileEntry.payloadBytesForHeadSize(Int(secret.fileSize))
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

            if pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId {
                lastActivity = .now
                let firstFrame = received / OfflineFileEntry.payloadBytesPerFrame
                let slices = TransportSliceParser.parseSlices(
                    rawPacket: pkt.raw,
                    fileId: fileIdStr,
                    decryptEnabled: decryptOn,
                    crypto: self.crypto,
                    firstFrameIndex: firstFrame
                )
                guard !slices.isEmpty else { return }
                var chunkBatch = Data(capacity: slices.count * 160)
                for s in slices {
                    chunkBatch.append(s.opusFrame)
                    if let h = s.highlightMs, !highlights.contains(h) {
                        highlights.append(h)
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

        do {
            try await transport.writeFrame(
                DeviceCommands.startTransportAudioFile(fileId: file.fileId, alreadyTransferred: 0, realtime: false)
            )

            // Wait up to 15s for file head (or early slices)
            let headDeadline = ContinuousClock.Instant.now + .seconds(15)
            while !cancelled && transport.isConnected && !headArrived && received == 0 && ContinuousClock.Instant.now < headDeadline {
                try await Task.sleep(for: .milliseconds(60))
            }
            if cancelled { throw BlePullError.cancelled }
            if rejected { throw BlePullError.rejectedByDevice }
            if missingDecryptKey { throw BlePullError.decryptionKeyUnavailable }
            if let bad = mismatchedId {
                throw BlePullError.mismatchedHead(expected: file.fileId, actual: bad)
            }

            while !cancelled && transport.isConnected && lastActivity.duration(to: .now) < inactivityTimeout {
                if rejected || missingDecryptKey || mismatchedId != nil || doneArrived { break }
                if expected > 0 && received >= expected { break }
                try await Task.sleep(for: .milliseconds(75))
            }

            if cancelled { throw BlePullError.cancelled }
            if rejected { throw BlePullError.rejectedByDevice }
            if missingDecryptKey { throw BlePullError.decryptionKeyUnavailable }
            if let bad = mismatchedId {
                throw BlePullError.mismatchedHead(expected: file.fileId, actual: bad)
            }
            if expected > 0 && Double(received) < Double(expected) * 0.95 {
                throw BlePullError.incompleteTransfer(received: received, expected: expected)
            }
            if received == 0 {
                throw BlePullError.emptyAudio(fileId: file.fileId)
            }

            transport.unsubscribePackets(subId)
            try? handle.synchronize()
            try? handle.close()
            crypto.clearFile(fileIdStr)

            let oggURL = try OpusCodec.ensureOggURL(for: opusURL)
            let playableURL = try OpusCodec.ensurePlayableURL(for: oggURL)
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
            try? handle.close()
            try? FileManager.default.removeItem(at: opusURL)
            crypto.clearFile(fileIdStr)
            throw error
        }
    }
}
