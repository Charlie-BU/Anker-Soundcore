import Foundation
import Observation

struct RealtimeStreamSnapshot: Sendable, Equatable {
    var active = false
    var fileId: UInt32?
    var opusURL: URL?
    var oggURL: URL?
    var bytesReceived = 0
    var highlightsMs: [Int] = []
    var message = ""
}

/// Decodes 166-byte D3200 `1A/08` & `1A/12` slice packets (`[seq u32 LE][flags u8][160B Opus][pad u8?]`).
enum TransportSliceParser {
    struct DecodedSlice: Sendable {
        let sequence: UInt32
        let flags: UInt8
        let opusFrame: Data
        let highlightMs: Int?
    }

    static func parseSlices(
        rawPacket: Data,
        fileId: String,
        decryptEnabled: Bool,
        crypto: DeviceCrypto,
        firstFrameIndex: Int
    ) -> [DecodedSlice] {
        let bytes = [UInt8](rawPacket)
        // Exclude trailing ProtocolFrame checksum byte from slice payload bounds!
        let payloadEnd = max(9, bytes.count - 1)
        let payloadLen = payloadEnd - 9
        guard payloadLen >= 165 else { return [] }
        let hasStridePad = (payloadLen % 166 == 0) || (payloadLen % 165 != 0)

        var out: [DecodedSlice] = []
        var i = 9
        var frameOffset = 0

        while payloadEnd - i >= 165 {
            let seq = rawPacket.readU32LE(at: i)
            i += 4
            let flags = bytes[i]
            i += 1
            let dataEnd = i + 160
            if dataEnd > payloadEnd { break }
            var chunk = Data(bytes[i..<dataEnd])
            i = dataEnd
            if hasStridePad && i < payloadEnd {
                i += 1 // optional 166-byte stride pad
            }

            if decryptEnabled, let plain = crypto.decryptChunk(fileId: fileId, sequence: seq, data: chunk) {
                chunk = plain
            }
            let highlight = (flags == 0x01) ? (firstFrameIndex + frameOffset) * OfflineFileEntry.frameDurationMs : nil
            out.append(DecodedSlice(sequence: seq, flags: flags, opusFrame: chunk, highlightMs: highlight))
            frameOffset += 1
        }
        return out
    }
}

/// Feishu-style live BLE audio stream (`1A/07` with `realtime: true` + `1A/06` file switch + race-free 2s idle settle).
@MainActor
@Observable
final class RealtimeBleStream {
    private(set) var snapshot = RealtimeStreamSnapshot()

    var onDecryptedOpusFrame: ((Data) -> Void)?
    var onFinalizedFile: ((UInt32, URL, [Int]) -> Void)?

    private let transport: BleTransport
    private let crypto: DeviceCrypto
    private let recordingsDirectory: URL
    private var listenerId: UUID?

    private var fileHandle: FileHandle?
    private var activeFileId: UInt32?
    private var activeOpusURL: URL?
    private var bytesReceived = 0
    private var highlightsMs: [Int] = []
    private var decryptOn = false
    private var starting = false
    private var stopRequested = false
    private var idleSettleDuration: Duration = .seconds(2)
    private var idleFinalizeTask: Task<Void, Never>?

    init(transport: BleTransport, crypto: DeviceCrypto, recordingsDirectory: URL) {
        self.transport = transport
        self.crypto = crypto
        self.recordingsDirectory = recordingsDirectory
    }

    func attach() {
        guard listenerId == nil else { return }
        listenerId = transport.subscribePackets { [weak self] pkt in
            self?.handlePacket(pkt)
        }
    }

    func detach() {
        if let id = listenerId {
            transport.unsubscribePackets(id)
            listenerId = nil
        }
        _ = finalizeNow(reason: "detach")
    }

    func startForFile(_ fileId: UInt32) async {
        attach()
        guard !starting else { return }
        if activeFileId == fileId, snapshot.active, fileHandle != nil {
            stopRequested = false
            idleFinalizeTask?.cancel()
            return
        }
        starting = true
        defer { starting = false }

        openSession(for: fileId)
        let transportOffset = UInt32((bytesReceived / OfflineFileEntry.payloadBytesPerFrame) * OfflineFileEntry.transportBytesPerFrame)
        do {
            try await transport.writeFrame(
                DeviceCommands.startTransportAudioFile(
                    fileId: fileId,
                    alreadyTransferred: transportOffset,
                    realtime: true
                )
            )
            snapshot = RealtimeStreamSnapshot(
                active: true,
                fileId: fileId,
                opusURL: activeOpusURL,
                oggURL: nil,
                bytesReceived: bytesReceived,
                highlightsMs: highlightsMs,
                message: "实时流传输中…"
            )
        } catch {
            transport.log("请求实时流失败 (\(fileId)): \(error.localizedDescription)")
        }
    }

    func markManualHighlight() {
        guard activeFileId != nil else { return }
        let currentMs = (bytesReceived / OfflineFileEntry.payloadBytesPerFrame) * OfflineFileEntry.frameDurationMs
        if !highlightsMs.contains(currentMs) {
            highlightsMs.append(currentMs)
            highlightsMs.sort()
            snapshot.highlightsMs = highlightsMs
        }
    }

    func onRecordingStopped(settle: Duration = .seconds(2)) {
        guard snapshot.active || fileHandle != nil else { return }
        stopRequested = true
        idleSettleDuration = settle
        armIdleFinalizeTimer()
    }

