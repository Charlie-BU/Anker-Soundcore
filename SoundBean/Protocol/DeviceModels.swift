import Foundation

struct DeviceInfoModel: Sendable, Codable, Equatable {
    var connectStatus: Int?
    var battery: Int?
    var charging: Bool = false
    var firmwareVersion: String = ""
    var serialNumber: String = ""
    var totalMemoryKB: UInt32?
    var freeMemoryKB: UInt32?
    var boxBattery: Int?
    var boxCharging: Bool = false
    var boxMac: String = ""
    var boxFirmware: String = ""
    var wifiFirmware: String = ""
    var deviceColor: UInt8?
    var autoPowerOffEnabled: Bool?
    var autoPowerOffIndex: UInt8?
    var pickupIndicatorLight: Bool?
    var boxIndicatorLight: Bool?
    var recording: Bool = false
    var rawHex: String = ""

    var hasIdentity: Bool {
        !serialNumber.isEmpty || !firmwareVersion.isEmpty
    }

    var displayBatteryPercent: Int {
        if let mic = Self.clampPercent(battery) { return mic }
        if let box = Self.clampPercent(boxBattery) { return box }
        return 0
    }

    var storageUsedFraction: Double {
        guard let total = totalMemoryKB, total > 0, let free = freeMemoryKB else { return 0 }
        let clampedFree = min(total, free)
        return Double(total - clampedFree) / Double(total)
    }

    var storageLabel: String {
        guard let total = totalMemoryKB, let free = freeMemoryKB else { return "—" }
        let clampedFree = min(total, free)
        let used = total - clampedFree
        return "\(Self.formatStorageKB(used)) / \(Self.formatStorageKB(total))"
    }

    var freeStorageLabel: String {
        guard let free = freeMemoryKB else { return "—" }
        return "\(Self.formatStorageKB(free)) 可用"
    }

    /// D3200 reports battery in 10 buckets (`0...9` -> `10%...100%`), preserving literal `10...100`.
    static func batteryRemaining(_ raw: Int?) -> Int? {
        guard let clamped = clampPercent(raw) else { return nil }
        if clamped <= 9 { return (clamped + 1) * 10 }
        return clamped
    }

    private static func clampPercent(_ v: Int?) -> Int? {
        guard let v, v >= 0, v != 0xFF else { return nil }
        if v > 100 {
            let masked = v & 0x7F
            return masked <= 100 ? masked : nil
        }
        return v
    }

