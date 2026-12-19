import Foundation

enum SttProviderKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case apple = "apple"
    case soniox = "soniox"
    case moss = "moss"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "Apple 端侧语音 (离线)"
        case .soniox: return "Soniox 实时多语种"
        case .moss: return "MOSS Pro 说话人分离"
        }
    }
}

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

struct ConversationTurn: Sendable, Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var sourceLanguage: String
    var targetLanguage: String
    var sourceText: String
    var translatedText: String
    var isFinal: Bool
}

struct LiveSpeechSnapshot: Sendable, Equatable {
    var isActive = false
    var transcriptText = ""
    var segments: [TranscriptSegment] = []
    var translatedText = ""
    var conversationTurns: [ConversationTurn] = []
    var errorMessage: String?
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

    static func normalize(_ raw: String) -> String {
        let withoutEnd = raw.replacingOccurrences(of: "<end>", with: "\n", options: .caseInsensitive)
        let lines = withoutEnd
            .components(separatedBy: .newlines)
            .map { line in
                line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            }
        var collapsed: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 { collapsed.append("") }
            } else {
                blankRun = 0
                collapsed.append(line)
            }
        }
        return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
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
