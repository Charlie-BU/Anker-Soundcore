import Foundation

struct FeishuMinutesSyncResult: Sendable {
    var syncedCount: Int
    var permissionDeniedTokens: [String]
    var errorMessages: [String]
}

/// Bidirectional Feishu Minutes (`飞书妙记`) OpenAPI client via Railway user OAuth (unified across iOS & macOS, no Bot required).
@MainActor
final class FeishuMinutesClient {
    private let syncEngine: SyncEngine

    init(syncEngine: SyncEngine) {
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
        await syncEngine.waitForIdleAndSync()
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
