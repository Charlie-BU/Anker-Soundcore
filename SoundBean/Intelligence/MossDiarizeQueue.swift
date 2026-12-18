import Foundation
import Observation

struct MossPendingJob: Sendable, Codable, Equatable, Identifiable {
    var recordingId: String
    var fileId: String?
    var taskId: String?
    var stage: String
    var createdAt: Date

    var id: String { recordingId }
}

enum MossSttError: LocalizedError {
    case missingApiKey
    case invalidCredentials
    case insufficientBalance
    case modelUnavailable
    case audioInvalid
    case emptyResult
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .missingApiKey:
            return "尚未配置 MOSS API Key，请在「设置 → AI 引擎」中填入。"
        case .invalidCredentials:
            return "MOSS API Key 无效，请检查后重试。"
        case .insufficientBalance:
            return "MOSS 账户余额不足，请充值后重试。"
        case .modelUnavailable:
            return "当前 API Key 无权访问 moss-transcribe-diarize-pro。"
        case .audioInvalid:
            return "音频文件过短或无法读取，请重新导出。"
        case .emptyResult:
            return "MOSS 未在录音中识别到有效人声。"
        case .serverError(let msg):
            return "MOSS 转写服务异常：\(msg)"
        }
    }
}

/// Persistent async speaker-diarization job queue for `https://api.mosi.cn/v1` (`moss-transcribe-diarize-pro`).
@MainActor
@Observable
final class MossDiarizeQueue {
    nonisolated static let baseURL = "https://api.mosi.cn/v1"
    nonisolated static let modelName = "moss-transcribe-diarize-pro"

    private(set) var jobsByRecordingId: [String: MossPendingJob] = [:]

    private let store: RecordingStore
    private let jobsFileURL: URL
    private var activeTasks: [String: Task<Void, Never>] = [:]

    init(store: RecordingStore) {
        self.store = store
        self.jobsFileURL = store.baseDirectory.appendingPathComponent("moss_jobs.json")
        loadPersistedJobs()
    }

