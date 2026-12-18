import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

struct GeneratedMinutesOutcome: Sendable, Equatable {
    var suggestedTitle: String
    var digest: RecordingDigest
}

/// On-device Apple Intelligence (`FoundationModels` `@Generable`) structured meeting minutes & smart title engine
/// with a deterministic extractive fallback when Apple Intelligence is disabled or unavailable.
enum LocalMinutesEngine {
    static var isAppleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    static func generate(
        from transcript: String,
        segments: [TranscriptSegment] = [],
        currentTitle: String = ""
    ) async -> GeneratedMinutesOutcome {
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return GeneratedMinutesOutcome(
                suggestedTitle: currentTitle.isEmpty ? "空白录音" : currentTitle,
                digest: RecordingDigest(provider: "local", summary: "暂无有效逐字稿内容。")
            )
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *), SystemLanguageModel.default.isAvailable {
            if let modelOutcome = try? await generateWithFoundationModel(transcript: cleaned, segments: segments) {
                return modelOutcome
            }
        }
        #endif

        return generateExtractiveFallback(transcript: cleaned, segments: segments, fallbackTitle: currentTitle)
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct StructuredMinutesSchema {
        @Guide(description: "简明扼要的中文标题，不超过14个字，不加书名号或引号")
        var suggestedTitle: String
        @Guide(description: "2到4句话的核心结论先行纪要摘要")
        var summary: String
        @Guide(description: "对话中明确提及的待办事项与下一步行动，每条一句话")
        var todos: [String]
        @Guide(description: "按讨论顺序提炼的3到5个章节小标题")
        var chapterTitles: [String]
        @Guide(description: "3到6个核心关键词")
        var keywords: [String]
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func generateWithFoundationModel(
        transcript: String,
        segments: [TranscriptSegment]
    ) async throws -> GeneratedMinutesOutcome {
        let excerpt = String(transcript.prefix(10_000))
        let prompt = """
        请阅读以下录音逐字稿，按照结论先行原则提炼结构化纪要（标题、核心摘要、待办事项、章节提纲、关键词）。保持客观准确，不要编造原文未提及的事实：

        \(excerpt)
        """
        let session = LanguageModelSession()
        let response = try await session.respond(to: prompt, generating: StructuredMinutesSchema.self)
        let content = response.content

        let chapters = zipChapterTimestamps(titles: content.chapterTitles, segments: segments)
        let digest = RecordingDigest(
            provider: "apple_intelligence",
            summary: content.summary.trimmingCharacters(in: .whitespacesAndNewlines),
            todos: content.todos.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            chapters: chapters,
            keywords: content.keywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        )
        let cleanTitle = content.suggestedTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "《", with: "")
            .replacingOccurrences(of: "》", with: "")
            .replacingOccurrences(of: "\"", with: "")
        return GeneratedMinutesOutcome(
            suggestedTitle: cleanTitle.isEmpty ? "录音纪要" : String(cleanTitle.prefix(24)),
            digest: digest
        )
    }
    #endif

    static func generateExtractiveFallback(
        transcript: String,
        segments: [TranscriptSegment],
        fallbackTitle: String
    ) -> GeneratedMinutesOutcome {
        let sentences = transcript
            .components(separatedBy: CharacterSet(charactersIn: "。！？.!?\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 4 }

        let stripSpeaker: (String) -> String = { line in
            if let idx = line.firstIndex(of: "："), line.distance(from: line.startIndex, to: idx) <= 14 {
                return String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            }
            return line
        }

        let summaryLines = Array(sentences.prefix(3)).map(stripSpeaker)
        let summary = summaryLines.isEmpty ? String(transcript.prefix(180)) : summaryLines.joined(separator: "。") + "。"

        let actionTriggers = ["需要", "待办", "跟进", "确认", "安排", "提交", "修复", "完成", "下一步", "TODO", "need to", "action", "follow up"]
        var todos: [String] = []
        for s in sentences {
            let body = stripSpeaker(s)
            if actionTriggers.contains(where: { body.localizedCaseInsensitiveContains($0) }) {
                todos.append(body)
                if todos.count >= 5 { break }
            }
        }

        var chapterTitles: [String] = []
        if sentences.count >= 3 {
            let strideStep = max(1, sentences.count / min(4, sentences.count))
            var idx = 0
            while idx < sentences.count && chapterTitles.count < 4 {
                let phrase = String(stripSpeaker(sentences[idx]).prefix(16))
                if !phrase.isEmpty { chapterTitles.append(phrase) }
                idx += strideStep
            }
        }

        let firstClean = sentences.first.map(stripSpeaker) ?? fallbackTitle
        let suggestedTitle = firstClean.isEmpty ? "录音纪要" : String(firstClean.prefix(14))
        let chapters = zipChapterTimestamps(titles: chapterTitles, segments: segments)

        return GeneratedMinutesOutcome(
            suggestedTitle: suggestedTitle,
            digest: RecordingDigest(
                provider: "local_extractive",
                summary: summary,
                todos: todos,
                chapters: chapters,
                keywords: []
            )
        )
    }

    private static func zipChapterTimestamps(titles: [String], segments: [TranscriptSegment]) -> [DigestChapter] {
        guard !titles.isEmpty else { return [] }
        return titles.enumerated().map { idx, title in
            var startMs: Int?
            if !segments.isEmpty {
                let segIdx = min(segments.count - 1, (idx * segments.count) / titles.count)
                startMs = segments[segIdx].startMs
            }
            return DigestChapter(title: title, startMs: startMs, summary: nil)
        }
    }
}
