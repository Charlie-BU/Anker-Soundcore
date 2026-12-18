import AVFoundation
import CoreMedia
import Foundation
import Speech
import Translation

enum AppleAssetStatus: String, Sendable, Equatable {
    case ready
    case needsDownload
    case unsupported
}

struct AppleSpeechCapabilities: Sendable, Equatable {
    var supported: Bool = false
    var speechStatus: AppleAssetStatus = .unsupported
    var translationStatus: AppleAssetStatus = .unsupported
    var speechLanguages: [LanguageOption] = LanguageOption.commonPresets
}

enum AppleSpeechError: LocalizedError {
    case unsupportedOS
    case languageUnsupported(String)
    case resourcesMissing(String)
    case audioInvalid
    case busy

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "当前系统版本暂不支持 iOS 26 / macOS 26 离线 SpeechAnalyzer，请切换 Soniox 或 MOSS。"
        case .languageUnsupported(let lang):
            return "Apple 端侧语音不支持语言「\(lang)」。"
        case .resourcesMissing(let lang):
            return "尚未下载「\(lang)」离线语音/翻译语言包，请在设置中点击下载。"
        case .audioInvalid:
            return "无法读取音频文件进行端侧转写。"
        case .busy:
            return "另一个端侧语音任务正在运行中。"
        }
    }
}

/// Pure volatile/final range accumulator matching `AppleSpeechTranscript` contract.
struct AppleSpeechAccumulator: Sendable {
    struct RangeEntry: Sendable {
        let startSec: Double
        let endSec: Double
        let text: String
        let isFinal: Bool
    }

    private(set) var entries: [RangeEntry] = []

    mutating func apply(text: String, startSec: Double, endSec: Double, isFinal: Bool) -> Bool {
        guard startSec.isFinite, endSec.isFinite, endSec >= startSec else { return false }
        if entries.contains(where: { $0.isFinal && $0.startSec == startSec && $0.endSec == endSec }) {
            return false
        }
        entries.removeAll { !$0.isFinal && ($0.startSec == startSec || ($0.startSec < endSec && startSec < $0.endSec)) }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            entries.append(RangeEntry(startSec: startSec, endSec: endSec, text: cleaned, isFinal: isFinal))
            entries.sort { $0.startSec < $1.startSec }
        }
        return isFinal && !cleaned.isEmpty
    }

    var fullText: String {
        entries.map(\.text).joined(separator: "\n")
    }

    var transcriptSegments: [TranscriptSegment] {
        entries.map {
            TranscriptSegment(
                startMs: max(0, Int(($0.startSec * 1000).rounded())),
                endMs: max(0, Int(($0.endSec * 1000).rounded())),
                speaker: nil,
                text: $0.text
            )
        }
    }
}

/// Retains a single `AVAudioConverter` across short BLE PCM16 packets so resampling phase survives packet boundaries.
final class AppleLivePCMConverter {
    let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
    let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private var trailingByte: UInt8?

    init(outputFormat: AVAudioFormat) throws {
        self.outputFormat = outputFormat
        guard let conv = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw AppleSpeechError.audioInvalid
        }
        self.converter = conv
    }

    func convert(_ data: Data, emit: (AVAudioPCMBuffer) throws -> Void) throws {
        var bytes = data
        if let trailingByte {
            bytes.insert(trailingByte, at: bytes.startIndex)
            self.trailingByte = nil
        }
        if !bytes.count.isMultiple(of: 2) {
            trailingByte = bytes.removeLast()
        }
        guard !bytes.isEmpty else { return }
        let frames = AVAudioFrameCount(bytes.count / 2)
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frames),
              let samples = input.int16ChannelData?[0] else {
            throw AppleSpeechError.audioInvalid
        }
        input.frameLength = frames
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                memcpy(samples, base, bytes.count)
            }
        }
        try runConvert(input: input, ending: false, emit: emit)
    }

    func finish(emit: (AVAudioPCMBuffer) throws -> Void) throws {
        trailingByte = nil
        try runConvert(input: nil, ending: true, emit: emit)
    }

    private func runConvert(input: AVAudioPCMBuffer?, ending: Bool, emit: (AVAudioPCMBuffer) throws -> Void) throws {
        let cap = AVAudioFrameCount(max(1024, ceil(Double(input?.frameLength ?? 0) * outputFormat.sampleRate / inputFormat.sampleRate) + 64))
        var supplied = false
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: cap) else {
                throw AppleSpeechError.audioInvalid
            }
            var err: NSError?
            let st = converter.convert(to: output, error: &err) { _, inStatus in
                if !supplied, let input {
                    supplied = true
                    inStatus.pointee = .haveData
                    return input
                }
                inStatus.pointee = ending ? .endOfStream : .noDataNow
                return nil
            }
            if let err { throw err }
            if st == .error { throw AppleSpeechError.audioInvalid }
            if output.frameLength > 0 { try emit(output) }
            if st != .haveData { break }
        }
    }
}

