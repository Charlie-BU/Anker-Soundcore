import Foundation

/// Binary framing for soundcore Work / D3200 (PROTOCOL.md §4).
enum ProtocolFrame {
    static let txMagic: [UInt8] = [0x08, 0xEE, 0x00, 0x00, 0x00]
    static let rxMagic: [UInt8] = [0x09, 0xFF, 0x00, 0x00]

    static func encode(cmdType: UInt8, cmdId: UInt8, payload: Data = Data()) -> Data {
        let totalLen = 5 + 2 + 2 + payload.count + 1
        var out = Data(capacity: totalLen)
        out.append(contentsOf: txMagic)
        out.append(cmdType)
        out.append(cmdId)
        out.append(UInt8(totalLen & 0xFF))
        out.append(UInt8((totalLen >> 8) & 0xFF))
        if !payload.isEmpty {
            out.append(payload)
        }
        out.append(checksum(out))
        return out
    }

    static func checksum<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        var sum: UInt8 = 0
        for b in bytes {
            sum = sum &+ b
        }
        return sum
    }

    static func verifyChecksum(_ packet: Data) -> Bool {
        guard packet.count >= 2, let expected = packet.last else { return false }
        return checksum(packet.dropLast()) == expected
    }

    static func isRxHeader(_ data: [UInt8], offset: Int = 0) -> Bool {
        guard offset + 4 <= data.count else { return false }
        return data[offset] == 0x09
            && data[offset + 1] == 0xFF
            && data[offset + 2] == 0x00
            && data[offset + 3] == 0x00
    }

    /// Maximum 16-bit `total_length` frame size (`UInt16.max` = 65,535 bytes).
    /// Note: BLE GATT frames are <= 512 B, whereas Wi-Fi SoftAP WebSocket `1A/08` packets batch dozens of 166-B slices (> 8 KB).
    static let maxFrameLength = 65_535

    /// Reassemble complete RX packets from a stream buffer, mutating `buffer` to drop consumed bytes.
    static func processBuffer(_ buffer: inout Data) -> [DecodedPacket] {
        guard buffer.count >= 4 else { return [] }
        let bytes = [UInt8](buffer)
        var results: [DecodedPacket] = []
        var i = 0

        while i + 4 <= bytes.count {
            var found = -1
            for j in i...(bytes.count - 4) {
                if isRxHeader(bytes, offset: j) {
                    found = j
                    break
                }
            }
            if found < 0 {
                i = max(i, bytes.count - 3)
                break
            }
            i = found
            if i + 10 > bytes.count { break }
            let totalLen = Int(bytes[i + 7]) | (Int(bytes[i + 8]) << 8)
            if totalLen < 10 || totalLen > maxFrameLength {
                i += 1
                continue
            }
            if i + totalLen > bytes.count { break }
            let slice = Data(bytes[i..<(i + totalLen)])
            if verifyChecksum(slice) {
                results.append(DecodedPacket(raw: slice))
                i += totalLen
            } else {
                i += 1
            }
        }

        if i > 0 && i <= buffer.count {
            buffer.removeSubrange(0..<i)
        }
        return results
    }
}

struct DecodedPacket: Sendable, Equatable {
    let raw: Data
    let statusByte: UInt8
    let cmdType: UInt8
    let cmdId: UInt8
    let payload: Data

    init(raw: Data) {
        self.raw = raw
        let bytes = [UInt8](raw)
        self.statusByte = bytes.count > 4 ? bytes[4] : 0
        self.cmdType = bytes.count > 5 ? bytes[5] : 0
        self.cmdId = bytes.count > 6 ? bytes[6] : 0
        if bytes.count > 10 {
            self.payload = Data(bytes[9..<(bytes.count - 1)])
        } else {
            self.payload = Data()
        }
    }

    var successFlag: UInt8 { statusByte & 0x0F }

    /// Firmware 03.56+ refuses unauthenticated commands with a single `0xFF` payload byte
    /// while leaving `statusByte` low nibble set to `1`.
    var isRejected: Bool {
        payload.count == 1 && payload[0] == 0xFF
    }

    var isSuccess: Bool {
        !isRejected && (successFlag == 1 || statusByte == 1)
    }
}

extension Data {
    func readU16LE(at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let b0 = UInt16(self[startIndex + offset])
        let b1 = UInt16(self[startIndex + offset + 1]) << 8
        return b0 | b1
    }

    func readU32LE(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        let b0 = UInt32(self[startIndex + offset])
        let b1 = UInt32(self[startIndex + offset + 1]) << 8
        let b2 = UInt32(self[startIndex + offset + 2]) << 16
        let b3 = UInt32(self[startIndex + offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    static func u16LE(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    static func u32LE(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }

    func hexString(separator: String = "", uppercase: Bool = true) -> String {
        let fmt = uppercase ? "%02X" : "%02x"
        return map { String(format: fmt, $0) }.joined(separator: separator)
    }

    init?(hexParsing input: String) {
        let cleaned = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .filter { !$0.isWhitespace && $0 != ":" && $0 != "-" }
        guard !cleaned.isEmpty, cleaned.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        self = bytes
    }
}
