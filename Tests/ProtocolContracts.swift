import AVFoundation
import AudioToolbox
import CryptoKit
import Foundation
#if !STANDALONE
import XCTest
@testable import SoundBean
#endif

@MainActor
enum ProtocolContractChecks {
    static func runAll() throws {
        try checkTxFramingAndCommands()
        try checkRxReassemblyAndRejection()
        try checkDeviceInfoAndFileSizing()
        try checkAdvertisementAndWifiIp()
        try checkEcdhAesCtrAndAuth0B8B()
        try checkBtsnoopExtraction()
        try checkOggOpusAndNativeCafAudio()
        try checkSoftApWebSocketAndBesOta()
        try checkStorageMergeAndCloudContracts()
        try checkIntelligenceEngineContracts()
        try checkKeychainIsolatedVaultAndFallback()
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() {
            struct Failure: LocalizedError {
                let errorDescription: String?
            }
            throw Failure(errorDescription: "Contract failed: \(message)")
        }
    }

    private static func buildRxPacket(status: UInt8 = 0x01, cmdType: UInt8, cmdId: UInt8, payload: Data) -> Data {
        let totalLen = 4 + 1 + 2 + 2 + payload.count + 1
        var out = Data([0x09, 0xFF, 0x00, 0x00, status, cmdType, cmdId])
        out.append(UInt8(totalLen & 0xFF))
        out.append(UInt8((totalLen >> 8) & 0xFF))
        out.append(payload)
        out.append(ProtocolFrame.checksum(out))
        return out
    }

    static func checkTxFramingAndCommands() throws {
        let infoCmd = DeviceCommands.getDeviceInfo()
        try expect(infoCmd.count == 10, "01/01 length must be 10")
        try expect(ProtocolFrame.verifyChecksum(infoCmd), "01/01 checksum must verify")
        try expect(Array(infoCmd.prefix(7)) == [0x08, 0xEE, 0x00, 0x00, 0x00, 0x01, 0x01], "01/01 header")

        let wsReq = DeviceCommands.wsFileRequestHex(fileId: 0x11223344, alreadyTransferred: 0)
        try expect(wsReq.count == 36, "wsFileRequestHex must be 18 bytes (36 hex chars)")
        try expect(wsReq.hasPrefix("08ee0000001a0712000000000044332211"), "wsFileRequestHex lowercase little-endian fileId")
        try expect(wsReq.hasSuffix("1b"), "wsFileRequestHex lowercase trailing 0x1b marker")

        let wsDone = DeviceCommands.wsTransferCompleteHex()
        try expect(wsDone == ProtocolFrame.encode(cmdType: 0x1A, cmdId: 0x0A, payload: Data([0x01])).hexString(uppercase: false), "wsTransferCompleteHex lowercase")

        let findMyOn = DeviceCommands.setFindMy(enabled: true)
        try expect(ProtocolFrame.verifyChecksum(findMyOn) && findMyOn[5] == 0x10 && findMyOn[6] == 0xA2 && findMyOn[9] == 0x01, "10/A2 Find My ON")

        let otaOn = DeviceCommands.setOtaMode(enabled: true)
        try expect(ProtocolFrame.verifyChecksum(otaOn) && otaOn[5] == 0x01 && otaOn[6] == 0xBB && otaOn[9] == 0x01, "01/BB OTA mode")
    }

    static func checkRxReassemblyAndRejection() throws {
        // Noise + false header with invalid checksum + fragmented real packet + rejected 0xFF packet
        let validPkt = buildRxPacket(status: 0x01, cmdType: 0x01, cmdId: 0x03, payload: Data([0x08]))
        let rejectedPkt = buildRxPacket(status: 0x01, cmdType: 0x1A, cmdId: 0x0E, payload: Data([0xFF]))
        let falseHeader = Data([0xAA, 0xBB, 0x09, 0xFF, 0x00, 0x00, 0x01, 0x1A, 0x0E, 0x0B, 0x00, 0x00, 0x00]) // wrong checksum

        var stream = Data()
        stream.append(falseHeader)
        stream.append(validPkt.prefix(6))
        let partial = ProtocolFrame.processBuffer(&stream)
        try expect(partial.isEmpty, "Partial packet must wait for remaining bytes")

        stream.append(validPkt.dropFirst(6))
        stream.append(rejectedPkt)
        let decoded = ProtocolFrame.processBuffer(&stream)
        try expect(decoded.count == 2, "Must recover both packets after false header: got \(decoded.count)")
        try expect(decoded[0].isSuccess && !decoded[0].isRejected && decoded[0].payload == Data([0x08]), "First packet valid")
        try expect(decoded[1].isRejected && !decoded[1].isSuccess, "0xFF single-byte payload must mark packet rejected even when status=0x01")
        try expect(stream.isEmpty, "Consumed buffer must be empty")

        // Wi-Fi SoftAP WebSocket batches 100+ slices into a single >8KB 1A/08 frame (up to uint16 65,535 bytes)
        var wifiBatchPayload = Data(capacity: 100 * 166)
        for seq in 0..<100 {
            wifiBatchPayload.append(Data.u32LE(UInt32(seq)))
            wifiBatchPayload.append(seq == 42 ? 0x01 : 0x00)
            wifiBatchPayload.append(Data(repeating: UInt8(seq & 0xFF), count: 160))
            wifiBatchPayload.append(0x00)
        }
        let wifiLargePkt = buildRxPacket(cmdType: 0x1A, cmdId: 0x08, payload: wifiBatchPayload)
        try expect(wifiLargePkt.count == 16_610, "100-slice Wi-Fi packet is 16,610 bytes (> 8192)")
        var wifiStream = Data()
        wifiStream.append(wifiLargePkt.prefix(9_000))
        try expect(ProtocolFrame.processBuffer(&wifiStream).isEmpty, "Half-arrived 16KB Wi-Fi packet waits for tail")
        wifiStream.append(wifiLargePkt.dropFirst(9_000))
        let wifiDecoded = ProtocolFrame.processBuffer(&wifiStream)
        try expect(wifiDecoded.count == 1 && wifiStream.isEmpty, "16.6KB Wi-Fi 1A/08 packet must reassemble without dropping")
        let wifiSlices = TransportSliceParser.parseSlices(rawPacket: wifiDecoded[0].raw, fileId: "w1", decryptEnabled: false, crypto: DeviceCrypto(), firstFrameIndex: 0)
        try expect(wifiSlices.count == 100 && wifiSlices[42].highlightMs == 42 * 20, "All 100 batched Wi-Fi slices parsed")
    }

    static func checkDeviceInfoAndFileSizing() throws {
        try expect(DeviceInfoModel.batteryRemaining(0) == 10, "Bucket 0 -> 10%")
        try expect(DeviceInfoModel.batteryRemaining(9) == 100, "Bucket 9 -> 100%")
        try expect(DeviceInfoModel.batteryRemaining(75) == 75, "Literal 75 -> 75%")
        try expect(DeviceInfoModel.batteryRemaining(0xFF) == nil, "Absent case 0xFF -> nil")

        // Build synthetic 01/01 payload: conn=1, micBat=7(80%), chg=1, fw="03.66", sn=16B, total=62914560KB (~60GB), free=31457280KB
        var p = Data([0x01, 0x07, 0x01])
        p.append(contentsOf: "03.66".utf8)
        var snBytes = Array("D3200SN123456789".utf8)
        while snBytes.count < 16 { snBytes.append(0) }
        p.append(contentsOf: snBytes.prefix(16))
        p.append(Data.u32LE(62_914_560))
        p.append(Data.u32LE(31_457_280))
        p.append(0x00) // boxChg
        p.append(contentsOf: "01.12".utf8)
        p.append(0x09) // boxBat -> 100%
        p.append(contentsOf: [0xF4, 0x9D, 0x8A, 0x11, 0x22, 0x33])

        let infoPkt = buildRxPacket(cmdType: 0x01, cmdId: 0x01, payload: p)
        let info = DeviceInfoModel.parsePacket(infoPkt)
        try expect(info.battery == 80 && info.charging, "Mic battery 80% charging")
        try expect(info.firmwareVersion == "03.66", "Firmware 03.66")
        try expect(info.boxBattery == 100, "Box battery 100%")
        try expect(info.boxMac == "F4:9D:8A:11:22:33", "Box MAC parsed")
        try expect(info.storageLabel == "30 GB / 60 GB", "KB storage formatting: got \(info.storageLabel)")

        // Three size domains: 500 frames = 10s -> listUnits=10_000, headSize=83_000, payload=80_000
        let entry = OfflineFileEntry(fileId: 1_735_000_000, sizeUnits: 10_000, endTime: 1_735_000_010)
        try expect(entry.frameCount == 500, "500 frames")
        try expect(entry.durationMs == 10_000, "10,000 ms duration")
        try expect(entry.payloadBytes == 80_000, "80,000 Opus payload bytes")
        try expect(OfflineFileEntry.payloadBytesForHeadSize(500 * 166) == 80_000, "Head 166B/frame -> 160B/frame payload")
    }

