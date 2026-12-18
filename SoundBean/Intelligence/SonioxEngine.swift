import Foundation

enum SonioxTranslationMode: Sendable, Equatable {
    case none
    case oneWay(target: String)
    case twoWay(languageA: String, languageB: String)

    func toConfigJSON() -> [String: Any]? {
        switch self {
        case .none:
            return nil
        case .oneWay(let target):
            let code = SonioxEngine.baseLanguageCode(target)
            guard !code.isEmpty else { return nil }
            return ["type": "one_way", "target_language": code]
        case .twoWay(let a, let b):
            let codeA = SonioxEngine.baseLanguageCode(a)
            let codeB = SonioxEngine.baseLanguageCode(b)
            guard !codeA.isEmpty, !codeB.isEmpty, codeA != codeB else { return nil }
            return ["type": "two_way", "language_a": codeA, "language_b": codeB]
        }
    }
}

enum SonioxError: LocalizedError {
    case missingApiKey
    case invalidAudio
    case serverError(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .missingApiKey:
            return "尚未配置 Soniox API Key，请在「设置 → AI 引擎」中填入。"
        case .invalidAudio:
            return "音频过短或格式无效，无法提交 Soniox 转写。"
        case .serverError(let msg):
            return "Soniox 服务异常：\(msg)"
        case .timedOut:
            return "Soniox 识别超时，请检查网络连接。"
        }
    }
}

/// Real-time (`wss://stt-rt.soniox.com/transcribe-websocket`, `stt-rt-v5`) and async file (`stt-async-v5`)
/// speech recognition, speaker diarization, and two-way live conversation translation engine.
@MainActor
final class SonioxEngine {
    static let realtimeURL = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    nonisolated static let restBaseURL = "https://api.soniox.com/v1"
    nonisolated static let realtimeModel = "stt-rt-v5"
    nonisolated static let asyncModel = "stt-async-v5"

    var onLiveSnapshot: ((LiveSpeechSnapshot) -> Void)?

    private var wsTask: URLSessionWebSocketTask?
    private var readLoopTask: Task<Void, Never>?
    private var pcmBuffer = Data()
    private var finalTokens: [[String: Any]] = []
    private var finishContinuation: CheckedContinuation<CompletedSpeechResult?, Never>?

    nonisolated static func baseLanguageCode(_ tag: String) -> String {
        let lower = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("yue") { return "yue" }
        return String(lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
    }

    // MARK: - Live WebSocket Streaming

    func startLiveStream(
        apiKey: String,
        sourceLanguage: String,
        translation: SonioxTranslationMode,
        sampleRate: Int = 16_000
    ) async throws {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw SonioxError.missingApiKey }
        await closeLiveStream()

        pcmBuffer.removeAll(keepingCapacity: true)
        finalTokens.removeAll()

        var req = URLRequest(url: Self.realtimeURL)
        req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        wsTask = task

        var hints: [String] = []
        switch translation {
        case .twoWay(let a, let b):
            for c in [Self.baseLanguageCode(a), Self.baseLanguageCode(b)] where !c.isEmpty && !hints.contains(c) {
                hints.append(c)
            }
        default:
            let src = Self.baseLanguageCode(sourceLanguage)
            if !src.isEmpty { hints.append(src) }
        }

        var config: [String: Any] = [
            "api_key": cleanKey,
            "model": Self.realtimeModel,
            "audio_format": "pcm_s16le",
            "sample_rate": sampleRate,
            "num_channels": 1,
            "language_hints": hints,
            "enable_language_identification": true,
            "enable_speaker_diarization": true,
            "enable_endpoint_detection": true,
            "max_endpoint_delay_ms": 1000,
        ]
        if let transCfg = translation.toConfigJSON() {
            config["translation"] = transCfg
        }

        let cfgData = try JSONSerialization.data(withJSONObject: config)
        let cfgText = String(decoding: cfgData, as: UTF8.self)
        try await task.send(.string(cfgText))

        readLoopTask = Task { @MainActor [weak self] in
            await self?.runReadLoop(task: task)
        }
    }