/// Dual-platform (iOS 26 + macOS 26) on-device `SpeechAnalyzer` + `TranslationSession` engine.
@MainActor
final class AppleSpeechEngine {
    var onLiveSnapshot: ((LiveSpeechSnapshot) -> Void)?

    private var activeStopHandler: (() async -> CompletedSpeechResult?)?
    private var activeFeedHandler: ((Data) throws -> Void)?

    static var isSupportedOnCurrentOS: Bool {
        if #available(iOS 26.0, macOS 26.0, *) {
            return true
        }
        return false
    }

    func inspectCapabilities(sourceLanguage: String, targetLanguage: String?) async -> AppleSpeechCapabilities {
        guard #available(iOS 26.0, macOS 26.0, *) else {
            return AppleSpeechCapabilities(supported: false)
        }
        return await AppleSpeechModernImpl.capabilities(source: sourceLanguage, target: targetLanguage)
    }

    func downloadSpeechAssets(sourceLanguage: String) async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else {
            throw AppleSpeechError.unsupportedOS
        }
        try await AppleSpeechModernImpl.prepareSpeechAssets(source: sourceLanguage)
    }

    func transcribeAudioFile(url: URL, sourceLanguage: String) async throws -> CompletedSpeechResult {
        guard #available(iOS 26.0, macOS 26.0, *) else {
            throw AppleSpeechError.unsupportedOS
        }
        let playableURL = try OpusCodec.ensurePlayableURL(for: url)
        return try await AppleSpeechModernImpl.transcribeFile(url: playableURL, source: sourceLanguage)
    }

    func translateText(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        guard #available(iOS 26.0, macOS 26.0, *) else {
            throw AppleSpeechError.unsupportedOS
        }
        return try await AppleSpeechModernImpl.translate(text: text, source: sourceLanguage, target: targetLanguage)
    }

    func startLiveStream(sourceLanguage: String, targetLanguage: String?) async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else {
            throw AppleSpeechError.unsupportedOS
        }
        if let stop = activeStopHandler {
            _ = await stop()
        }
        let session = try await AppleSpeechModernImpl.startLive(
            source: sourceLanguage,
            target: targetLanguage,
            onUpdate: { [weak self] snap in
                self?.onLiveSnapshot?(snap)
            }
        )
        activeFeedHandler = { pcm16 in
            try session.appendPCM16(pcm16)
        }
        activeStopHandler = {
            await session.finish()
        }
    }

    func appendLivePCM16(_ pcm16: Data) {
        try? activeFeedHandler?(pcm16)
    }

    func finishLiveStream() async -> CompletedSpeechResult? {
        let stop = activeStopHandler
        activeStopHandler = nil
        activeFeedHandler = nil
        return await stop?()
    }
}