    static func checkAdvertisementAndWifiIp() throws {
        var msd = Data([0xF4, 0x9D, 0x8A, 0xAA, 0xBB, 0xCC, 0x93, 0x00])
        msd.append(contentsOf: "soundc".utf8)
        let adv = RawAdvertisement(
            peripheralId: "12345678-1234-1234-1234-1234567890AB",
            peripheralName: nil,
            localName: nil,
            rssi: -52,
            serviceUUIDs: ["DAF50C02-0000-1000-8000-00805F9B34FB"],
            serviceDataUUIDs: [],
            manufacturerData: msd
        )
        let parsed = AdvertisementParser.tryParse(adv)
        try expect(parsed?.isD3200 == true, "Reversed DAF50C02 UUID must match D3200")
        try expect(parsed?.macAddress == "F4:9D:8A:AA:BB:CC", "Manufacturer MAC")
        try expect(parsed?.isBoundAdvertised == true && parsed?.deviceColor == "1" && parsed?.channelId == "3", "Flags byte 0x93")

        // Wi-Fi 1A/05 IP bytes reversed: 192.168.43.1 stored as [1, 43, 168, 192], port 443 LE = [0xBB, 0x01]
        let wifiRaw = buildRxPacket(cmdType: 0x1A, cmdId: 0x05, payload: Data([1, 43, 168, 192, 0xBB, 0x01]))
        let wifiPkt = DecodedPacket(raw: wifiRaw)
        let ep = WifiEndpoint.parsePacket(wifiPkt, ssid: "WiFi-1", password: "1")
        try expect(ep?.ip == "192.168.43.1" && ep?.port == 443, "Reversed SoftAP IP & LE port 443")
    }

    static func checkEcdhAesCtrAndAuth0B8B() throws {
        let crypto = DeviceCrypto()
        let appPub = crypto.ensureKeyPair()
        try expect(appPub.count == 65 && appPub[0] == 0x04, "Uncompressed P-256 public key (65B)")

        // Simulate D3200 firmware peer keypair
        let fwPriv = P256.KeyAgreement.PrivateKey()
        let fwPub = fwPriv.publicKey.x963Representation
        guard let fwShared = DeviceCrypto.computeSharedSecret(privateKey: fwPriv, peerPublicUncompressed: appPub) else {
            try expect(false, "Firmware ECDH compute failed")
            return
        }
        try expect(crypto.completeHandshake(devicePublicKey: fwPub, deviceSharedKey: fwShared), "2E/01 ECDH handshake must verify")
        let sessionKey = DeviceCrypto.hkdfSHA256(ikm: fwShared, salt: DeviceCrypto.hkdfSalt, info: DeviceCrypto.hkdfInfo)
        try expect(crypto.sessionKey == sessionKey, "Session key HKDF match")

        // Simulate encrypted 46B fileKey ("soundcored3200" + 32B random key)
        let realFileKey = Data((0..<32).map { UInt8($0 &+ 7) })
        let sessionNonce = Data((0..<16).map { UInt8($0 &+ 0x20) })
        let fileNonce = Data((0..<16).map { UInt8($0 &+ 0x40) })
        var plainKeyBlob = Data(DeviceCrypto.fileKeyMagic.utf8)
        plainKeyBlob.append(realFileKey)
        guard let encFileKey = DeviceCrypto.aesCtrCrypt(data: plainKeyBlob, key: sessionKey, iv: sessionNonce) else {
            try expect(false, "Encrypt fileKey blob failed")
            return
        }

        try expect(crypto.initFileDecrypt(fileId: "42", encryptedFileKey: encFileKey, sessionNonce: sessionNonce, nonce: fileNonce), "initFileDecrypt must validate magic")

        // Encrypt slice #3 (counter = 3 * 10 = 30) and verify decryption
        let opusPlain = Data((0..<160).map { UInt8(($0 * 3) & 0xFF) })
        let decryptor = AesCtrStreamDecrypt(fileKey: realFileKey, nonce: fileNonce)
        let iv3 = decryptor.buildCounter(blockIndex: 3)
        try expect(Array(iv3.suffix(4)) == [0, 0, 0, 30], "Slice #3 counter must be BE(30)")
        guard let cipherSlice = DeviceCrypto.aesCtrCrypt(data: opusPlain, key: realFileKey, iv: iv3),
              let recovered = crypto.decryptChunk(fileId: "42", sequence: 3, data: cipherSlice) else {
            try expect(false, "Slice decrypt failed")
            return
        }
        try expect(recovered == opusPlain, "AES-256-CTR slice #3 roundtrip must match byte-for-byte")

        // Verify 0B/8B 62-byte auth payload layout for 40-char hex accountId
        let bindSession = crypto.startBindSession(accountId: String(repeating: "a1", count: 20))
        let bindPriv = P256.KeyAgreement.PrivateKey()
        guard let bindShared = DeviceCrypto.computeSharedSecret(privateKey: bindPriv, peerPublicUncompressed: bindSession.publicKey) else {
            try expect(false, "Bind ECDH failed")
            return
        }
        var confirmRaw = Data([0x00, 0x41])
        confirmRaw.append(bindPriv.publicKey.x963Representation)
        confirmRaw.append(0x20)
        confirmRaw.append(bindShared)
        guard let parsedConfirm = BindConfirmPayload.parse(confirmRaw),
              let done = crypto.completeBindSession(parsedConfirm) else {
            try expect(false, "BindConfirm parse/complete failed")
            return
        }
        try expect(done.bindingKey.count == 32, "0B/88 ECDH verified")

        // Spoofed/corrupted 0B/88 sharedSecret MUST be rejected (return nil)
        _ = crypto.startBindSession(accountId: String(repeating: "b2", count: 20))
        var badConfirmRaw = Data([0x00, 0x41])
        badConfirmRaw.append(bindPriv.publicKey.x963Representation)
        badConfirmRaw.append(0x20)
        badConfirmRaw.append(Data(repeating: 0xAA, count: 32))
        if let badParsed = BindConfirmPayload.parse(badConfirmRaw) {
            try expect(crypto.completeBindSession(badParsed) == nil, "Mismatched 0B/88 ECDH secret must return nil")
        }

        let fixedNonce = Data(repeating: 0x5A, count: 16)
        guard let authPayload = DeviceCrypto.buildAuthPayload(
            accountId: done.accountId,
            bindingKey: done.bindingKey,
            timestampSeconds: 1_735_000_123,
            nonce: fixedNonce
        ) else {
            try expect(false, "0B/8B auth payload failed")
            return
        }
        try expect(authPayload.count == 62, "40B accountId + 4B ts -> 62B 0B/8B payload: got \(authPayload.count)")
        try expect(authPayload[0] == 44 && authPayload[45] == 16, "0B/8B length prefixes 0x2C and 0x10")
        let decryptedAuth = DeviceCrypto.aesCtrCrypt(data: authPayload.subdata(in: 1..<45), key: done.bindingKey, iv: fixedNonce)
        try expect(decryptedAuth?.prefix(40) == Data(done.accountId.utf8), "0B/8B decrypts back to accountId")
        try expect(decryptedAuth?.readU32LE(at: 40) == 1_735_000_123, "0B/8B decrypts back to LE timestamp")
    }

    static func checkBtsnoopExtraction() throws {
        let accountId = "0123456789abcdef0123456789abcdef01234567"
        let pub65 = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let secret32 = Data((0..<32).map { UInt8($0 &+ 0x11) })

        let txEmail = DeviceCommands.sendAccount(email: "charlie@soundbean.local")
        let txBind = DeviceCommands.bindWithKey(accountId: accountId, publicKey65Bytes: pub65, timestampSeconds: 1_700_000_000)
        var rxConfirmPayload = Data([0x00, 0x41])
        rxConfirmPayload.append(pub65)
        rxConfirmPayload.append(0x20)
        rxConfirmPayload.append(secret32)
        let rxConfirm = buildRxPacket(cmdType: 0x0B, cmdId: 0x88, payload: rxConfirmPayload)

        // Wrap inside RFC 1761 btsnoop H4 (datalink 1002) with fragmented L2CAP ATT packets
        var snoop = Data([0x62, 0x74, 0x73, 0x6E, 0x6F, 0x6F, 0x70, 0x00])
        snoop.append(contentsOf: [0, 0, 0, 1, 0, 0, 0x03, 0xEA]) // v1, datalink 1002 (H4)

        func appendH4Acl(isRx: Bool, pbFlag: UInt16, payload: Data) {
            var h4 = Data([0x02])
            let handleWord: UInt16 = 0x0040 | (pbFlag << 12)
            h4.append(Data.u16LE(handleWord))
            h4.append(Data.u16LE(UInt16(payload.count)))
            h4.append(payload)

            var rec = Data()
            let len = UInt32(h4.count)
            let lenBE = [UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)]
            rec.append(contentsOf: lenBE) // orig len
            rec.append(contentsOf: lenBE) // inc len
            rec.append(contentsOf: [0, 0, 0, isRx ? 1 : 0]) // flags
            rec.append(contentsOf: [0, 0, 0, 0]) // drops
            rec.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // timestamp
            rec.append(h4)
            snoop.append(rec)
        }

