import AVFoundation
import AudioToolbox
import Foundation

enum OpusCodecError: LocalizedError {
    case formatUnavailable
    case emptyInput
    case unsupportedContainer
    case cafCreateFailed(OSStatus)
    case cafWriteFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .formatUnavailable: return "无法初始化系统 Opus 音频编解码器"
        case .emptyInput: return "音频数据为空"
        case .unsupportedContainer: return "音频文件格式损坏或非有效 Opus 容器，请清除缓存后重新同步"
        case .cafCreateFailed(let st): return "创建 CAF 音频容器失败（\(st)）"
        case .cafWriteFailed(let st): return "写入 CAF 音频帧失败（\(st)）"
        }
    }
}

/// Zero-dependency Apple AudioToolbox / AVFAudio Opus codec & `.caf` container bridge.
enum OpusCodec {
    static func opusStreamDescription() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 960,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
    }

    /// Writes Opus packets directly into a Core Audio Format (`.caf`) container without re-encoding.
    /// Playable natively by `AVAudioPlayer`, `AVPlayer`, and `AVAudioFile` / `SpeechAnalyzer` on iOS & macOS.
    static func writePlayableCAF(packets: [Data], to destinationURL: URL) throws {
        let valid = packets.filter { !$0.isEmpty }
        guard !valid.isEmpty else { throw OpusCodecError.emptyInput }

        var asbd = opusStreamDescription()
        var audioFile: AudioFileID?
        let createStatus = AudioFileCreateWithURL(
            destinationURL as CFURL,
            kAudioFileCAFType,
            &asbd,
            .eraseFile,
            &audioFile
        )
        guard createStatus == noErr, let af = audioFile else {
            throw OpusCodecError.cafCreateFailed(createStatus)
        }
        defer { AudioFileClose(af) }

        var combined = Data()
        var descriptions: [AudioStreamPacketDescription] = []
        descriptions.reserveCapacity(valid.count)

        for pkt in valid {
            descriptions.append(
                AudioStreamPacketDescription(
                    mStartOffset: Int64(combined.count),
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(pkt.count)
                )
            )
            combined.append(pkt)
        }

        let byteCount = UInt32(combined.count)
        var packetCount = UInt32(descriptions.count)
        let writeStatus = combined.withUnsafeBytes { rawPtr in
            descriptions.withUnsafeMutableBufferPointer { descBuf in
                AudioFileWritePackets(
                    af,
                    false,
                    byteCount,
                    descBuf.baseAddress,
                    0,
                    &packetCount,
                    rawPtr.baseAddress!
                )
            }
        }
        guard writeStatus == noErr else {
            throw OpusCodecError.cafWriteFailed(writeStatus)
        }
    }

    private static let nativeAppleAudioExtensions: Set<String> = ["caf", "wav", "m4a", "mp3", "mp4", "aac"]

    /// Ensures a playable local audio file URL for `AVAudioPlayer` / `SpeechAnalyzer`.
    /// - Natively playable Apple containers (`.m4a`, `.mp4`, `.mp3`, `.aac`, `.wav`, `.caf`) are returned directly by magic header
    ///   (and rescued to their true extension if previously misnamed as `.ogg`, preventing static noise!).
    /// - Valid `OggS` Opus streams and raw D3200 `.opus` streams are wrapped into a cached zero-reencode `.caf` sibling.
    static func ensurePlayableURL(for sourceURL: URL) throws -> URL {
        let ext = sourceURL.pathExtension.lowercased()
        guard let head = OggOpusMuxer.readFileMagic(at: sourceURL), !head.isEmpty else {
            throw OpusCodecError.emptyInput
        }
        let magicExt = OggOpusMuxer.detectContainerExtension(head)

        if let magicExt, nativeAppleAudioExtensions.contains(magicExt) {
            if ext == magicExt {
                return sourceURL
            }
            // Rescue a native container (e.g. Feishu `.m4a`/`.mp4`) that was saved under `.ogg`, and purge any poisoned `.caf`.
            let stem = sourceURL.deletingPathExtension()
            if magicExt != "caf" {
                try? FileManager.default.removeItem(at: stem.appendingPathExtension("caf"))
            }
            let targetURL = stem.appendingPathExtension(magicExt)
            if !FileManager.default.fileExists(atPath: targetURL.path) {
                try FileManager.default.copyItem(at: sourceURL, to: targetURL)
            }
            return targetURL
        }

        if nativeAppleAudioExtensions.contains(ext) && magicExt == nil {
            return sourceURL
        }

        let cafURL = sourceURL.deletingPathExtension().appendingPathExtension("caf")
        if magicExt == "ogg" || ext == "opus" {
            if FileManager.default.fileExists(atPath: cafURL.path) {
                let srcDate = (try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let cafValues = try? cafURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if let cafDate = cafValues?.contentModificationDate,
                   let cafSize = cafValues?.fileSize,
                   cafDate >= srcDate && cafSize > 64 {
                    return cafURL
                }
            }
            let raw = try Data(contentsOf: sourceURL)
            guard !raw.isEmpty else { throw OpusCodecError.emptyInput }
            let packets: [Data]
            if OggOpusMuxer.isOgg(raw) {
                packets = OggOpusMuxer.demuxPackets(raw)
            } else if ext == "opus" {
                packets = OggOpusMuxer.splitRawD3200Frames(raw)
            } else {
                throw OpusCodecError.unsupportedContainer
            }
            try writePlayableCAF(packets: packets, to: cafURL)
            return cafURL
        }

        throw OpusCodecError.unsupportedContainer
    }

    /// Ensures a canonical `.ogg` (`OggS`) sibling exists for D3200 raw `.opus` cloud upload.
    /// Native containers (`.m4a`, `.mp4`, `.wav`, `.caf`, `.mp3`, `.aac`) are returned untouched.
    static func ensureOggURL(for sourceURL: URL) throws -> URL {
        guard let head = OggOpusMuxer.readFileMagic(at: sourceURL), !head.isEmpty else {
            throw OpusCodecError.emptyInput
        }
        if let magicExt = OggOpusMuxer.detectContainerExtension(head) {
            if magicExt == "ogg" || nativeAppleAudioExtensions.contains(magicExt) {
                return sourceURL
            }
        }
        guard sourceURL.pathExtension.lowercased() == "opus" else {
            throw OpusCodecError.unsupportedContainer
        }
        let raw = try Data(contentsOf: sourceURL)
        let oggURL = sourceURL.deletingPathExtension().appendingPathExtension("ogg")
        let muxed = OggOpusMuxer.muxRawFrames(raw)
        try muxed.write(to: oggURL, options: .atomic)
        return oggURL
    }

    /// Decodes Opus packets (or raw D3200 `.opus` / `.ogg` bytes) to 16-bit signed mono PCM (`pcm_s16le`).
    static func decodeToPCM16(_ sourceData: Data, sampleRate: Double = 16_000) throws -> Data {
        if OggOpusMuxer.isOgg(sourceData) {
            return try decodePacketsToPCM16(OggOpusMuxer.demuxPackets(sourceData), sampleRate: sampleRate)
        }
        if OggOpusMuxer.detectContainerExtension(sourceData) != nil {
            throw OpusCodecError.unsupportedContainer
        }
        return try decodePacketsToPCM16(OggOpusMuxer.splitRawD3200Frames(sourceData), sampleRate: sampleRate)
    }

    static func decodePacketsToPCM16(_ packets: [Data], sampleRate: Double = 16_000) throws -> Data {
        let valid = packets.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return Data() }
        let decoder = try StreamingOpusDecoder(targetSampleRate: sampleRate)
        var out = Data(capacity: valid.count * Int(sampleRate * 0.02) * 2)
        for pkt in valid {
            if let pcm = decoder.decodeFrame(pkt) {
                out.append(pcm)
            }
        }
        return out
    }
}

