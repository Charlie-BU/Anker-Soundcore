import Foundation
import Observation

enum BesOtaError: LocalizedError {
    case emptyImage
    case safetyNotConfirmed
    case stepTimedOut(step: String)
    case stepRejected(step: String, code: UInt8)

    var errorDescription: String? {
        switch self {
        case .emptyImage:
            return "固件镜像文件为空"
        case .safetyNotConfirmed:
            return "请先勾选电量充足与固件型号核验确认"
        case .stepTimedOut(let step):
            return "BES OTA 握手步骤超时：\(step)"
        case .stepRejected(let step, let code):
            return String(format: "BES OTA 步骤被设备拒绝：%@（状态码 0x%02X）", step, code)
        }
    }
}

/// BES (`BEST`) raw characteristic framing & 12-step Bluetooth OTA engine (`PROTOCOL.md §5.8`).
/// Wire layout on `77777777-7777-7777-7777-777777777777`: `[opcode u8][payloadLength u32 LE][payload]`.
enum BesOtaCodec {
    static let userMagic = Data("BEST".utf8) // 0x42 0x45 0x53 0x54
    static let chunkSize = 504 // 5-byte BES header + 504-byte payload <= 509-byte ATT limit at 512 MTU
    static let segmentInterval = 32_768

    private static let reflectedCrcTable: [UInt32] = {
        (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = (c >> 1) ^ 0xEDB8_8320
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    /// Standard reflected CRC-32 (`0xEDB88320`), matching BES OTA segment & whole-image verification.
    static func reflectedCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ reflectedCrcTable[idx]
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func encode(opcode: UInt8, payload: Data = Data()) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(opcode)
        out.append(Data.u32LE(UInt32(payload.count)))
        out.append(payload)
        return out
    }

    static func decodeMessages(_ buffer: inout Data) -> [(opcode: UInt8, payload: Data)] {
        var out: [(UInt8, Data)] = []
        let bytes = [UInt8](buffer)
        var i = 0
        while i + 5 <= bytes.count {
            let opcode = bytes[i]
            let len = Int(buffer.readU32LE(at: i + 1))
            guard len >= 0 && len <= 65_536 else {
                i = bytes.count
                break
            }
            guard i + 5 + len <= bytes.count else { break }
            let payload = Data(bytes[(i + 5)..<(i + 5 + len)])
            out.append((opcode, payload))
            i += 5 + len
        }
        if i > 0 && i <= buffer.count {
            buffer.removeSubrange(0..<i)
        }
        return out
    }
}

@MainActor
@Observable
final class BesOtaUpdater {
    private(set) var isUpdating = false
    private(set) var statusText = ""
    private(set) var fraction: Double = 0

    private let transport: BleTransport

    init(transport: BleTransport) {
        self.transport = transport
    }

