import Foundation
import Observation

enum RecordingSource: String, Sendable, Codable, Equatable, CaseIterable {
    case d3200 = "d3200"
    case feishuMinutes = "feishu_minutes"

    var badgeTitle: String {
        switch self {
        case .d3200: return "录音豆"
        case .feishuMinutes: return "飞书妙记"
        }
    }
}

enum CloudSyncStatus: String, Sendable, Codable, Equatable {
    case localOnly
    case pendingUpload
    case uploading
    case synced
    case failed

    var label: String {
        switch self {
        case .localOnly: return "待上云"
        case .pendingUpload, .uploading: return "上传云端中"
        case .synced: return "已上云"
        case .failed: return "云端重试中"
        }
    }
}

struct TranscriptSegment: Sendable, Codable, Equatable, Identifiable {
    var startMs: Int
    var endMs: Int
    var speaker: String?
    var text: String

    var id: String { "\(startMs)-\(endMs)-\(speaker ?? "")-\(text.prefix(12))" }
}

struct DigestChapter: Sendable, Codable, Equatable, Identifiable {
    var title: String
    var startMs: Int?
    var summary: String?

    var id: String { "\(startMs ?? 0)-\(title)" }
}

/// Resilient AI digest representation compatible with both Apple FoundationModels and Feishu Minutes OpenAPI payloads.
struct RecordingDigest: Sendable, Codable, Equatable {
    var provider: String
    var summary: String
    var todos: [String]
    var chapters: [DigestChapter]
    var keywords: [String]

    init(
        provider: String = "apple_intelligence",
        summary: String = "",
        todos: [String] = [],
        chapters: [DigestChapter] = [],
        keywords: [String] = []
    ) {
        self.provider = provider
        self.summary = summary
        self.todos = todos
        self.chapters = chapters
        self.keywords = keywords
    }

    private enum CodingKeys: String, CodingKey {
        case provider, summary, todos, chapters, keywords
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.provider = (try? c.decode(String.self, forKey: .provider)) ?? "ai"
        self.summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        self.keywords = (try? c.decode([String].self, forKey: .keywords)) ?? []

        if let strTodos = try? c.decode([String].self, forKey: .todos) {
            self.todos = strTodos
        } else if let objTodos = try? c.decode([[String: String]].self, forKey: .todos) {
            self.todos = objTodos.compactMap { $0["content"] ?? $0["text"] ?? $0["title"] }.filter { !$0.isEmpty }
        } else {
            self.todos = []
        }

        if let typedChapters = try? c.decode([DigestChapter].self, forKey: .chapters) {
            self.chapters = typedChapters
        } else if let rawChapters = try? c.decode([[String: String]].self, forKey: .chapters) {
            self.chapters = rawChapters.compactMap { dict in
                guard let t = dict["title"] ?? dict["heading"], !t.isEmpty else { return nil }
                return DigestChapter(title: t, startMs: nil, summary: dict["summary"] ?? dict["content"])
            }
        } else {
            self.chapters = []
        }
    }
}

struct RecordingItem: Sendable, Codable, Equatable, Identifiable {
    var id: String
    var source: RecordingSource
    var deviceSn: String?
    var deviceFileId: UInt32?
    var feishuMinuteToken: String?
    var feishuMinuteUrl: String?
    var feishuNoteId: String?
    var title: String
    var recordedAt: Date
    var durationMs: Int
    var sizeBytes: Int
    /// Relative filename inside `recordingsDirectory` so iOS container relocation across Xcode builds never breaks audio links.
    var localAudioFilename: String?
    var audioS3Key: String?
    var audioFormat: String?
    var highlightsMs: [Int]
    var speakerAliases: [String: String]
    var transcriptText: String
    var transcriptSegments: [TranscriptSegment]
    var translations: [String: String]
    var aiDigest: RecordingDigest?
    var sttProvider: String?
    var sourceLanguage: String?
    var syncStatus: CloudSyncStatus
    var cloudRevision: Int
    var updatedAt: Date

