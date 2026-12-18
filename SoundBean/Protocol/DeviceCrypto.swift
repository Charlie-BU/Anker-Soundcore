import CommonCrypto
import CryptoKit
import Foundation

/// Parsed `1A/07` file head (>= 97 bytes when encrypted).
struct AudioFileSecretKey: Sendable, Equatable {
    let fileId: UInt32
    let fileSize: UInt32
    let nonce: Data // 16 bytes
    let encryptedFileKey: Data // 46 bytes
    let sessionNonce: Data // 16 bytes
    let errorCode: UInt8

    var hasEncryptedKeyMaterial: Bool {
        encryptedFileKey.contains(where: { $0 != 0 })
    }

    static func parseFrame(_ raw: Data) -> AudioFileSecretKey? {
        guard raw.count >= 97 else { return nil }
        let fileId = raw.readU32LE(at: 9)
        let fileSize = raw.readU32LE(at: 13)
        let nonce = raw.subdata(in: 17..<33)
        let encKey = raw.subdata(in: 33..<79)
        let sessNonce = raw.subdata(in: 79..<95)
        let err: UInt8 = raw[95]
        return AudioFileSecretKey(
            fileId: fileId,
            fileSize: fileSize,
            nonce: nonce,
            encryptedFileKey: encKey,
            sessionNonce: sessNonce,
            errorCode: err
        )
    }
}

/// Parsed `RX 0B/88` extended binding confirmation payload (firmware 03.56+):
/// `[flag(1B)] [0x41] [device_binding_pubkey(65B)] [0x20] [shared_secret(32B)]` = 100 bytes.
struct BindConfirmPayload: Sendable, Equatable {
    let flag: UInt8
    let devicePublicKey: Data // 65B uncompressed P-256
    let sharedSecret: Data // 32B raw ECDH X coordinate

    func deriveBindingKey() -> Data {
        DeviceCrypto.deriveBindingKey(sharedSecret: sharedSecret)
    }

    static func parse(_ payload: Data) -> BindConfirmPayload? {
        guard payload.count >= 100 else { return nil }
        let bytes = [UInt8](payload)
        let flag = bytes[0]
        let pubLen = Int(bytes[1])
        guard pubLen == 0x41 else { return nil }
        let secretLenOffset = 2 + pubLen
        guard bytes.count > secretLenOffset, bytes[secretLenOffset] == 0x20 else { return nil }
        let secretStart = secretLenOffset + 1
        guard bytes.count >= secretStart + 32 else { return nil }
        return BindConfirmPayload(
            flag: flag,
            devicePublicKey: Data(bytes[2..<(2 + pubLen)]),
            sharedSecret: Data(bytes[secretStart..<(secretStart + 32)])
        )
    }
}

/// Persistent `0B/8B` BLE session credentials for firmware `03.56 / 03.66+`.
struct DeviceAuthCredentials: Sendable, Codable, Equatable {
    var accountId: String
    var bindingKeyHex: String
    var email: String?

    var bindingKey: Data? {
        guard let d = Data(hexParsing: bindingKeyHex), d.count == 32 else { return nil }
        return d
    }

    var isValid: Bool {
        !accountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && bindingKey != nil
    }

    static func fromSharedSecret(accountId: String, sharedSecret: Data, email: String? = nil) -> DeviceAuthCredentials? {
        guard sharedSecret.count == 32 else { return nil }
        let key = DeviceCrypto.deriveBindingKey(sharedSecret: sharedSecret)
        let cleanEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DeviceAuthCredentials(
            accountId: accountId.trimmingCharacters(in: .whitespacesAndNewlines),
            bindingKeyHex: key.hexString(uppercase: false),
            email: (cleanEmail?.isEmpty == true) ? nil : cleanEmail
        )
    }
}

/// Per-file AES-256-CTR stream decryptor.
/// IV for slice `sequence`: `nonce[0..<12] || BE_UInt32(sequence * 10)` (160B slice = 10 AES blocks).
struct AesCtrStreamDecrypt: Sendable {
    let fileKey: Data
    let nonce: Data

    func buildCounter(blockIndex: UInt32) -> Data {
        var iv = Data(count: 16)
        let prefixCount = min(12, nonce.count)
        iv.replaceSubrange(0..<prefixCount, with: nonce.prefix(prefixCount))
        let counter = blockIndex &* 10
        iv[12] = UInt8((counter >> 24) & 0xFF)
        iv[13] = UInt8((counter >> 16) & 0xFF)
        iv[14] = UInt8((counter >> 8) & 0xFF)
        iv[15] = UInt8(counter & 0xFF)
        return iv
    }

