import Foundation

struct ExtractedBindingCredentials: Sendable, Equatable {
    var accountId: String?
    var email: String?
    var sharedSecret: Data?
    var bindingKey: Data?

    var isComplete: Bool {
        guard let accountId, !accountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let bindingKey, bindingKey.count == 32 else { return false }
        return true
    }

    func toAuthCredentials() -> DeviceAuthCredentials? {
        guard isComplete, let accountId, let bindingKey else { return nil }
        return DeviceAuthCredentials(
            accountId: accountId.trimmingCharacters(in: .whitespacesAndNewlines),
            bindingKeyHex: bindingKey.hexString(uppercase: false),
            email: email
        )
    }
}

/// Recovers `0B/03` email, `0B/87` accountId, and `0B/88` sharedSecret -> `bindingKey`
/// from an RFC 1761 `btsnoop_hci.log` capture or raw BLE packet dump.
enum BtsnoopParser {
    private static let magic: [UInt8] = [0x62, 0x74, 0x73, 0x6E, 0x6F, 0x6F, 0x70, 0x00]
    private static let attCID: UInt16 = 0x0004

    static func extract(from data: Data) -> ExtractedBindingCredentials {
        var accountId: String?
        var email: String?
        var sharedSecret: Data?

        let bytes = [UInt8](data)
        if hasMagic(bytes) {
            let streams = extractAttStreams(bytes)
            for key in streams.txKeys {
                if let tx = streams.tx[key] {
                    let found = scanTxFrames(tx)
                    if let a = found.accountId { accountId = a }
                    if let e = found.email { email = e }
                }
            }
            for key in streams.rxKeys {
                if let rx = streams.rx[key], let s = scanRxFrames(rx) {
                    sharedSecret = s
                }
            }
        }

        if accountId == nil || email == nil {
            let rawTx = scanTxFrames(data)
            if accountId == nil { accountId = rawTx.accountId }
            if email == nil { email = rawTx.email }
        }
        if sharedSecret == nil {
            sharedSecret = scanRxFrames(data)
        }

        let bindingKey = sharedSecret.flatMap { $0.count == 32 ? DeviceCrypto.deriveBindingKey(sharedSecret: $0) : nil }
        return ExtractedBindingCredentials(
            accountId: accountId,
            email: email,
            sharedSecret: sharedSecret,
            bindingKey: bindingKey
        )
    }

    private static func hasMagic(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 16 else { return false }
        return Array(bytes[0..<8]) == magic
    }

