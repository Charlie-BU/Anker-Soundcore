import Foundation

enum AnkerUUIDs {
    static let d3200ServiceString = "020CF5DA-0000-1000-8000-00805F9B34FB"
    static let writeCharacteristicString = "00007777-0000-1000-8000-00805F9B34FB"
    static let notifyCharacteristicString = "00008888-0000-1000-8000-00805F9B34FB"
    static let otaServiceString = "66666666-6666-6666-6666-666666666666"
    static let otaCharacteristicString = "77777777-7777-7777-7777-777777777777"

    static func isD3200Service(_ uuidString: String) -> Bool {
        let s = uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return s.contains("020cf5da") || s.contains("daf50c02") || s == "f5da" || s.hasSuffix("f5da")
    }

    static func isWriteCharacteristic(_ uuidString: String) -> Bool {
        let s = uuidString.lowercased()
        return s == "7777" || s.hasPrefix("00007777-")
    }

    static func isNotifyCharacteristic(_ uuidString: String) -> Bool {
        let s = uuidString.lowercased()
        return s == "8888" || s.hasPrefix("00008888-")
    }
}

enum RxCmd {
    static let deviceInfoType: UInt8 = 0x01
    static let deviceInfoId: UInt8 = 0x01
    static let batteryId: UInt8 = 0x03
    static let chargingId: UInt8 = 0x04
    static let syncTimeId: UInt8 = 0xA6
    static let resetId: UInt8 = 0xB8
    static let otaModeId: UInt8 = 0xBB

    static let bindType: UInt8 = 0x0B
    static let accountId: UInt8 = 0x03
    static let bindResultId: UInt8 = 0x87
    static let bindConfirmId: UInt8 = 0x88
    static let authResultId: UInt8 = 0x8B

    static let moreSettingsType: UInt8 = 0x10
    static let findMyId: UInt8 = 0xA2

    static let audioType: UInt8 = 0x18
    static let audioControlId: UInt8 = 0x82

    static let transportType: UInt8 = 0x1A
    static let transportTypeAlt: UInt8 = 0x1B
    static let wifiCloseId: UInt8 = 0x02
    static let wifiConfigId: UInt8 = 0x05
    static let recordStatusId: UInt8 = 0x06
    static let fileHeadId: UInt8 = 0x07
    static let fileSliceId: UInt8 = 0x08
    static let fileDoneId: UInt8 = 0x0A
    static let fileListId: UInt8 = 0x0E
    static let btStatusId: UInt8 = 0x0F
    static let deleteId: UInt8 = 0x10
    static let fileSliceMarkId: UInt8 = 0x12

    static let encryptType: UInt8 = 0x2E
    static let encryptHandshakeId: UInt8 = 0x01

    static let logType: UInt8 = 0xFF
    static let logConfigId: UInt8 = 0x20
    static let logListId: UInt8 = 0x21
    static let logPullId: UInt8 = 0x27
}

/// Complete TX command builders for soundcore Work / D3200 (PROTOCOL.md §5).
enum DeviceCommands {
    // ── Device Info & Lifecycle (0x01) ───────────────────────────────────
    static func getDeviceInfo() -> Data {
        ProtocolFrame.encode(cmdType: 0x01, cmdId: 0x01)
    }

    static func syncTime(date: Date = .now, timeZone: TimeZone = .current) -> Data {
        let utcSeconds = UInt32(max(0, Int64(date.timeIntervalSince1970)))
        let tzHours = Int8(clamping: timeZone.secondsFromGMT(for: date) / 3600)
        var payload = Data.u32LE(utcSeconds)
        payload.append(UInt8(bitPattern: tzHours))
        return ProtocolFrame.encode(cmdType: 0x01, cmdId: 0xA6, payload: payload)
    }

    static func resetDevice() -> Data {
        ProtocolFrame.encode(cmdType: 0x01, cmdId: 0xB8)
    }

    static func setOtaMode(enabled: Bool) -> Data {
        ProtocolFrame.encode(cmdType: 0x01, cmdId: 0xBB, payload: Data([enabled ? 0x01 : 0x00]))
    }

    // ── Audio Control (0x18) ─────────────────────────────────────────────
    static func startRecord() -> Data {
        ProtocolFrame.encode(cmdType: 0x18, cmdId: 0x82, payload: Data([0x01]))
    }

    static func pauseRecord() -> Data {
        ProtocolFrame.encode(cmdType: 0x18, cmdId: 0x82, payload: Data([0x02]))
    }

    // ── File Inventory & Transport (0x1A / 0x1B) ─────────────────────────
    static func listFilesWithEndTime(page: UInt16 = 0) -> Data {
        ProtocolFrame.encode(cmdType: 0x1B, cmdId: 0x0E, payload: Data.u16LE(page))
    }