    func decryptChunk(_ data: Data, sequence: UInt32) -> Data? {
        DeviceCrypto.aesCtrCrypt(data: data, key: fileKey, iv: buildCounter(blockIndex: sequence))
    }
}

/// ECDH (secp256r1) + HKDF-SHA256 + CommonCrypto AES-256-CTR for D3200 encryption & `0B/8B` authentication.
final class DeviceCrypto: @unchecked Sendable {
    static let fileKeyMagic = "soundcored3200" // 14 bytes ASCII
    static let hkdfSalt = Data([0x01, 0x02, 0x03])
    static let hkdfInfo = Data([0x01, 0x02, 0x03])

    private let lock = NSLock()
    private var privateKey: P256.KeyAgreement.PrivateKey?
    private(set) var sessionKey: Data?
    private var pendingBindPrivateKey: P256.KeyAgreement.PrivateKey?
    private var pendingBindAccountId: String?
    private var fileDecryptors: [String: AesCtrStreamDecrypt] = [:]

    var hasSession: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionKey?.count == 32
    }

    func ensureKeyPair() -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let existing = privateKey {
            return existing.publicKey.x963Representation
        }
        let generated = P256.KeyAgreement.PrivateKey()
        privateKey = generated
        return generated.publicKey.x963Representation
    }

    func startBindSession(accountId: String? = nil) -> (accountId: String, publicKey: Data) {
        lock.lock()
        defer { lock.unlock() }
        let key = P256.KeyAgreement.PrivateKey()
        let clean = accountId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedId = clean.isEmpty ? Self.generateAccountId() : clean
        pendingBindPrivateKey = key
        pendingBindAccountId = resolvedId
        return (resolvedId, key.publicKey.x963Representation)
    }

    func completeBindSession(_ confirm: BindConfirmPayload) -> (accountId: String, bindingKey: Data)? {
        lock.lock()
        let priv = pendingBindPrivateKey
        let id = pendingBindAccountId
        pendingBindPrivateKey = nil
        pendingBindAccountId = nil
        lock.unlock()

        guard let priv, let id,
              let expected = Self.computeSharedSecret(privateKey: priv, peerPublicUncompressed: confirm.devicePublicKey),
              expected == confirm.sharedSecret else {
            return nil
        }
        return (id, confirm.deriveBindingKey())
    }

    func clearBindSession() {
        lock.lock()
        pendingBindPrivateKey = nil
        pendingBindAccountId = nil
        lock.unlock()
    }

    func completeHandshake(devicePublicKey: Data, deviceSharedKey: Data) -> Bool {
        lock.lock()
        let priv: P256.KeyAgreement.PrivateKey = {
            if let existing = privateKey { return existing }
            let fresh = P256.KeyAgreement.PrivateKey()
            privateKey = fresh
            return fresh
        }()
        lock.unlock()

        guard devicePublicKey.count >= 64,
              let shared = Self.computeSharedSecret(privateKey: priv, peerPublicUncompressed: devicePublicKey),
              shared == deviceSharedKey.prefix(32) else {
            return false
        }

        let derived = Self.hkdfSHA256(ikm: shared, salt: Self.hkdfSalt, info: Self.hkdfInfo, outputByteCount: 32)
        lock.lock()
        sessionKey = derived
        lock.unlock()
        return true
    }

    func initFileDecrypt(fileId: String, encryptedFileKey: Data, sessionNonce: Data, nonce: Data) -> Bool {
        lock.lock()
        guard let sk = sessionKey, sk.count == 32 else {
            lock.unlock()
            return false
        }
        lock.unlock()

        guard sessionNonce.count == 16,
              let plain = Self.aesCtrCrypt(data: encryptedFileKey, key: sk, iv: sessionNonce),
              plain.count >= 46 else {
            return false
        }

        let magicData = plain.prefix(14)
        guard String(data: magicData, encoding: .utf8) == Self.fileKeyMagic else {
            return false
        }

        let remaining = plain.dropFirst(14)
        guard remaining.count >= 16 else { return false }
        let fileKey = remaining.count >= 32 ? Data(remaining.prefix(32)) : Data(remaining)
        let cleanNonce = nonce.count >= 12 ? Data(nonce.prefix(min(16, nonce.count))) : nonce

        lock.lock()
        fileDecryptors[fileId] = AesCtrStreamDecrypt(fileKey: fileKey, nonce: cleanNonce)
        lock.unlock()
        return true
    }

    func decryptChunk(fileId: String, sequence: UInt32, data: Data) -> Data? {
        lock.lock()
        let decryptor = fileDecryptors[fileId]
        lock.unlock()
        return decryptor?.decryptChunk(data, sequence: sequence)
    }

    func hasFileDecryptor(_ fileId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return fileDecryptors[fileId] != nil
    }

    func clearFile(_ fileId: String) {
        lock.lock()
        fileDecryptors.removeValue(forKey: fileId)
        lock.unlock()
    }

    func resetSession() {
        lock.lock()
        sessionKey = nil
        fileDecryptors.removeAll()
        lock.unlock()
    }

    // ── Static Primitives ────────────────────────────────────────────────

    static func generateAccountId() -> String {
        randomBytes(20).hexString(uppercase: false)
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    static func computeSharedSecret(
        privateKey: P256.KeyAgreement.PrivateKey,
        peerPublicUncompressed: Data
    ) -> Data? {
        let normalized: Data
        if peerPublicUncompressed.count >= 65 && peerPublicUncompressed[peerPublicUncompressed.startIndex] == 0x04 {
            normalized = Data(peerPublicUncompressed.prefix(65))
        } else if peerPublicUncompressed.count == 64 {
            normalized = Data([0x04]) + peerPublicUncompressed
        } else {
            return nil
        }
        guard let peerKey = try? P256.KeyAgreement.PublicKey(x963Representation: normalized),
              let secret = try? privateKey.sharedSecretFromKeyAgreement(with: peerKey) else {
            return nil
        }
        return secret.withUnsafeBytes { Data($0) }
    }

    static func hkdfSHA256(ikm: Data, salt: Data, info: Data, outputByteCount: Int = 32) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: outputByteCount
        )
        return key.withUnsafeBytes { Data($0) }
    }

    static func deriveBindingKey(sharedSecret: Data) -> Data {
        precondition(sharedSecret.count == 32, "Shared secret must be 32 bytes")
        return hkdfSHA256(ikm: sharedSecret, salt: hkdfSalt, info: hkdfInfo, outputByteCount: 32)
    }

    /// Build `TX 0B/8B` 62-byte payload for firmware 03.56 / 03.66+:
    /// `[len_ct] [AES-256-CTR(bindingKey, nonce, ascii(accountId) || u32_LE(ts))] [0x10] [nonce_16B]`.
    static func buildAuthPayload(
        accountId: String,
        bindingKey: Data,
        timestampSeconds: UInt32? = nil,
        nonce: Data? = nil
    ) -> Data? {
        let trimmed = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, bindingKey.count == 32 else { return nil }
        let idBytes = Data(trimmed.utf8)
        guard idBytes.count + 4 <= 255 else { return nil }

        let iv = nonce ?? randomBytes(16)
        guard iv.count == 16 else { return nil }

        let ts = timestampSeconds ?? UInt32(max(0, Int64(Date.now.timeIntervalSince1970)))
        var plaintext = Data(capacity: idBytes.count + 4)
        plaintext.append(idBytes)
        plaintext.append(Data.u32LE(ts))

        guard let ciphertext = aesCtrCrypt(data: plaintext, key: bindingKey, iv: iv) else { return nil }
        var out = Data(capacity: 2 + ciphertext.count + iv.count)
        out.append(UInt8(ciphertext.count & 0xFF))
        out.append(ciphertext)
        out.append(UInt8(iv.count & 0xFF))
        out.append(iv)
        return out
    }

    /// Hardware-accelerated Big-Endian AES-CTR (equivalent to JCE `AES/CTR/NoPadding`).
    static func aesCtrCrypt(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == 16 || key.count == 24 || key.count == 32 else { return nil }
        if data.isEmpty { return Data() }

        var paddedIV = Data(count: 16)
        let copyLen = min(16, iv.count)
        paddedIV.replaceSubrange(0..<copyLen, with: iv.prefix(copyLen))

        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            paddedIV.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }

        var out = Data(count: data.count)
        var moved = 0
        let updateStatus = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    data.count,
                    outPtr.baseAddress,
                    data.count,
                    &moved
                )
            }
        }
        guard updateStatus == kCCSuccess else { return nil }
        out.count = moved
        return out
    }
}