    func appendLivePCM16(_ pcm16: Data) {
        guard let task = wsTask, !pcm16.isEmpty else { return }
        pcmBuffer.append(pcm16)
        let chunkBytes = 3200 // 100ms @ 16kHz Int16 mono
        while pcmBuffer.count >= chunkBytes {
            let chunk = pcmBuffer.prefix(chunkBytes)
            pcmBuffer.removeFirst(chunkBytes)
            let payload = Data(chunk)
            task.send(.data(payload)) { _ in }
        }
    }

    func finishLiveStream() async -> CompletedSpeechResult? {
        guard let task = wsTask else { return nil }
        if !pcmBuffer.isEmpty {
            let tail = pcmBuffer
            pcmBuffer.removeAll()
            try? await task.send(.data(tail))
        }
        // Empty binary frame signals EOS to Soniox realtime WebSocket
        try? await task.send(.data(Data()))

        let result: CompletedSpeechResult? = await withCheckedContinuation { cont in
            self.finishContinuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, let pending = self.finishContinuation else { return }
                self.finishContinuation = nil
                let parsed = Self.renderTokenStream(self.finalTokens)
                pending.resume(returning: CompletedSpeechResult(text: parsed.text, segments: parsed.segments, durationMs: nil, language: nil))
            }
        }
        await closeLiveStream()
        return result
    }

    func closeLiveStream() async {
        readLoopTask?.cancel()
        readLoopTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        if let pending = finishContinuation {
            finishContinuation = nil
            let parsed = Self.renderTokenStream(finalTokens)
            pending.resume(returning: CompletedSpeechResult(text: parsed.text, segments: parsed.segments, durationMs: nil, language: nil))
        }
    }

    private func runReadLoop(task: URLSessionWebSocketTask) async {
        defer {
            if let cont = finishContinuation {
                finishContinuation = nil
                let finalRendered = Self.renderTokenStream(finalTokens)
                cont.resume(returning: CompletedSpeechResult(
                    text: finalRendered.text,
                    segments: finalRendered.segments,
                    durationMs: nil,
                    language: nil
                ))
            }
        }
        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                guard case .string(let text) = msg,
                      let data = text.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                if let errCode = json["error_code"] {
                    let errMsg = "\(errCode) \(json["error_message"] ?? "")".trimmingCharacters(in: .whitespaces)
                    onLiveSnapshot?(LiveSpeechSnapshot(isActive: false, errorMessage: errMsg))
                    break
                }

                var nonFinal: [[String: Any]] = []
                if let rawTokens = json["tokens"] as? [[String: Any]] {
                    for tok in rawTokens {
                        let t = (tok["text"] as? String) ?? ""
                        guard !t.isEmpty else { continue }
                        if (tok["is_final"] as? Bool) == true {
                            finalTokens.append(tok)
                        } else {
                            nonFinal.append(tok)
                        }
                    }
                }

                let combined = finalTokens + nonFinal
                let rendered = Self.renderTokenStream(combined)
                let turns = Self.renderTranslationTurns(combined)
                let translatedText = turns.map(\.translatedText).joined(separator: "\n")
                let finished = (json["finished"] as? Bool) == true

                onLiveSnapshot?(
                    LiveSpeechSnapshot(
                        isActive: !finished,
                        transcriptText: rendered.text,
                        segments: rendered.segments,
                        translatedText: translatedText,
                        conversationTurns: turns
                    )
                )

                if finished {
                    let finalRendered = Self.renderTokenStream(finalTokens)
                    let durMs = (json["total_audio_proc_ms"] as? NSNumber)?.intValue
                    if let cont = finishContinuation {
                        finishContinuation = nil
                        cont.resume(returning: CompletedSpeechResult(
                            text: finalRendered.text,
                            segments: finalRendered.segments,
                            durationMs: durMs,
                            language: nil
                        ))
                    }
                    break
                }
            } catch {
                break
            }
        }
    }

    // MARK: - Token Rendering & Diarization / Translation Extraction

    static func renderTokenStream(_ tokens: [[String: Any]]) -> (text: String, segments: [TranscriptSegment]) {
        var textBuf = ""
        var segments: [TranscriptSegment] = []
        var currentSpeaker: String?
        var segText = ""
        var segStartMs = 0
        var segEndMs = 0

        func flushSegment() {
            let clean = SpeechTextNormalizer.normalize(segText)
            if !clean.isEmpty {
                let spkLabel = currentSpeaker.map { "说话人 \($0)" }
                segments.append(TranscriptSegment(
                    startMs: segStartMs,
                    endMs: max(segStartMs + 500, segEndMs),
                    speaker: spkLabel,
                    text: clean
                ))
            }
            segText = ""
        }

        for tok in tokens {
            if (tok["translation_status"] as? String) == "translation" { continue }
            var piece = (tok["text"] as? String) ?? ""
            guard !piece.isEmpty else { continue }

            if piece.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("<end>") == .orderedSame {
                textBuf.append("\n")
                flushSegment()
                continue
            }

            let startMs = (tok["start_ms"] as? NSNumber)?.intValue ?? segEndMs
            let endMs = (tok["end_ms"] as? NSNumber)?.intValue ?? (startMs + 240)
            let rawSpeaker = tok["speaker"].map { "\($0)".trimmingCharacters(in: .whitespaces) }
            let speaker = (rawSpeaker?.isEmpty == false) ? rawSpeaker : nil

            if let speaker, speaker != currentSpeaker {
                flushSegment()
                if !textBuf.isEmpty { textBuf.append("\n") }
                textBuf.append("说话人 \(speaker)：")
                currentSpeaker = speaker
                piece = String(piece.drop(while: { $0 == " " }))
                segStartMs = startMs
            } else if segText.isEmpty {
                segStartMs = startMs
            }

            textBuf.append(piece)
            segText.append(piece)
            segEndMs = max(segEndMs, endMs)
        }
        flushSegment()
        return (SpeechTextNormalizer.normalize(textBuf), segments)
    }

    static func renderTranslationTurns(_ tokens: [[String: Any]]) -> [ConversationTurn] {
        var turns: [ConversationTurn] = []
        var pendingSource = ""
        var pendingSourceLang = ""
        var activeTargetLang = ""
        var activeTranslated = ""
        var activeSource = ""
        var activeSourceLang = ""
        var activeFinal = true
        var inTranslation = false

        func flushTurn() {
            let cleanTrans = SpeechTextNormalizer.normalize(activeTranslated)
            if !cleanTrans.isEmpty {
                turns.append(ConversationTurn(
                    sourceLanguage: activeSourceLang,
                    targetLanguage: activeTargetLang,
                    sourceText: SpeechTextNormalizer.normalize(activeSource),
                    translatedText: cleanTrans,
                    isFinal: activeFinal
                ))
            }
            activeTranslated = ""
            activeSource = ""
            activeFinal = true
            inTranslation = false
        }

        for tok in tokens {
            let piece = (tok["text"] as? String) ?? ""
            guard !piece.isEmpty else { continue }
            if piece.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("<end>") == .orderedSame {
                continue
            }
            let status = (tok["translation_status"] as? String) ?? ""
            let lang = (tok["language"] as? String) ?? ""
            let isFinal = (tok["is_final"] as? Bool) ?? false

            if status == "translation" {
                if !inTranslation || (!lang.isEmpty && lang != activeTargetLang) {
                    if inTranslation { flushTurn() }
                    inTranslation = true
                    activeTargetLang = lang
                    activeSource = pendingSource
                    activeSourceLang = pendingSourceLang
                    pendingSource = ""
                    pendingSourceLang = ""
                }
                activeTranslated.append(piece)
                activeFinal = activeFinal && isFinal
            } else {
                if inTranslation { flushTurn() }
                pendingSource.append(piece)
                if !lang.isEmpty { pendingSourceLang = lang }
            }
        }
        if inTranslation { flushTurn() }
        return turns
    }

    // MARK: - Batch File Transcription (`/v1/files` + `/v1/transcriptions`)

    static func transcribeAudioFile(url: URL, apiKey: String, sourceLanguage: String?) async throws -> CompletedSpeechResult {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw SonioxError.missingApiKey }

        let oggURL = try OpusCodec.ensureOggURL(for: url)
        let audioBytes = try Data(contentsOf: oggURL)
        guard audioBytes.count >= 64 else { throw SonioxError.invalidAudio }

        var fileId: String?
        var jobId: String?
        defer {
            let fId = fileId
            let jId = jobId
            Task.detached {
                if let jId { try? await Self.deleteResource(path: "/transcriptions/\(jId)", apiKey: cleanKey) }
                if let fId { try? await Self.deleteResource(path: "/files/\(fId)", apiKey: cleanKey) }
            }
        }

        fileId = try await uploadMultipartFile(data: audioBytes, filename: oggURL.lastPathComponent, apiKey: cleanKey)
        jobId = try await createAsyncJob(fileId: fileId!, language: sourceLanguage, apiKey: cleanKey)
        try await waitForAsyncJob(jobId: jobId!, apiKey: cleanKey)
        return try await fetchAsyncTranscript(jobId: jobId!, apiKey: cleanKey)
    }

    private static func uploadMultipartFile(data: Data, filename: String, apiKey: String) async throws -> String {
        let boundary = "SoundBean-\(UUID().uuidString)"
        var req = URLRequest(url: URL(string: "\(restBaseURL)/files")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/ogg\r\n\r\n".utf8)
        body.append(data)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        let (respData, resp) = try await URLSession.shared.upload(for: req, from: body)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code),
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else {
            throw SonioxError.serverError("上传失败 (HTTP \(code))")
        }
        return id
    }

    private static func createAsyncJob(fileId: String, language: String?, apiKey: String) async throws -> String {
        var req = URLRequest(url: URL(string: "\(restBaseURL)/transcriptions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var cfg: [String: Any] = [
            "model": asyncModel,
            "file_id": fileId,
            "enable_language_identification": true,
            "enable_speaker_diarization": true,
        ]
        if let language {
            let hint = baseLanguageCode(language)
            if !hint.isEmpty && hint != "auto" {
                cfg["language_hints"] = [hint]
            }
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: cfg)

        let (respData, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code),
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else {
            throw SonioxError.serverError("创建任务失败 (HTTP \(code))")
        }
        return id
    }

    private static func waitForAsyncJob(jobId: String, apiKey: String) async throws {
        let deadline = ContinuousClock.Instant.now + .seconds(240)
        while ContinuousClock.Instant.now < deadline {
            var req = URLRequest(url: URL(string: "\(restBaseURL)/transcriptions/\(jobId)")!)
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SonioxError.serverError("轮询状态失败 (HTTP \(code))")
            }
            let status = (json["status"] as? String) ?? ""
            if status == "completed" { return }
            if status == "error" {
                throw SonioxError.serverError((json["error_message"] as? String) ?? "识别任务失败")
            }
            try await Task.sleep(for: .milliseconds(800))
        }
        throw SonioxError.timedOut
    }

    private static func fetchAsyncTranscript(jobId: String, apiKey: String) async throws -> CompletedSpeechResult {
        var req = URLRequest(url: URL(string: "\(restBaseURL)/transcriptions/\(jobId)/transcript")!)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SonioxError.serverError("拉取逐字稿失败 (HTTP \(code))")
        }
        if let tokens = json["tokens"] as? [[String: Any]], !tokens.isEmpty {
            let rendered = renderTokenStream(tokens)
            return CompletedSpeechResult(text: rendered.text, segments: rendered.segments, durationMs: nil, language: nil)
        }
        let fallback = SpeechTextNormalizer.normalize((json["text"] as? String) ?? "")
        return CompletedSpeechResult(text: fallback, segments: [], durationMs: nil, language: nil)
    }

    nonisolated private static func deleteResource(path: String, apiKey: String) async throws {
        var req = URLRequest(url: URL(string: "\(restBaseURL)\(path)")!)
        req.httpMethod = "DELETE"
        req.timeoutInterval = 15
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        _ = try? await URLSession.shared.data(for: req)
    }
}