        func appendAttPacket(isRx: Bool, opcode: UInt8, attValue: Data, splitAt: Int? = nil) {
            var att = Data([opcode, 0x15, 0x00])
            att.append(attValue)
            var l2cap = Data.u16LE(UInt16(att.count))
            l2cap.append(Data.u16LE(0x0004)) // ATT CID
            l2cap.append(att)
            if let splitAt, splitAt < l2cap.count {
                appendH4Acl(isRx: isRx, pbFlag: 0x00, payload: l2cap.prefix(splitAt))
                appendH4Acl(isRx: isRx, pbFlag: 0x01, payload: l2cap.dropFirst(splitAt))
            } else {
                appendH4Acl(isRx: isRx, pbFlag: 0x00, payload: l2cap)
            }
        }

        appendAttPacket(isRx: false, opcode: 0x52, attValue: txEmail)
        appendAttPacket(isRx: false, opcode: 0x52, attValue: txBind, splitAt: 27)
        appendAttPacket(isRx: true, opcode: 0x1B, attValue: rxConfirm, splitAt: 31)

        let extracted = BtsnoopParser.extract(from: snoop)
        try expect(extracted.isComplete, "Fragmented btsnoop extraction must succeed")
        try expect(extracted.email == "charlie@soundbean.local", "Extracted 0B/03 email")
        try expect(extracted.accountId == accountId, "Extracted 0B/87 accountId")
        try expect(extracted.bindingKey == DeviceCrypto.deriveBindingKey(sharedSecret: secret32), "Derived 32B bindingKey")
    }

    static func checkOggOpusAndNativeCafAudio() throws {
        // Synthesize 10 frames (200ms) of 48kHz mono Opus, pad each to D3200 160B frame layout, mux to Ogg, demux, write CAF, decode PCM16
        let pcm48Fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        var asbd = OpusCodec.opusStreamDescription()
        let opusFmt = AVAudioFormat(streamDescription: &asbd)!
        let encoder = AVAudioConverter(from: pcm48Fmt, to: opusFmt)!

        var rawD3200Stream = Data()
        var originalTrimmed: [Data] = []
        for f in 0..<10 {
            let inBuf = AVAudioPCMBuffer(pcmFormat: pcm48Fmt, frameCapacity: 960)!
            inBuf.frameLength = 960
            let ptr = inBuf.floatChannelData![0]
            for s in 0..<960 { ptr[s] = sin(Float(f * 960 + s) * 0.06) * 0.25 }
            let outBuf = AVAudioCompressedBuffer(format: opusFmt, packetCapacity: 1, maximumPacketSize: 160)
            var fed = false
            var err: NSError?
            _ = encoder.convert(to: outBuf, error: &err) { _, st in
                if fed { st.pointee = .noDataNow; return nil }
                fed = true; st.pointee = .haveData; return inBuf
            }
            if outBuf.packetCount > 0, let desc = outBuf.packetDescriptions {
                let pkt = Data(bytes: outBuf.data.advanced(by: Int(desc[0].mStartOffset)), count: min(158, Int(desc[0].mDataByteSize)))
                originalTrimmed.append(pkt)
                var padded = pkt
                if padded.count < 160 { padded.append(Data(repeating: 0, count: 160 - padded.count)) }
                rawD3200Stream.append(padded)
            }
        }
        try expect(!originalTrimmed.isEmpty, "Opus test frames encoded")

        // Verify blank 160B slot -> 0xF8 20ms silence TOC & Code-3 padded packet preservation
        try expect(OggOpusMuxer.trimTrailingZeros(Data(repeating: 0, count: 160)) == Data([0xF8]), "All-zero 160B slot -> 0xF8 20ms CELT DTX")
        let code3Padded = Data([0xFB, 0x41, 0x04, 0x11, 0x22, 0x00, 0x00])
        try expect(OggOpusMuxer.trimTrailingZeros(code3Padded) == code3Padded, "Code-3 padded packet keeps trailing zeros")

        // Verify muxPackets preserves packets legitimately ending in 0x00 and splits pages >255 segments
        var trailingZeroPkt = originalTrimmed[0]
        trailingZeroPkt.append(0x00)
        let exactMuxed = OggOpusMuxer.muxPackets([trailingZeroPkt])
        try expect(OggOpusMuxer.demuxPackets(exactMuxed) == [trailingZeroPkt], "Ogg muxPackets preserves trailing 0x00 byte")

        let bigPackets = (0..<50).map { Data(repeating: UInt8($0 + 1), count: 1500) } // 7 segments each -> 350 > 255
        let multiPageOgg = OggOpusMuxer.muxPackets(bigPackets)
        try expect(OggOpusMuxer.demuxPackets(multiPageOgg) == bigPackets, "Ogg muxPackets splits >255 lacing segments across pages")

        let ogg = OggOpusMuxer.muxRawFrames(rawD3200Stream)
        try expect(OggOpusMuxer.isOgg(ogg), "Muxed Ogg must start with OggS")
        let demuxed = OggOpusMuxer.demuxPackets(ogg)
        try expect(demuxed.count == originalTrimmed.count, "Ogg mux -> demux frame count match")

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let oggURL = tmpDir.appendingPathComponent("sample.ogg")
        try ogg.write(to: oggURL)
        let cafURL = try OpusCodec.ensurePlayableURL(for: oggURL)
        try expect(cafURL.pathExtension == "caf", "Playable container must be native .caf")
        let player = try AVAudioPlayer(contentsOf: cafURL)
        try expect(player.duration >= 0.15 && player.duration <= 0.30, "AVAudioPlayer duration for 10 frames (~0.2s): got \(player.duration)")

        let pcm16 = try OpusCodec.decodeToPCM16(ogg, sampleRate: 16_000)
        try expect(pcm16.count >= 2_000, "Opus -> 16kHz PCM16 decoded bytes: \(pcm16.count)")

        // Magic-byte container detection & anti-static-noise guard for misnamed Feishu M4A/MP4 or error payloads
        try expect(OggOpusMuxer.detectContainerExtension(Data("OggS\u{00}\u{02}".utf8)) == "ogg", "Magic detects OggS -> ogg")
        try expect(OggOpusMuxer.detectContainerExtension(Data("caff\u{00}\u{01}".utf8)) == "caf", "Magic detects caff -> caf")
        try expect(OggOpusMuxer.detectContainerExtension(Data("RIFF\u{24}\u{00}\u{00}\u{00}WAVE".utf8)) == "wav", "Magic detects RIFF..WAVE -> wav")
        try expect(OggOpusMuxer.detectContainerExtension(Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20])) == "m4a", "Magic detects ftypM4A -> m4a")
        try expect(OggOpusMuxer.detectContainerExtension(Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D])) == "mp4", "Magic detects ftypisom -> mp4")
        try expect(OggOpusMuxer.detectContainerExtension(Data("ID3\u{04}\u{00}".utf8)) == "mp3", "Magic detects ID3 -> mp3")
        try expect(OggOpusMuxer.detectContainerExtension(Data([0xFF, 0xF1, 0x50, 0x80])) == "aac", "Magic detects ADTS -> aac")
        try expect(OggOpusMuxer.detectContainerExtension(Data([0xF8, 0x00, 0x00, 0x00])) == nil, "Raw D3200 Opus TOC has no container magic")

        let misnamedM4aAsOgg = tmpDir.appendingPathComponent("feishu_misnamed.ogg")
        let poisonedSiblingCaf = tmpDir.appendingPathComponent("feishu_misnamed.caf")
        try Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x02, 0x00]).write(to: misnamedM4aAsOgg)
        try Data("caff_poisoned_static".utf8).write(to: poisonedSiblingCaf)
        let rescuedM4aURL = try OpusCodec.ensurePlayableURL(for: misnamedM4aAsOgg)
        try expect(rescuedM4aURL.pathExtension == "m4a" && FileManager.default.fileExists(atPath: rescuedM4aURL.path), "ftypM4A misnamed .ogg rescued to .m4a")
        try expect(!FileManager.default.fileExists(atPath: poisonedSiblingCaf.path), "Poisoned sibling .caf deleted when rescuing .m4a")

        let corruptJsonOgg = tmpDir.appendingPathComponent("not_found_err.ogg")
        try Data(#"{"error":"not_found","code":190002}"#.utf8).write(to: corruptJsonOgg)
        var rejectedCorruptOgg = false
        do {
            _ = try OpusCodec.ensurePlayableURL(for: corruptJsonOgg)
        } catch OpusCodecError.unsupportedContainer {
            rejectedCorruptOgg = true
        }
        try expect(rejectedCorruptOgg && !FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent("not_found_err.caf").path), "Non-Ogg garbage .ogg must throw unsupportedContainer instead of slicing into static .caf")

        var rejectedM4aDecode = false
        do {
            _ = try OpusCodec.decodeToPCM16(Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20]))
        } catch OpusCodecError.unsupportedContainer {
            rejectedM4aDecode = true
        }
        try expect(rejectedM4aDecode, "OpusCodec.decodeToPCM16 must reject M4A/MP4 magic instead of slicing into 160B fake Opus frames")

        let pb = PlaybackController()
        var failedLoad = false
        do {
            try pb.loadAndPlay(recordingId: "bad-rec", title: "Bad", localURL: corruptJsonOgg, remoteURL: nil)
        } catch {
            failedLoad = true
        }
        try expect(failedLoad && pb.activeRecordingId == nil && !pb.isPlaying, "Failed PlaybackController.loadAndPlay leaves zero stale activeRecordingId")
    }

    static func checkSoftApWebSocketAndBesOta() throws {
        // Subnet detection & VPN utun* filtering without TCP 443 probe
        try expect(SoftApWebSocketCodec.sharesIPv4Subnet(deviceIP: "192.168.43.1", localIPs: ["10.0.0.5", "192.168.43.22"]), "Matching /24 subnet")
        try expect(!SoftApWebSocketCodec.sharesIPv4Subnet(deviceIP: "192.168.43.1", localIPs: ["192.168.43.1", "192.168.1.22"]), "Same IP or wrong /24 must be false")
        let fakeIfaces = [
            SoftApWebSocketCodec.LocalInterfaceAddress(name: "utun4", ip: "192.168.43.99"),
            SoftApWebSocketCodec.LocalInterfaceAddress(name: "en0", ip: "192.168.43.18"),
        ]
        try expect(SoftApWebSocketCodec.matchingInterfaceName(deviceIP: "192.168.43.1", interfaces: fakeIfaces) == "en0", "matchingInterfaceName skips utun* and pins physical en0")
        let fakeEp = WifiEndpoint(ssid: "WiFi-1", password: "1", ip: "192.168.43.1", port: 443)
        try expect(SoftApExportProgress(phase: .error, endpoint: fakeEp).isActiveSession, "Retryable SoftAP error holds radio session")
        try expect(!SoftApExportProgress(phase: .error, endpoint: nil).isActiveSession, "Pre-SoftAP error does not hold radio session")

        // Exact title-case OkHttp upgrade request (no Cache-Control, exact casing)
        let rfcKey = "dGhlIHNhbXBsZSBub25jZQ=="
        let reqText = String(decoding: SoftApWebSocketCodec.buildOkHttpUpgradeRequest(host: "192.168.43.1", port: 443, secWebSocketKey: rfcKey), as: UTF8.self)
        try expect(reqText.contains("Upgrade: websocket\r\n"), "Title-case Upgrade header")
        try expect(reqText.contains("Connection: Upgrade\r\n"), "Title-case Connection header")
        try expect(reqText.contains("User-Agent: okhttp/3.12.13.18\r\n"), "OkHttp User-Agent")
        try expect(!reqText.lowercased().contains("cache-control"), "Must NOT include Cache-Control")
        try expect(SoftApWebSocketCodec.expectedAccept(forKey: rfcKey) == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455 §1.3 SHA-1 vector")

        let respRaw = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\nTRAILING".utf8)
        let parsedResp = SoftApWebSocketCodec.parseUpgradeResponse(respRaw, expectedKey: rfcKey)
        try expect(parsedResp?.accepted == true && String(decoding: parsedResp!.remaining, as: UTF8.self) == "TRAILING", "101 upgrade parsed + trailing preserved")

        // Masked client frame roundtrip
        var wsBuf = SoftApWebSocketCodec.encodeClientText("FINISH", maskKey: Data([0x12, 0x34, 0x56, 0x78]))
        let frames = SoftApWebSocketCodec.decodeFrames(&wsBuf)
        try expect(frames.count == 1 && frames[0].opcode == 0x01 && String(decoding: frames[0].payload, as: UTF8.self) == "FINISH", "Masked WS frame roundtrip")

        // Slice double-tap highlight flag 0x01 -> frameIndex * 20ms
        var slicePayload = Data()
        // Frame #0 (normal, flags=0x00) + Frame #1 (double-tap, flags=0x01)
        slicePayload.append(Data.u32LE(0))
        slicePayload.append(0x00)
        slicePayload.append(Data(repeating: 0x11, count: 160))
        slicePayload.append(0x00)
        slicePayload.append(Data.u32LE(1))
        slicePayload.append(0x01)
        slicePayload.append(Data(repeating: 0x22, count: 160))
        slicePayload.append(0x00)
        let slicePkt = buildRxPacket(cmdType: 0x1A, cmdId: 0x08, payload: slicePayload)
        let parsedSlices = TransportSliceParser.parseSlices(rawPacket: slicePkt, fileId: "99", decryptEnabled: false, crypto: DeviceCrypto(), firstFrameIndex: 50)
        try expect(parsedSlices.count == 2 && parsedSlices[0].highlightMs == nil && parsedSlices[1].highlightMs == 51 * 20, "Double-tap highlight at frame 51 -> 1020ms")

        // Unpadded 2 * 165B = 330B multi-slice packet & truncated 164B payload checksum exclusion
        var unpadded2 = Data()
        unpadded2.append(Data.u32LE(7))
        unpadded2.append(0x00)
        unpadded2.append(Data(repeating: 0x33, count: 160))
        unpadded2.append(Data.u32LE(8))
        unpadded2.append(0x01)
        unpadded2.append(Data(repeating: 0x44, count: 160))
        let unpaddedPkt = buildRxPacket(cmdType: 0x1A, cmdId: 0x08, payload: unpadded2)
        let unpaddedParsed = TransportSliceParser.parseSlices(rawPacket: unpaddedPkt, fileId: "99", decryptEnabled: false, crypto: DeviceCrypto(), firstFrameIndex: 0)
        try expect(unpaddedParsed.count == 2 && unpaddedParsed[1].sequence == 8 && unpaddedParsed[1].highlightMs == 20, "Unpadded 165B stride multi-slice alignment")

        let truncatedPkt = buildRxPacket(cmdType: 0x1A, cmdId: 0x08, payload: Data(repeating: 0x55, count: 164))
        try expect(TransportSliceParser.parseSlices(rawPacket: truncatedPkt, fileId: "99", decryptEnabled: false, crypto: DeviceCrypto(), firstFrameIndex: 0).isEmpty, "164B truncated payload must not consume packet checksum")

        // BES OTA reflected CRC-32 standard vector & framing
        try expect(BesOtaCodec.reflectedCRC32(Data("123456789".utf8)) == 0xCBF4_3926, "Reflected CRC-32 standard check vector")
        var besStream = BesOtaCodec.encode(opcode: 0x99, payload: BesOtaCodec.userMagic)
        let besMsgs = BesOtaCodec.decodeMessages(&besStream)
        try expect(besMsgs.count == 1 && besMsgs[0].opcode == 0x99 && besMsgs[0].payload == Data("BEST".utf8) && besStream.isEmpty, "BES OTA raw framing")

        // Breakpoint resume partial alignment, overlap deduplication, and forward-gap detection
        let partialTmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-partial-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: partialTmpDir) }
        let partURL = AudioPartialResume.partialURL(in: partialTmpDir, fileId: 777)
        try FileManager.default.createDirectory(at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Write 3 complete 160B frames + 47 trailing garbage bytes -> must align down to 480B (3 frames)
        try Data(repeating: 0xAB, count: 3 * 160 + 47).write(to: partURL)
        let (appendHandle, existingFrames) = try AudioPartialResume.prepareAppendHandle(at: partURL)
        try? appendHandle.close()
        try expect(existingFrames == 3, "Unaligned partial truncates cleanly to 3 complete 160B frames")
        try expect(AudioPartialResume.transportOffsetBytes(forFrames: 500) == 500 * 166, "1A/07 alreadyTransferred uses 166B D3200 transport frame stride")
        try expect(AudioPartialResume.listPartials(in: partialTmpDir)[777] == 480, "listPartials reports exact aligned breakpoint bytes")
        AudioPartialResume.savePartialHighlights([420, 120], in: partialTmpDir, fileId: 777)
        try expect(AudioPartialResume.loadPartialHighlights(in: partialTmpDir, fileId: 777) == [120, 420], "Partial highlights persist sorted across resume")

        let mkSlice: (UInt32) -> TransportSliceParser.DecodedSlice = { seq in
            TransportSliceParser.DecodedSlice(sequence: seq, flags: 0, opusFrame: Data(repeating: UInt8(seq & 0xFF), count: 160), highlightMs: nil)
        }
        var expectedFrame = 10
        var resumeSynced = false
        let overlapRes = AudioPartialResume.filterResumableSlices([mkSlice(8), mkSlice(9), mkSlice(10), mkSlice(11)], expectedNextFrame: &expectedFrame, resumeSynced: &resumeSynced)
        try expect(!overlapRes.gapDetected && resumeSynced && overlapRes.accepted.map(\.sequence) == [10, 11] && expectedFrame == 12, "Resume skips overlapping frames 8-9 and appends 10-11 seamlessly")

        var gapExpected = 10
        var gapSynced = false
        let gapRes = AudioPartialResume.filterResumableSlices([mkSlice(15)], expectedNextFrame: &gapExpected, resumeSynced: &gapSynced)
        try expect(gapRes.gapDetected && gapRes.accepted.isEmpty, "Forward sequence jump on resume triggers clean restart from 0")
    }

    static func checkStorageMergeAndCloudContracts() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = RecordingStore(baseDirectory: tmpDir)
        let first = RecordingItem(
            source: .d3200,
            deviceSn: "d3200sn001",
            deviceFileId: 1_735_000_000,
            title: "项目评审",
            durationMs: 65_000,
            highlightsMs: [12_000, 4_000],
            speakerAliases: ["spk1": "Charlie"],
            transcriptText: "第一段话",
            transcriptSegments: [TranscriptSegment(startMs: 0, endMs: 4000, speaker: "spk1", text: "第一段话")]
        )
        let saved1 = store.upsert(first)
        try expect(saved1.highlightsMs == [4000, 12_000], "Highlights sorted and deduplicated")

        // Upsert incoming cloud delta matching (deviceSn, deviceFileId) with extra highlight & alias
        let delta = RecordingItem(
            source: .d3200,
            deviceSn: "d3200sn001",
            deviceFileId: 1_735_000_000,
            title: "项目评审（终版）",
            highlightsMs: [12_000, 30_000],
            speakerAliases: ["spk2": "Alice"],
            translations: ["en-US": "Project Review"],
            syncStatus: .synced,
            cloudRevision: 7
        )
        let merged = store.upsert(delta, markPendingSync: false)
        try expect(store.recordings.count == 1 && merged.id == delta.id, "Must merge by (deviceSn, deviceFileId) and adopt canonical cloud UUID")
        try expect(merged.syncStatus == .pendingUpload, "Dirty local edits remain pendingUpload after pull")
        try expect(merged.cloudRevision == 0, "Dirty local edits must retain base cloudRevision until push reconciles")
        try expect(merged.highlightsMs == [4000, 12_000, 30_000], "Highlights unioned")
        try expect(merged.speakerAliases["spk1"] == "Charlie" && merged.speakerAliases["spk2"] == "Alice", "Speaker aliases merged")
        try expect(merged.transcriptText == "第一段话", "Existing transcript preserved when delta omits text")

        // Simulate push reconciliation completing (.synced + server-assigned revision), then reload from disk
        store.update(merged.id, markPendingSync: false) {
            $0.cloudRevision = 8
            $0.syncStatus = .synced
        }
        let reloaded = RecordingStore(baseDirectory: tmpDir)
        try expect(reloaded.recordings.count == 1 && reloaded.recordings[0].cloudRevision == 8, "Persisted library reloaded")

        let md = RecordingStore.exportMarkdown(for: merged)
        let srt = RecordingStore.exportSRT(for: merged)
        try expect(md.contains("Charlie") && md.contains("00:04"), "Markdown export includes speaker alias & highlight")
        try expect(srt.contains("00:00:00,000 --> 00:00:04,000") && srt.contains("Charlie: 第一段话"), "SRT export valid")

        // Resilient RecordingDigest decoding for Feishu object-array todos
        let feishuDigestJSON = Data(#"{"provider":"feishu_minutes","summary":"核心结论","todos":[{"content":"跟进硬件固件"}],"keywords":["D3200"]}"#.utf8)
        let decodedDigest = try JSONDecoder().decode(RecordingDigest.self, from: feishuDigestJSON)
        try expect(decodedDigest.todos == ["跟进硬件固件"], "Resilient Feishu todos decoding")

        // CloudPairing URL parser & HTTPS enforcement & CoreImage QR code generator
        let parsedPair = CloudPairing.parsePairInput("soundbean://pair?endpoint=https%3A%2F%2Fsoundbean-api-production.up.railway.app&invite=ab23cd45")
        try expect(parsedPair?.endpoint == "https://soundbean-api-production.up.railway.app" && parsedPair?.inviteCode == "AB23CD45", "Pair URL parsed")
        try expect(CloudPairing.parsePairInput("soundbean://pair?endpoint=http%3A%2F%2Fevil.example&invite=ab23cd45") == nil, "Non-HTTPS pair URL must be rejected")
        try expect(CloudPairing.generateQRCodeImage(from: "soundbean://pair?invite=AB23CD45") != nil, "CoreImage QR generated")
        try expect(FeishuMinutesClient.extractMinuteToken("https://airjelly.feishu.cn/minutes/obcn8899aabbcc?from=from_copylink") == "obcn8899aabbcc", "Feishu minute token extracted")

        // Canonical cloud UUID adoption & displayTranscriptText alias application
        let canonicalId = UUID().uuidString.lowercased()
        let cloudAuthoritative = RecordingItem(
            id: canonicalId,
            source: .d3200,
            deviceSn: "d3200sn001",
            deviceFileId: 1_735_000_000,
            title: "云端权威标题",
            speakerAliases: ["spk1": "", "spk2": "Alice"],
            transcriptText: "spk2：测试文本别名替换",
            syncStatus: .synced,
            cloudRevision: 12
        )
        let adopted = store.upsert(cloudAuthoritative, markPendingSync: false)
        try expect(adopted.id == canonicalId, "Local item must adopt canonical cloud UUID")
        try expect(adopted.speakerAliases["spk1"] == nil && adopted.speakerAliases["spk2"] == "Alice", "Empty alias tombstones stripped on authoritative sync")
        try expect(adopted.displayTranscriptText == "Alice：测试文本别名替换", "displayTranscriptText applies speaker aliases")

        // SavedBeanDevice coalescing when cloud-synced SN row meets local peripheralId row
        store.upsertDevice(SavedBeanDevice(serialNumber: "3200sn99", peripheralId: nil, bleMac: "F4:9D:8A:00:00:01", name: "CloudBean", firmware: "03.66", accountId: "acc1", hasBindingKey: true, updatedAt: .now))
        store.upsertDevice(SavedBeanDevice(serialNumber: "", peripheralId: "AAAA-BBBB", bleMac: nil, name: "LocalBean", firmware: nil, accountId: nil, hasBindingKey: false, updatedAt: .now))
        store.upsertDevice(SavedBeanDevice(serialNumber: "3200sn99", peripheralId: "AAAA-BBBB", bleMac: "F4:9D:8A:00:00:01", name: "MergedBean", firmware: "03.66", accountId: nil, hasBindingKey: false, updatedAt: .now))
        try expect(store.devices.count == 1 && store.devices[0].serialNumber == "3200sn99" && store.devices[0].peripheralId == "AAAA-BBBB" && store.devices[0].hasBindingKey, "upsertDevice coalesces cloud SN row and local peripheralId row")

        // Backward-compatible AppPreferences decoding, polluted legacy en-US/en-US self-heal vs intentional modern en-US, & 500MB LRU safety
        let legacyPrefsJSON = Data(#"{"sttProvider":"apple","sourceLanguage":"en-US","targetLanguage":"en-US","guestLanguage":"en-US","autoPullOnConnect":true,"autoTranscribeAfterPull":true,"autoCloudSync":true,"findMyEnabled":false}"#.utf8)
        let decodedPrefs = try JSONDecoder().decode(AppPreferences.self, from: legacyPrefsJSON)
        try expect(decodedPrefs.autoPushFeishu == true, "Legacy preferences JSON defaults autoPushFeishu to true")
        try expect(decodedPrefs.sourceLanguage == "zh-CN" && decodedPrefs.targetLanguage == "en-US", "Polluted legacy en-US/en-US preferences self-heal sourceLanguage to zh-CN")
        let modernEnJSON = Data(#"{"sourceLanguage":"en-US","targetLanguage":"en-US","autoPullOnConnect":true,"autoTranscribeAfterPull":true,"autoCloudSync":true,"autoPushFeishu":true,"findMyEnabled":false}"#.utf8)
        let modernEnPrefs = try JSONDecoder().decode(AppPreferences.self, from: modernEnJSON)
        try expect(modernEnPrefs.sourceLanguage == "en-US", "Modern preferences without legacy keys preserve explicit English sourceLanguage")

        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cacheStore = RecordingStore(baseDirectory: cacheDir)
        let oldURL = cacheStore.recordingsDirectory.appendingPathComponent("old.ogg")
        let newURL = cacheStore.recordingsDirectory.appendingPathComponent("new.ogg")
        let pendURL = cacheStore.recordingsDirectory.appendingPathComponent("pending.ogg")
        try Data(repeating: 0x11, count: 4096).write(to: oldURL)
        try Data(repeating: 0x22, count: 4096).write(to: newURL)
        try Data(repeating: 0x33, count: 4096).write(to: pendURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: oldURL.path)
        let activePartURL = AudioPartialResume.partialURL(in: cacheStore.recordingsDirectory, fileId: 999)
        try FileManager.default.createDirectory(at: activePartURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x44, count: 320).write(to: activePartURL)

        let rOld = cacheStore.upsert(RecordingItem(title: "Old Synced", localAudioFilename: "old.ogg", audioS3Key: "recordings/old/audio.ogg", syncStatus: .synced, cloudRevision: 1), markPendingSync: false)
        let rNew = cacheStore.upsert(RecordingItem(title: "New Synced", localAudioFilename: "new.ogg", audioS3Key: "recordings/new/audio.ogg", syncStatus: .synced, cloudRevision: 2), markPendingSync: false)
        let rPend = cacheStore.upsert(RecordingItem(title: "Pending Upload", localAudioFilename: "pending.ogg", audioS3Key: nil, syncStatus: .pendingUpload), markPendingSync: true)
        cacheStore.touchCachedAudio(for: rNew)

        // Prune with 9000B budget (3 files = 12,288B -> must evict oldest synced `old.ogg` only, keeping `new.ogg` and unsynced `pending.ogg`)
        cacheStore.pruneAudioCacheIfNeeded(maxBytes: 9_000)
        try expect(cacheStore.recording(byId: rOld.id)?.localAudioFilename == nil && !FileManager.default.fileExists(atPath: oldURL.path), "LRU prunes oldest synced audio")
        try expect(cacheStore.recording(byId: rNew.id)?.localAudioFilename == "new.ogg" && FileManager.default.fileExists(atPath: newURL.path), "LRU retains recently touched synced audio")
        try expect(cacheStore.recording(byId: rPend.id)?.localAudioFilename == "pending.ogg" && FileManager.default.fileExists(atPath: pendURL.path), "LRU never evicts unsynced upload")

        // Explicit clearSyncedAudioCache frees `new.ogg` while preserving unsynced upload, live recording, and active `.opus.part` breakpoint
        let liveURL = cacheStore.recordingsDirectory.appendingPathComponent("live_active.opus")
        try Data(repeating: 0x55, count: 1024).write(to: liveURL)
        try expect(cacheStore.clearableAudioCacheBytes(excludingFilenames: ["live_active.opus"]) == 4096, "clearableAudioCacheBytes counts only synced clearable audio")
        let freed = cacheStore.clearSyncedAudioCache(excludingFilenames: ["live_active.opus"])
        try expect(freed >= 4096 && cacheStore.recording(byId: rNew.id)?.localAudioFilename == nil, "clearSyncedAudioCache frees remaining synced cache")
        try expect(FileManager.default.fileExists(atPath: pendURL.path), "clearSyncedAudioCache never deletes unsynced recording")
        try expect(FileManager.default.fileExists(atPath: liveURL.path), "clearSyncedAudioCache never deletes active live recording")
        try expect(FileManager.default.fileExists(atPath: activePartURL.path), "clearSyncedAudioCache preserves active transfer breakpoint")

        // Cloud-only deleted Bean files stay excluded from auto-sync until explicitly cleared
        cacheStore.markBeanFileCloudDeleted(deviceSn: "3200SN99", fileId: 12345)
        try expect(cacheStore.isBeanFileCloudDeleted(deviceSn: "3200sn99", fileId: 12345), "Cloud-only delete suppresses auto-resurrection")
        cacheStore.clearBeanFileCloudDeleted(deviceSn: "3200sn99", fileId: 12345)
        try expect(!cacheStore.isBeanFileCloudDeleted(deviceSn: "3200sn99", fileId: 12345), "Manual sync or hardware delete clears cloud-deleted marker")

        // Poisoned Feishu .ogg/.caf/.wave.json cache auto-heal on RecordingStore startup + rekeyRecording file & callback propagation
        let healDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-heal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: healDir) }
        do {
            let seedStore = RecordingStore(baseDirectory: healDir)
            let victimOgg = seedStore.recordingsDirectory.appendingPathComponent("victim.ogg")
            let victimCaf = seedStore.recordingsDirectory.appendingPathComponent("victim.caf")
            let victimWave = seedStore.recordingsDirectory.appendingPathComponent("victim.ogg.wave.json")
            let poisonedHtmlM4a = seedStore.recordingsDirectory.appendingPathComponent("html_err.m4a")
            let validOgg = seedStore.recordingsDirectory.appendingPathComponent("valid_bean.ogg")
            try Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20]).write(to: victimOgg)
            try Data("caff_static".utf8).write(to: victimCaf)
            try Data("[0.5,0.4]".utf8).write(to: victimWave)
            try Data("<html>502 Bad Gateway</html>".utf8).write(to: poisonedHtmlM4a)
            try OggOpusMuxer.muxPackets([Data([0xF8])]).write(to: validOgg)
            _ = seedStore.upsert(
                RecordingItem(
                    id: "victim",
                    source: .feishuMinutes,
                    feishuMinuteToken: "obcn_victim",
                    title: "Poisoned Feishu Minute",
                    localAudioFilename: "victim.ogg",
                    audioS3Key: nil,
                    audioFormat: "ogg",
                    syncStatus: .synced,
                    cloudRevision: 3
                ),
                markPendingSync: false
            )
            _ = seedStore.upsert(
                RecordingItem(
                    id: "html_err",
                    source: .feishuMinutes,
                    title: "Poisoned HTML M4A",
                    localAudioFilename: "html_err.m4a",
                    audioS3Key: "recordings/html_err/audio.m4a",
                    audioFormat: "m4a",
                    syncStatus: .synced,
                    cloudRevision: 5
                ),
                markPendingSync: false
            )
            _ = seedStore.upsert(
                RecordingItem(
                    id: "valid_bean",
                    source: .d3200,
                    title: "Valid Bean Opus",
                    localAudioFilename: "valid_bean.ogg",
                    audioS3Key: "recordings/valid_bean/audio.ogg",
                    audioFormat: "ogg",
                    syncStatus: .synced,
                    cloudRevision: 4
                ),
                markPendingSync: false
            )
        }
        let healedStore = RecordingStore(baseDirectory: healDir)
        let healedVictim = healedStore.recording(byId: "victim")
        try expect(healedVictim?.localAudioFilename == nil && healedVictim?.audioFormat == nil, "Startup heal clears poisoned Feishu .ogg cache and bogus audioFormat='ogg'")
        try expect(!FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("victim.ogg").path)
            && !FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("victim.caf").path)
            && !FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("victim.ogg.wave.json").path),
            "Startup heal deletes poisoned .ogg, static-noise .caf, and .wave.json sidecar")
        try expect(healedStore.recording(byId: "html_err")?.localAudioFilename == nil
            && !FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("html_err.m4a").path),
            "Startup heal purges non-container HTML/JSON files saved as .m4a")
        try expect(healedStore.recording(byId: "valid_bean")?.localAudioFilename == "valid_bean.ogg"
            && FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("valid_bean.ogg").path),
            "Startup heal preserves genuine OggS Opus recordings")

        // rekeyRecording renames local audio + sidecar and fires onRecordingRekeyed callback
        let oldM4a = healedStore.recordingsDirectory.appendingPathComponent("local-temp-id.m4a")
        let oldWave = healedStore.recordingsDirectory.appendingPathComponent("local-temp-id.m4a.wave.json")
        try Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20]).write(to: oldM4a)
        try Data("[0.2,0.8]".utf8).write(to: oldWave)
        _ = healedStore.upsert(
            RecordingItem(id: "local-temp-id", source: .feishuMinutes, title: "Rekey Me", localAudioFilename: "local-temp-id.m4a", audioFormat: "m4a", syncStatus: .synced, cloudRevision: 1),
            markPendingSync: false
        )
        var rekeyObserved: (String, String)?
        healedStore.onRecordingRekeyed = { oldId, newId in rekeyObserved = (oldId, newId) }
        healedStore.rekeyRecording(from: "local-temp-id", to: "canonical-cloud-id")
        try expect(rekeyObserved?.0 == "local-temp-id" && rekeyObserved?.1 == "canonical-cloud-id", "rekeyRecording fires onRecordingRekeyed")
        try expect(healedStore.recording(byId: "canonical-cloud-id")?.localAudioFilename == "canonical-cloud-id.m4a", "rekeyRecording updates localAudioFilename")
        try expect(FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("canonical-cloud-id.m4a").path)
            && FileManager.default.fileExists(atPath: healedStore.recordingsDirectory.appendingPathComponent("canonical-cloud-id.m4a.wave.json").path),
            "rekeyRecording renames audio file and waveform sidecar on disk")
    }

    static func checkIntelligenceEngineContracts() throws {
        // AppleSpeechAccumulator volatile replacement vs immutable final
        var acc = AppleSpeechAccumulator()
        _ = acc.apply(text: "今天讨论安克", startSec: 0.0, endSec: 1.5, isFinal: false)
        _ = acc.apply(text: "今天讨论安克录音豆方案", startSec: 0.0, endSec: 2.2, isFinal: true)
        _ = acc.apply(text: "晚到的旧草稿", startSec: 0.0, endSec: 2.2, isFinal: false)
        try expect(acc.entries.count == 1 && acc.fullText == "今天讨论安克录音豆方案", "Final range must replace volatile and reject duplicate overwrite")
        try expect(acc.transcriptSegments.first?.endMs == 2200, "CMTimeRange converted to milliseconds")

        // Extractive minutes fallback (used when Apple Intelligence FoundationModels is unavailable offline)
        let sampleSegments = [
            TranscriptSegment(startMs: 0, endMs: 4200, speaker: "说话人 1", text: "录音豆硬件固件已完成验证。"),
            TranscriptSegment(startMs: 4500, endMs: 9000, speaker: "说话人 2", text: "下一步需要把云端同步推到 Railway。"),
        ]
        let fallback = LocalMinutesEngine.generateExtractiveFallback(
            transcript: sampleSegments.map(\.text).joined(separator: "\n"),
            segments: sampleSegments,
            fallbackTitle: "默认标题"
        )
        try expect(!fallback.digest.summary.isEmpty && !fallback.digest.todos.isEmpty, "Extractive minutes picks action item")
    }

    static func checkKeychainIsolatedVaultAndFallback() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-vault-contract-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Pre-connect btsnoop / manual key saved with nil/empty serialNumber must resolve after 01/01 SN discovery.
        let sampleKeyHex = String(repeating: "ab", count: 32)
        let preConnectAuth = DeviceAuthCredentials(accountId: "acc_preconnect_01", bindingKeyHex: sampleKeyHex, email: "bean@example.com")
        KeychainStore.saveDeviceAuth(preConnectAuth, serialNumber: nil, appSupportDirectory: tempDir)

        let resolvedForRealSn = KeychainStore.loadDeviceAuth(serialNumber: "3200007f1d05d78f", appSupportDirectory: tempDir)
        try expect(resolvedForRealSn == preConnectAuth, "Pre-connect default 0B/8B key resolves when real device SN is queried")

        // Cloud session & provider keys roundtrip inside isolated directory without touching real user vault
        let session = CloudSessionCredentials(endpoint: "https://example.up.railway.app/", sessionId: "s1", token: "tok_123", deviceName: "TestMac")
        try expect(KeychainStore.saveCloudSession(session, appSupportDirectory: tempDir), "Isolated cloud session save succeeds")
        try expect(KeychainStore.loadCloudSession(appSupportDirectory: tempDir)?.normalizedEndpoint == "https://example.up.railway.app", "Isolated cloud session loads back")

        let vaultFile = tempDir.appendingPathComponent(".vault.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: vaultFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try expect((perms & 0o777) == 0o600, "Local vault file enforces strict 0600 owner-only permissions")

        KeychainStore.clearCloudSession(appSupportDirectory: tempDir)
        try expect(KeychainStore.loadCloudSession(appSupportDirectory: tempDir) == nil, "Cleared cloud session returns nil")
        KeychainStore.clearAllVaultItems(appSupportDirectory: tempDir)
        try expect(KeychainStore.loadDeviceAuth(serialNumber: "3200007f1d05d78f", appSupportDirectory: tempDir) == nil, "clearAllVaultItems wipes all saved 0B/8B keys")

        // Friendly device display name humanizes raw mDNS `.local` slugs while preserving space-formatted names
        try expect(HostNameHelper.friendlyDisplayName("charlies-iphone-17.local") == "Charlies iPhone 17", "mDNS iPhone slug converts to clean display name")
        try expect(HostNameHelper.friendlyDisplayName("MacBook-Pro.local.") == "MacBook Pro", "mDNS MacBook slug strips .local. and joins words")
        try expect(HostNameHelper.friendlyDisplayName("Charlie's MacBook Pro for Work") == "Charlie's MacBook Pro for Work", "Already formatted Mac name is preserved")
        try expect(HostNameHelper.friendlyDisplayName("localhost", fallback: "iPhone") == "iPhone"
            && HostNameHelper.friendlyDisplayName("localhost.localdomain", fallback: "iPhone") == "iPhone",
            "Cellular fallback localhost maps to friendly fallback device label")
    }
}