    init(
        id: String = UUID().uuidString.lowercased(),
        source: RecordingSource = .d3200,
        deviceSn: String? = nil,
        deviceFileId: UInt32? = nil,
        feishuMinuteToken: String? = nil,
        feishuMinuteUrl: String? = nil,
        feishuNoteId: String? = nil,
        title: String,
        recordedAt: Date = .now,
        durationMs: Int = 0,
        sizeBytes: Int = 0,
        localAudioFilename: String? = nil,
        audioS3Key: String? = nil,
        audioFormat: String? = nil,
        highlightsMs: [Int] = [],
        speakerAliases: [String: String] = [:],
        transcriptText: String = "",
        transcriptSegments: [TranscriptSegment] = [],
        translations: [String: String] = [:],
        aiDigest: RecordingDigest? = nil,
        sttProvider: String? = nil,
        sourceLanguage: String? = nil,
        syncStatus: CloudSyncStatus = .pendingUpload,
        cloudRevision: Int = 0,
        updatedAt: Date = .now
    ) {
        self.id = id.lowercased()
        self.source = source
        self.deviceSn = deviceSn?.lowercased()
        self.deviceFileId = deviceFileId
        self.feishuMinuteToken = feishuMinuteToken
        self.feishuMinuteUrl = feishuMinuteUrl
        self.feishuNoteId = feishuNoteId
        self.title = title
        self.recordedAt = recordedAt
        self.durationMs = durationMs
        self.sizeBytes = sizeBytes
        self.localAudioFilename = localAudioFilename
        self.audioS3Key = audioS3Key
        self.audioFormat = audioFormat
        self.highlightsMs = Array(Set(highlightsMs)).sorted()
        self.speakerAliases = speakerAliases
        self.transcriptText = transcriptText
        self.transcriptSegments = transcriptSegments
        self.translations = translations
        self.aiDigest = aiDigest
        self.sttProvider = sttProvider
        self.sourceLanguage = sourceLanguage
        self.syncStatus = syncStatus
        self.cloudRevision = cloudRevision
        self.updatedAt = updatedAt
    }

    var hasHighlights: Bool { !highlightsMs.isEmpty }
    var hasTranscript: Bool { !transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !transcriptSegments.isEmpty }
    var hasDigest: Bool { aiDigest != nil && !(aiDigest?.summary.isEmpty ?? true && (aiDigest?.todos.isEmpty ?? true)) }

    func displaySpeaker(for rawSpeaker: String?) -> String? {
        let cleaned = rawSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleaned.isEmpty else { return nil }
        if let alias = speakerAliases[cleaned]?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            return alias
        }
        return cleaned
    }

    var displayTranscriptText: String {
        guard !transcriptText.isEmpty, !speakerAliases.isEmpty else { return transcriptText }
        return transcriptText
            .components(separatedBy: "\n")
            .map { line in
                guard let colon = line.firstIndex(of: "：") else { return line }
                let rawPrefix = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                if let alias = speakerAliases[rawPrefix]?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
                    return "\(alias)\(line[colon...])"
                }
                return line
            }
            .joined(separator: "\n")
    }

    var durationFormatted: String {
        Self.formatTimestamp(ms: durationMs)
    }

    static func formatTimestamp(ms: Int) -> String {
        let totalSec = max(0, ms / 1000)
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

struct SavedBeanDevice: Sendable, Codable, Equatable, Identifiable {
    var serialNumber: String
    var peripheralId: String?
    var bleMac: String?
    var name: String
    var firmware: String?
    var accountId: String?
    var hasBindingKey: Bool
    var updatedAt: Date

    var id: String { serialNumber.isEmpty ? (peripheralId ?? name) : serialNumber }
}

struct AppPreferences: Sendable, Codable, Equatable {
    var sourceLanguage: String = "zh-CN"
    var targetLanguage: String = "en-US"
    var autoPullOnConnect: Bool = true
    var autoTranscribeAfterPull: Bool = true
    var autoCloudSync: Bool = true
    var autoPushFeishu: Bool = true
    var findMyEnabled: Bool = false

    init(
        sourceLanguage: String = "zh-CN",
        targetLanguage: String = "en-US",
        autoPullOnConnect: Bool = true,
        autoTranscribeAfterPull: Bool = true,
        autoCloudSync: Bool = true,
        autoPushFeishu: Bool = true,
        findMyEnabled: Bool = false
    ) {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.autoPullOnConnect = autoPullOnConnect
        self.autoTranscribeAfterPull = autoTranscribeAfterPull
        self.autoCloudSync = autoCloudSync
        self.autoPushFeishu = autoPushFeishu
        self.findMyEnabled = findMyEnabled
    }

    private enum LegacyPreferenceKeys: String, CodingKey {
        case sttProvider, guestLanguage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try? decoder.container(keyedBy: LegacyPreferenceKeys.self)
        let hasLegacySchema = (legacy?.contains(.sttProvider) == true) || (legacy?.contains(.guestLanguage) == true)
        var src = (try? c.decodeIfPresent(String.self, forKey: .sourceLanguage)) ?? "zh-CN"
        let tgt = (try? c.decodeIfPresent(String.self, forKey: .targetLanguage)) ?? "en-US"
        // Self-heal legacy CommunicationView configs where swapping languages left both source & target as en-US.
        if hasLegacySchema && src == tgt && tgt == "en-US" {
            src = "zh-CN"
        }
        self.sourceLanguage = src
        self.targetLanguage = tgt
        self.autoPullOnConnect = (try? c.decodeIfPresent(Bool.self, forKey: .autoPullOnConnect)) ?? true
        self.autoTranscribeAfterPull = (try? c.decodeIfPresent(Bool.self, forKey: .autoTranscribeAfterPull)) ?? true
        self.autoCloudSync = (try? c.decodeIfPresent(Bool.self, forKey: .autoCloudSync)) ?? true
        self.autoPushFeishu = (try? c.decodeIfPresent(Bool.self, forKey: .autoPushFeishu)) ?? true
        self.findMyEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .findMyEnabled)) ?? false
    }
}

