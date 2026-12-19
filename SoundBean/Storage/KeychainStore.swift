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

/// Thread-safe credential vault for Railway session tokens and D3200 `0B/8B` binding keys.
/// - iOS: native Data Protection Keychain (`SecItem*`).
/// - macOS: owner-only (`0600`) `.vault.json` primary store + non-interactive (`kSecUseAuthenticationUISkip`) Keychain mirror
///   so ad-hoc signed local rebuilds never diverge or stall on modal CDHash ACL prompts.
/// - Isolated tests (`appSupportDirectory != defaultAppSupportDirectory()`): scoped strictly to `appSupportDirectory/.vault.json`.
enum KeychainStore {
    static let serviceName = "app.soundbean.vault"
    static let defaultRailwayEndpoint = "https://soundbean-api-production.up.railway.app"

    private static let cloudSessionAccount = "cloud.railway.session"
    private static let deviceAuthPrefix = "d3200.auth."
    private static let freshInstallSentinelKey = "app.soundbean.install_sentinel.v1"
    private static let vaultLock = NSLock()

    /// Purges orphan Keychain items (`app.soundbean.vault`) after a clean app uninstall/wipe + reinstall,
    /// while preserving credentials on in-place app updates where `library.json` already exists.
    static func purgeOrphanKeychainOnFreshInstallIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: freshInstallSentinelKey) else { return }
        let libraryURL = defaultAppSupportDirectory().appendingPathComponent("library.json")
        if !FileManager.default.fileExists(atPath: libraryURL.path) {
            clearAllVaultItems()
        }
        defaults.set(true, forKey: freshInstallSentinelKey)
    }

    /// Wipes all saved Railway sessions and D3200 `0B/8B` binding keys in the target vault.
    static func clearAllVaultItems(appSupportDirectory: URL? = nil) {
        let dir = appSupportDirectory ?? defaultAppSupportDirectory()
        vaultLock.lock()
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(".vault.json"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("cloud_session.json"))
        vaultLock.unlock()

        guard !isIsolatedDirectory(appSupportDirectory) else { return }
        #if os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        #else
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
        ]
        #endif
        _ = SecItemDelete(query as CFDictionary)
    }

    // MARK: - Cloud Session

    static func loadCloudSession(appSupportDirectory: URL? = nil) -> CloudSessionCredentials? {
        if let data = readData(account: cloudSessionAccount, appSupportDirectory: appSupportDirectory),
           let decoded = try? JSONDecoder().decode(CloudSessionCredentials.self, from: data),
           decoded.isValid {
            return decoded
        }

        // First-launch bootstrap adoption from `<appSupport>/cloud_session.json` if present.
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
            if saveCloudSession(creds, appSupportDirectory: appSupportDirectory) {
                try? FileManager.default.removeItem(at: bootstrapURL)
            }
            return creds
        }
        return nil
    }

    @discardableResult
    static func saveCloudSession(_ creds: CloudSessionCredentials, appSupportDirectory: URL? = nil) -> Bool {
        guard let data = try? JSONEncoder().encode(creds) else { return false }
        return writeData(data, account: cloudSessionAccount, appSupportDirectory: appSupportDirectory)
    }

    static func clearCloudSession(appSupportDirectory: URL? = nil) {
        deleteData(account: cloudSessionAccount, appSupportDirectory: appSupportDirectory)
    }

    // MARK: - D3200 0B/8B Binding Key Vault

    static func loadDeviceAuth(serialNumber: String?, appSupportDirectory: URL? = nil) -> DeviceAuthCredentials? {
        let key = normalizedSerialKey(serialNumber)
        if let data = readData(account: deviceAuthPrefix + key, appSupportDirectory: appSupportDirectory),
           let creds = try? JSONDecoder().decode(DeviceAuthCredentials.self, from: data),
           creds.isValid {
            return creds
        }
        // Fallback to pre-connect `"default"` entry (e.g. btsnoop/manual key imported before 01/01 SN handshake).
        if key != "default",
           let data = readData(account: deviceAuthPrefix + "default", appSupportDirectory: appSupportDirectory),
           let creds = try? JSONDecoder().decode(DeviceAuthCredentials.self, from: data),
           creds.isValid {
            return creds
        }
        return nil
    }

    static func saveDeviceAuth(_ creds: DeviceAuthCredentials, serialNumber: String?, appSupportDirectory: URL? = nil) {
        guard creds.isValid, let data = try? JSONEncoder().encode(creds) else { return }
        let key = normalizedSerialKey(serialNumber)
        _ = writeData(data, account: deviceAuthPrefix + key, appSupportDirectory: appSupportDirectory)
        // Mirror to "default" so pre-01/01 handshake (when serialNumber is not yet known) can authenticate immediately.
        if key != "default" {
            _ = writeData(data, account: deviceAuthPrefix + "default", appSupportDirectory: appSupportDirectory)
        }
    }

    static func clearDeviceAuth(serialNumber: String?, appSupportDirectory: URL? = nil) {
        let key = normalizedSerialKey(serialNumber)
        deleteData(account: deviceAuthPrefix + key, appSupportDirectory: appSupportDirectory)
        if key == "default" { return }
        deleteData(account: deviceAuthPrefix + "default", appSupportDirectory: appSupportDirectory)
    }

    private static func normalizedSerialKey(_ sn: String?) -> String {
        let clean = sn?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return clean.isEmpty ? "default" : clean
    }

    // MARK: - Storage Backend Routing

    static func defaultAppSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SoundBean", isDirectory: true)
    }

    private static func isIsolatedDirectory(_ dir: URL?) -> Bool {
        guard let dir else { return false }
        return dir.standardizedFileURL != defaultAppSupportDirectory().standardizedFileURL
    }

    @discardableResult
    private static func writeData(_ data: Data, account: String, appSupportDirectory: URL?) -> Bool {
        if isIsolatedDirectory(appSupportDirectory), let dir = appSupportDirectory {
            return writeLocalVault(data, account: account, directory: dir)
        }

        #if os(macOS)
        let savedVault = writeLocalVault(data, account: account, directory: defaultAppSupportDirectory())
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            query.removeValue(forKey: kSecUseAuthenticationUI as String)
            var insert = query
            for (k, v) in attributes { insert[k] = v }
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        return savedVault || status == errSecSuccess
        #else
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
        #endif
    }

    private static func readData(account: String, appSupportDirectory: URL?) -> Data? {
        if isIsolatedDirectory(appSupportDirectory), let dir = appSupportDirectory {
            return readLocalVault(account: account, directory: dir)
        }

        #if os(macOS)
        let defaultDir = defaultAppSupportDirectory()
        if let vaultData = readLocalVault(account: account, directory: defaultDir) {
            return vaultData
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            _ = writeLocalVault(data, account: account, directory: defaultDir)
            return data
        }
        return nil
        #else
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
        #endif
    }

    private static func deleteData(account: String, appSupportDirectory: URL?) {
        if isIsolatedDirectory(appSupportDirectory), let dir = appSupportDirectory {
            deleteLocalVault(account: account, directory: dir)
            return
        }

        #if os(macOS)
        deleteLocalVault(account: account, directory: defaultAppSupportDirectory())
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        _ = SecItemDelete(query as CFDictionary)
        #else
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(query as CFDictionary)
        #endif
    }

    // MARK: - Owner-Only (`0600`) File Vault

    private static func vaultFileURL(in directory: URL) -> URL {
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory.appendingPathComponent(".vault.json")
    }

    private static func loadVaultMap(in directory: URL) -> [String: String] {
        let url = vaultFileURL(in: directory)
        guard let raw = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: raw) else {
            return [:]
        }
        return map
    }

    @discardableResult
    private static func saveVaultMap(_ map: [String: String], in directory: URL) -> Bool {
        guard let encoded = try? JSONEncoder().encode(map) else { return false }
        let fm = FileManager.default
        let targetURL = vaultFileURL(in: directory)
        let tempURL = directory.appendingPathComponent(".vault.\(UUID().uuidString).tmp")
        // Create temp file with 0600 permissions at birth (no 0644 window).
        guard fm.createFile(atPath: tempURL.path, contents: encoded, attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        do {
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: targetURL)
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
            return true
        } catch {
            try? fm.removeItem(at: tempURL)
            return false
        }
    }

    @discardableResult
    private static func writeLocalVault(_ data: Data, account: String, directory: URL) -> Bool {
        vaultLock.lock()
        defer { vaultLock.unlock() }
        var map = loadVaultMap(in: directory)
        map[account] = data.base64EncodedString()
        return saveVaultMap(map, in: directory)
    }

    private static func readLocalVault(account: String, directory: URL) -> Data? {
        vaultLock.lock()
        defer { vaultLock.unlock() }
        guard let b64 = loadVaultMap(in: directory)[account] else { return nil }
        return Data(base64Encoded: b64)
    }

    private static func deleteLocalVault(account: String, directory: URL) {
        vaultLock.lock()
        defer { vaultLock.unlock() }
        var map = loadVaultMap(in: directory)
        map.removeValue(forKey: account)
        _ = saveVaultMap(map, in: directory)
    }
}