#if STANDALONE
@main
struct ProtocolContractRunner {
    static func main() throws {
        try ProtocolContractChecks.runAll()
        print("ALL PROTOCOL CONTRACTS PASSED")
    }
}
#else
final class ProtocolContractTests: XCTestCase {
    @MainActor
    func testAllProtocolContracts() throws {
        try ProtocolContractChecks.runAll()
    }

    @MainActor
    func testWorkspaceAuthBindingAndNavigationStateMachines() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-ws-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ws = BeanWorkspace(baseDirectory: tmpDir, enableNetworkMonitor: false)
        XCTAssertEqual(ws.authStatus, .ready, "Fresh workspace without Keychain key must default to .ready, never false-alarm .needsBinding")

        func rx(status: UInt8 = 0x01, cmdType: UInt8, cmdId: UInt8, payload: Data) -> DecodedPacket {
            let totalLen = 4 + 1 + 2 + 2 + payload.count + 1
            var out = Data([0x09, 0xFF, 0x00, 0x00, status, cmdType, cmdId])
            out.append(UInt8(totalLen & 0xFF))
            out.append(UInt8((totalLen >> 8) & 0xFF))
            out.append(payload)
            out.append(ProtocolFrame.checksum(out))
            return DecodedPacket(raw: out)
        }

