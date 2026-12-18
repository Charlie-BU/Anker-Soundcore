import CryptoKit
import Darwin
import Foundation
import Network
import Observation
import Security
#if os(iOS)
import NetworkExtension
#endif

enum SoftApExportPhase: String, Sendable, Equatable {
    case idle
    case openingSoftAp
    case awaitingJoin
    case connectingWebSocket
    case transferring
    case done
    case error
}

struct SoftApExportProgress: Sendable, Equatable {
    var phase: SoftApExportPhase = .idle
    var message: String = ""
    var endpoint: WifiEndpoint?
    var currentFileId: UInt32?
    var currentFileIndex: Int = 0
    var totalFiles: Int = 0
    var bytesReceived: Int = 0
    var bytesExpected: Int = 0
    var completedCount: Int = 0
    var errorMessage: String?

    var fileFraction: Double {
        guard bytesExpected > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesReceived) / Double(bytesExpected)))
    }

    var batchFraction: Double {
        guard totalFiles > 0 else { return 0 }
        let base = Double(min(currentFileIndex, totalFiles)) / Double(totalFiles)
        return min(1.0, max(0.0, base + fileFraction / Double(totalFiles)))
    }
}

/// Pure subnet & RFC 6455 OkHttp-compatible WebSocket framing helpers for D3200 SoftAP (`PROTOCOL.md §6.4–6.5`).
enum SoftApWebSocketCodec {
    static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    struct Frame: Sendable, Equatable {
        let fin: Bool
        let opcode: UInt8
        let payload: Data
    }

    /// Checks whether any local IPv4 interface is on the recorder's `/24` SoftAP subnet without probing TCP 443.
    static func sharesIPv4Subnet(deviceIP: String, localIPs: [String]) -> Bool {
        guard let target = parseIPv4(deviceIP) else { return false }
        return localIPs.contains { candidate in
            guard let local = parseIPv4(candidate) else { return false }
            return local.0 == target.0 && local.1 == target.1 && local.2 == target.2 && local.3 != target.3
        }
    }

    static func parseIPv4(_ ip: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = UInt8(parts[0]),
              let b = UInt8(parts[1]),
              let c = UInt8(parts[2]),
              let d = UInt8(parts[3]) else { return nil }
        return (a, b, c, d)
    }