@available(iOS 26.0, macOS 26.0, *)
@MainActor
private enum AppleSpeechModernImpl {
    static func resolveModule(source: String, live: Bool, requireInstalled: Bool) async throws -> any SpeechModule {
        let locale = Locale(identifier: source)
        if SpeechTranscriber.isAvailable,
           let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            if requireInstalled, !(await SpeechTranscriber.installedLocales.contains(supported)) {
                throw AppleSpeechError.resourcesMissing(source)
            }
            return SpeechTranscriber(
                locale: supported,
                transcriptionOptions: [],
                reportingOptions: live ? [.volatileResults] : [],
                attributeOptions: [.audioTimeRange]
            )
        }
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AppleSpeechError.languageUnsupported(source)
        }
        if requireInstalled, !(await DictationTranscriber.installedLocales.contains(supported)) {
            throw AppleSpeechError.resourcesMissing(source)
        }
        return DictationTranscriber(
            locale: supported,
            contentHints: [.farField],
            transcriptionOptions: [.punctuation],
            reportingOptions: live ? [.volatileResults, .frequentFinalization] : [],
            attributeOptions: [.audioTimeRange]
        )
    }

    static func speechStatus(_ source: String) async -> AppleAssetStatus {
        do {
            _ = try await resolveModule(source: source, live: false, requireInstalled: true)
            return .ready
        } catch AppleSpeechError.resourcesMissing {
            return .needsDownload
        } catch {
            return .unsupported
        }
    }

    static func translationStatus(source: String, target: String?) async -> AppleAssetStatus {
        guard let target, !target.isEmpty else { return .ready }
        if Locale.Language(identifier: source) == Locale.Language(identifier: target) {
            return .ready
        }
        switch await LanguageAvailability().status(
            from: Locale.Language(identifier: source),
            to: Locale.Language(identifier: target)
        ) {
        case .installed: return .ready
        case .supported: return .needsDownload
        default: return .unsupported
        }
    }

    static func capabilities(source: String, target: String?) async -> AppleSpeechCapabilities {
        let speechLocales = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocales : []
        let dictationLocales = await DictationTranscriber.supportedLocales
        let merged = Array(Set(speechLocales + dictationLocales)).sorted { $0.identifier < $1.identifier }
        let options: [LanguageOption] = merged.isEmpty
            ? LanguageOption.commonPresets
            : merged.map { loc in
                let code = loc.identifier.replacingOccurrences(of: "_", with: "-")
                let name = Locale.current.localizedString(forIdentifier: loc.identifier) ?? code
                return LanguageOption(code: code, name: name)
            }

        return AppleSpeechCapabilities(
            supported: !merged.isEmpty,
            speechStatus: await speechStatus(source),
            translationStatus: await translationStatus(source: source, target: target),
            speechLanguages: options
        )
    }

    static func prepareSpeechAssets(source: String) async throws {
        let module = try await resolveModule(source: source, live: false, requireInstalled: false)
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await req.downloadAndInstall()
        }
    }

    static func translate(text: String, source: String, target: String) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if Locale.Language(identifier: source) == Locale.Language(identifier: target) {
            return trimmed
        }
        let status = await translationStatus(source: source, target: target)
        guard status == .ready else {
            throw status == .needsDownload
                ? AppleSpeechError.resourcesMissing("\(source) → \(target)")
                : AppleSpeechError.languageUnsupported(target)
        }
        let session = TranslationSession(
            installedSource: Locale.Language(identifier: source),
            target: Locale.Language(identifier: target)
        )
        var out: [String] = []
        for chunk in SpeechTextNormalizer.translationChunks(trimmed) {
            try Task.checkCancellation()
            let resp = try await session.translate(chunk)
            out.append(resp.targetText)
        }
        return out.joined(separator: "\n\n")
    }

    static func transcribeFile(url: URL, source: String) async throws -> CompletedSpeechResult {
        let module = try await resolveModule(source: source, live: false, requireInstalled: true)
        guard let audioFile = try? AVAudioFile(forReading: url) else {
            throw AppleSpeechError.audioInvalid
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        let collector = Task { @MainActor () throws -> AppleSpeechAccumulator in
            var acc = AppleSpeechAccumulator()
            try await iterateResults(module) { text, range, isFinal in
                if isFinal {
                    _ = acc.apply(
                        text: text,
                        startSec: range.start.seconds,
                        endSec: CMTimeRangeGetEnd(range).seconds,
                        isFinal: true
                    )
                }
            }
            return acc
        }

        do {
            try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
            let acc = try await collector.value
            let durMs = Int((Double(audioFile.length) / max(1, audioFile.processingFormat.sampleRate)) * 1000)
            return CompletedSpeechResult(
                text: acc.fullText,
                segments: acc.transcriptSegments,
                durationMs: durMs,
                language: source
            )
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    static func iterateResults(
        _ module: any SpeechModule,
        receive: (String, CMTimeRange, Bool) -> Void
    ) async throws {
        if let st = module as? SpeechTranscriber {
            for try await res in st.results {
                try Task.checkCancellation()
                receive(String(res.text.characters), res.range, res.isFinal)
            }
        } else if let dt = module as? DictationTranscriber {
            for try await res in dt.results {
                try Task.checkCancellation()
                receive(String(res.text.characters), res.range, res.isFinal)
            }
        }
    }

    static func startLive(
        source: String,
        target: String?,
        onUpdate: @escaping @MainActor (LiveSpeechSnapshot) -> Void
    ) async throws -> LiveSession {
        let module = try await resolveModule(source: source, live: true, requireInstalled: true)
        let session = LiveSession(module: module, source: source, target: target, onUpdate: onUpdate)
        try await session.start()
        return session
    }

    @MainActor
    final class LiveSession {
        private let module: any SpeechModule
        private let source: String
        private let target: String?
        private let onUpdate: @MainActor (LiveSpeechSnapshot) -> Void
        private let analyzer: SpeechAnalyzer

        private var converter: AppleLivePCMConverter?
        private var continuation: AsyncStream<AnalyzerInput>.Continuation?
        private var resultsTask: Task<Void, Error>?
        private var analysisTask: Task<Void, Error>?
        private var translationTask: Task<Void, Never>?
        private var accumulator = AppleSpeechAccumulator()
        private var turns: [ConversationTurn] = []
        private var translationQueue: [String] = []
        private var inputFrames: Int64 = 0
        private var inputRate: Double = 16_000
        private var acceptingInput = true
        private var closed = false

        init(
            module: any SpeechModule,
            source: String,
            target: String?,
            onUpdate: @escaping @MainActor (LiveSpeechSnapshot) -> Void
        ) {
            self.module = module
            self.source = source
            self.target = target
            self.onUpdate = onUpdate
            self.analyzer = SpeechAnalyzer(modules: [module])
        }

        func start() async throws {
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                throw AppleSpeechError.audioInvalid
            }
            converter = try AppleLivePCMConverter(outputFormat: format)
            inputRate = format.sampleRate

            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(60))
            continuation = cont

            resultsTask = Task { @MainActor [weak self, module] in
                try await AppleSpeechModernImpl.iterateResults(module) { text, range, isFinal in
                    self?.handleResult(text: text, range: range, isFinal: isFinal)
                }
            }
            try await analyzer.prepareToAnalyze(in: format)
            analysisTask = Task { @MainActor [analyzer] in
                try await analyzer.start(inputSequence: stream)
            }
            emitSnapshot()
        }

        func appendPCM16(_ pcm16: Data) throws {
            guard acceptingInput, !closed, let converter else { return }
            for offset in stride(from: 0, to: pcm16.count, by: 3200) {
                let slice = pcm16.subdata(in: offset..<min(offset + 3200, pcm16.count))
                try converter.convert(slice) { buf in
                    enqueueBuffer(buf)
                }
            }
        }

        private func enqueueBuffer(_ buffer: AVAudioPCMBuffer) {
            guard let continuation else { return }
            let time = CMTime(value: inputFrames, timescale: CMTimeScale(inputRate))
            if case .enqueued = continuation.yield(AnalyzerInput(buffer: buffer, bufferStartTime: time)) {
                inputFrames += Int64(buffer.frameLength)
            }
        }

        private func handleResult(text: String, range: CMTimeRange, isFinal: Bool) {
            guard !closed else { return }
            let addedFinal = accumulator.apply(
                text: text,
                startSec: range.start.seconds,
                endSec: CMTimeRangeGetEnd(range).seconds,
                isFinal: isFinal
            )
            if addedFinal, let target, !target.isEmpty,
               Locale.Language(identifier: source) != Locale.Language(identifier: target) {
                translationQueue.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
                drainTranslations()
            }
            emitSnapshot()
        }

        private func drainTranslations() {
            guard translationTask == nil, let target else { return }
            translationTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.translationTask = nil }
                while !self.translationQueue.isEmpty && !self.closed {
                    let srcText = self.translationQueue.removeFirst()
                    guard !srcText.isEmpty else { continue }
                    if let translated = try? await AppleSpeechModernImpl.translate(text: srcText, source: self.source, target: target) {
                        self.turns.append(
                            ConversationTurn(
                                sourceLanguage: self.source,
                                targetLanguage: target,
                                sourceText: srcText,
                                translatedText: translated,
                                isFinal: true
                            )
                        )
                        self.emitSnapshot()
                    }
                }
            }
        }

        private func emitSnapshot() {
            let translatedJoined = turns.map(\.translatedText).joined(separator: "\n")
            onUpdate(
                LiveSpeechSnapshot(
                    isActive: !closed,
                    transcriptText: accumulator.fullText,
                    segments: accumulator.transcriptSegments,
                    translatedText: translatedJoined,
                    conversationTurns: turns
                )
            )
        }

        func finish() async -> CompletedSpeechResult? {
            guard !closed else { return nil }
            acceptingInput = false
            try? converter?.finish { enqueueBuffer($0) }
            continuation?.finish()
            continuation = nil
            _ = try? await analysisTask?.value
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            _ = try? await resultsTask?.value
            await translationTask?.value
            closed = true
            emitSnapshot()
            let durMs = Int((Double(inputFrames) / max(1, inputRate)) * 1000)
            return CompletedSpeechResult(
                text: accumulator.fullText,
                segments: accumulator.transcriptSegments,
                durationMs: durMs,
                language: source
            )
        }
    }
}