        // 1. Unsolicited / unbind 0B/87 ACK (when isAwaitingBindAck == false) must NOT trap UI in .bindingPendingConfirm
        ws.handleBlePacket(rx(cmdType: 0x0B, cmdId: 0x87, payload: Data([0x00])))
        XCTAssertEqual(ws.authStatus, .ready, "Unbind 0B/87 reply must keep .ready instead of entering .bindingPendingConfirm")

        // 2. Firmware 0xFF rejection on file list (1A/0E) transitions .ready -> .needsBinding
        ws.handleBlePacket(rx(cmdType: 0x1A, cmdId: 0x0E, payload: Data([0xFF])))
        XCTAssertEqual(ws.authStatus, .needsBinding)

        // 3. Rejected 0B/87 bind request keeps .needsBinding so urgent unbind/retry controls remain visible
        ws.isAwaitingBindAck = true
        ws.handleBlePacket(rx(cmdType: 0x0B, cmdId: 0x87, payload: Data([0xFF])))
        XCTAssertEqual(ws.authStatus, .needsBinding)

        // 4. Accepted 0B/87 ACK moves to .bindingPendingConfirm (waiting for physical button press)
        let bindSession = ws.crypto.startBindSession(accountId: String(repeating: "c3", count: 20))
        ws.isAwaitingBindAck = true
        ws.handleBlePacket(rx(cmdType: 0x0B, cmdId: 0x87, payload: Data([0x00])))
        XCTAssertEqual(ws.authStatus, .bindingPendingConfirm)

