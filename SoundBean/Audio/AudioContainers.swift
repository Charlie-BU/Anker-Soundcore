import Foundation

/// Pure-Swift Ogg Opus (`OggS`) muxer and demuxer for D3200 160-byte 20ms @ 48kHz mono frames.
enum OggOpusMuxer {
    static let frameSize = 160
    static let sampleRate: UInt32 = 48_000
    static let samplesPerFrame: UInt64 = 960
    static let streamSerial: UInt32 = 0x4152_4B52 // 'ARKR'

    static func isOgg(_ data: Data) -> Bool {
        data.count >= 4
            && data[data.startIndex] == 0x4F
            && data[data.startIndex + 1] == 0x67
            && data[data.startIndex + 2] == 0x67
            && data[data.startIndex + 3] == 0x53
    }

    static func isCAF(_ data: Data) -> Bool {
        data.count >= 4
            && data[data.startIndex] == 0x63
            && data[data.startIndex + 1] == 0x61
            && data[data.startIndex + 2] == 0x66
            && data[data.startIndex + 3] == 0x66
    }

    static func isWAV(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let s = data.startIndex
        return data[s] == 0x52 && data[s + 1] == 0x49 && data[s + 2] == 0x46 && data[s + 3] == 0x46
            && data[s + 8] == 0x57 && data[s + 9] == 0x41 && data[s + 10] == 0x56 && data[s + 11] == 0x45
    }