    static func localIPv4Addresses() -> [String] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }

        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let addr = cursor?.pointee {
            defer { cursor = addr.ifa_next }
            guard let sa = addr.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(addr.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if result == 0 {
                let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let str = String(decoding: bytes, as: UTF8.self)
                if !str.isEmpty { addresses.append(str) }
            }
        }
        return addresses
    }

    /// Emits byte-for-byte title-case HTTP/1.1 WebSocket upgrade headers matching OkHttp `3.12.13.18`
    /// (required by the D3200 embedded HTTP parser, which fails lowercase headers or `Cache-Control`).
    static func buildOkHttpUpgradeRequest(host: String, port: UInt16, secWebSocketKey: String) -> Data {
        let lines = [
            "GET / HTTP/1.1",
            "Host: \(host):\(port)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(secWebSocketKey)",
            "Sec-WebSocket-Version: 13",
            "Accept-Encoding: gzip",
            "User-Agent: okhttp/3.12.13.18",
            "",
            "",
        ]
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    static func expectedAccept(forKey secWebSocketKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((secWebSocketKey + wsGUID).utf8))
        return Data(digest).base64EncodedString()
    }

    /// Parses an HTTP/1.1 101 response header block if `\r\n\r\n` has arrived.
    /// Returns `.none` if more bytes are needed, or `(accepted, remainingBytes)`.
    static func parseUpgradeResponse(_ buffer: Data, expectedKey: String) -> (accepted: Bool, statusLine: String, remaining: Data)? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let sepRange = buffer.range(of: separator) else { return nil }
        let headerData = buffer.subdata(in: buffer.startIndex..<sepRange.lowerBound)
        let remaining = buffer.subdata(in: sepRange.upperBound..<buffer.endIndex)
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        let statusLine = lines.first ?? ""
        guard statusLine.contains(" 101 ") || statusLine.hasSuffix(" 101") else {
            return (false, statusLine, remaining)
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = val
        }

        let upgradeOK = headers["upgrade"]?.lowercased() == "websocket"
        let connOK = headers["connection"]?.lowercased().contains("upgrade") == true
        let acceptOK = headers["sec-websocket-accept"] == expectedAccept(forKey: expectedKey)
        return (upgradeOK && connOK && acceptOK, statusLine, remaining)
    }

    /// Encodes a masked client-to-server WebSocket frame (RFC 6455 §5.3).
    static func encodeClientFrame(opcode: UInt8, payload: Data, maskKey: Data? = nil) -> Data {
        let mask = (maskKey?.count == 4) ? maskKey! : DeviceCrypto.randomBytes(4)
        let maskBytes = [UInt8](mask)
        var out = Data(capacity: 14 + payload.count)
        out.append(0x80 | (opcode & 0x0F))

        let len = payload.count
        if len < 126 {
            out.append(0x80 | UInt8(len))
        } else if len <= 0xFFFF {
            out.append(0x80 | 126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x80 | 127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        out.append(contentsOf: maskBytes)

        let payloadBytes = [UInt8](payload)
        var masked = [UInt8](repeating: 0, count: payloadBytes.count)
        for i in 0..<payloadBytes.count {
            masked[i] = payloadBytes[i] ^ maskBytes[i & 3]
        }
        out.append(contentsOf: masked)
        return out
    }

    static func encodeClientText(_ text: String, maskKey: Data? = nil) -> Data {
        encodeClientFrame(opcode: 0x01, payload: Data(text.utf8), maskKey: maskKey)
    }

    /// Decodes complete RFC 6455 frames from `buffer`, mutating `buffer` to drop consumed bytes.
    static func decodeFrames(_ buffer: inout Data) -> [Frame] {
        var out: [Frame] = []
        let bytes = [UInt8](buffer)
        var i = 0

        while i + 2 <= bytes.count {
            let b0 = bytes[i]
            let b1 = bytes[i + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let isMasked = (b1 & 0x80) != 0
            var payloadLen = Int(b1 & 0x7F)
            var cursor = i + 2

            if payloadLen == 126 {
                guard cursor + 2 <= bytes.count else { break }
                payloadLen = (Int(bytes[cursor]) << 8) | Int(bytes[cursor + 1])
                cursor += 2
            } else if payloadLen == 127 {
                guard cursor + 8 <= bytes.count else { break }
                var len64: UInt64 = 0
                for k in 0..<8 {
                    len64 = (len64 << 8) | UInt64(bytes[cursor + k])
                }
                guard len64 <= 32 * 1024 * 1024 else {
                    i = bytes.count
                    break
                }
                payloadLen = Int(len64)
                cursor += 8
            }

            var maskBytes: [UInt8] = []
            if isMasked {
                guard cursor + 4 <= bytes.count else { break }
                maskBytes = Array(bytes[cursor..<(cursor + 4)])
                cursor += 4
            }

            guard cursor + payloadLen <= bytes.count else { break }
            var payload = Array(bytes[cursor..<(cursor + payloadLen)])
            if isMasked {
                for k in 0..<payload.count {
                    payload[k] ^= maskBytes[k & 3]
                }
            }
            out.append(Frame(fin: fin, opcode: opcode, payload: Data(payload)))
            i = cursor + payloadLen
        }

        if i > 0 && i <= buffer.count {
            buffer.removeSubrange(0..<i)
        }
        return out
    }
}

enum SoftApError: LocalizedError {
    case cancelled
    case rejectedByDevice
    case decryptionKeyUnavailable
    case configTimedOut
    case upgradeFailed(String)
    case mismatchedHead(expected: UInt32, actual: UInt32)
    case fileMissingOnDevice(UInt32)
    case emptyReceive(ssid: String, fileId: UInt32)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "已取消 Wi-Fi 批量导出"
        case .rejectedByDevice:
            return "录音豆拒绝开启 Wi-Fi 热点（请确认已完成 0B/8B 绑定鉴权且未处于录音中）"
        case .decryptionKeyUnavailable:
            return "加密会话密钥（2E/01）未就绪，请先保持蓝牙连接完成握手后再启动 Wi-Fi 快传。"
        case .configTimedOut:
            return "等待录音豆热点配置（1A/05）超时，请保持蓝牙连接后重试。"
        case .upgradeFailed(let detail):
            return "录音豆 WebSocket 握手失败：\(detail)"
        case .mismatchedHead(let expected, let actual):
            return "录音豆返回了其他文件（\(actual)）而非 \(expected)，请停止录音后重试。"
        case .fileMissingOnDevice(let id):
            return "录音豆上不存在文件 \(id)。"
        case .emptyReceive(let ssid, let id):
            return "未收到文件 \(id) 的数据，请确认已连接热点「\(ssid)」。"
        }
    }
}