        // 5. Valid 0B/88 100B+ ECDH confirmation completes binding -> .authenticated & saves 32B key in isolated vault
        let fwPriv = P256.KeyAgreement.PrivateKey()
        let shared = try XCTUnwrap(DeviceCrypto.computeSharedSecret(privateKey: fwPriv, peerPublicUncompressed: bindSession.publicKey))
        var confirmPayload = Data([0x00, 0x41])
        confirmPayload.append(fwPriv.publicKey.x963Representation)
        confirmPayload.append(0x20)
        confirmPayload.append(shared)
        ws.handleBlePacket(rx(cmdType: 0x0B, cmdId: 0x88, payload: confirmPayload))
        XCTAssertEqual(ws.authStatus, .authenticated)

        // 6. Spoofed 0B/88 ECDH shared secret returns to .needsBinding (keeping unbind button visible) and surfaces errorBanner
        _ = ws.crypto.startBindSession(accountId: String(repeating: "d4", count: 20))
        var badConfirm = Data([0x00, 0x41])
        badConfirm.append(fwPriv.publicKey.x963Representation)
        badConfirm.append(0x20)
        badConfirm.append(Data(repeating: 0xEE, count: 32))
        ws.handleBlePacket(rx(cmdType: 0x0B, cmdId: 0x88, payload: badConfirm))
        XCTAssertEqual(ws.authStatus, .needsBinding)
        XCTAssertNotNil(ws.errorBanner)

