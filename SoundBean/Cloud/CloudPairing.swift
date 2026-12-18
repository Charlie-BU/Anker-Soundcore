import CoreImage
import Foundation

struct PairingInvite: Sendable, Codable, Equatable {
    let code: String
    let pairUrl: String
    let endpoint: String
    let expiresAt: String
}

struct ActiveClientSession: Sendable, Codable, Equatable, Identifiable {
    let id: String
    let deviceName: String
    let platform: String
    let isCurrent: Bool
    let lastSeenAt: String
    let createdAt: String
}

enum CloudClientError: LocalizedError {
    case notPaired
    case invalidEndpoint
    case unauthorized
    case httpStatus(Int, String)
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .notPaired:
            return "尚未连接 Railway 云端，请先扫码或输入邀请码配对。"
        case .invalidEndpoint:
            return "云端服务地址必须使用安全的 https:// 协议。"
        case .unauthorized:
            return "云端会话已失效或邀请码已过期，请重新配对。"
        case .httpStatus(_, let msg):
            return msg
        case .serverError(let msg):
            return msg
        }
    }
}

enum CloudPairing {
    static func isAllowedEndpoint(_ raw: String) -> Bool {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        #if DEBUG
        if scheme == "http" && (host == "localhost" || host == "127.0.0.1") {
            return true
        }
        #endif
        return false
    }

    /// Parses `soundbean://pair?endpoint=https%3A...&invite=ABCD1234` or a bare 8-char invite code.
    static func parsePairInput(_ raw: String, fallbackEndpoint: String = KeychainStore.defaultRailwayEndpoint) -> (endpoint: String, inviteCode: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let comps = URLComponents(string: trimmed),
           comps.scheme?.lowercased() == "soundbean",
           comps.host?.lowercased() == "pair" {
            let items = comps.queryItems ?? []
            var ep = (items.first(where: { $0.name == "endpoint" })?.value ?? fallbackEndpoint)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            while ep.hasSuffix("/") { ep.removeLast() }
            let code = items.first(where: { $0.name == "invite" })?.value?.uppercased() ?? ""
            guard !code.isEmpty, isAllowedEndpoint(ep) else { return nil }
            return (ep, code)
        }

        var cleanFallback = fallbackEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanFallback.hasSuffix("/") { cleanFallback.removeLast() }
        let upper = trimmed.uppercased()
        if upper.count >= 6 && upper.count <= 16 && upper.allSatisfy({ $0.isLetter || $0.isNumber }),
           isAllowedEndpoint(cleanFallback) {
            return (cleanFallback, upper)
        }
        return nil
    }

    /// Generates a crisp monochrome QR code `CGImage` using built-in `CoreImage` (`CIQRCodeGenerator`).
    static func generateQRCodeImage(from payload: String, scale: CGFloat = 8) -> CGImage? {
        guard !payload.isEmpty,
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(scaled, from: scaled.extent)
    }

    static func pair(
        endpoint: String = KeychainStore.defaultRailwayEndpoint,
        inviteCode: String? = nil,
        masterKey: String? = nil,
        bootstrap: Bool = false,
        deviceName: String = HostNameHelper.currentDeviceName()
    ) async throws -> CloudSessionCredentials {
        var cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanEndpoint.hasSuffix("/") { cleanEndpoint.removeLast() }
        guard isAllowedEndpoint(cleanEndpoint), let url = URL(string: "\(cleanEndpoint)/v1/pair") else {
            throw CloudClientError.invalidEndpoint
        }

        var body: [String: Any] = [
            "deviceName": deviceName,
            "platform": HostNameHelper.platformSlug,
        ]
        if let inviteCode, !inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["inviteCode"] = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }
        if let masterKey, !masterKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["masterKey"] = masterKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if bootstrap {
            body["bootstrap"] = true
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            throw CloudClientError.unauthorized
        }
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty else {
            let msg = extractServerError(from: data) ?? "配对失败 (HTTP \(status))"
            throw CloudClientError.serverError(msg)
        }

        let creds = CloudSessionCredentials(
            endpoint: cleanEndpoint,
            sessionId: (json["sessionId"] as? String) ?? "",
            token: token,
            deviceName: deviceName
        )
        KeychainStore.saveCloudSession(creds)
        return creds
    }

    static func createInvite(session: CloudSessionCredentials) async throws -> PairingInvite {
        let data = try await CloudHTTP.request(path: "/v1/pair/invite", method: "POST", session: session)
        struct Resp: Decodable {
            let code: String
            let pairUrl: String
            let endpoint: String
            let expiresAt: String
        }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return PairingInvite(code: decoded.code, pairUrl: decoded.pairUrl, endpoint: decoded.endpoint, expiresAt: decoded.expiresAt)
    }

    static func listSessions(session: CloudSessionCredentials) async throws -> [ActiveClientSession] {
        let data = try await CloudHTTP.request(path: "/v1/sessions", method: "GET", session: session)
        struct Resp: Decodable {
            let sessions: [ActiveClientSession]
        }
        return try JSONDecoder().decode(Resp.self, from: data).sessions
    }

    static func revokeSession(id: String, session: CloudSessionCredentials) async throws {
        _ = try await CloudHTTP.request(path: "/v1/sessions/\(id)", method: "DELETE", session: session)
    }

    static func extractServerError(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["error"] as? String) ?? (json["message"] as? String)
    }
}

enum CloudHTTP {
    static func request(
        path: String,
        method: String = "GET",
        jsonObject: Any? = nil,
        rawBody: Data? = nil,
        session: CloudSessionCredentials,
        timeout: TimeInterval = 25
    ) async throws -> Data {
        guard session.isValid,
              CloudPairing.isAllowedEndpoint(session.normalizedEndpoint),
              let url = URL(string: session.normalizedEndpoint + path) else {
            throw CloudClientError.invalidEndpoint
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        if let jsonObject {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonObject)
        } else if let rawBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = rawBody
        }

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            throw CloudClientError.unauthorized
        }
        guard (200..<300).contains(status) else {
            let msg = CloudPairing.extractServerError(from: data) ?? "云端请求错误 (HTTP \(status))"
            throw CloudClientError.httpStatus(status, msg)
        }
        return data
    }
}