enum HostNameHelper {
    static func currentDeviceName() -> String {
        #if os(macOS)
        return friendlyDisplayName(Host.current().localizedName ?? "Mac", fallback: "Mac")
        #else
        return friendlyDisplayName(ProcessInfo.processInfo.hostName, fallback: "iPhone")
        #endif
    }

    /// Converts raw mDNS hostnames like `charlies-iphone-17.local` into clean human titles (`Charlies iPhone 17`),
    /// maps cellular fallback `localhost` to a friendly device label, and preserves space-formatted names.
    static func friendlyDisplayName(_ raw: String, fallback: String = "已配对设备") -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return fallback }

        for suffix in [".localdomain.", ".localdomain", ".local.", ".local", ".lan.", ".lan"]
            where cleaned.lowercased().hasSuffix(suffix) {
            cleaned.removeLast(suffix.count)
            break
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.lowercased() == "localhost" {
            return fallback
        }

        if !cleaned.contains(" ") && cleaned.contains("-") {
            let appleTokens: [String: String] = [
                "iphone": "iPhone",
                "ipad": "iPad",
                "macbook": "MacBook",
                "imac": "iMac",
                "mac": "Mac",
                "airpods": "AirPods",
                "pro": "Pro",
                "air": "Air",
                "max": "Max",
                "mini": "mini",
                "plus": "Plus",
                "ultra": "Ultra",
                "se": "SE",
            ]
            let parts = cleaned.split(separator: "-").map { token -> String in
                let sub = String(token)
                if let mapped = appleTokens[sub.lowercased()] {
                    return mapped
                }
                guard let first = sub.first else { return sub }
                return first.uppercased() + sub.dropFirst()
            }
            if !parts.isEmpty {
                return parts.joined(separator: " ")
            }
        }
        return cleaned
    }

    static var platformSlug: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }
}
