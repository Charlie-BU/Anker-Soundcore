import Foundation
#if os(macOS)
import AppKit
#endif

struct FeishuMinutesSyncResult: Sendable {
    var syncedCount: Int
    var permissionDeniedTokens: [String]
    var errorMessages: [String]
}

/// Bidirectional Feishu Minutes (`飞书妙记`) OpenAPI client via Railway + optional macOS local `lark-cli` zero-config bridge.
@MainActor
final class FeishuMinutesClient {
    private let store: RecordingStore
    private let syncEngine: SyncEngine

    init(store: RecordingStore, syncEngine: SyncEngine) {
        self.store = store
        self.syncEngine = syncEngine
    }

    private func requireSession() throws -> CloudSessionCredentials {
        guard let s = syncEngine.session, s.isValid else {
            throw CloudClientError.notPaired
        }
        return s
    }

    // MARK: - OAuth & Token Configuration

    func configureApp(appId: String, appSecret: String) async throws {
        let session = try requireSession()
        _ = try await CloudHTTP.request(
            path: "/v1/feishu/config",
            method: "POST",
            jsonObject: ["appId": appId, "appSecret": appSecret],
            session: session
        )
        await syncEngine.syncNow()
    }

    func startOAuth() async throws -> URL {
        let session = try requireSession()
        let raw = try await CloudHTTP.request(path: "/v1/feishu/oauth/start", method: "POST", session: session)
        struct Resp: Decodable {
            let authorizeUrl: String
        }
        let str = try JSONDecoder().decode(Resp.self, from: raw).authorizeUrl
        guard let url = URL(string: str) else {
            throw CloudClientError.invalidEndpoint
        }
        return url
    }