    private static func readU32BE(_ b: [UInt8], _ o: Int) -> UInt32 {
        (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }

    private static func extractAttStreams(_ bytes: [UInt8]) -> (tx: [Int: Data], txKeys: [Int], rx: [Int: Data], rxKeys: [Int]) {
        let datalink = readU32BE(bytes, 12)
        var txStreams: [Int: Data] = [:]
        var rxStreams: [Int: Data] = [:]
        var txOrder: [Int] = []
        var rxOrder: [Int] = []
        var reassemblers: [Int: L2capReassembler] = [:]

        var offset = 16
        while offset + 24 <= bytes.count {
            let incLen = Int(readU32BE(bytes, offset + 4))
            let flags = readU32BE(bytes, offset + 8)
            offset += 24
            if incLen <= 0 || offset + incLen > bytes.count { break }

            let pkt = Array(bytes[offset..<(offset + incLen)])
            offset += incLen

            guard let acl = extractAclPayload(pkt, datalink: datalink, flags: flags),
                  acl.data.count >= 4 else { continue }

            let handleWord = UInt16(acl.data[0]) | (UInt16(acl.data[1]) << 8)
            let connHandle = Int(handleWord & 0x0FFF)
            let pbFlag = Int((handleWord >> 12) & 0x03)
            let aclLen = Int(acl.data[2]) | (Int(acl.data[3]) << 8)
            guard 4 + aclLen <= acl.data.count else { continue }

            let frag = Data(acl.data[4..<(4 + aclLen)])
            let key = (connHandle << 1) | (acl.isRx ? 1 : 0)
            var reassembler = reassemblers[key] ?? L2capReassembler()
            let sdu = reassembler.feed(pbFlag: pbFlag, fragment: frag)
            reassemblers[key] = reassembler

            guard let sdu, sdu.cid == attCID, sdu.payload.count >= 4 else { continue }
            let att = [UInt8](sdu.payload)
            let opcode = att[0]
            let attHandle = Int(att[1]) | (Int(att[2]) << 8)
            let value = Data(att[3...])
            let streamKey = (connHandle << 16) | attHandle

            if opcode == 0x12 || opcode == 0x52 {
                if txStreams[streamKey] == nil { txOrder.append(streamKey) }
                txStreams[streamKey, default: Data()].append(value)
            } else if opcode == 0x1B || opcode == 0x1D {
                if rxStreams[streamKey] == nil { rxOrder.append(streamKey) }
                rxStreams[streamKey, default: Data()].append(value)
            }
        }
        return (txStreams, txOrder, rxStreams, rxOrder)
    }

    private static func extractAclPayload(_ pkt: [UInt8], datalink: UInt32, flags: UInt32) -> (isRx: Bool, data: [UInt8])? {
        let isRx = (flags & 0x01) != 0
        if datalink == 1002 {
            guard pkt.count >= 5, pkt[0] == 0x02 else { return nil }
            return (isRx, Array(pkt[1...]))
        }
        if datalink == 1001 {
            guard (flags & 0x02) == 0 else { return nil }
            return (isRx, pkt)
        }
        if datalink == 2001 {
            guard pkt.count >= 8 else { return nil }
            let opcode = (UInt16(pkt[2]) << 8) | UInt16(pkt[3])
            guard opcode == 4 || opcode == 5 else { return nil }
            return (opcode == 5, Array(pkt[4...]))
        }
        return nil
    }

    private static func scanTxFrames(_ data: Data) -> (accountId: String?, email: String?) {
        let bytes = [UInt8](data)
        var accountId: String?
        var email: String?
        var i = 0
        while i + 10 <= bytes.count {
            guard bytes[i] == 0x08, bytes[i + 1] == 0xEE, bytes[i + 2] == 0, bytes[i + 3] == 0, bytes[i + 4] == 0 else {
                i += 1
                continue
            }
            let cmdType = bytes[i + 5]
            let cmdId = bytes[i + 6]
            let totalLen = Int(bytes[i + 7]) | (Int(bytes[i + 8]) << 8)
            guard totalLen >= 10, i + totalLen <= bytes.count else {
                i += 1
                continue
            }
            let frame = Data(bytes[i..<(i + totalLen)])
            guard ProtocolFrame.verifyChecksum(frame) else {
                i += 1
                continue
            }
            let payload = [UInt8](frame.subdata(in: 9..<(frame.count - 1)))
            if cmdType == RxCmd.bindType && cmdId == RxCmd.accountId, let len = payload.first.map(Int.init) {
                if len > 0 && payload.count >= 1 + len {
                    let parsed = String(decoding: payload[1..<(1 + len)], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !parsed.isEmpty { email = parsed }
                }
            } else if cmdType == RxCmd.bindType && cmdId == RxCmd.bindResultId {
                if payload.count >= 73 && payload[0] == 0x01 {
                    let idLen = Int(payload[1])
                    let pubLenOff = 2 + idLen + 4
                    if idLen > 0 && payload.count >= pubLenOff + 1 + 65 && payload[pubLenOff] == 0x41 {
                        let parsed = String(decoding: payload[2..<(2 + idLen)], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !parsed.isEmpty { accountId = parsed }
                    }
                }
            }
            i += totalLen
        }
        return (accountId, email)
    }

    private static func scanRxFrames(_ data: Data) -> Data? {
        var buffer = data
        let packets = ProtocolFrame.processBuffer(&buffer)
        var secret: Data?
        for p in packets where p.cmdType == RxCmd.bindType && p.cmdId == RxCmd.bindConfirmId {
            if let confirm = BindConfirmPayload.parse(p.payload) {
                secret = confirm.sharedSecret
            }
        }
        return secret
    }
}

private struct L2capReassembler {
    private var expectedLen = 0
    private var cid: UInt16 = 0
    private var buffer: Data?

    mutating func feed(pbFlag: Int, fragment: Data) -> (cid: UInt16, payload: Data)? {
        if pbFlag == 0x00 || pbFlag == 0x02 {
            guard fragment.count >= 4 else { return nil }
            expectedLen = Int(fragment.readU16LE(at: 0))
            cid = fragment.readU16LE(at: 2)
            buffer = fragment.subdata(in: 4..<fragment.count)
        } else if pbFlag == 0x01 {
            guard buffer != nil else { return nil }
            buffer?.append(fragment)
        } else {
            return nil
        }

        if let buf = buffer, expectedLen > 0, buf.count >= expectedLen {
            let payload = buf.count == expectedLen ? buf : buf.prefix(expectedLen)
            let outCid = cid
            buffer = nil
            expectedLen = 0
            cid = 0
            return (outCid, Data(payload))
        }
        return nil
    }
}