private struct PersistedLibrarySnapshot: Codable {
    var recordings: [RecordingItem] = []
    var deletedRecordingIds: [String] = []
    var cloudDeletedBeanKeys: [String] = []
    var devices: [SavedBeanDevice] = []
    var lastConnectedPeripheralId: String?
    var lastConnectedSerialNumber: String?
    var lastSyncRevision: Int = 0
    var preferences = AppPreferences()

    init(
        recordings: [RecordingItem] = [],
        deletedRecordingIds: [String] = [],
        cloudDeletedBeanKeys: [String] = [],
        devices: [SavedBeanDevice] = [],
        lastConnectedPeripheralId: String? = nil,
        lastConnectedSerialNumber: String? = nil,
        lastSyncRevision: Int = 0,
        preferences: AppPreferences = AppPreferences()
    ) {
        self.recordings = recordings
        self.deletedRecordingIds = deletedRecordingIds
        self.cloudDeletedBeanKeys = cloudDeletedBeanKeys
        self.devices = devices
        self.lastConnectedPeripheralId = lastConnectedPeripheralId
        self.lastConnectedSerialNumber = lastConnectedSerialNumber
        self.lastSyncRevision = lastSyncRevision
        self.preferences = preferences
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.recordings = (try? c.decodeIfPresent([RecordingItem].self, forKey: .recordings)) ?? []
        self.deletedRecordingIds = (try? c.decodeIfPresent([String].self, forKey: .deletedRecordingIds)) ?? []
        self.cloudDeletedBeanKeys = (try? c.decodeIfPresent([String].self, forKey: .cloudDeletedBeanKeys)) ?? []
        self.devices = (try? c.decodeIfPresent([SavedBeanDevice].self, forKey: .devices)) ?? []
        self.lastConnectedPeripheralId = try? c.decodeIfPresent(String.self, forKey: .lastConnectedPeripheralId)
        self.lastConnectedSerialNumber = try? c.decodeIfPresent(String.self, forKey: .lastConnectedSerialNumber)
        self.lastSyncRevision = (try? c.decodeIfPresent(Int.self, forKey: .lastSyncRevision)) ?? 0
        self.preferences = (try? c.decodeIfPresent(AppPreferences.self, forKey: .preferences)) ?? AppPreferences()
    }
}

/// Local-first atomic library store for recordings, paired D3200 devices, preferences, and sync cursors.
@MainActor
@Observable
final class RecordingStore {
    let baseDirectory: URL
    let recordingsDirectory: URL
    private let snapshotURL: URL
    var onRecordingRekeyed: (@MainActor (_ oldId: String, _ newId: String) -> Void)?

    private(set) var recordings: [RecordingItem] = []
    private(set) var deletedRecordingIds: Set<String> = []
    private(set) var cloudDeletedBeanKeys: Set<String> = []
    private(set) var devices: [SavedBeanDevice] = []
    var lastConnectedPeripheralId: String? { didSet { save() } }
    var lastConnectedSerialNumber: String? { didSet { save() } }
    var lastSyncRevision: Int = 0 { didSet { save() } }
    var preferences = AppPreferences() { didSet { save() } }

    private var isLoading = false

    init(baseDirectory: URL? = nil) {
        if baseDirectory == nil {
            KeychainStore.purgeOrphanKeychainOnFreshInstallIfNeeded()
        }
        let dir = baseDirectory ?? KeychainStore.defaultAppSupportDirectory()
        self.baseDirectory = dir
        self.recordingsDirectory = dir.appendingPathComponent("Recordings", isDirectory: true)
        self.snapshotURL = dir.appendingPathComponent("library.json")
        prepareDirectories()
        load()
        healPoisonedAudioCache()
    }