    static func deleteFile(_ fileId: UInt32) -> Data {
        ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x10, payload: Data.u32LE(fileId))
    }

    static func startBtTransport(isIOS: Bool) -> Data {
        ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x0F, payload: Data([isIOS ? 0x01 : 0x00]))
    }

    static func startTransportAudioFile(fileId: UInt32, alreadyTransferred: UInt32 = 0, realtime: Bool = false) -> Data {
        var payload = Data(capacity: 9)
        payload.append(Data.u32LE(alreadyTransferred))
        payload.append(Data.u32LE(fileId))
        payload.append(realtime ? 0x01 : 0x00)
        return ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x07, payload: payload)
    }

    static func sendWifiConfig(ssid: String, password: String) -> Data {
        let ssidBytes = Data(ssid.utf8.prefix(250))
        let pwdBytes = Data(password.utf8.prefix(250))
        var payload = Data(capacity: 2 + ssidBytes.count + pwdBytes.count)
        payload.append(UInt8(ssidBytes.count))
        payload.append(ssidBytes)
        payload.append(UInt8(pwdBytes.count))
        payload.append(pwdBytes)
        return ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x05, payload: payload)
    }

    static func closeWifiMode() -> Data {
        ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x02)
    }

    /// Wi-Fi WebSocket file request sent as lowercase HEX text (18 bytes, no checksum, trailing 0x1B — matches Anker SDK & `toRadixString(16)`).
    static func wsFileRequestHex(fileId: UInt32, alreadyTransferred: UInt32 = 0) -> String {
        var frame = Data([0x08, 0xEE, 0x00, 0x00, 0x00, 0x1A, 0x07, 0x12, 0x00])
        frame.append(Data.u32LE(alreadyTransferred))
        frame.append(Data.u32LE(fileId))
        frame.append(0x1B)
        return frame.hexString(uppercase: false)
    }

    /// Wi-Fi WebSocket transfer-complete control frame sent as lowercase HEX text.
    static func wsTransferCompleteHex() -> String {
        ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x0A, payload: Data([0x01])).hexString(uppercase: false)
    }

    // ── Encryption Handshake (0x2E) ──────────────────────────────────────
    static func notifyEncryptPublicKey(_ publicKey65Bytes: Data) -> Data {
        ProtocolFrame.encode(cmdType: 0x2E, cmdId: 0x01, payload: publicKey65Bytes)
    }

    // ── Binding & Firmware 03.56+ Authentication (0x0B) ──────────────────
    static func sendAccount(email: String) -> Data {
        let bytes = Data(email.trimmingCharacters(in: .whitespacesAndNewlines).utf8.prefix(250))
        var payload = Data(capacity: 1 + bytes.count)
        payload.append(UInt8(bytes.count))
        payload.append(bytes)
        return ProtocolFrame.encode(cmdType: 0x0B, cmdId: 0x03, payload: payload)
    }

    static func unbind() -> Data {
        ProtocolFrame.encode(cmdType: 0x0B, cmdId: 0x87, payload: Data([0x00]))
    }

    static func bindWithKey(accountId: String, publicKey65Bytes: Data, timestampSeconds: UInt32? = nil) -> Data {
        let idBytes = Data(accountId.trimmingCharacters(in: .whitespacesAndNewlines).utf8.prefix(250))
        let ts = timestampSeconds ?? UInt32(max(0, Int64(Date.now.timeIntervalSince1970)))
        var payload = Data(capacity: 2 + idBytes.count + 4 + 1 + publicKey65Bytes.count)
        payload.append(0x01)
        payload.append(UInt8(idBytes.count))
        payload.append(idBytes)
        payload.append(Data.u32LE(ts))
        payload.append(UInt8(min(255, publicKey65Bytes.count)))
        payload.append(publicKey65Bytes.prefix(255))
        return ProtocolFrame.encode(cmdType: 0x0B, cmdId: 0x87, payload: payload)
    }

    static func authenticate(_ authPayload: Data) -> Data {
        ProtocolFrame.encode(cmdType: 0x0B, cmdId: 0x8B, payload: authPayload)
    }

    // ── More Settings & Find My (0x10) ───────────────────────────────────
    static func setFindMy(enabled: Bool) -> Data {
        ProtocolFrame.encode(cmdType: 0x10, cmdId: 0xA2, payload: Data([enabled ? 0x01 : 0x00]))
    }

    // ── Device Diagnostic Logs (0xFF) ────────────────────────────────────
    static func configureDeviceLogs(enabled: Bool, encrypted: Bool = false, level: UInt8 = 1, moduleMask: UInt8 = 0xFF) -> Data {
        let payload = Data([enabled ? 1 : 0, encrypted ? 1 : 0, level, moduleMask])
        return ProtocolFrame.encode(cmdType: 0xFF, cmdId: 0x20, payload: payload)
    }

    static func listDeviceLogs() -> Data {
        ProtocolFrame.encode(cmdType: 0xFF, cmdId: 0x21)
    }
}