    private func armIdleFinalizeTimer() {
        idleFinalizeTask?.cancel()
        let delay = idleSettleDuration
        idleFinalizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            _ = self.finalizeNow(reason: "recording_stopped")
        }
    }

    private func openSession(for fileId: UInt32) {
        if let prev = activeFileId, prev != fileId {
            _ = finalizeNow(reason: "switch_file")
        }
        if activeFileId == fileId, fileHandle != nil, activeOpusURL != nil {
            return
        }
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let url = recordingsDirectory.appendingPathComponent("\(fileId).opus")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let existingSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()

        fileHandle = handle
        activeOpusURL = url
        activeFileId = fileId
        bytesReceived = existingSize
        highlightsMs = []
        decryptOn = false
        stopRequested = false
        idleFinalizeTask?.cancel()
    }

    private func handlePacket(_ pkt: DecodedPacket) {
        guard pkt.cmdType == RxCmd.transportType || pkt.cmdType == RxCmd.transportTypeAlt else {
            return
        }

        // 1A/06 active recording file announcement
        if pkt.cmdId == RxCmd.recordStatusId, pkt.payload.count >= 4 {
            let newId = pkt.payload.readU32LE(at: 0)
            if newId > 0 && newId != activeFileId {
                Task { @MainActor [weak self] in
                    await self?.startForFile(newId)
                }
            }
            return
        }

        guard let fileId = activeFileId, let handle = fileHandle else { return }

        if pkt.cmdId == RxCmd.fileHeadId {
            if pkt.isRejected {
                _ = finalizeNow(reason: "rejected", emptyMessage: "设备拒绝实时流（请先完成 0B/8B 鉴权）")
                return
            }
            if let secret = AudioFileSecretKey.parseFrame(pkt.raw) {
                decryptOn = crypto.initFileDecrypt(
                    fileId: "\(fileId)",
                    encryptedFileKey: secret.encryptedFileKey,
                    sessionNonce: secret.sessionNonce,
                    nonce: secret.nonce
                )
                if secret.hasEncryptedKeyMaterial && !decryptOn {
                    _ = finalizeNow(reason: "decrypt_key_missing", emptyMessage: "实时流解密密钥未就绪（2E/01），请重连重试")
                    return
                }
            }
            return
        }

        if pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId {
            let firstFrame = bytesReceived / OfflineFileEntry.payloadBytesPerFrame
            let slices = TransportSliceParser.parseSlices(
                rawPacket: pkt.raw,
                fileId: "\(fileId)",
                decryptEnabled: decryptOn,
                crypto: crypto,
                firstFrameIndex: firstFrame
            )
            guard !slices.isEmpty else { return }

            var batch = Data(capacity: slices.count * 160)
            for s in slices {
                batch.append(s.opusFrame)
                if let h = s.highlightMs, !highlightsMs.contains(h) {
                    highlightsMs.append(h)
                }
                onDecryptedOpusFrame?(OggOpusMuxer.trimTrailingZeros(s.opusFrame))
            }
            try? handle.write(contentsOf: batch)
            bytesReceived += batch.count

            if stopRequested {
                armIdleFinalizeTimer()
            } else {
                idleFinalizeTask?.cancel()
            }

            snapshot = RealtimeStreamSnapshot(
                active: true,
                fileId: fileId,
                opusURL: activeOpusURL,
                oggURL: nil,
                bytesReceived: bytesReceived,
                highlightsMs: highlightsMs,
                message: String(format: "实时接收 %.1f KB", Double(bytesReceived) / 1024.0)
            )
            return
        }

        if pkt.cmdId == RxCmd.fileDoneId {
            _ = finalizeNow(reason: "file_done")
        }
    }

    @discardableResult
    func finalizeNow(reason: String, emptyMessage: String = "") -> URL? {
        stopRequested = false
        idleFinalizeTask?.cancel()
        idleFinalizeTask = nil

        // Synchronously detach handle before closing so late slices cannot race with flush/close.
        let handle = fileHandle
        let opusURL = activeOpusURL
        let fileId = activeFileId
        let totalBytes = bytesReceived
        let pins = highlightsMs.sorted()

        fileHandle = nil
        activeOpusURL = nil
        activeFileId = nil
        bytesReceived = 0
        highlightsMs = []
        decryptOn = false

        try? handle?.synchronize()
        try? handle?.close()
        if let fileId {
            crypto.clearFile("\(fileId)")
        }

        guard let opusURL, let fileId, totalBytes > 0 else {
            if let opusURL {
                try? FileManager.default.removeItem(at: opusURL)
            }
            snapshot = RealtimeStreamSnapshot(active: false, message: emptyMessage)
            return nil
        }

        let oggURL = (try? OpusCodec.ensureOggURL(for: opusURL)) ?? opusURL
        _ = try? OpusCodec.ensurePlayableURL(for: oggURL)
        snapshot = RealtimeStreamSnapshot(
            active: false,
            fileId: fileId,
            opusURL: opusURL,
            oggURL: oggURL,
            bytesReceived: totalBytes,
            highlightsMs: pins,
            message: "已保存实时录音（\(totalBytes / 1024) KB）"
        )
        onFinalizedFile?(fileId, oggURL, pins)
        return oggURL
    }
}