/// Stateful per-stream Opus -> 16-bit PCM mono decoder for D3200 48kHz Opus packets.
final class StreamingOpusDecoder {
    private let opusFormat: AVAudioFormat
    private let pcmFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init(targetSampleRate: Double = 16_000) throws {
        var asbd = OpusCodec.opusStreamDescription()
        guard let inFmt = AVAudioFormat(streamDescription: &asbd),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: targetSampleRate, channels: 1, interleaved: true),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw OpusCodecError.formatUnavailable
        }
        self.opusFormat = inFmt
        self.pcmFormat = outFmt
        self.converter = conv
    }

    func decodeFrame(_ opusPacket: Data) -> Data? {
        guard !opusPacket.isEmpty else { return nil }

        let capacity = AVAudioFrameCount(max(320, Int(pcmFormat.sampleRate * 0.04)))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: capacity) else {
            return nil
        }

        var supplied = false
        var error: NSError?
        _ = converter.convert(to: outBuf, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            let comp = AVAudioCompressedBuffer(
                format: self.opusFormat,
                packetCapacity: 1,
                maximumPacketSize: max(opusPacket.count, 16)
            )
            opusPacket.copyBytes(to: comp.data.assumingMemoryBound(to: UInt8.self), count: opusPacket.count)
            comp.byteLength = UInt32(opusPacket.count)
            comp.packetCount = 1
            comp.packetDescriptions?[0] = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(opusPacket.count)
            )
            status.pointee = .haveData
            return comp
        }

        let frames = Int(outBuf.frameLength)
        guard frames > 0, let channelPtr = outBuf.int16ChannelData?[0] else { return nil }
        return Data(bytes: channelPtr, count: frames * MemoryLayout<Int16>.size)
    }
}
