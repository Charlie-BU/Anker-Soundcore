import Foundation

struct LanguageOption: Sendable, Equatable, Identifiable {
    let code: String
    let name: String
    var id: String { code }

    static let commonPresets: [LanguageOption] = [
        LanguageOption(code: "zh-CN", name: "中文 · 普通话"),
        LanguageOption(code: "en-US", name: "English (US)"),
        LanguageOption(code: "ja-JP", name: "日本語"),
        LanguageOption(code: "ko-KR", name: "한국어"),
        LanguageOption(code: "yue-CN", name: "中文 · 粤语"),
        LanguageOption(code: "fr-FR", name: "Français"),
        LanguageOption(code: "de-DE", name: "Deutsch"),
        LanguageOption(code: "es-ES", name: "Español"),
    ]
}

struct CompletedSpeechResult: Sendable, Equatable {
    var text: String
    var segments: [TranscriptSegment]
    var durationMs: Int?
    var language: String?
}

enum SpeechTextNormalizer {
    /// Splits long text at paragraph/sentence/word boundaries without breaking Unicode grapheme clusters.
    static func translationChunks(_ text: String, limit: Int = 2400) -> [String] {
        guard limit > 0 else { return [] }
        var remaining = text[...]
        var chunks: [String] = []
        while !remaining.isEmpty {
            let maxEnd = remaining.index(remaining.startIndex, offsetBy: limit, limitedBy: remaining.endIndex)
                ?? remaining.endIndex
            var end = maxEnd
            if maxEnd != remaining.endIndex {
                let candidate = remaining[..<maxEnd]
                if let boundary = candidate.lastIndex(where: { $0 == "\n" || $0 == "。" || $0 == "." || $0 == " " }),
                   candidate.distance(from: candidate.startIndex, to: boundary) >= limit / 2 {
                    end = remaining.index(after: boundary)
                }
            }
            let chunk = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { chunks.append(chunk) }
            remaining = remaining[end...]
        }
        return chunks
    }

    /// Extracts distinct speaker IDs from `TranscriptSegment`s or `说话人 X：` prefixes.
    static func uniqueSpeakers(segments: [TranscriptSegment], text: String) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for seg in segments {
            if let s = seg.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, seen.insert(s).inserted {
                ordered.append(s)
            }
        }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("说话人 "), let colon = trimmed.firstIndex(of: "：") {
                let raw = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)..<colon]).trimmingCharacters(in: .whitespaces)
                let label = "说话人 \(raw)"
                if !raw.isEmpty, seen.insert(label).inserted {
                    ordered.append(label)
                }
            }
        }
        return ordered
    }
}
