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
        case .localOnly: return "仅本地"
        case .pendingUpload: return "待同步"
        case .uploading: return "同步中"
        case .synced: return "已上云"
        case .failed: return "同步重试"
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
        audioFormat: String? = "ogg",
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
    var sttProvider: String = "apple" // "apple" | "soniox" | "moss"
    var sourceLanguage: String = "zh-CN"
    var targetLanguage: String = "en-US"
    var guestLanguage: String = "en-US"
    var autoPullOnConnect: Bool = false
    var autoTranscribeAfterPull: Bool = true
    var autoCloudSync: Bool = true
    var findMyEnabled: Bool = false
}

private struct PersistedLibrarySnapshot: Codable {
    var recordings: [RecordingItem] = []
    var deletedRecordingIds: [String] = []
    var devices: [SavedBeanDevice] = []
    var lastConnectedPeripheralId: String?
    var lastConnectedSerialNumber: String?
    var lastSyncRevision: Int = 0
    var preferences = AppPreferences()
}

/// Local-first atomic library store for recordings, paired D3200 devices, preferences, and sync cursors.
@MainActor
@Observable
final class RecordingStore {
    let baseDirectory: URL
    let recordingsDirectory: URL
    private let snapshotURL: URL

    private(set) var recordings: [RecordingItem] = []
    private(set) var deletedRecordingIds: Set<String> = []
    private(set) var devices: [SavedBeanDevice] = []
    var lastConnectedPeripheralId: String? { didSet { save() } }
    var lastConnectedSerialNumber: String? { didSet { save() } }
    var lastSyncRevision: Int = 0 { didSet { save() } }
    var preferences = AppPreferences() { didSet { save() } }

    private var isLoading = false

    init(baseDirectory: URL? = nil) {
        let dir = baseDirectory ?? KeychainStore.defaultAppSupportDirectory()
        self.baseDirectory = dir
        self.recordingsDirectory = dir.appendingPathComponent("Recordings", isDirectory: true)
        self.snapshotURL = dir.appendingPathComponent("library.json")
        prepareDirectories()
        load()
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

    func localAudioURL(for item: RecordingItem) -> URL? {
        guard let filename = item.localAudioFilename, !filename.isEmpty else { return nil }
        let url = recordingsDirectory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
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
            if isAuthoritativeCloudRow && ex.id != item.id {
                if let oldFile = ex.localAudioFilename, oldFile.hasPrefix(ex.id) {
                    let ext = (oldFile as NSString).pathExtension
                    let newFile = ext.isEmpty ? item.id : "\(item.id).\(ext)"
                    let oldURL = recordingsDirectory.appendingPathComponent(oldFile)
                    let newURL = recordingsDirectory.appendingPathComponent(newFile)
                    if (try? FileManager.default.moveItem(at: oldURL, to: newURL)) != nil {
                        item.localAudioFilename = newFile
                    } else {
                        item.localAudioFilename = oldFile
                    }
                } else if item.localAudioFilename == nil {
                    item.localAudioFilename = ex.localAudioFilename
                }
            } else {
                item.id = ex.id
                if item.localAudioFilename == nil { item.localAudioFilename = ex.localAudioFilename }
            }

            if item.audioS3Key == nil { item.audioS3Key = ex.audioS3Key }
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
                let url = recordingsDirectory.appendingPathComponent(filename)
                let caf = url.deletingPathExtension().appendingPathExtension("caf")
                let opus = url.deletingPathExtension().appendingPathExtension("opus")
                let wave = url.appendingPathExtension("wave.json")
                for u in [url, caf, opus, wave] {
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
            recordings[targetIdx].id = lowerNew
            save()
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