    private func prepareDirectories() {
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: baseDirectory.path
        )
        #endif
    }

    static let defaultAudioCacheLimitBytes: Int64 = 500 * 1024 * 1024

    func localAudioURL(for item: RecordingItem) -> URL? {
        guard let filename = item.localAudioFilename, !filename.isEmpty else { return nil }
        let url = recordingsDirectory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Updates modification date on playback so recently played cloud audio stays warm in the 500 MB LRU cache.
    func touchCachedAudio(for item: RecordingItem) {
        guard let url = localAudioURL(for: item) else { return }
        let now = Date.now
        let caf = url.deletingPathExtension().appendingPathExtension("caf")
        for u in [url, caf] where FileManager.default.fileExists(atPath: u.path) {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: u.path)
        }
    }

    private func relatedAudioURLs(for filename: String) -> [URL] {
        let base = recordingsDirectory.appendingPathComponent(filename)
        let stem = base.deletingPathExtension()
        var urls: [URL] = [
            base,
            stem.appendingPathExtension("caf"),
            stem.appendingPathExtension("opus"),
            stem.appendingPathExtension("ogg"),
            stem.appendingPathExtension("m4a"),
            stem.appendingPathExtension("mp4"),
            stem.appendingPathExtension("mp3"),
            base.appendingPathExtension("wave.json"),
            stem.appendingPathExtension("ogg").appendingPathExtension("wave.json"),
            stem.appendingPathExtension("m4a").appendingPathExtension("wave.json"),
        ]
        var seen = Set<String>()
        urls = urls.filter { seen.insert($0.path).inserted }
        return urls
    }

    /// Purges legacy poisoned `.ogg` / `.caf` / `.wave.json` cache files where non-Ogg media (e.g. Feishu `.m4a` / `.mp4`)
    /// was previously saved under `.ogg` and sliced into static-noise `.caf`, and resets stale `audioFormat = "ogg"`.
    @discardableResult
    func healPoisonedAudioCache() -> Int {
        var healedCount = 0
        var mutated = false
        for idx in recordings.indices {
            if recordings[idx].source == .feishuMinutes
                && recordings[idx].audioS3Key == nil
                && recordings[idx].audioFormat?.lowercased() == "ogg" {
                recordings[idx].audioFormat = nil
                mutated = true
            }
            guard let filename = recordings[idx].localAudioFilename, !filename.isEmpty else { continue }
            let url = recordingsDirectory.appendingPathComponent(filename)
            guard FileManager.default.fileExists(atPath: url.path) else {
                recordings[idx].localAudioFilename = nil
                mutated = true
                continue
            }
            let ext = (filename as NSString).pathExtension.lowercased()
            if ext != "opus" {
                let head = OggOpusMuxer.readFileMagic(at: url) ?? Data()
                let magic = OggOpusMuxer.detectContainerExtension(head)
                let isPoisoned = (ext == "ogg" && magic != "ogg") || magic == nil
                if isPoisoned {
                    for u in relatedAudioURLs(for: filename) {
                        try? FileManager.default.removeItem(at: u)
                    }
                    recordings[idx].localAudioFilename = nil
                    if recordings[idx].audioS3Key == nil {
                        recordings[idx].audioFormat = nil
                    }
                    healedCount += 1
                    mutated = true
                }
            }
        }
        if mutated { save() }
        return healedCount
    }

    private func renameLocalAudioFiles(oldId: String, newId: String, currentFilename: String?) -> String? {
        guard let oldFile = currentFilename, !oldFile.isEmpty else { return nil }
        guard oldFile.lowercased().hasPrefix(oldId.lowercased()) else { return oldFile }
        let ext = (oldFile as NSString).pathExtension
        let newFile = ext.isEmpty ? newId : "\(newId).\(ext)"
        let oldURL = recordingsDirectory.appendingPathComponent(oldFile)
        let newURL = recordingsDirectory.appendingPathComponent(newFile)
        if FileManager.default.fileExists(atPath: oldURL.path) {
            try? FileManager.default.removeItem(at: newURL)
            if (try? FileManager.default.moveItem(at: oldURL, to: newURL)) == nil {
                return oldFile
            }
        }
        for sibExt in ["caf", "wave.json"] {
            let oldSib = sibExt == "wave.json"
                ? oldURL.appendingPathExtension("wave.json")
                : oldURL.deletingPathExtension().appendingPathExtension(sibExt)
            let newSib = sibExt == "wave.json"
                ? newURL.appendingPathExtension("wave.json")
                : newURL.deletingPathExtension().appendingPathExtension(sibExt)
            if FileManager.default.fileExists(atPath: oldSib.path) {
                try? FileManager.default.removeItem(at: newSib)
                try? FileManager.default.moveItem(at: oldSib, to: newSib)
            }
        }
        return newFile
    }

    /// Calculates total disk usage of local audio cache (excluding active `.opus.part` transfer breakpoints).
    func audioCacheBytes() -> Int64 {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: recordingsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    private func protectedAudioFilenames(excludingFilenames: Set<String>) -> Set<String> {
        var protectedNames = excludingFilenames
        for rec in recordings where rec.syncStatus != .synced || rec.audioS3Key == nil {
            if let filename = rec.localAudioFilename, !filename.isEmpty {
                for u in relatedAudioURLs(for: filename) {
                    protectedNames.insert(u.lastPathComponent)
                }
            }
        }
        return protectedNames
    }

    /// Disk bytes eligible to be cleared by `clearSyncedAudioCache()` (excludes unsynced uploads and live recording streams).
    func clearableAudioCacheBytes(excludingFilenames: Set<String> = []) -> Int64 {
        let protectedNames = protectedAudioFilenames(excludingFilenames: excludingFilenames)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: recordingsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  !protectedNames.contains(url.lastPathComponent) else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    /// Transparent 500 MB LRU cache eviction: only evicts recordings safely persisted in Railway S3 (`synced` + `audioS3Key != nil`).
    func pruneAudioCacheIfNeeded(maxBytes: Int64 = defaultAudioCacheLimitBytes) {
        var total = audioCacheBytes()
        guard total > maxBytes else { return }

        let candidates: [(id: String, filename: String, accessedAt: Date)] = recordings.compactMap { rec in
            guard rec.syncStatus == .synced,
                  rec.audioS3Key != nil,
                  let filename = rec.localAudioFilename,
                  let url = localAudioURL(for: rec) else { return nil }
            let mdate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? rec.updatedAt
            return (rec.id, filename, mdate)
        }.sorted { $0.accessedAt < $1.accessedAt }

        var mutated = false
        for c in candidates where total > maxBytes {
            var freed: Int64 = 0
            for u in relatedAudioURLs(for: c.filename) where FileManager.default.fileExists(atPath: u.path) {
                let sz = Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if (try? FileManager.default.removeItem(at: u)) != nil {
                    freed += sz
                }
            }
            if let idx = recordings.firstIndex(where: { $0.id == c.id }) {
                recordings[idx].localAudioFilename = nil
                mutated = true
            }
            total = max(0, total - freed)
        }
        if mutated { save() }
    }

    /// Clears all local cached audio files for cloud-synced recordings (preserving unsynced uploads, live recordings, and active transfer breakpoints).
    @discardableResult
    func clearSyncedAudioCache(excludingFilenames: Set<String> = []) -> Int64 {
        let protectedNames = protectedAudioFilenames(excludingFilenames: excludingFilenames)

        var freed: Int64 = 0
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: recordingsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in urls {
                guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      vals.isRegularFile == true,
                      !protectedNames.contains(url.lastPathComponent) else { continue }
                let sz = Int64(vals.fileSize ?? 0)
                if (try? FileManager.default.removeItem(at: url)) != nil {
                    freed += sz
                }
            }
        }

        var mutated = false
        for idx in recordings.indices where recordings[idx].syncStatus == .synced && recordings[idx].audioS3Key != nil {
            if recordings[idx].localAudioFilename != nil {
                recordings[idx].localAudioFilename = nil
                mutated = true
            }
        }
        if mutated { save() }
        return freed
    }

    private static func beanFileKey(deviceSn: String?, fileId: UInt32) -> String {
        let sn = deviceSn?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return "\(sn):\(fileId)"
    }

    func markBeanFileCloudDeleted(deviceSn: String?, fileId: UInt32) {
        cloudDeletedBeanKeys.insert(Self.beanFileKey(deviceSn: deviceSn, fileId: fileId))
        save()
    }

    func clearBeanFileCloudDeleted(deviceSn: String?, fileId: UInt32) {
        let exact = Self.beanFileKey(deviceSn: deviceSn, fileId: fileId)
        let wildcard = ":\(fileId)"
        if cloudDeletedBeanKeys.remove(exact) != nil || cloudDeletedBeanKeys.remove(wildcard) != nil {
            save()
        }
    }

    func isBeanFileCloudDeleted(deviceSn: String?, fileId: UInt32) -> Bool {
        cloudDeletedBeanKeys.contains(Self.beanFileKey(deviceSn: deviceSn, fileId: fileId))
            || cloudDeletedBeanKeys.contains(":\(fileId)")
    }

    func recording(byId id: String) -> RecordingItem? {
        recordings.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    func recording(deviceSn: String?, deviceFileId: UInt32) -> RecordingItem? {
        recordings.first { rec in
            guard rec.deviceFileId == deviceFileId else { return false }
            if let sn = deviceSn?.lowercased(), !sn.isEmpty,
               let rSn = rec.deviceSn?.lowercased(), !rSn.isEmpty {
                return sn == rSn
            }
            return true
        }
    }

    @discardableResult
    func upsert(_ incoming: RecordingItem, markPendingSync: Bool = true) -> RecordingItem {
        var item = incoming
        item.id = item.id.lowercased()
        item.highlightsMs = Array(Set(item.highlightsMs)).sorted()
        if markPendingSync && item.syncStatus != .uploading {
            item.syncStatus = .pendingUpload
            item.updatedAt = .now
        }

        let matchIdx = recordings.firstIndex { existing in
            if existing.id == item.id { return true }
            if let sn = item.deviceSn, !sn.isEmpty,
               let fid = item.deviceFileId,
               existing.deviceSn == sn && existing.deviceFileId == fid {
                return true
            }
            if let tk = item.feishuMinuteToken, !tk.isEmpty,
               existing.feishuMinuteToken == tk {
                return true
            }
            return false
        }

        if let idx = matchIdx {
            let ex = recordings[idx]
            let isAuthoritativeCloudRow = !markPendingSync && item.cloudRevision > 0
            // Adopt canonical cloud UUID if two devices imported the same bean file / Feishu Minute independently!
            var didRekeyFrom: String?
            if isAuthoritativeCloudRow && ex.id != item.id {
                item.localAudioFilename = renameLocalAudioFiles(
                    oldId: ex.id,
                    newId: item.id,
                    currentFilename: ex.localAudioFilename
                ) ?? item.localAudioFilename
                didRekeyFrom = ex.id
            } else {
                item.id = ex.id
                if item.localAudioFilename == nil { item.localAudioFilename = ex.localAudioFilename }
            }

            if item.audioS3Key == nil { item.audioS3Key = ex.audioS3Key }
            if item.audioFormat == nil && !(item.source == .feishuMinutes && item.audioS3Key == nil) {
                item.audioFormat = ex.audioFormat
            }
            if let curLocal = item.localAudioFilename,
               let curFmt = item.audioFormat?.lowercased(), !curFmt.isEmpty,
               (curLocal as NSString).pathExtension.lowercased() != curFmt,
               item.audioS3Key != nil {
                // Cloud media format upgraded (e.g. archived `.m4a` replaced a prior extension); drop mismatched local cache.
                for u in relatedAudioURLs(for: curLocal) {
                    try? FileManager.default.removeItem(at: u)
                }
                item.localAudioFilename = nil
            }
            if item.deviceSn == nil { item.deviceSn = ex.deviceSn }
            if item.deviceFileId == nil { item.deviceFileId = ex.deviceFileId }
            if item.feishuMinuteToken == nil { item.feishuMinuteToken = ex.feishuMinuteToken }
            if item.feishuMinuteUrl == nil { item.feishuMinuteUrl = ex.feishuMinuteUrl }
            if item.durationMs <= 0 { item.durationMs = ex.durationMs }
            if item.sizeBytes <= 0 { item.sizeBytes = ex.sizeBytes }
            item.highlightsMs = Array(Set(ex.highlightsMs + item.highlightsMs)).sorted()

            let preserveLocalDirty = isAuthoritativeCloudRow && (ex.syncStatus == .pendingUpload || ex.syncStatus == .failed)
            var mergedAliases = isAuthoritativeCloudRow ? item.speakerAliases : ex.speakerAliases
            if preserveLocalDirty {
                for (k, v) in ex.speakerAliases { mergedAliases[k] = v }
            } else if !isAuthoritativeCloudRow {
                for (k, v) in item.speakerAliases { mergedAliases[k] = v }
            }
            if isAuthoritativeCloudRow && !preserveLocalDirty {
                mergedAliases = mergedAliases.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
            item.speakerAliases = mergedAliases

            var mergedTrans = ex.translations
            for (k, v) in item.translations { mergedTrans[k] = v }
            if preserveLocalDirty {
                for (k, v) in ex.translations { mergedTrans[k] = v }
            }
            item.translations = mergedTrans

            if preserveLocalDirty {
                item.title = ex.title
                if !ex.transcriptText.isEmpty { item.transcriptText = ex.transcriptText }
                if !ex.transcriptSegments.isEmpty { item.transcriptSegments = ex.transcriptSegments }
                if ex.aiDigest != nil { item.aiDigest = ex.aiDigest }
                item.cloudRevision = ex.cloudRevision
                item.syncStatus = .pendingUpload
            } else {
                if item.transcriptText.isEmpty { item.transcriptText = ex.transcriptText }
                if item.transcriptSegments.isEmpty { item.transcriptSegments = ex.transcriptSegments }
                if item.aiDigest == nil { item.aiDigest = ex.aiDigest }
            }
            if item.cloudRevision == 0 { item.cloudRevision = ex.cloudRevision }
            recordings[idx] = item
            if let oldId = didRekeyFrom {
                onRecordingRekeyed?(oldId, item.id)
            }
        } else {
            if !markPendingSync && item.cloudRevision > 0 {
                item.speakerAliases = item.speakerAliases.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
            recordings.append(item)
        }

        deletedRecordingIds.remove(item.id)
        recordings.sort { $0.recordedAt > $1.recordedAt }
        save()
        return item
    }

    func update(_ id: String, markPendingSync: Bool = true, mutate: (inout RecordingItem) -> Void) {
        guard let idx = recordings.firstIndex(where: { $0.id == id.lowercased() }) else { return }
        var copy = recordings[idx]
        mutate(&copy)
        copy.highlightsMs = Array(Set(copy.highlightsMs)).sorted()
        if markPendingSync {
            copy.syncStatus = .pendingUpload
            copy.updatedAt = .now
        }
        recordings[idx] = copy
        recordings.sort { $0.recordedAt > $1.recordedAt }
        save()
    }

    func delete(id: String, recordRemoteTombstone: Bool = true) {
        let lower = id.lowercased()
        if let idx = recordings.firstIndex(where: { $0.id == lower }) {
            let removed = recordings.remove(at: idx)
            if let filename = removed.localAudioFilename {
                for u in relatedAudioURLs(for: filename) {
                    try? FileManager.default.removeItem(at: u)
                }
            }
            if recordRemoteTombstone && (removed.cloudRevision > 0 || removed.audioS3Key != nil) {
                deletedRecordingIds.insert(lower)
            }
            save()
        }
    }

    func rekeyRecording(from oldId: String, to canonicalId: String) {
        let lowerOld = oldId.lowercased()
        let lowerNew = canonicalId.lowercased()
        guard lowerOld != lowerNew,
              let idx = recordings.firstIndex(where: { $0.id == lowerOld }) else { return }
        if let dupIdx = recordings.firstIndex(where: { $0.id == lowerNew }), dupIdx != idx {
            recordings.remove(at: dupIdx)
        }
        if let targetIdx = recordings.firstIndex(where: { $0.id == lowerOld }) {
            recordings[targetIdx].localAudioFilename = renameLocalAudioFiles(
                oldId: lowerOld,
                newId: lowerNew,
                currentFilename: recordings[targetIdx].localAudioFilename
            )
            recordings[targetIdx].id = lowerNew
            save()
            onRecordingRekeyed?(lowerOld, lowerNew)
        }
    }

    func clearRemoteTombstone(id: String) {
        deletedRecordingIds.remove(id.lowercased())
        save()
    }

    func upsertDevice(_ device: SavedBeanDevice) {
        let matchingIndices = devices.indices.filter { idx in
            let existing = devices[idx]
            let snMatch = !existing.serialNumber.isEmpty && !device.serialNumber.isEmpty
                && existing.serialNumber.caseInsensitiveCompare(device.serialNumber) == .orderedSame
            let idMatch = existing.peripheralId != nil && device.peripheralId != nil
                && existing.peripheralId?.caseInsensitiveCompare(device.peripheralId ?? "") == .orderedSame
            let macMatch = existing.bleMac != nil && device.bleMac != nil
                && !(existing.bleMac?.isEmpty ?? true) && !(device.bleMac?.isEmpty ?? true)
                && existing.bleMac?.caseInsensitiveCompare(device.bleMac ?? "") == .orderedSame
            return snMatch || idMatch || macMatch
        }

        if let primaryIdx = matchingIndices.first {
            var merged = devices[primaryIdx]
            for extraIdx in matchingIndices.dropFirst() {
                let extra = devices[extraIdx]
                if merged.serialNumber.isEmpty && !extra.serialNumber.isEmpty { merged.serialNumber = extra.serialNumber }
                if merged.peripheralId == nil { merged.peripheralId = extra.peripheralId }
                if (merged.bleMac ?? "").isEmpty, let m = extra.bleMac, !m.isEmpty { merged.bleMac = m }
                if (merged.firmware ?? "").isEmpty, let f = extra.firmware, !f.isEmpty { merged.firmware = f }
                if (merged.accountId ?? "").isEmpty, let a = extra.accountId, !a.isEmpty { merged.accountId = a }
                merged.hasBindingKey = merged.hasBindingKey || extra.hasBindingKey
            }
            if !device.serialNumber.isEmpty { merged.serialNumber = device.serialNumber }
            if let p = device.peripheralId, !p.isEmpty { merged.peripheralId = p }
            if let m = device.bleMac, !m.isEmpty { merged.bleMac = m }
            if !device.name.isEmpty { merged.name = device.name }
            if let f = device.firmware, !f.isEmpty { merged.firmware = f }
            if let a = device.accountId, !a.isEmpty { merged.accountId = a }
            merged.hasBindingKey = merged.hasBindingKey || device.hasBindingKey
            merged.updatedAt = device.updatedAt
            devices[primaryIdx] = merged
            for extraIdx in matchingIndices.dropFirst().reversed() {
                devices.remove(at: extraIdx)
            }
        } else {
            devices.insert(device, at: 0)
        }
        save()
    }

    // MARK: - Rich Share Exporters (Markdown & SRT)

    static func exportMarkdown(for item: RecordingItem) -> String {
        var lines: [String] = []
        lines.append("# \(item.title)")
        lines.append("")
        let fmt = ISO8601DateFormatter()
        lines.append("- **来源**：\(item.source.badgeTitle)")
        lines.append("- **时间**：\(fmt.string(from: item.recordedAt))")
        lines.append("- **时长**：\(item.durationFormatted)")
        if let url = item.feishuMinuteUrl, !url.isEmpty {
            lines.append("- **飞书妙记**：\(url)")
        }
        if !item.highlightsMs.isEmpty {
            let stamps = item.highlightsMs.map { RecordingItem.formatTimestamp(ms: $0) }.joined(separator: "、")
            lines.append("- **重点标记 (★)**：\(stamps)")
        }
        lines.append("")

        if let digest = item.aiDigest {
            if !digest.summary.isEmpty {
                lines.append("## AI 摘要")
                lines.append(digest.summary)
                lines.append("")
            }
            if !digest.todos.isEmpty {
                lines.append("## 待办事项")
                for todo in digest.todos {
                    lines.append("- [ ] \(todo)")
                }
                lines.append("")
            }
            if !digest.chapters.isEmpty {
                lines.append("## 章节提纲")
                for ch in digest.chapters {
                    let prefix = ch.startMs.map { "[\(RecordingItem.formatTimestamp(ms: $0))] " } ?? ""
                    lines.append("- **\(prefix)\(ch.title)**\(ch.summary.map { "：\($0)" } ?? "")")
                }
                lines.append("")
            }
        }

        if !item.transcriptSegments.isEmpty {
            lines.append("## 逐字稿")
            for seg in item.transcriptSegments {
                let speaker = item.displaySpeaker(for: seg.speaker).map { "**\($0)** " } ?? ""
                lines.append("[\(RecordingItem.formatTimestamp(ms: seg.startMs))] \(speaker)\(seg.text)")
            }
        } else if !item.transcriptText.isEmpty {
            lines.append("## 逐字稿")
            lines.append(item.displayTranscriptText)
        }

        for (lang, translated) in item.translations.sorted(by: { $0.key < $1.key }) where !translated.isEmpty {
            lines.append("")
            lines.append("## 译文 (\(lang))")
            lines.append(translated)
        }
        return lines.joined(separator: "\n")
    }

    static func exportSRT(for item: RecordingItem) -> String {
        guard !item.transcriptSegments.isEmpty else {
            return item.displayTranscriptText
        }
        func srtTime(_ ms: Int) -> String {
            let clamped = max(0, ms)
            let h = clamped / 3_600_000
            let m = (clamped % 3_600_000) / 60_000
            let s = (clamped % 60_000) / 1_000
            let rem = clamped % 1_000
            return String(format: "%02d:%02d:%02d,%03d", h, m, s, rem)
        }
        return item.transcriptSegments.enumerated().map { idx, seg in
            let end = max(seg.startMs + 800, seg.endMs)
            let speaker = item.displaySpeaker(for: seg.speaker).map { "\($0): " } ?? ""
            return "\(idx + 1)\n\(srtTime(seg.startMs)) --> \(srtTime(end))\n\(speaker)\(seg.text)"
        }.joined(separator: "\n\n")
    }

    // MARK: - Atomic Persistence

    private func load() {
        isLoading = true
        defer { isLoading = false }
        guard let data = try? Data(contentsOf: snapshotURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snap = try? decoder.decode(PersistedLibrarySnapshot.self, from: data) else { return }
        self.recordings = snap.recordings.sorted { $0.recordedAt > $1.recordedAt }
        self.deletedRecordingIds = Set(snap.deletedRecordingIds)
        self.cloudDeletedBeanKeys = Set(snap.cloudDeletedBeanKeys)
        self.devices = snap.devices
        self.lastConnectedPeripheralId = snap.lastConnectedPeripheralId
        self.lastConnectedSerialNumber = snap.lastConnectedSerialNumber
        self.lastSyncRevision = snap.lastSyncRevision
        self.preferences = snap.preferences
    }

    func save() {
        guard !isLoading else { return }
        let snap = PersistedLibrarySnapshot(
            recordings: recordings,
            deletedRecordingIds: Array(deletedRecordingIds),
            cloudDeletedBeanKeys: Array(cloudDeletedBeanKeys),
            devices: devices,
            lastConnectedPeripheralId: lastConnectedPeripheralId,
            lastConnectedSerialNumber: lastConnectedSerialNumber,
            lastSyncRevision: lastSyncRevision,
            preferences: preferences
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snap) else { return }
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try? data.write(to: snapshotURL, options: options)
    }
}