    func resumePendingJobs(apiKey: String, onCompleted: (@MainActor (String) -> Void)? = nil) {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { return }
        for job in jobsByRecordingId.values where activeTasks[job.recordingId] == nil {
            guard let taskId = job.taskId else { continue }
            activeTasks[job.recordingId] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.activeTasks.removeValue(forKey: job.recordingId) }
                do {
                    let result = try await Self.pollAndFetch(taskId: taskId, fileId: job.fileId, apiKey: cleanKey)
                    self.applyResult(result, to: job.recordingId)
                    self.removeJob(recordingId: job.recordingId)
                    onCompleted?(job.recordingId)
                } catch is URLError {
                    // Keep persisted job on disk when temporarily offline
                } catch is CancellationError {
                    // Keep persisted job across cancellation
                } catch {
                    if let fId = job.fileId {
                        Task.detached { try? await Self.deleteFile(fileId: fId, apiKey: cleanKey) }
                    }
                    self.removeJob(recordingId: job.recordingId)
                }
            }
        }
    }

    func transcribeRecording(
        recordingId: String,
        audioURL: URL,
        apiKey: String
    ) async throws -> CompletedSpeechResult {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw MossSttError.missingApiKey }

        let oggURL = try OpusCodec.ensureOggURL(for: audioURL)
        let bytes = try Data(contentsOf: oggURL)
        guard bytes.count >= 64 else { throw MossSttError.audioInvalid }

        var job = MossPendingJob(recordingId: recordingId, fileId: nil, taskId: nil, stage: "正在上传音频…", createdAt: .now)
        jobsByRecordingId[recordingId] = job
        savePersistedJobs()

        do {
            let uploadedFileId = try await Self.uploadFile(data: bytes, filename: oggURL.lastPathComponent, apiKey: cleanKey)
            job.fileId = uploadedFileId
            job.stage = "正在提交说话人分离任务…"
            jobsByRecordingId[recordingId] = job
            savePersistedJobs()

            let submittedTaskId = try await Self.submitTranscription(fileId: uploadedFileId, apiKey: cleanKey)
            job.taskId = submittedTaskId
            job.stage = "云端说话人分离处理中…"
            jobsByRecordingId[recordingId] = job
            savePersistedJobs()

            let outcome = try await Self.pollAndFetch(taskId: submittedTaskId, fileId: uploadedFileId, apiKey: cleanKey)
            applyResult(outcome, to: recordingId)
            removeJob(recordingId: recordingId)
            return outcome
        } catch {
            if let fId = job.fileId {
                Task.detached { try? await Self.deleteFile(fileId: fId, apiKey: cleanKey) }
            }
            removeJob(recordingId: recordingId)
            throw error
        }
    }

    private func applyResult(_ outcome: CompletedSpeechResult, to recordingId: String) {
        store.update(recordingId, markPendingSync: true) { rec in
            rec.transcriptText = outcome.text
            rec.transcriptSegments = outcome.segments
            if let d = outcome.durationMs, d > 0 && rec.durationMs <= 0 {
                rec.durationMs = d
            }
            if let lang = outcome.language {
                rec.sourceLanguage = lang
            }
            rec.sttProvider = SttProviderKind.moss.rawValue
        }
    }

    // MARK: - HTTP Operations

    static func validateApiKey(_ apiKey: String) async throws {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw MossSttError.missingApiKey }
        var req = URLRequest(url: URL(string: "\(baseURL)/models")!)
        req.timeoutInterval = 20
        req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try checkStatus(resp)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]],
              list.contains(where: { ($0["id"] as? String) == modelName }) else {
            throw MossSttError.modelUnavailable
        }
    }

    private static func uploadFile(data: Data, filename: String, apiKey: String) async throws -> String {
        let boundary = "SoundBeanMoss-\(UUID().uuidString)"
        var req = URLRequest(url: URL(string: "\(baseURL)/files")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"purpose\"\r\n\r\naudio\r\n".utf8)
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/ogg\r\n\r\n".utf8)
        body.append(data)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        let (respData, resp) = try await URLSession.shared.upload(for: req, from: body)
        try checkStatus(resp)
        guard let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else {
            throw MossSttError.serverError("上传未返回 file_id")
        }
        return id
    }

    private static func submitTranscription(fileId: String, apiKey: String) async throws -> String {
        var req = URLRequest(url: URL(string: "\(baseURL)/audio/transcriptions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": modelName,
            "file_id": fileId,
            "diarize": true,
            "response_format": "json",
            "async": true,
        ])

        let (respData, resp) = try await URLSession.shared.data(for: req)
        try checkStatus(resp)
        guard let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let taskId = (json["task_id"] as? String) ?? (json["id"] as? String),
              !taskId.isEmpty else {
            throw MossSttError.serverError("未返回 task_id")
        }
        return taskId
    }

    private static func pollAndFetch(taskId: String, fileId: String?, apiKey: String) async throws -> CompletedSpeechResult {
        let encoded = taskId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? taskId
        let deadline = ContinuousClock.Instant.now + .seconds(900)

        while ContinuousClock.Instant.now < deadline {
            var req = URLRequest(url: URL(string: "\(baseURL)/audio/tasks/\(encoded)")!)
            req.timeoutInterval = 45
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            try checkStatus(resp)
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw MossSttError.serverError("解析任务状态失败")
            }

            let status = ((json["status"] as? String) ?? "").lowercased()
            if status == "succeeded" || status == "completed" || json["segments"] != nil || json["result"] != nil {
                let resultPayload = (json["result"] as? [String: Any]) ?? json
                let parsed = try parseDiarizedPayload(resultPayload)
                if let fileId {
                    Task.detached { try? await deleteFile(fileId: fileId, apiKey: apiKey) }
                }
                return parsed
            }
            if status == "failed" || status == "error" || status == "cancelled" {
                if let fileId {
                    Task.detached { try? await deleteFile(fileId: fileId, apiKey: apiKey) }
                }
                let errMsg = (json["error"] as? String) ?? (json["message"] as? String) ?? "任务执行失败"
                throw MossSttError.serverError(errMsg)
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw MossSttError.serverError("轮询等待超时")
    }

    static func parseDiarizedPayload(_ data: [String: Any]) throws -> CompletedSpeechResult {
        var lines: [String] = []
        var segments: [TranscriptSegment] = []
        var lastSpeaker: String?

        if let rawSegs = data["segments"] as? [[String: Any]] {
            for seg in rawSegs {
                let text = ((seg["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let rawSpk = seg["speaker"].map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) }
                let spkLabel = (rawSpk?.isEmpty == false) ? "说话人 \(rawSpk!)" : nil
                let startSec = (seg["start"] as? NSNumber)?.doubleValue ?? 0
                let endSec = (seg["end"] as? NSNumber)?.doubleValue ?? (startSec + 2.0)

                segments.append(TranscriptSegment(
                    startMs: max(0, Int((startSec * 1000).rounded())),
                    endMs: max(0, Int((endSec * 1000).rounded())),
                    speaker: spkLabel,
                    text: text
                ))

                if let spkLabel {
                    if spkLabel == lastSpeaker, !lines.isEmpty {
                        lines[lines.count - 1] += " \(text)"
                    } else {
                        lines.append("\(spkLabel)：\(text)")
                    }
                    lastSpeaker = spkLabel
                } else {
                    lines.append(text)
                }
            }
        }

        let joined = lines.isEmpty
            ? ((data["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : lines.joined(separator: "\n")
        guard !joined.isEmpty else { throw MossSttError.emptyResult }
        let durSec = (data["duration"] as? NSNumber)?.doubleValue
        let lang = data["language"] as? String
        return CompletedSpeechResult(
            text: joined,
            segments: segments,
            durationMs: durSec.map { Int(($0 * 1000).rounded()) },
            language: lang
        )
    }

    nonisolated private static func deleteFile(fileId: String, apiKey: String) async throws {
        let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        var req = URLRequest(url: URL(string: "\(baseURL)/files/\(encoded)")!)
        req.httpMethod = "DELETE"
        req.timeoutInterval = 20
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        _ = try? await URLSession.shared.data(for: req)
    }

    private static func checkStatus(_ response: URLResponse?) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200..<300).contains(code) else { return }
        switch code {
        case 401, 403: throw MossSttError.invalidCredentials
        case 402: throw MossSttError.insufficientBalance
        default: throw MossSttError.serverError("HTTP \(code)")
        }
    }

    // MARK: - Job Persistence

    private func removeJob(recordingId: String) {
        jobsByRecordingId.removeValue(forKey: recordingId)
        savePersistedJobs()
    }

    private func loadPersistedJobs() {
        guard let data = try? Data(contentsOf: jobsFileURL),
              let list = try? JSONDecoder().decode([MossPendingJob].self, from: data) else { return }
        jobsByRecordingId = Dictionary(uniqueKeysWithValues: list.map { ($0.recordingId, $0) })
    }

    private func savePersistedJobs() {
        let list = Array(jobsByRecordingId.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: jobsFileURL, options: .atomic)
    }
}