    func performOtaUpgrade(firmwareImage: Data, userConfirmedSafety: Bool) async throws {
        guard userConfirmedSafety else { throw BesOtaError.safetyNotConfirmed }
        guard !firmwareImage.isEmpty else { throw BesOtaError.emptyImage }

        isUpdating = true
        fraction = 0
        statusText = "正在切换录音豆进入 BES OTA 模式（01/BB）…"
        defer { isUpdating = false }

        var rxQueue: [(opcode: UInt8, payload: Data)] = []
        var rxBuffer = Data()
        let subId = transport.subscribeOtaData { chunk in
            rxBuffer.append(chunk)
            rxQueue.append(contentsOf: BesOtaCodec.decodeMessages(&rxBuffer))
        }
        defer { transport.unsubscribeOtaData(subId) }

        func exchange(txOpcode: UInt8, payload: Data = Data(), expectedRx: UInt8, label: String, timeout: Duration = .seconds(8)) async throws -> Data {
            statusText = "OTA 握手：\(label)…"
            rxQueue.removeAll(where: { $0.opcode == expectedRx })
            try await transport.writeOtaRaw(BesOtaCodec.encode(opcode: txOpcode, payload: payload))
            let deadline = ContinuousClock.Instant.now + timeout
            while ContinuousClock.Instant.now < deadline {
                if let idx = rxQueue.firstIndex(where: { $0.opcode == expectedRx }) {
                    let msg = rxQueue.remove(at: idx)
                    return msg.payload
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            throw BesOtaError.stepTimedOut(step: label)
        }

        do {
            // Enter OTA mode over control channel and discover BES OTA GATT characteristic (`77777777-...`)
            try await transport.writeFrame(DeviceCommands.setOtaMode(enabled: true))
            try await Task.sleep(for: .milliseconds(450))
            try await transport.ensureOtaCharacteristicReady()

            // 1. 0x99 protocol version -> 0x9A
            _ = try await exchange(txOpcode: 0x99, payload: BesOtaCodec.userMagic, expectedRx: 0x9A, label: "协议版本 (0x99)")
            // 2. 0x97 set OTA user ('BEST') -> 0x98
            _ = try await exchange(txOpcode: 0x97, payload: Data([0x01]), expectedRx: 0x98, label: "用户通道 (0x97)")
            // 3. 0x8E hardware info -> 0x8F
            _ = try await exchange(txOpcode: 0x8E, expectedRx: 0x8F, label: "硬件信息 (0x8E)")
            // 4. 0x9D upgrade type -> 0x9E
            _ = try await exchange(txOpcode: 0x9D, payload: Data([0x00]), expectedRx: 0x9E, label: "升级类型 (0x9D)")
            // 5. 0x9B role random id -> 0x9C
            _ = try await exchange(txOpcode: 0x9B, payload: DeviceCrypto.randomBytes(4), expectedRx: 0x9C, label: "会话标识 (0x9B)")
            // 6. 0x90 select side -> 0x91
            _ = try await exchange(txOpcode: 0x90, payload: Data([0x00]), expectedRx: 0x91, label: "分区选择 (0x90)")
            // 7. 0x8C breakpoint check -> 0x8D
            let bpResp = try await exchange(txOpcode: 0x8C, expectedRx: 0x8D, label: "断点续传检查 (0x8C)")
            let resumeOffset = bpResp.count >= 4 ? Int(bpResp.readU32LE(at: 0)) : 0
            let startOffset = (resumeOffset > 0 && resumeOffset < firmwareImage.count && resumeOffset.isMultiple(of: BesOtaCodec.segmentInterval))
                ? resumeOffset
                : 0

            // 8. 0x80 image size + CRC32 -> 0x81
            let fullCRC = BesOtaCodec.reflectedCRC32(firmwareImage)
            var sizeAndCrc = Data.u32LE(UInt32(firmwareImage.count))
            sizeAndCrc.append(Data.u32LE(fullCRC))
            let ack81 = try await exchange(txOpcode: 0x80, payload: sizeAndCrc, expectedRx: 0x81, label: "镜像头部校验 (0x80)")
            if let first = ack81.first, first == 0x00 {
                throw BesOtaError.stepRejected(step: "0x80 镜像校验", code: first)
            }

            // 9. 0x86 config block -> 0x87
            _ = try await exchange(txOpcode: 0x86, payload: Data(repeating: 0, count: 8), expectedRx: 0x87, label: "写入配置块 (0x86)")

            // 10. 0x85 504B chunks + 0x82 segment CRC every 32768 bytes -> 0x83
            var cursor = startOffset
            var segmentStart = startOffset
            while cursor < firmwareImage.count {
                let end = min(firmwareImage.count, cursor + BesOtaCodec.chunkSize)
                let slice = firmwareImage.subdata(in: cursor..<end)
                try await transport.writeOtaRaw(BesOtaCodec.encode(opcode: 0x85, payload: slice))
                cursor = end
                fraction = Double(cursor) / Double(firmwareImage.count)
                statusText = String(format: "正在传输固件 %.0f%%（%d / %d KB）", fraction * 100, cursor / 1024, firmwareImage.count / 1024)

                if (cursor - segmentStart) >= BesOtaCodec.segmentInterval || cursor == firmwareImage.count {
                    let segSlice = firmwareImage.subdata(in: segmentStart..<cursor)
                    let segCRC = BesOtaCodec.reflectedCRC32(segSlice)
                    let ack83 = try await exchange(
                        txOpcode: 0x82,
                        payload: Data.u32LE(segCRC),
                        expectedRx: 0x83,
                        label: "分段 CRC 校验 (\(cursor / 1024) KB)"
                    )
                    if let first = ack83.first, first == 0x00 {
                        throw BesOtaError.stepRejected(step: "0x82 分段 CRC", code: first)
                    }
                    segmentStart = cursor
                }
            }

            // 11. 0x88 whole-image CRC -> 0x84
            let ack84 = try await exchange(txOpcode: 0x88, expectedRx: 0x84, label: "整包 CRC 终检 (0x88)", timeout: .seconds(15))
            if let first = ack84.first, first == 0x00 {
                throw BesOtaError.stepRejected(step: "0x88 整包 CRC", code: first)
            }

            // 12. 0x92 apply image -> 0x93
            _ = try await exchange(txOpcode: 0x92, expectedRx: 0x93, label: "激活新固件并重启 (0x92)")
            fraction = 1.0
            statusText = "固件升级成功，录音豆正在重启…"
        } catch {
            statusText = "OTA 升级中止：\(error.localizedDescription)"
            throw error
        }
    }
}
