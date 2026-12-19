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

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "当前系统版本暂不支持 iOS 26 / macOS 26 离线语音识别，请连接飞书妙记生成逐字稿。"
        case .languageUnsupported(let lang):
            return "Apple 端侧语音不支持语言「\(lang)」。"
        case .resourcesMissing(let lang):
            return "尚未下载「\(lang)」离线语音/翻译语言包，请在设置中点击下载。"
        case .audioInvalid:
            return "无法读取音频文件进行端侧转写。"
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

/// Dual-platform (iOS 26 + macOS 26) on-device fallback `SpeechAnalyzer` + `TranslationSession` engine.
@MainActor
final class AppleSpeechEngine {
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
}

@available(iOS 26.0, macOS 26.0, *)
@MainActor
private enum AppleSpeechModernImpl {
    static func resolveModule(source: String, requireInstalled: Bool) async throws -> any SpeechModule {
        let locale = Locale(identifier: source)
        if SpeechTranscriber.isAvailable,
           let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            if requireInstalled, !(await SpeechTranscriber.installedLocales.contains(supported)) {
                throw AppleSpeechError.resourcesMissing(source)
            }
            return SpeechTranscriber(
                locale: supported,
                transcriptionOptions: [],
                reportingOptions: [],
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
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
    }

    static func speechStatus(_ source: String) async -> AppleAssetStatus {
        do {
            _ = try await resolveModule(source: source, requireInstalled: true)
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
        let module = try await resolveModule(source: source, requireInstalled: false)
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
        let module = try await resolveModule(source: source, requireInstalled: true)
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
}