    /// Reads up to `maxBytes` from the head of a local file without loading multi-megabyte media into memory.
    static func readFileMagic(at url: URL, maxBytes: Int = 32) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        return try? fh.read(upToCount: maxBytes)
    }

    /// Sniffs actual media container extension from leading magic bytes (`ogg`, `caf`, `wav`, `m4a`, `mp4`, `mp3`, `aac`),
    /// returning `nil` for headerless raw streams (such as D3200 raw 160B `.opus` slices) or unrecognized data.
    static func detectContainerExtension(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        if isOgg(data) { return "ogg" }
        if isCAF(data) { return "caf" }
        if isWAV(data) { return "wav" }

        let s = data.startIndex
        // ISO Base Media File Format (`....ftyp<brand>`) used by Feishu `.m4a` and `.mp4`
        if data.count >= 12,
           data[s + 4] == 0x66, data[s + 5] == 0x74, data[s + 6] == 0x79, data[s + 7] == 0x70 {
            let brand = String(decoding: data[(s + 8)..<(s + 12)], as: UTF8.self).uppercased()
            if brand.hasPrefix("M4A") || brand.hasPrefix("M4B") {
                return "m4a"
            }
            return "mp4"
        }

        // ID3v2-tagged MP3
        if data[s] == 0x49 && data[s + 1] == 0x44 && data[s + 2] == 0x33 {
            return "mp3"
        }

        // Raw ADTS AAC vs MPEG audio frame sync
        if data[s] == 0xFF && (data[s + 1] & 0xF6) == 0xF0 {
            return "aac"
        }
        if data[s] == 0xFF && (data[s + 1] & 0xE0) == 0xE0 {
            return "mp3"
        }
        return nil
    }

    /// Splits concatenated 160-byte D3200 raw Opus frames and strips trailing `0x00` padding per frame.
    static func splitRawD3200Frames(_ raw: Data) -> [Data] {
        guard !raw.isEmpty else { return [] }
        if isOgg(raw) {
            return demuxPackets(raw)
        }
        var packets: [Data] = []
        packets.reserveCapacity(max(1, raw.count / frameSize))
        if raw.count >= frameSize {
            var offset = 0
            while offset + frameSize <= raw.count {
                let slice = raw.subdata(in: (raw.startIndex + offset)..<(raw.startIndex + offset + frameSize))
                packets.append(trimTrailingZeros(slice))
                offset += frameSize
            }
            if offset < raw.count {
                let tail = raw.subdata(in: (raw.startIndex + offset)..<raw.endIndex)
                let trimmed = trimTrailingZeros(tail)
                if !trimmed.isEmpty { packets.append(trimmed) }
            }
        } else {
            packets.append(trimTrailingZeros(raw))
        }
        return packets
    }

    static func trimTrailingZeros(_ frame: Data) -> Data {
        guard !frame.isEmpty else { return frame }
        let bytes = [UInt8](frame)
        if bytes.allSatisfy({ $0 == 0 }) {
            // Replace blank 160B flash slot with 1-byte 20ms CELT FB DTX Opus TOC (960 samples @ 48kHz)
            return Data([0xF8])
        }
        // Preserve RFC 6716 §3.2.5 Code-3 padded packets whose trailing 0x00 bytes are declared in-band
        if bytes.count >= 3 && (bytes[0] & 0x03) == 3 && (bytes[1] & 0x40) != 0 {
            return frame
        }
        var n = bytes.count
        while n > 1 && bytes[n - 1] == 0 {
            n -= 1
        }
        return n == bytes.count ? frame : Data(bytes[0..<n])
    }

    /// Muxes raw 160-byte D3200 frames (or pre-split Opus packets) into a standards-compliant Ogg Opus stream.
    static func muxRawFrames(_ raw: Data) -> Data {
        if isOgg(raw) { return raw }
        return muxPackets(splitRawD3200Frames(raw))
    }

    static func muxPackets(_ packets: [Data]) -> Data {
        guard !packets.isEmpty else { return Data() }
        var out = Data()
        var seq: UInt32 = 0

        out.append(buildPage(
            packets: [opusHead(channels: 1, sampleRate: sampleRate)],
            serial: streamSerial,
            sequence: seq,
            granule: 0,
            bos: true
        ))
        seq += 1

        out.append(buildPage(
            packets: [opusTags(vendor: "SoundBean")],
            serial: streamSerial,
            sequence: seq,
            granule: 0
        ))
        seq += 1

        var granule: UInt64 = 0
        let maxPerPage = 50
        var i = 0
        while i < packets.count {
            var batch: [Data] = []
            var segBudget = 0
            while i < packets.count && batch.count < maxPerPage {
                let pkt = packets[i]
                let neededSegs = (pkt.count / 255) + 1
                if !batch.isEmpty && segBudget + neededSegs > 255 {
                    break
                }
                batch.append(pkt)
                segBudget += neededSegs
                i += 1
            }
            granule &+= samplesPerFrame * UInt64(batch.count)
            let isEOS = i >= packets.count
            out.append(buildPage(
                packets: batch,
                serial: streamSerial,
                sequence: seq,
                granule: granule,
                eos: isEOS
            ))
            seq += 1
        }
        return out
    }

    /// Demuxes audio Opus packets from an `OggS` stream (skipping `OpusHead` and `OpusTags` headers).
    static func demuxPackets(_ ogg: Data) -> [Data] {
        guard isOgg(ogg) else { return [] }
        let bytes = [UInt8](ogg)
        var packets: [Data] = []
        var carry = Data()
        var offset = 0

        while offset + 27 <= bytes.count {
            guard bytes[offset] == 0x4F,
                  bytes[offset + 1] == 0x67,
                  bytes[offset + 2] == 0x67,
                  bytes[offset + 3] == 0x53 else {
                offset += 1
                continue
            }
            let segCount = Int(bytes[offset + 26])
            let tableEnd = offset + 27 + segCount
            guard tableEnd <= bytes.count else { break }
            var bodyOffset = tableEnd

            for s in 0..<segCount {
                let segLen = Int(bytes[offset + 27 + s])
                guard bodyOffset + segLen <= bytes.count else { return packets }
                if segLen > 0 {
                    carry.append(contentsOf: bytes[bodyOffset..<(bodyOffset + segLen)])
                }
                bodyOffset += segLen
                if segLen < 255 {
                    if !isOpusHeaderPacket(carry) && !carry.isEmpty {
                        packets.append(carry)
                    }
                    carry = Data()
                }
            }
            offset = bodyOffset
        }
        if !carry.isEmpty && !isOpusHeaderPacket(carry) {
            packets.append(carry)
        }
        return packets
    }

    private static func isOpusHeaderPacket(_ pkt: Data) -> Bool {
        guard pkt.count >= 8 else { return false }
        let head = String(decoding: pkt.prefix(8), as: UTF8.self)
        return head == "OpusHead" || head == "OpusTags"
    }

    private static func opusHead(channels: UInt8, sampleRate: UInt32) -> Data {
        var b = Data("OpusHead".utf8)
        b.append(1) // version
        b.append(channels)
        b.append(Data.u16LE(3840)) // pre-skip (80ms @ 48kHz)
        b.append(Data.u32LE(sampleRate))
        b.append(Data.u16LE(0)) // output gain
        b.append(0) // channel mapping family
        return b
    }

    private static func opusTags(vendor: String) -> Data {
        var b = Data("OpusTags".utf8)
        let vendorBytes = Data(vendor.utf8)
        b.append(Data.u32LE(UInt32(vendorBytes.count)))
        b.append(vendorBytes)
        b.append(Data.u32LE(0))
        return b
    }

    private static func u64LE(_ v: UInt64) -> Data {
        var out = Data(capacity: 8)
        for shift in stride(from: 0, to: 64, by: 8) {
            out.append(UInt8((v >> shift) & 0xFF))
        }
        return out
    }

    private static func buildPage(
        packets: [Data],
        serial: UInt32,
        sequence: UInt32,
        granule: UInt64,
        bos: Bool = false,
        eos: Bool = false,
        continued: Bool = false
    ) -> Data {
        var segs: [UInt8] = []
        var body = Data()
        for pkt in packets {
            body.append(pkt)
            var n = pkt.count
            while n >= 255 {
                segs.append(255)
                n -= 255
            }
            segs.append(UInt8(n))
        }

        var headerType: UInt8 = 0
        if continued { headerType |= 0x01 }
        if bos { headerType |= 0x02 }
        if eos { headerType |= 0x04 }

        var page = Data(capacity: 27 + segs.count + body.count)
        page.append(contentsOf: "OggS".utf8)
        page.append(0) // version
        page.append(headerType)
        page.append(u64LE(granule))
        page.append(Data.u32LE(serial))
        page.append(Data.u32LE(sequence))
        page.append(contentsOf: [0, 0, 0, 0]) // CRC placeholder at 22..<26
        page.append(UInt8(segs.count & 0xFF))
        page.append(contentsOf: segs)
        page.append(body)

        let crc = oggCRC32(page)
        page[22] = UInt8(crc & 0xFF)
        page[23] = UInt8((crc >> 8) & 0xFF)
        page[24] = UInt8((crc >> 16) & 0xFF)
        page[25] = UInt8((crc >> 24) & 0xFF)
        return page
    }

    private static let oggCrcTable: [UInt32] = {
        (0..<256).map { i in
            var r = UInt32(i) << 24
            for _ in 0..<8 {
                if (r & 0x8000_0000) != 0 {
                    r = (r << 1) ^ 0x04C1_1DB7
                } else {
                    r <<= 1
                }
            }
            return r
        }
    }()

    /// Non-reflected Ogg CRC-32 (`0x04C11DB7`, init 0).
    static func oggCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data {
            let idx = Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)
            crc = (crc << 8) ^ oggCrcTable[idx]
        }
        return crc
    }
}
