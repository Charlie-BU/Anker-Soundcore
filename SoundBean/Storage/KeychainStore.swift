import Foundation
import Security

struct CloudSessionCredentials: Sendable, Codable, Equatable {
    var endpoint: String
    var sessionId: String
    var token: String
    var deviceName: String

    var normalizedEndpoint: String {
        var clean = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasSuffix("/") { clean.removeLast() }
        return clean
    }

    var isValid: Bool {
        !normalizedEndpoint.isEmpty && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ProviderApiKeys: Sendable, Codable, Equatable {
    var sonioxApiKey: String = ""
    var mossApiKey: String = ""
}

/// Thread-safe Apple Keychain store for Railway session tokens, D3200 `0B/8B` binding keys, and STT API keys.
enum KeychainStore {
    static let serviceName = "app.soundbean.vault"
    static let defaultRailwayEndpoint = "https://soundbean-api-production.up.railway.app"

    private static let cloudSessionAccount = "cloud.railway.session"
    private static let providerKeysAccount = "ai.provider.keys"
    private static let deviceAuthPrefix = "d3200.auth."

    // MARK: - Cloud Session

    static func loadCloudSession(appSupportDirectory: URL? = nil) -> CloudSessionCredentials? {
        if let data = readData(account: cloudSessionAccount),
           let decoded = try? JSONDecoder().decode(CloudSessionCredentials.self, from: data),
           decoded.isValid {
            return decoded
        }

        // First-launch bootstrap adoption from `~/Library/Application Support/SoundBean/cloud_session.json` if present.
        let baseDir = appSupportDirectory ?? defaultAppSupportDirectory()
        let bootstrapURL = baseDir.appendingPathComponent("cloud_session.json")
        if let raw = try? Data(contentsOf: bootstrapURL),
           let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let token = json["token"] as? String, !token.isEmpty {
            let creds = CloudSessionCredentials(
                endpoint: (json["endpoint"] as? String) ?? defaultRailwayEndpoint,
                sessionId: (json["sessionId"] as? String) ?? "",
                token: token,
                deviceName: (json["deviceName"] as? String) ?? HostNameHelper.currentDeviceName()
            )
            if saveCloudSession(creds) {
                try? FileManager.default.removeItem(at: bootstrapURL)
            }
            return creds
        }
        return nil
    }

    @discardableResult
    static func saveCloudSession(_ creds: CloudSessionCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(creds) else { return false }
        return writeData(data, account: cloudSessionAccount)
    }

    static func clearCloudSession() {
        deleteData(account: cloudSessionAccount)
    }

    // MARK: - D3200 0B/8B Binding Key Vault

    static func loadDeviceAuth(serialNumber: String?) -> DeviceAuthCredentials? {
        let key = normalizedSerialKey(serialNumber)
        if let data = readData(account: deviceAuthPrefix + key),
           let creds = try? JSONDecoder().decode(DeviceAuthCredentials.self, from: data),
           creds.isValid {
            return creds
        }
        return nil
    }

    static func saveDeviceAuth(_ creds: DeviceAuthCredentials, serialNumber: String?) {
        guard creds.isValid, let data = try? JSONEncoder().encode(creds) else { return }
        let key = normalizedSerialKey(serialNumber)
        _ = writeData(data, account: deviceAuthPrefix + key)
        // Mirror to "default" so pre-01/01 handshake (when serialNumber is not yet known) can authenticate immediately.
        if key != "default" {
            _ = writeData(data, account: deviceAuthPrefix + "default")
        }
    }

    static func clearDeviceAuth(serialNumber: String?) {
        let key = normalizedSerialKey(serialNumber)
        deleteData(account: deviceAuthPrefix + key)
        if key == "default" { return }
        deleteData(account: deviceAuthPrefix + "default")
    }

    private static func normalizedSerialKey(_ sn: String?) -> String {
        let clean = sn?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return clean.isEmpty ? "default" : clean
    }

    // MARK: - AI Provider Keys

    static func loadProviderKeys() -> ProviderApiKeys {
        guard let data = readData(account: providerKeysAccount),
              let decoded = try? JSONDecoder().decode(ProviderApiKeys.self, from: data) else {
            return ProviderApiKeys()
        }
        return decoded
    }

    static func saveProviderKeys(_ keys: ProviderApiKeys) {
        guard let data = try? JSONEncoder().encode(keys) else { return }
        _ = writeData(data, account: providerKeysAccount)
    }

    // MARK: - Raw SecItem Operations

    static func defaultAppSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SoundBean", isDirectory: true)
    }

    @discardableResult
    private static func writeData(_ data: Data, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            for (k, v) in attributes { insert[k] = v }
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    private static func readData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func deleteData(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

enum HostNameHelper {
    static func currentDeviceName() -> String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }

    static var platformSlug: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }
}