    func importUserToken(
        accessToken: String,
        refreshToken: String? = nil,
        appId: String? = nil
    ) async throws {
        let session = try requireSession()
        var body: [String: Any] = ["accessToken": accessToken.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let refreshToken, !refreshToken.isEmpty { body["refreshToken"] = refreshToken }
        if let appId, !appId.isEmpty { body["appId"] = appId }
        _ = try await CloudHTTP.request(
            path: "/v1/feishu/token",
            method: "POST",
            jsonObject: body,
            session: session
        )
        await syncEngine.syncNow()
    }

    func disconnect() async throws {
        let session = try requireSession()
        _ = try await CloudHTTP.request(path: "/v1/feishu", method: "DELETE", session: session)
        await syncEngine.syncNow()
    }

    // MARK: - Sync & Permission Apply & Upload

    func syncFromCloud(query: String? = nil, minuteUrlOrToken: String? = nil) async throws -> FeishuMinutesSyncResult {
        let session = try requireSession()
        var body: [String: Any] = [:]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["query"] = query.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let minuteUrlOrToken, !minuteUrlOrToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["minuteUrlOrToken"] = minuteUrlOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let raw = try await CloudHTTP.request(
            path: "/v1/feishu/minutes/sync",
            method: "POST",
            jsonObject: body,
            session: session,
            timeout: 45
        )
        struct ErrEntry: Decodable {
            let minuteToken: String
            let error: String
        }
        struct SyncResp: Decodable {
            let syncedCount: Int
            let permissionDenied: [String]?
            let errors: [ErrEntry]?
        }
        let decoded = try JSONDecoder().decode(SyncResp.self, from: raw)
        await syncEngine.syncNow()
        return FeishuMinutesSyncResult(
            syncedCount: decoded.syncedCount,
            permissionDeniedTokens: decoded.permissionDenied ?? [],
            errorMessages: (decoded.errors ?? []).map { "\($0.minuteToken): \($0.error)" }
        )
    }

    func applyPermission(minuteToken: String, perm: String = "view") async throws {
        let session = try requireSession()
        let encoded = minuteToken.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? minuteToken
        _ = try await CloudHTTP.request(
            path: "/v1/feishu/minutes/\(encoded)/apply-permission",
            method: "POST",
            jsonObject: ["perm": perm],
            session: session
        )
    }

    func pushRecordingToFeishu(recordingId: String) async throws -> String {
        let session = try requireSession()
        await syncEngine.syncNow()
        let raw = try await CloudHTTP.request(
            path: "/v1/recordings/\(recordingId)/push-to-feishu",
            method: "POST",
            session: session,
            timeout: 120
        )
        struct PushResp: Decodable {
            let minuteToken: String?
            let minuteUrl: String?
        }
        let decoded = try JSONDecoder().decode(PushResp.self, from: raw)
        await syncEngine.syncNow()
        return decoded.minuteUrl ?? ""
    }

    // MARK: - macOS Local `lark-cli` Zero-Config Convenience Bridge

    #if os(macOS)
    static func detectLocalLarkCliPath() -> String? {
        for candidate in ["/opt/homebrew/bin/lark-cli", "/usr/local/bin/lark-cli"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    static func detectLocalLarkAppId() -> String? {
        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lark-cli/config.json")
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let apps = json["apps"] as? [[String: Any]],
              let appId = apps.first?["appId"] as? String,
              !appId.isEmpty else { return nil }
        return appId
    }

    /// Uses an already-installed local `lark-cli` on Mac to fetch Feishu Minutes (auto-triggering browser Device Flow login if needed) and immediately sync them to Railway for iPhone + Mac!
    func syncViaLocalLarkCli(query: String? = nil, minuteUrlOrToken: String? = nil) async throws -> FeishuMinutesSyncResult {
        guard let cli = Self.detectLocalLarkCliPath() else {
            throw CloudClientError.serverError("未检测到本机 lark-cli，请使用飞书网页 OAuth 连接。")
        }

        do {
            return try await performLocalLarkCliSync(cli: cli, query: query, minuteUrlOrToken: minuteUrlOrToken)
        } catch let err as LarkCliInvokeError where err.requiresUserAuth {
            try await authorizeLocalLarkCliInBrowser(cli: cli)
            return try await performLocalLarkCliSync(cli: cli, query: query, minuteUrlOrToken: minuteUrlOrToken)
        }
    }

    private func authorizeLocalLarkCliInBrowser(cli: String) async throws {
        let initOut = try await Self.runCli(
            executable: cli,
            arguments: ["auth", "login", "--domain", "minutes,drive", "--no-wait", "--json"],
            timeoutSeconds: 20
        )
        guard let root = try? JSONSerialization.jsonObject(with: initOut) as? [String: Any] else {
            throw CloudClientError.serverError("启动本机 lark-cli 飞书授权失败")
        }
        let dataDict = (root["data"] as? [String: Any]) ?? root
        let urlString = (dataDict["verification_uri_complete"] as? String)
            ?? (dataDict["verification_url"] as? String)
            ?? (dataDict["verification_uri"] as? String)
            ?? (root["verification_uri_complete"] as? String)
            ?? (root["verification_url"] as? String)
        let deviceCode = (dataDict["device_code"] as? String) ?? (root["device_code"] as? String)
        guard let urlString, let verifyURL = URL(string: urlString), let deviceCode, !deviceCode.isEmpty else {
            throw CloudClientError.serverError("未能获取飞书浏览器授权链接，请使用网页 OAuth 或终端执行 lark-cli auth login")
        }
        _ = NSWorkspace.shared.open(verifyURL)
        _ = try await Self.runCli(
            executable: cli,
            arguments: ["auth", "login", "--device-code", deviceCode, "--json"],
            timeoutSeconds: 180
        )
    }

    private func performLocalLarkCliSync(cli: String, query: String?, minuteUrlOrToken: String?) async throws -> FeishuMinutesSyncResult {
        var orderedTokens: [String] = []
        var seenTokens = Set<String>()
        var searchMetaByToken: [String: [String: Any]] = [:]

        func recordToken(_ raw: String, meta: [String: Any]? = nil) {
            guard !raw.isEmpty else { return }
            if let meta { searchMetaByToken[raw] = meta }
            if seenTokens.insert(raw).inserted {
                orderedTokens.append(raw)
            }
        }

        if let input = minuteUrlOrToken?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty,
           let extracted = Self.extractMinuteToken(input) {
            recordToken(extracted)
        }

        if orderedTokens.isEmpty {
            let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let searchArgSets: [[String]] = !trimmedQuery.isEmpty
                ? [["minutes", "+search", "--as", "user", "--query", trimmedQuery, "--format", "json"]]
                : [
                    ["minutes", "+search", "--as", "user", "--owner-ids", "me", "--format", "json"],
                    ["minutes", "+search", "--as", "user", "--participant-ids", "me", "--format", "json"],
                ]

            for (idx, args) in searchArgSets.enumerated() {
                do {
                    let searchOut = try await Self.runCli(executable: cli, arguments: args)
                    if let obj = try? JSONSerialization.jsonObject(with: searchOut) as? [String: Any],
                       let data = obj["data"] as? [String: Any] {
                        let items = (data["minutes"] as? [[String: Any]]) ?? (data["items"] as? [[String: Any]]) ?? []
                        for it in items {
                            if let tk = (it["minute_token"] as? String) ?? (it["token"] as? String) {
                                recordToken(tk, meta: it)
                            } else if let urlStr = it["url"] as? String, let tk = Self.extractMinuteToken(urlStr) {
                                recordToken(tk, meta: it)
                            }
                        }
                    }
                } catch {
                    if idx == 0 && searchArgSets.count == 1 { throw error }
                    if let invokeErr = error as? LarkCliInvokeError, invokeErr.requiresUserAuth { throw invokeErr }
                }
            }
        }

        let uniqueTokens = Array(orderedTokens.prefix(15))
        guard !uniqueTokens.isEmpty else {
            return FeishuMinutesSyncResult(syncedCount: 0, permissionDeniedTokens: [], errorMessages: [])
        }

        let tempOutDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("soundbean-lark-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempOutDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempOutDir) }

        let detailArgs = [
            "minutes", "+detail", "--as", "user",
            "--minute-tokens", uniqueTokens.joined(separator: ","),
            "--summary", "--todo", "--chapter", "--keyword", "--transcript",
            "--output-dir", tempOutDir.path,
            "--overwrite",
            "--format", "json",
        ]
        let detailOut = try await Self.runCli(executable: cli, arguments: detailArgs, timeoutSeconds: 45)
        guard let root = try? JSONSerialization.jsonObject(with: detailOut) as? [String: Any] else {
            throw CloudClientError.serverError("解析 lark-cli 妙记结果失败")
        }

        var count = 0
        let dataNode = root["data"]
        let items: [[String: Any]] = {
            if let arr = dataNode as? [[String: Any]] { return arr }
            if let dict = dataNode as? [String: Any] {
                if let list = dict["minutes"] as? [[String: Any]] ?? dict["items"] as? [[String: Any]] {
                    return list
                }
                return [dict]
            }
            return []
        }()

        for entry in items {
            let minuteDict = (entry["minute"] as? [String: Any]) ?? entry
            guard let tk = (minuteDict["token"] as? String)
                ?? (minuteDict["minute_token"] as? String)
                ?? (entry["minute_token"] as? String) else { continue }
            let searchFallback = searchMetaByToken[tk] ?? [:]

            let title = (minuteDict["title"] as? String)
                ?? (searchFallback["title"] as? String)
                ?? "飞书妙记 \(tk.suffix(6))"
            let url = (minuteDict["url"] as? String)
                ?? (searchFallback["url"] as? String)
                ?? "https://feishu.cn/minutes/\(tk)"
            let noteId = (entry["note_id"] as? String) ?? (minuteDict["note_id"] as? String)
            let rawDur = Int("\(minuteDict["duration"] ?? searchFallback["duration"] ?? 0)") ?? 0
            let durMs = rawDur > 100_000 ? rawDur : rawDur * 1000
            let rawCreate = Double("\(minuteDict["create_time"] ?? searchFallback["create_time"] ?? 0)") ?? 0
            let createSec = rawCreate > 1e11 ? rawCreate / 1000.0 : rawCreate
            let recordedAt = createSec > 0 ? Date(timeIntervalSince1970: createSec) : .now

            let artifacts = (entry["artifacts"] as? [String: Any]) ?? entry
            let summary = (artifacts["summary"] as? String) ?? ""
            let todos: [String] = {
                if let arr = artifacts["todos"] as? [String] { return arr }
                if let arr = artifacts["todos"] as? [[String: Any]] {
                    return arr.compactMap { ($0["content"] as? String) ?? ($0["text"] as? String) }
                }
                return []
            }()
            let keywords = (artifacts["keywords"] as? [String]) ?? []
            var transcript = (artifacts["transcript"] as? String) ?? ""
            if transcript.isEmpty, let trFile = artifacts["transcript_file"] as? String {
                transcript = (try? String(contentsOfFile: trFile, encoding: .utf8)) ?? ""
            }
            let parsedTranscript = Self.parseFeishuTranscript(transcript)
            let chapters: [DigestChapter] = {
                if let rawCh = artifacts["chapters"] as? [[String: Any]] {
                    return rawCh.compactMap { dict in
                        guard let h = (dict["title"] as? String) ?? (dict["heading"] as? String), !h.isEmpty else { return nil }
                        let ms = (dict["start_ms"] as? NSNumber)?.intValue
                        return DigestChapter(title: h, startMs: ms, summary: (dict["summary"] as? String) ?? (dict["content"] as? String))
                    }
                }
                if let strCh = artifacts["chapters"] as? [String] {
                    return strCh.filter { !$0.isEmpty }.map { DigestChapter(title: $0, startMs: nil, summary: nil) }
                }
                return []
            }()

            let digest = (!summary.isEmpty || !todos.isEmpty || !chapters.isEmpty || !keywords.isEmpty)
                ? RecordingDigest(provider: "feishu_minutes", summary: summary, todos: todos, chapters: chapters, keywords: keywords)
                : nil

            let rec = RecordingItem(
                source: .feishuMinutes,
                feishuMinuteToken: tk,
                feishuMinuteUrl: url,
                feishuNoteId: noteId,
                title: title,
                recordedAt: recordedAt,
                durationMs: durMs,
                transcriptText: parsedTranscript.fullText,
                transcriptSegments: parsedTranscript.segments,
                aiDigest: digest,
                sttProvider: "feishu",
                syncStatus: .pendingUpload
            )
            store.upsert(rec, markPendingSync: true)
            count += 1
        }

        await syncEngine.syncNow()
        return FeishuMinutesSyncResult(syncedCount: count, permissionDeniedTokens: [], errorMessages: [])
    }

    struct LarkCliInvokeError: LocalizedError, Sendable {
        let message: String
        let requiresUserAuth: Bool
        var errorDescription: String? { message }
    }

    nonisolated static func parseLarkCliErrorEnvelope(_ data: Data) -> LarkCliInvokeError? {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == false else { return nil }
        let errDict = (obj["error"] as? [String: Any]) ?? [:]
        let errType = (errDict["type"] as? String) ?? ""
        let subtype = (errDict["subtype"] as? String) ?? ""
        let msg = (errDict["message"] as? String) ?? "lark-cli 调用失败"
        let needsAuth = errType == "authentication"
            || subtype == "token_missing"
            || subtype == "token_expired"
            || subtype == "missing_scope"
            || msg.contains("need_user_authorization")
        return LarkCliInvokeError(message: msg, requiresUserAuth: needsAuth)
    }

    private static func runCli(executable: String, arguments: [String], timeoutSeconds: Int = 30) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env["LARKSUITE_CLI_NO_UPDATE_NOTIFIER"] = "1"
            env["LARKSUITE_CLI_NO_SKILLS_NOTIFIER"] = "1"
            proc.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()

            let watchdog = Task {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                if proc.isRunning { proc.terminate() }
            }
            defer { watchdog.cancel() }

            async let outTask = Task.detached { outPipe.fileHandleForReading.readDataToEndOfFile() }.value
            async let errTask = Task.detached { errPipe.fileHandleForReading.readDataToEndOfFile() }.value
            let (outData, errData) = await (outTask, errTask)
            proc.waitUntilExit()

            if let cliErr = parseLarkCliErrorEnvelope(outData) ?? parseLarkCliErrorEnvelope(errData) {
                throw cliErr
            }
            if proc.terminationStatus != 0 && outData.isEmpty {
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw CloudClientError.serverError(errText.isEmpty ? "lark-cli 调用超时或失败" : errText)
            }
            return outData
        }.value
    }
    #endif

    static func parseFeishuTranscript(_ raw: String) -> (fullText: String, segments: [TranscriptSegment]) {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let pattern = try? NSRegularExpression(pattern: #"^(.+?)\s+(\d{1,2}):(\d{2})(?::(\d{2}))?(?:\.(\d{1,3}))?\s*$"#)

        var segments: [TranscriptSegment] = []
        var currentSpeaker: String?
        var currentStartMs = 0
        var currentLines: [String] = []

        func flush(nextStartMs: Int?) {
            let text = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let endMs = (nextStartMs != nil && nextStartMs! > currentStartMs) ? nextStartMs! : (currentStartMs + 3000)
                segments.append(TranscriptSegment(startMs: currentStartMs, endMs: endMs, speaker: currentSpeaker, text: text))
            }
            currentLines.removeAll()
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let ns = trimmed as NSString
            if let match = pattern?.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                let speaker = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                let g2 = Int(ns.substring(with: match.range(at: 2))) ?? 0
                let g3 = Int(ns.substring(with: match.range(at: 3))) ?? 0
                let hasHours = match.range(at: 4).location != NSNotFound
                let hours = hasHours ? g2 : 0
                let mins = hasHours ? g3 : g2
                let secs = hasHours ? (Int(ns.substring(with: match.range(at: 4))) ?? 0) : g3
                var frac = 0
                if match.range(at: 5).location != NSNotFound {
                    var fStr = ns.substring(with: match.range(at: 5))
                    while fStr.count < 3 { fStr.append("0") }
                    frac = Int(fStr) ?? 0
                }
                let ms = ((hours * 3600 + mins * 60 + secs) * 1000) + frac
                flush(nextStartMs: ms)
                currentSpeaker = speaker
                currentStartMs = ms
            } else if !trimmed.isEmpty {
                currentLines.append(trimmed)
            }
        }
        flush(nextStartMs: nil)

        if segments.isEmpty {
            return (raw.trimmingCharacters(in: .whitespacesAndNewlines), [])
        }
        let fullText = segments.map { s in
            if let spk = s.speaker, !spk.isEmpty { return "\(spk)：\(s.text)" }
            return s.text
        }.joined(separator: "\n")
        return (fullText, segments)
    }

    static func extractMinuteToken(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme, scheme.hasPrefix("http") {
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if let idx = parts.firstIndex(of: "minutes"), idx + 1 < parts.count {
                return parts[idx + 1]
            }
            return parts.last
        }
        return trimmed
    }
}
