import CoreBluetooth
import Foundation

struct RawAdvertisement: Sendable {
    var peripheralId: String
    var peripheralName: String?
    var localName: String?
    var rssi: Int
    var serviceUUIDs: [String]
    var serviceDataUUIDs: [String]
    var manufacturerData: Data?
}

/// Parses D3200 BLE advertisements (PROTOCOL.md §3.1 & AdvertisementParser).
enum AdvertisementParser {
    static func tryParse(
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) -> ScannedBeanDevice? {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let svcUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? []
        let svcData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?.keys.map(\.uuidString) ?? []
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

        let raw = RawAdvertisement(
            peripheralId: peripheral.identifier.uuidString,
            peripheralName: peripheral.name,
            localName: localName,
            rssi: rssi.intValue,
            serviceUUIDs: svcUUIDs,
            serviceDataUUIDs: Array(svcData),
            manufacturerData: mfg
        )
        return tryParse(raw)
    }

    static func tryParse(_ raw: RawAdvertisement) -> ScannedBeanDevice? {
        let allUUIDs = raw.serviceUUIDs + raw.serviceDataUUIDs
        let bestName = [raw.localName, raw.peripheralName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""

        let isD3200UUID = allUUIDs.contains { AnkerUUIDs.isD3200Service($0) }
        var isSoundcoreFamily = isD3200UUID || nameLooksLikeSoundcore(bestName)

        for uuid in allUUIDs where !isSoundcoreFamily {
            let pre = preUUID(uuid)
            if pre.hasSuffix("F5DA") || pre.contains("F5DA") || pre.contains("020CF5DA") {
                isSoundcoreFamily = true
            }
        }

        var macFromMfg: String?
        var productMark: String?
        var deviceColor = "0"
        var boundFlag = false
        var channelId = "0"

        if let msd = raw.manufacturerData, !msd.isEmpty {
            let bytes = [UInt8](msd)
            if bytes.count >= 6 {
                let candidateMac = DeviceInfoModel.formatMac(Array(bytes[0..<6]))
                if !candidateMac.isEmpty { macFromMfg = candidateMac }
            }
            if bytes.count > 6 {
                let flags = bytes[6]
                deviceColor = (flags & 0x70) == 0x10 ? "1" : "0"
                boundFlag = (flags & 0x80) != 0
                channelId = "\(flags & 0x0F)"
            }
            if bytes.count >= 14 {
                let markChars = bytes[8..<14].map { Character(UnicodeScalar($0 & 0x7F)) }
                let mark = String(markChars)
                productMark = mark
                let lower = mark.lowercased()
                if lower.contains("sound") || lower.contains("scor") || lower == "soundc" {
                    isSoundcoreFamily = true
                }
            }
            let hex = msd.hexString(uppercase: false)
            if hex.contains("f5da") || hex.contains("020cf5") {
                isSoundcoreFamily = true
            }
        }

        guard isSoundcoreFamily || isD3200UUID else { return nil }

        let productCode = (isD3200UUID || bestName.lowercased().contains("work")) ? "D3200" : "SOUNDCORE"
        let primaryService = allUUIDs.first { AnkerUUIDs.isD3200Service($0) } ?? allUUIDs.first

        return ScannedBeanDevice(
            peripheralId: raw.peripheralId,
            name: friendlyName(localName: bestName.isEmpty ? nil : bestName, productCode: productCode, mac: macFromMfg),
            rssi: raw.rssi,
            advName: raw.localName,
            productCode: productCode,
            serviceUUID: primaryService,
            macAddress: macFromMfg,
            deviceColor: deviceColor,
            channelId: channelId,
            isBoundAdvertised: boundFlag,
            isD3200: productCode == "D3200",
            manufacturerMark: productMark
        )
    }

    private static func nameLooksLikeSoundcore(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("soundcore")
            || n.contains("soundcor")
            || n.contains("d3200")
            || (n.contains("work") && n.contains("sound"))
            || n.contains("录音")
            || (n.contains("anker") && n.contains("record"))
    }

    private static func preUUID(_ uuid: String) -> String {
        let head = String(uuid.split(separator: "-").first ?? "").uppercased()
        if head.hasPrefix("DAF5") {
            return reverseHexPairs(head)
        }
        return head
    }

    private static func reverseHexPairs(_ hex: String) -> String {
        let chars = Array(hex)
        var out = ""
        var i = chars.count - 1
        while i > 0 {
            out.append(chars[i - 1])
            out.append(chars[i])
            i -= 2
        }
        return out.uppercased()
    }

    private static func friendlyName(localName: String?, productCode: String, mac: String?) -> String {
        if let localName, !localName.isEmpty {
            let lower = localName.lowercased()
            if lower.contains("soundcore") || lower.contains("work") || lower.contains("d3200") {
                return localName
            }
            return "soundcore Work (\(localName))"
        }
        if productCode == "D3200" {
            if let mac, !mac.isEmpty {
                let compact = mac.replacingOccurrences(of: ":", with: "")
                return "soundcore Work · \(compact.suffix(4))"
            }
            return "soundcore Work"
        }
        if let mac, !mac.isEmpty {
            return "soundcore · \(mac.prefix(8))…"
        }
        return "soundcore Work"
    }
}
