import AVFoundation
import Foundation

/// Computes normalized `[0.0 ... 1.0]` RMS waveform bars from `.opus`, `.ogg`, `.caf`, `.wav`, or `.m4a`
/// and caches them as a tiny sidecar `.wave.json` next to the audio file.
enum WaveformAnalyzer {
    static let defaultBucketCount = 96

    static func analyze(url: URL, bucketCount: Int = defaultBucketCount) -> [Float] {
        guard bucketCount > 0 else { return [] }
        let cacheURL = url.appendingPathExtension("wave.json")
        let srcDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let cacheDate = (try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if cacheDate >= srcDate,
           let cachedData = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode([Float].self, from: cachedData),
           cached.count == bucketCount {
            return cached
        }

        let samples = extractMonoFloatSamples(from: url)
        let bars = bucketize(samples: samples, count: bucketCount)
        if !samples.isEmpty && !bars.isEmpty, let encoded = try? JSONEncoder().encode(bars) {
            try? encoded.write(to: cacheURL, options: .atomic)
        }
        return bars
    }

    static func bucketize(samples: [Float], count: Int) -> [Float] {
        guard count > 0 else { return [] }
        guard !samples.isEmpty else {
            return Array(repeating: 0.08, count: count)
        }
        var rmsValues = [Float](repeating: 0, count: count)
        var peak: Float = 0.001

        for bucket in 0..<count {
            let start = (bucket * samples.count) / count
            let end = max(start + 1, min(samples.count, ((bucket + 1) * samples.count) / count))
            var sumSq: Float = 0
            let step = max(1, (end - start) / 256)
            var n = 0
            var idx = start
            while idx < end {
                let s = samples[idx]
                sumSq += s * s
                n += 1
                idx += step
            }
            let rms = n > 0 ? sqrt(sumSq / Float(n)) : 0
            rmsValues[bucket] = rms
            if rms > peak { peak = rms }
        }

        return rmsValues.map { min(1.0, max(0.08, $0 / peak)) }
    }

    private static func extractMonoFloatSamples(from sourceURL: URL) -> [Float] {
        if let playableURL = try? OpusCodec.ensurePlayableURL(for: sourceURL),
           let file = try? AVAudioFile(forReading: playableURL) {
            let totalFrames = Int(file.length)
            let readFmt = file.processingFormat
            guard totalFrames > 0, readFmt.channelCount >= 1 else { return [] }

            var collected: [Float] = []
            let chunkSize: AVAudioFrameCount = 16_384
            let decimate = max(1, totalFrames / 48_000) // cap retained samples to ~48k floats
            collected.reserveCapacity(min(totalFrames, 50_000))

            guard let buffer = AVAudioPCMBuffer(pcmFormat: readFmt, frameCapacity: chunkSize) else {
                return []
            }
            while file.framePosition < file.length {
                do {
                    try file.read(into: buffer)
                    let n = Int(buffer.frameLength)
                    if n == 0 { break }
                    if let ch = buffer.floatChannelData?[0] {
                        var i = 0
                        while i < n {
                            collected.append(ch[i])
                            i += decimate
                        }
                    }
                } catch {
                    break
                }
            }
            if !collected.isEmpty { return collected }
        }

        // Fallback: decode raw D3200 `.opus` or `OggS` Opus directly via OpusCodec (never slurp `.mp4` or non-Opus files into RAM)
        let ext = sourceURL.pathExtension.lowercased()
        let fileBytes = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if fileBytes > 0 && fileBytes <= 64 * 1024 * 1024,
           let head = OggOpusMuxer.readFileMagic(at: sourceURL),
           (OggOpusMuxer.isOgg(head) || (ext == "opus" && OggOpusMuxer.detectContainerExtension(head) == nil)),
           let raw = try? Data(contentsOf: sourceURL),
           let pcm16 = try? OpusCodec.decodeToPCM16(raw, sampleRate: 16_000),
           pcm16.count >= 2 {
            let count = pcm16.count / 2
            let step = max(1, count / 48_000)
            var out: [Float] = []
            out.reserveCapacity(count / step + 1)
            pcm16.withUnsafeBytes { rawPtr in
                let ints = rawPtr.bindMemory(to: Int16.self)
                var i = 0
                while i < ints.count {
                    out.append(Float(Int16(littleEndian: ints[i])) / 32768.0)
                    i += step
                }
            }
            return out
        }
        return []
    }
}