        // 7. Legacy/non-enforcing <100B 0B/88 short confirmation completes to .authenticated
        ws.handleBlePacket(rx(cmdType: 0x0B, cmdId: 0x88, payload: Data([0x00])))
        XCTAssertEqual(ws.authStatus, .authenticated)

        // 8. Navigating recordings or tabs clears stale errorBanner; rekeyRecording & library deduplication work
        ws.selectedRecordingId = "rec-old"
        XCTAssertNil(ws.errorBanner, "Switching selectedRecordingId must clear stale errorBanner")
        ws.showError("模拟错误")
        ws.selectedTab = .device
        XCTAssertNil(ws.errorBanner, "Switching selectedTab must clear stale errorBanner")

        _ = ws.store.upsert(RecordingItem(id: "rec-old", deviceFileId: 9988, title: "Rekey Target", syncStatus: .synced, cloudRevision: 1), markPendingSync: false)
        ws.deviceFiles = [OfflineFileEntry(fileId: 9988, sizeUnits: 2000, endTime: 1_735_000_010)]
        XCTAssertEqual(ws.deduplicatedAllLibraryCount, 1, "Metadata-only recording overlapping unpulled Bean file must count once in All")
        ws.store.rekeyRecording(from: "rec-old", to: "rec-canonical")
        XCTAssertEqual(ws.selectedRecordingId, "rec-canonical")
    }

    @MainActor
    func testPlaybackGenerationAndCrossRecordingGhostPrevention() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("soundbean-ghost-pb-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ws = BeanWorkspace(baseDirectory: tmpDir, enableNetworkMonitor: false)
        let sampleOgg = ws.store.recordingsDirectory.appendingPathComponent("valid_clip.ogg")
        try OggOpusMuxer.muxPackets([Data([0xF8]), Data([0xF8]), Data([0xF8])]).write(to: sampleOgg)

        let recA = ws.store.upsert(RecordingItem(id: "rec-a", title: "Recording A", durationMs: 5000, syncStatus: .synced, cloudRevision: 1), markPendingSync: false)
        let recB = ws.store.upsert(RecordingItem(id: "rec-b", title: "Recording B", durationMs: 5000, syncStatus: .synced, cloudRevision: 2), markPendingSync: false)
        let recC = ws.store.upsert(RecordingItem(id: "rec-c", title: "Recording C", durationMs: 5000, syncStatus: .synced, cloudRevision: 3), markPendingSync: false)

        var pendingContinuations: [String: [CheckedContinuation<(localURL: URL?, remoteURL: URL?), Error>]] = [:]
        ws.audioResolverOverrideForTesting = { id in
            try await withCheckedThrowingContinuation { cont in
                pendingContinuations[id, default: []].append(cont)
            }
        }

        // 1. User opens A and taps Play (stalls loading); switches to B and taps Play (stalls loading); switches to C without tapping Play.
        ws.selectedRecordingId = recA.id
        ws.requestTogglePlayback(for: recA)
        XCTAssertEqual(ws.loadingPlaybackRecordingId, recA.id)

        ws.selectedRecordingId = recB.id
        XCTAssertNil(ws.loadingPlaybackRecordingId, "Leaving A immediately cancels A's pending load")
        ws.requestTogglePlayback(for: recB)
        XCTAssertEqual(ws.loadingPlaybackRecordingId, recB.id)

        ws.selectedRecordingId = recC.id
        XCTAssertNil(ws.loadingPlaybackRecordingId, "Leaving B for C immediately cancels B's pending load")
        await Task.yield()

        // Both stalled network callbacks for A and B arrive late while user is viewing C -> MUST NOT ghost-play!
        for id in [recA.id, recB.id] {
            for cont in pendingContinuations.removeValue(forKey: id) ?? [] {
                cont.resume(returning: (sampleOgg, nil))
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(ws.playback.activeRecordingId, "Late arrivals from A or B must never start playing while viewing C")
        XCTAssertFalse(ws.playback.isPlaying)

        // 2. Tapping Play on C and tapping Play a second time while loading cancels loading cleanly
        ws.requestTogglePlayback(for: recC)
        XCTAssertEqual(ws.loadingPlaybackRecordingId, recC.id)
        await Task.yield()
        ws.requestTogglePlayback(for: recC)
        XCTAssertNil(ws.loadingPlaybackRecordingId, "Second tap on loading spinner cancels pending playback")
        for cont in pendingContinuations.removeValue(forKey: recC.id) ?? [] {
            cont.resume(returning: (sampleOgg, nil))
        }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(ws.playback.activeRecordingId)

        // 3. Normal tap on C while staying on C loads and plays C, and cloud UUID rekey preserves active playback
        ws.requestTogglePlayback(for: recC)
        await Task.yield()
        for cont in pendingContinuations.removeValue(forKey: recC.id) ?? [] {
            cont.resume(returning: (sampleOgg, nil))
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(ws.playback.activeRecordingId, recC.id)

        ws.store.rekeyRecording(from: recC.id, to: "rec-c-cloud")
        XCTAssertEqual(ws.selectedRecordingId, "rec-c-cloud")
        XCTAssertEqual(ws.playback.activeRecordingId, "rec-c-cloud", "Rekeying active recording must NOT kill ongoing playback")

        // Leaving C to nil (e.g. iOS back button to Library) stops playback immediately
        ws.selectedRecordingId = nil
        XCTAssertNil(ws.playback.activeRecordingId)
        XCTAssertFalse(ws.playback.isPlaying)

        // 4. Remote stream initialSeekMs + skip(+-15s) while buffering preserves playhead offset, and macOS tab switch stops buffering stream
        let recStream = ws.store.upsert(RecordingItem(id: "rec-stream", title: "Remote Stream", durationMs: 1_200_000, syncStatus: .synced, cloudRevision: 4), markPendingSync: false)
        ws.selectedTab = .library
        ws.selectedRecordingId = recStream.id
        ws.requestSeekAndPlay(for: recStream, targetMs: 600_000, autoStart: true)
        await Task.yield()
        for cont in pendingContinuations.removeValue(forKey: recStream.id) ?? [] {
            cont.resume(returning: (nil, URL(string: "https://soundbean.local/media/rec-stream.m4a")!))
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(ws.playback.activeRecordingId, recStream.id)
        XCTAssertTrue(ws.playback.isBuffering, "Unresolved remote AVPlayer starts in isBuffering == true")
        XCTAssertEqual(ws.playback.currentTimeMs, 600_000)

        ws.playback.skip(deltaMs: 15_000)
        XCTAssertEqual(ws.playback.currentTimeMs, 615_000, "+15s skip while buffering must advance from 10:00 to 10:15, never reset to 00:15")
        ws.playback.skip(deltaMs: -30_000)
        XCTAssertEqual(ws.playback.currentTimeMs, 585_000, "-30s skip while buffering must move to 09:45, never reset to 00:00")

        ws.selectedTab = .settings
        XCTAssertNil(ws.playback.activeRecordingId, "Switching away from Library while remote stream is still buffering stops playback")
        XCTAssertFalse(ws.playback.isBuffering)
    }
}
#endif