/// Manages the D3200 Wi-Fi SoftAP lifecycle, subnet detection, custom OkHttp TLS WebSocket session,
/// UDP `:32003` keepalive, and multi-file decrypted Opus -> Ogg/CAF batch transfer.
@MainActor
@Observable
final class SoftApExporter {
    static let softApStartupDelay: Duration = .seconds(10)

    private(set) var progress = SoftApExportProgress()

    private let transport: BleTransport
    private let crypto: DeviceCrypto
    private let recordingsDirectory: URL

    private var cancelled = false
    private var wsConnection: NWConnection?
    private var udpConnection: NWConnection?
    private var udpTask: Task<Void, Never>?

    init(transport: BleTransport, crypto: DeviceCrypto, recordingsDirectory: URL) {
        self.transport = transport
        self.crypto = crypto
        self.recordingsDirectory = recordingsDirectory
    }

    func isOnSoftApSubnet(_ endpoint: WifiEndpoint) -> Bool {
        SoftApWebSocketCodec.sharesIPv4Subnet(
            deviceIP: endpoint.ip,
            localIPs: SoftApWebSocketCodec.localIPv4Addresses()
        )
    }

    /// Best-effort iOS `NEHotspotConfigurationManager` auto-join (gracefully returns `false` under free Personal Team signing).
    func tryAutoJoinHotspot(_ endpoint: WifiEndpoint) async -> Bool {
        #if os(iOS)
        let config = NEHotspotConfiguration(ssid: endpoint.ssid, passphrase: endpoint.password, isWEP: false)
        config.joinOnce = true
        let applied: Bool = await withCheckedContinuation { cont in
            NEHotspotConfigurationManager.shared.apply(config) { error in
                cont.resume(returning: error == nil)
            }
        }
        return applied
        #else
        return false
        #endif
    }

    func openSoftAp(timeout: Duration = .seconds(40), startupDelay: Duration = softApStartupDelay) async throws -> WifiEndpoint {
        cancelled = false
        let creds = WifiEndpoint.generateCredentials()
        progress = SoftApExportProgress(
            phase: .openingSoftAp,
            message: "正在开启录音豆 Wi-Fi 热点…"
        )

        var resolvedEndpoint: WifiEndpoint?
        var rejected = false
        let subId = transport.subscribePackets { pkt in
            if let ep = WifiEndpoint.parsePacket(pkt, ssid: creds.ssid, password: creds.password) {
                resolvedEndpoint = ep
            } else if pkt.cmdType == RxCmd.transportType && pkt.cmdId == RxCmd.wifiConfigId && !pkt.isSuccess {
                rejected = true
            }
        }

        defer { transport.unsubscribePackets(subId) }

        try await transport.writeFrame(DeviceCommands.sendWifiConfig(ssid: creds.ssid, password: creds.password))
        let deadline = ContinuousClock.Instant.now + timeout
        while !cancelled && resolvedEndpoint == nil && !rejected && ContinuousClock.Instant.now < deadline {
            try await Task.sleep(for: .milliseconds(80))
        }
        if cancelled { throw SoftApError.cancelled }
        if rejected {
            progress.phase = .error
            progress.errorMessage = SoftApError.rejectedByDevice.localizedDescription
            throw SoftApError.rejectedByDevice
        }
        guard let ep = resolvedEndpoint else {
            progress.phase = .error
            progress.errorMessage = SoftApError.configTimedOut.localizedDescription
            throw SoftApError.configTimedOut
        }

        progress = SoftApExportProgress(
            phase: .awaitingJoin,
            message: "录音豆热点启动中（约 10 秒）…",
            endpoint: ep
        )

        // Wait 10s for embedded SoftAP radio & WSS listener to finish booting
        let bootEnd = ContinuousClock.Instant.now + startupDelay
        while !cancelled && ContinuousClock.Instant.now < bootEnd {
            try await Task.sleep(for: .milliseconds(200))
        }
        if cancelled { throw SoftApError.cancelled }

        _ = await tryAutoJoinHotspot(ep)
        progress.message = isOnSoftApSubnet(ep)
            ? "已加入录音豆热点「\(ep.ssid)」，准备高速传输…"
            : "请在系统 Wi-Fi 中加入热点「\(ep.ssid)」（密码已可一键复制）"
        return ep
    }