    static func parsePacket(_ raw: Data) -> DeviceInfoModel {
        let hex = raw.hexString(separator: " ")
        guard raw.count >= 20 else {
            return DeviceInfoModel(rawHex: hex)
        }
        let bytes = [UInt8](raw)
        let payloadEnd = bytes.count - 1 // exclude trailing checksum
        var o = 9

        func takeU8() -> UInt8? {
            guard o < payloadEnd else { return nil }
            defer { o += 1 }
            return bytes[o]
        }

        func takeSlice(_ count: Int) -> [UInt8] {
            let end = min(payloadEnd, o + count)
            guard o < end else { return [] }
            defer { o = end }
            return Array(bytes[o..<end])
        }

        func parseASCII(_ slice: [UInt8]) -> String {
            let trimmed = slice.prefix { $0 != 0 }
            return String(decoding: trimmed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let conn = takeU8(),
              let micBatRaw = takeU8(),
              let micChg = takeU8() else {
            return DeviceInfoModel(rawHex: hex)
        }

        let fw = o + 5 <= payloadEnd ? parseASCII(takeSlice(5)) : ""
        let sn = o + 16 <= payloadEnd ? parseASCII(takeSlice(16)).lowercased() : ""

        var totalMem: UInt32?
        var freeMem: UInt32?
        if o + 8 <= payloadEnd {
            totalMem = raw.readU32LE(at: o)
            freeMem = raw.readU32LE(at: o + 4)
            o += 8
        }

        let boxChg = takeU8() == 1
        let boxFw = o + 5 <= payloadEnd ? parseASCII(takeSlice(5)) : ""
        let boxBat = takeU8().flatMap { batteryRemaining(Int($0)) }
        let boxMac = o + 6 <= payloadEnd ? formatMac(takeSlice(6)) : ""

        var color: UInt8?
        var autoOff: Bool?
        var autoOffIdx: UInt8?
        var pickupLight: Bool?
        var boxLight: Bool?
        var isRec = false
        var wifiFw = ""

        if o + 5 <= payloadEnd {
            color = takeU8()
            autoOff = takeU8().map { $0 == 1 }
            autoOffIdx = takeU8()
            pickupLight = takeU8().map { $0 == 1 }
            boxLight = takeU8().map { $0 == 1 }
            if let recByte = takeU8() {
                isRec = recByte == 1
            }
            if o + 5 <= payloadEnd {
                wifiFw = parseASCII(takeSlice(5))
            }
        }

        return DeviceInfoModel(
            connectStatus: Int(conn),
            battery: batteryRemaining(Int(micBatRaw)) ?? 0,
            charging: micChg == 1,
            firmwareVersion: fw,
            serialNumber: sn,
            totalMemoryKB: totalMem,
            freeMemoryKB: freeMem,
            boxBattery: boxBat,
            boxCharging: boxChg,
            boxMac: boxMac,
            boxFirmware: boxFw,
            wifiFirmware: wifiFw,
            deviceColor: color,
            autoPowerOffEnabled: autoOff,
            autoPowerOffIndex: autoOffIdx,
            pickupIndicatorLight: pickupLight,
            boxIndicatorLight: boxLight,
            recording: isRec,
            rawHex: hex
        )
    }

    static func formatMac(_ macBytes: [UInt8]) -> String {
        guard macBytes.count >= 6 else { return "" }
        let prefix = Array(macBytes.prefix(6))
        let allZero = prefix.allSatisfy { $0 == 0 }
        let allSame = prefix.allSatisfy { $0 == prefix[0] }
        if allZero || allSame { return "" }
        return prefix.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func formatStorageKB(_ kb: UInt32) -> String {
        if kb == 0 { return "0 MB" }
        let val = Double(kb)
        if val >= 1024 * 1024 {
            return compactDecimal(val / (1024 * 1024)) + " GB"
        }
        if val >= 1024 {
            return compactDecimal(val / 1024) + " MB"
        }
        return "\(kb) KB"
    }

    private static func compactDecimal(_ value: Double) -> String {
        let s = String(format: "%.1f", value)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }
}

struct OfflineFileEntry: Sendable, Codable, Equatable, Identifiable {
    static let frameDurationMs = 20
    static let listUnitsPerFrame = 20
    static let transportBytesPerFrame = 166
    static let payloadBytesPerFrame = 160

    static func payloadBytesForHeadSize(_ headSize: Int) -> Int {
        guard headSize > 0 else { return 0 }
        return (headSize / transportBytesPerFrame) * payloadBytesPerFrame
    }

    let fileId: UInt32
    /// Device file-list units (`frames * 20`, equal to duration in ms).
    let sizeUnits: UInt32
    let endTime: UInt32?

    var id: UInt32 { fileId }

    var frameCount: Int {
        sizeUnits > 0 ? Int(sizeUnits) / Self.listUnitsPerFrame : 0
    }

    var durationMs: Int {
        frameCount * Self.frameDurationMs
    }

    var payloadBytes: Int {
        frameCount * Self.payloadBytesPerFrame
    }

    var recordedDate: Date? {
        if fileId > 1_000_000_000 && fileId < 4_000_000_000 {
            return Date(timeIntervalSince1970: TimeInterval(fileId))
        }
        if let endTime, endTime > 1_000_000_000 && endTime < 4_000_000_000 {
            return Date(timeIntervalSince1970: TimeInterval(endTime) - TimeInterval(durationMs) / 1000)
        }
        return nil
    }

    private static let titleFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt
    }()

    var defaultTitle: String {
        if let date = recordedDate {
            return Self.titleFormatter.string(from: date)
        }
        return "录音 \(fileId)"
    }

    var sizeLabel: String {
        let bytes = payloadBytes
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.2f MB", Double(bytes) / (1024 * 1024))
    }
}

struct OfflineFileList: Sendable, Equatable {
    let files: [OfflineFileEntry]
    let totalCount: Int
    let currentTransportTimestamp: UInt32?
    let currentTransportDuration: UInt32?

    static func parse(_ payload: Data, withEndTime: Bool) -> OfflineFileList {
        guard payload.count >= 2 else {
            return OfflineFileList(files: [], totalCount: 0, currentTransportTimestamp: nil, currentTransportDuration: nil)
        }
        let count = Int(payload.readU16LE(at: 0))
        var o = 2
        let entrySize = withEndTime ? 12 : 8
        var entries: [OfflineFileEntry] = []

        for _ in 0..<count {
            guard o + entrySize <= payload.count else { break }
            let fileId = payload.readU32LE(at: o)
            o += 4
            var endTime: UInt32?
            if withEndTime {
                endTime = payload.readU32LE(at: o)
                o += 4
            }
            let size = payload.readU32LE(at: o)
            o += 4
            if size > 0 {
                entries.append(OfflineFileEntry(fileId: fileId, sizeUnits: size, endTime: endTime))
            }
        }

        var currTs: UInt32?
        var currDur: UInt32?
        if o + 8 <= payload.count {
            currTs = payload.readU32LE(at: o)
            currDur = payload.readU32LE(at: o + 4)
        }

        return OfflineFileList(
            files: entries,
            totalCount: count,
            currentTransportTimestamp: currTs,
            currentTransportDuration: currDur
        )
    }
}

struct WifiEndpoint: Sendable, Equatable {
    let ssid: String
    let password: String
    let ip: String
    let port: UInt16

    var displayEndpoint: String { "\(ip):\(port)" }

    static func generateCredentials(nowMs: Int64 = Int64(Date.now.timeIntervalSince1970 * 1000)) -> (ssid: String, password: String) {
        ("WiFi-\(nowMs)", "\(nowMs)")
    }

    /// Parses RX `1A/05` SoftAP response: IP bytes at offsets 9...12 are reversed (`data[12].data[11].data[10].data[9]`).
    static func parsePacket(_ packet: DecodedPacket, ssid: String, password: String) -> WifiEndpoint? {
        guard packet.cmdType == RxCmd.transportType,
              packet.cmdId == RxCmd.wifiConfigId,
              packet.isSuccess,
              packet.raw.count >= 15 else { return nil }
        let b = [UInt8](packet.raw)
        let ip = "\(b[12]).\(b[11]).\(b[10]).\(b[9])"
        let port = UInt16(b[13]) | (UInt16(b[14]) << 8)
        guard port > 0 else { return nil }
        return WifiEndpoint(ssid: ssid, password: password, ip: ip, port: port)
    }
}

struct ScannedBeanDevice: Sendable, Codable, Equatable, Identifiable {
    var peripheralId: String
    var name: String
    var rssi: Int
    var advName: String?
    var productCode: String?
    var serviceUUID: String?
    var macAddress: String?
    var deviceColor: String?
    var channelId: String?
    var isBoundAdvertised: Bool = false
    var isD3200: Bool = false
    var manufacturerMark: String?

    var id: String {
        if let mac = macAddress?.replacingOccurrences(of: ":", with: "").uppercased(), !mac.isEmpty {
            return "mac:\(mac)"
        }
        return "id:\(peripheralId)"
    }

    var displayName: String {
        if !name.isEmpty { return name }
        if let advName, !advName.isEmpty { return advName }
        return "soundcore Work"
    }

    var subtitle: String {
        var parts: [String] = []
        if let productCode { parts.append(productCode) }
        if let macAddress, !macAddress.isEmpty {
            parts.append(macAddress)
        } else if peripheralId.count >= 12 {
            parts.append("\(peripheralId.prefix(6))…\(peripheralId.suffix(4))")
        }
        if isBoundAdvertised { parts.append("已绑定") }
        return parts.joined(separator: " · ")
    }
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