    func transferFiles(endpoint: WifiEndpoint, files: [OfflineFileEntry]) async throws -> [PulledAudioResult] {
        guard !files.isEmpty else { return [] }
        if cancelled { throw SoftApError.cancelled }
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)

        progress = SoftApExportProgress(
            phase: .connectingWebSocket,
            message: "正在连接录音豆高速通道 \(endpoint.displayEndpoint)…",
            endpoint: endpoint,
            totalFiles: files.count
        )

        var results: [PulledAudioResult] = []
        var protocolBuffer = Data()
        var currentSink: FileHandle?
        var currentFileIdStr = ""
        var currentRequestedId: UInt32 = 0
        var currentExpectedBytes = 0
        var currentReceivedBytes = 0
        var currentDecryptOn = false
        var currentHighlights: [Int] = []
        var headArrived = false
        var headErrorCode: UInt8 = 0
        var missingDecryptKey = false
        var mismatchedId: UInt32?
        var fileDone = false

        func ingestProtocolBytes(_ bytes: Data) {
            protocolBuffer.append(bytes)
            let packets = ProtocolFrame.processBuffer(&protocolBuffer)
            for pkt in packets {
                guard pkt.cmdType == RxCmd.transportType || pkt.cmdType == RxCmd.transportTypeAlt else { continue }
                guard mismatchedId == nil && !missingDecryptKey else { continue }

                if pkt.cmdId == RxCmd.fileHeadId {
                    // Require at least 8 payload bytes (9 header + 8 payload + 1 checksum = 18 raw bytes)
                    guard pkt.raw.count >= 18 else { continue }
                    let headFileId = pkt.raw.readU32LE(at: 9)
                    let headSize = pkt.raw.readU32LE(at: 13)
                    // Byte 95 is errorCode ONLY when frame >= 97 bytes (otherwise byte 95 on a 96B frame is the checksum!)
                    headErrorCode = pkt.raw.count >= 97 ? pkt.raw[95] : 0
                    if headFileId != currentRequestedId {
                        mismatchedId = headFileId
                        headArrived = true
                        return
                    }
                    fileDone = false
                    if headSize > 0 {
                        currentExpectedBytes = OfflineFileEntry.payloadBytesForHeadSize(Int(headSize))
                        progress.bytesExpected = currentExpectedBytes
                    }
                    if let secret = AudioFileSecretKey.parseFrame(pkt.raw) {
                        currentDecryptOn = crypto.initFileDecrypt(
                            fileId: currentFileIdStr,
                            encryptedFileKey: secret.encryptedFileKey,
                            sessionNonce: secret.sessionNonce,
                            nonce: secret.nonce
                        )
                        if secret.hasEncryptedKeyMaterial && !currentDecryptOn {
                            missingDecryptKey = true
                        }
                    }
                    headArrived = true
                } else if pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId {
                    let firstFrame = currentReceivedBytes / OfflineFileEntry.payloadBytesPerFrame
                    let slices = TransportSliceParser.parseSlices(
                        rawPacket: pkt.raw,
                        fileId: currentFileIdStr,
                        decryptEnabled: currentDecryptOn,
                        crypto: crypto,
                        firstFrameIndex: firstFrame
                    )
                    guard !slices.isEmpty else { continue }
                    var chunkBatch = Data(capacity: slices.count * 160)
                    for s in slices {
                        chunkBatch.append(s.opusFrame)
                        if let h = s.highlightMs, !currentHighlights.contains(h) {
                            currentHighlights.append(h)
                        }
                    }
                    try? currentSink?.write(contentsOf: chunkBatch)
                    currentReceivedBytes += chunkBatch.count
                    progress.bytesReceived = currentReceivedBytes
                } else if pkt.cmdId == RxCmd.fileDoneId {
                    if headArrived || currentReceivedBytes > 0 {
                        fileDone = true
                    }
                }
            }
        }

        do {
            let (conn, initialTrailing) = try await connectAuthenticatedWebSocket(endpoint: endpoint)
            wsConnection = conn
            startUdpKeepalive(ip: endpoint.ip)
            startWebSocketReadLoop(on: conn, initialBuffer: initialTrailing, onFrame: { [weak self] frame in
                guard self != nil else { return }
                if frame.opcode == 0x02 {
                    ingestProtocolBytes(frame.payload)
                } else if frame.opcode == 0x01 {
                    let txt = String(decoding: frame.payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    let upper = txt.uppercased()
                    if upper == "ACK" || upper == "OK" || upper == "PONG" { return }
                    if txt.count >= 20, let raw = Data(hexParsing: txt) {
                        ingestProtocolBytes(raw)
                    }
                }
            })

            for (idx, file) in files.enumerated() {
                if cancelled { break }
                let opusURL = recordingsDirectory.appendingPathComponent("\(file.fileId).opus")
                FileManager.default.createFile(atPath: opusURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: opusURL)

                currentSink = handle
                currentFileIdStr = "\(file.fileId)"
                currentRequestedId = file.fileId
                currentExpectedBytes = file.payloadBytes
                currentReceivedBytes = 0
                currentDecryptOn = crypto.hasFileDecryptor(currentFileIdStr)
                currentHighlights = []
                headArrived = false
                headErrorCode = 0
                missingDecryptKey = false
                mismatchedId = nil
                fileDone = false

                progress.phase = .transferring
                progress.currentFileId = file.fileId
                progress.currentFileIndex = idx
                progress.bytesReceived = 0
                progress.bytesExpected = currentExpectedBytes
                progress.message = "正在高速导出 \(file.defaultTitle)（\(idx + 1)/\(files.count)）…"

                let reqHex = DeviceCommands.wsFileRequestHex(fileId: file.fileId, alreadyTransferred: 0)
                try await sendWebSocketFrame(SoftApWebSocketCodec.encodeClientText(reqHex), over: conn)

                let headLimit = ContinuousClock.Instant.now + .seconds(18)
                while !cancelled && !headArrived && currentReceivedBytes == 0 && ContinuousClock.Instant.now < headLimit {
                    try await Task.sleep(for: .milliseconds(60))
                }
                if cancelled {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: opusURL)
                    crypto.clearFile(currentFileIdStr)
                    break
                }
                if missingDecryptKey {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: opusURL)
                    crypto.clearFile(currentFileIdStr)
                    throw SoftApError.decryptionKeyUnavailable
                }
                if let bad = mismatchedId {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: opusURL)
                    crypto.clearFile(currentFileIdStr)
                    throw SoftApError.mismatchedHead(expected: file.fileId, actual: bad)
                }
                if headErrorCode == 1 {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: opusURL)
                    crypto.clearFile(currentFileIdStr)
                    throw SoftApError.fileMissingOnDevice(file.fileId)
                }

                let timeoutSec = max(30, min(600, 30 + currentExpectedBytes / 8_000))
                let fileDeadline = ContinuousClock.Instant.now + .seconds(timeoutSec)
                while !cancelled && ContinuousClock.Instant.now < fileDeadline {
                    if missingDecryptKey || mismatchedId != nil || fileDone { break }
                    if currentExpectedBytes > 0 && currentReceivedBytes >= currentExpectedBytes {
                        // Drain trailing 1A/0A for up to 160ms so it cannot bleed into the next file in batch!
                        let drainEnd = ContinuousClock.Instant.now + .milliseconds(160)
                        while !fileDone && !cancelled && ContinuousClock.Instant.now < drainEnd {
                            try? await Task.sleep(for: .milliseconds(30))
                        }
                        break
                    }
                    try await Task.sleep(for: .milliseconds(80))
                }

                try? handle.synchronize()
                try? handle.close()
                currentSink = nil
                crypto.clearFile(currentFileIdStr)

                if missingDecryptKey {
                    try? FileManager.default.removeItem(at: opusURL)
                    throw SoftApError.decryptionKeyUnavailable
                }

                if let bad = mismatchedId {
                    try? FileManager.default.removeItem(at: opusURL)
                    throw SoftApError.mismatchedHead(expected: file.fileId, actual: bad)
                }
                if currentReceivedBytes == 0 {
                    try? FileManager.default.removeItem(at: opusURL)
                    throw SoftApError.emptyReceive(ssid: endpoint.ssid, fileId: file.fileId)
                }

                let oggURL = try OpusCodec.ensureOggURL(for: opusURL)
                let playableURL = try OpusCodec.ensurePlayableURL(for: oggURL)
                results.append(
                    PulledAudioResult(
                        fileId: file.fileId,
                        opusURL: opusURL,
                        oggURL: oggURL,
                        playableURL: playableURL,
                        bytesReceived: currentReceivedBytes,
                        highlightsMs: currentHighlights.sorted()
                    )
                )
                progress.completedCount = results.count
                progress.currentFileIndex = idx + 1
            }

            if !cancelled {
                try? await sendWebSocketFrame(SoftApWebSocketCodec.encodeClientText("FINISH"), over: conn)
                try? await Task.sleep(for: .milliseconds(180))
                let completeHex = DeviceCommands.wsTransferCompleteHex()
                try? await sendWebSocketFrame(SoftApWebSocketCodec.encodeClientText(completeHex), over: conn)
                progress.phase = .done
                progress.message = "已高速导出 \(results.count) 条录音"
            }
            await teardownLink(closeDeviceWifi: true)
            return results
        } catch {
            try? currentSink?.close()
            currentSink = nil
            if !currentFileIdStr.isEmpty { crypto.clearFile(currentFileIdStr) }
            await teardownLink(closeDeviceWifi: true)
            if cancelled {
                progress.phase = .idle
                progress.message = "已取消 Wi-Fi 导出"
                return results
            }
            progress.phase = .error
            progress.errorMessage = error.localizedDescription
            progress.message = "Wi-Fi 导出失败"
            throw error
        }
    }

    func cancel() {
        cancelled = true
        progress.phase = .idle
        progress.message = "已取消 Wi-Fi 导出"
        Task { @MainActor [weak self] in
            await self?.teardownLink(closeDeviceWifi: true)
        }
    }

    // MARK: - Custom OkHttp TLS WebSocket & UDP Keepalive

    private func connectAuthenticatedWebSocket(endpoint: WifiEndpoint) async throws -> (NWConnection, Data) {
        var lastError: Error = SoftApError.upgradeFailed("连接超时")
        for attempt in 1...3 {
            if cancelled { throw SoftApError.cancelled }
            progress.message = "正在连接录音豆高速通道 \(endpoint.displayEndpoint)（\(attempt)/3）…"
            do {
                return try await connectWebSocketOnce(endpoint: endpoint)
            } catch {
                lastError = error
                if attempt < 3 && !cancelled {
                    try? await Task.sleep(for: .milliseconds(600))
                }
            }
        }
        throw lastError
    }

    private func connectWebSocketOnce(endpoint: WifiEndpoint) async throws -> (NWConnection, Data) {
        let tlsOptions = NWProtocolTLS.Options()
        // D3200 SoftAP serves a self-signed certificate on its local /24 hotspot IP returned over authenticated BLE 1A/05.
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, complete in complete(true) },
            DispatchQueue.main
        )
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = 8
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)

        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw SoftApError.upgradeFailed("无效端口 \(endpoint.port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(endpoint.ip), port: nwPort, using: params)
        self.wsConnection = conn

        final class ResumeOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            func tryClaim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if resumed { return false }
                resumed = true
                return true
            }
        }
        let gate = ResumeOnce()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let timeoutTask = Task {
                try? await Task.sleep(for: .seconds(8))
                if gate.tryClaim() {
                    conn.cancel()
                    cont.resume(throwing: SoftApError.upgradeFailed("TLS 握手超时"))
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.tryClaim() {
                        timeoutTask.cancel()
                        cont.resume(returning: ())
                    }
                case .failed(let err):
                    if gate.tryClaim() {
                        timeoutTask.cancel()
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    if gate.tryClaim() {
                        timeoutTask.cancel()
                        cont.resume(throwing: SoftApError.cancelled)
                    }
                default:
                    break
                }
            }
            conn.start(queue: .main)
        }

        let upgradeTimeout = Task {
            try? await Task.sleep(for: .seconds(6))
            conn.cancel()
        }
        defer { upgradeTimeout.cancel() }

        do {
            let wsKey = DeviceCrypto.randomBytes(16).base64EncodedString()
            let reqData = SoftApWebSocketCodec.buildOkHttpUpgradeRequest(
                host: endpoint.ip,
                port: endpoint.port,
                secWebSocketKey: wsKey
            )
            try await sendWebSocketFrame(reqData, over: conn)

            var headerBuf = Data()
            while !cancelled {
                let chunk = try await receiveChunk(from: conn)
                guard !chunk.isEmpty else {
                    throw SoftApError.upgradeFailed("对端关闭了连接")
                }
                headerBuf.append(chunk)
                if let parsed = SoftApWebSocketCodec.parseUpgradeResponse(headerBuf, expectedKey: wsKey) {
                    if !parsed.accepted {
                        throw SoftApError.upgradeFailed(parsed.statusLine)
                    }
                    return (conn, parsed.remaining)
                }
            }
            throw SoftApError.cancelled
        } catch {
            conn.cancel()
            if wsConnection === conn { wsConnection = nil }
            throw error
        }
    }

    private func sendWebSocketFrame(_ data: Data, over conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            })
        }
    }

    private func receiveChunk(from conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(returning: Data())
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    private func startWebSocketReadLoop(
        on conn: NWConnection,
        initialBuffer: Data,
        onFrame: @escaping @MainActor (SoftApWebSocketCodec.Frame) -> Void
    ) {
        Task { @MainActor [weak self] in
            var frameBuffer = initialBuffer
            var fragOpcode: UInt8 = 0
            var fragPayload = Data()

            @MainActor func drainFrames() async -> Bool {
                guard let self else { return false }
                let frames = SoftApWebSocketCodec.decodeFrames(&frameBuffer)
                for f in frames {
                    if f.opcode == 0x09 {
                        let pong = SoftApWebSocketCodec.encodeClientFrame(opcode: 0x0A, payload: f.payload)
                        try? await self.sendWebSocketFrame(pong, over: conn)
                    } else if f.opcode == 0x08 {
                        return false
                    } else if f.opcode == 0x00 {
                        fragPayload.append(f.payload)
                        if f.fin && fragOpcode != 0 {
                            onFrame(SoftApWebSocketCodec.Frame(fin: true, opcode: fragOpcode, payload: fragPayload))
                            fragOpcode = 0
                            fragPayload.removeAll(keepingCapacity: true)
                        }
                    } else if !f.fin {
                        fragOpcode = f.opcode
                        fragPayload = f.payload
                    } else {
                        onFrame(f)
                    }
                }
                return true
            }

            if !frameBuffer.isEmpty {
                let keepGoing = await drainFrames()
                if !keepGoing { return }
            }

            while let self, !self.cancelled {
                do {
                    let chunk = try await self.receiveChunk(from: conn)
                    if chunk.isEmpty { break }
                    frameBuffer.append(chunk)
                    let keepGoing = await drainFrames()
                    if !keepGoing { return }
                } catch {
                    break
                }
            }
        }
    }

    private func startUdpKeepalive(ip: String) {
        udpTask?.cancel()
        udpConnection?.cancel()
        guard let port = NWEndpoint.Port(rawValue: 32003) else { return }
        let udp = NWConnection(host: NWEndpoint.Host(ip), port: port, using: .udp)
        udp.start(queue: .main)
        udpConnection = udp
        let keepalivePayload = Data("soundcore-keep-alive-unicast".utf8)

        udpTask = Task { @MainActor in
            while !Task.isCancelled {
                udp.send(content: keepalivePayload, completion: .idempotent)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func teardownLink(closeDeviceWifi: Bool) async {
        udpTask?.cancel()
        udpTask = nil
        udpConnection?.cancel()
        udpConnection = nil
        wsConnection?.cancel()
        wsConnection = nil

        if closeDeviceWifi, transport.isConnected {
            try? await transport.writeFrame(DeviceCommands.closeWifiMode())
        }
    }
}
