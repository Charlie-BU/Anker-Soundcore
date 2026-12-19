import Foundation
import Network
import Observation

enum CloudReachabilityState: String, Sendable, Equatable {
    case unpaired
    case online
    case reconnecting // MausBot rule #01: 10s quiet grace before reporting offline
    case offline
}

struct FeishuIntegrationStatus: Sendable, Codable, Equatable {
    var connected: Bool = false
    var appId: String?
    var userOpenId: String?
    var userName: String?
    var expiresAt: String?
    var scopes: String?
}

private struct RemoteSyncPayload: Decodable {
    struct RemoteDevice: Decodable {
        let serialNumber: String
        let bleMac: String?
        let name: String
        let firmware: String?
        let accountId: String?
        let bindingKeyHex: String?
        let revision: Int
        let updatedAt: String
    }

    struct RemoteRecording: Decodable {
        let id: String
        let source: String
        let deviceSn: String?
        let deviceFileId: UInt32?
        let feishuMinuteToken: String?
        let feishuMinuteUrl: String?
        let feishuNoteId: String?
        let title: String
        let recordedAt: String
        let durationMs: Int
        let sizeBytes: Int
        let audioS3Key: String?
        let audioFormat: String?
        let highlightsMs: [Int]
        let speakerAliases: [String: String]
        let transcriptText: String
        let transcriptSegments: [TranscriptSegment]
        let translations: [String: String]
        let aiDigest: RecordingDigest?
        let sttProvider: String?
        let sourceLanguage: String?
        let deletedAt: String?
        let revision: Int
        let updatedAt: String
    }

    let devices: [RemoteDevice]
    let recordings: [RemoteRecording]
    let feishu: FeishuIntegrationStatus
    let currentRevision: Int
    let nextSince: Int
    let hasMore: Bool
}

/// Local-first incremental Railway cloud sync engine (`Postgres` metadata/revisions + `S3` presigned `.ogg` media).
@MainActor
@Observable
final class SyncEngine {
    static let quietOfflineGrace: Duration = .seconds(10)
    private static let allowedAudioFormats: Set<String> = ["ogg", "opus", "m4a", "wav", "caf"]

    var onRemoteDeleted: (@MainActor (String) -> Void)?

    private(set) var session: CloudSessionCredentials?
    private(set) var reachability: CloudReachabilityState = .unpaired
    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastSyncError: String?
    private(set) var feishuStatus = FeishuIntegrationStatus()

    private let store: RecordingStore
    private var monitor: NWPathMonitor?
    private var offlineGraceTask: Task<Void, Never>?
    private var feishuPollTask: Task<Void, Never>?
    /// Recently uploaded D3200 recording IDs awaiting Railway's asynchronous auto-push to assign `feishuMinuteToken`.
    private var pendingFeishuAutoPushIds: [String: Date] = [:]
    private var syncQueued = false

    init(store: RecordingStore) {
        self.store = store
        self.session = KeychainStore.loadCloudSession(appSupportDirectory: store.baseDirectory)
        self.reachability = (session?.isValid == true) ? .online : .unpaired
    }

    var isPaired: Bool {
        session?.isValid == true
    }

    static let feishuArtifactPollWindow: TimeInterval = 2 * 3600
    static let feishuAutoPushGraceWindow: TimeInterval = 10 * 60

    var hasPendingFeishuArtifacts: Bool {
        let now = Date.now
        let hasRecentAutoPush = pendingFeishuAutoPushIds.contains { id, pushedAt in
            guard now.timeIntervalSince(pushedAt) < Self.feishuAutoPushGraceWindow,
                  let rec = store.recording(byId: id) else { return false }
            return !rec.hasTranscript || !rec.hasDigest
        }
        if hasRecentAutoPush { return true }

        return store.recordings.contains { rec in
            guard let tk = rec.feishuMinuteToken, !tk.isEmpty else { return false }
            guard now.timeIntervalSince(rec.updatedAt) < Self.feishuArtifactPollWindow else { return false }
            return !rec.hasTranscript || !rec.hasDigest
        }
    }

    func isAwaitingFeishuArtifacts(_ rec: RecordingItem) -> Bool {
        let now = Date.now
        if let pushedAt = pendingFeishuAutoPushIds[rec.id],
           now.timeIntervalSince(pushedAt) < Self.feishuAutoPushGraceWindow,
           (!rec.hasTranscript || !rec.hasDigest) {
            return true
        }
        guard let tk = rec.feishuMinuteToken, !tk.isEmpty else { return false }
        guard now.timeIntervalSince(rec.updatedAt) < Self.feishuArtifactPollWindow else { return false }
        return !rec.hasTranscript || !rec.hasDigest
    }

    private func prunePendingFeishuAutoPushes() {
        let now = Date.now
        pendingFeishuAutoPushIds = pendingFeishuAutoPushIds.filter { id, pushedAt in
            guard now.timeIntervalSince(pushedAt) < Self.feishuAutoPushGraceWindow,
                  let rec = store.recording(byId: id) else { return false }
            return rec.feishuMinuteToken == nil && (!rec.hasTranscript || !rec.hasDigest)
        }
    }

    /// Quietly polls `/v1/sync` every 15s while any uploaded recording is waiting for Railway's Feishu Minutes pipeline
    /// to finish pushing and generating speaker-diarized transcription and AI minutes.
    func startFeishuArtifactPollerIfNeeded() {
        prunePendingFeishuAutoPushes()
        guard isPaired && hasPendingFeishuArtifacts else {
            feishuPollTask?.cancel()
            feishuPollTask = nil
            return
        }
        guard feishuPollTask == nil else { return }
        feishuPollTask = Task { @MainActor [weak self] in
            defer { self?.feishuPollTask = nil }
            for _ in 0..<40 {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self, self.isPaired else { return }
                self.prunePendingFeishuAutoPushes()
                guard self.hasPendingFeishuArtifacts else { return }
                await self.syncNow()
            }
        }
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange(isSatisfied: satisfied)
            }
        }
        m.start(queue: DispatchQueue(label: "app.soundbean.pathmonitor"))
        if isPaired {
            Task { @MainActor [weak self] in
                await self?.syncNow()
            }
        }
    }

    func stopMonitoring() {
        offlineGraceTask?.cancel()
        offlineGraceTask = nil
        feishuPollTask?.cancel()
        feishuPollTask = nil
        monitor?.cancel()
        monitor = nil
    }

    func adoptSession(_ creds: CloudSessionCredentials) {
        let endpointChanged = session?.normalizedEndpoint != creds.normalizedEndpoint
        KeychainStore.saveCloudSession(creds, appSupportDirectory: store.baseDirectory)
        if endpointChanged {
            store.lastSyncRevision = 0
        }
        session = creds
        reachability = .online
        lastSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.pushDeviceBindingVault(session: creds)
            await self.syncNow()
        }
    }

    func signOut() {
        KeychainStore.clearCloudSession(appSupportDirectory: store.baseDirectory)
        store.lastSyncRevision = 0
        session = nil
        reachability = .unpaired
        feishuStatus = FeishuIntegrationStatus()
    }

    private func handleNetworkPathChange(isSatisfied: Bool) {
        guard isPaired else {
            reachability = .unpaired
            return
        }
        if isSatisfied {
            offlineGraceTask?.cancel()
            offlineGraceTask = nil
            let wasDown = reachability != .online
            reachability = .online
            if wasDown && store.preferences.autoCloudSync {
                Task { @MainActor [weak self] in
                    await self?.syncNow()
                }
            }
        } else {
            guard reachability == .online else { return }
            reachability = .reconnecting
            offlineGraceTask?.cancel()
            offlineGraceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.quietOfflineGrace)
                guard !Task.isCancelled, let self, self.reachability == .reconnecting else { return }
                self.reachability = .offline
            }
        }
    }

    // MARK: - Incremental Push + Pull

    func syncNow() async {
        guard let activeSession = session, activeSession.isValid else {
            reachability = .unpaired
            return
        }
        if isSyncing {
            syncQueued = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        do {
            try await pushDeletedTombstones(session: activeSession)
            try await pullIncrementalChanges(session: activeSession)
            let didPush = try await pushPendingRecordings(session: activeSession)
            if didPush {
                try await pullIncrementalChanges(session: activeSession)
            }
            lastSyncedAt = .now
            lastSyncError = nil
            offlineGraceTask?.cancel()
            reachability = .online
            store.pruneAudioCacheIfNeeded()
            startFeishuArtifactPollerIfNeeded()
        } catch CloudClientError.unauthorized {
            lastSyncError = CloudClientError.unauthorized.localizedDescription
            reachability = .offline
        } catch {
            lastSyncError = error.localizedDescription
            if reachability == .online {
                reachability = .reconnecting
            }
        }

        if syncQueued {
            syncQueued = false
            await syncNow()
        }
    }

    private func pushDeletedTombstones(session: CloudSessionCredentials) async throws {
        let tombstones = Array(store.deletedRecordingIds)
        for id in tombstones {
            do {
                _ = try await CloudHTTP.request(path: "/v1/recordings/\(id)", method: "DELETE", session: session)
                store.clearRemoteTombstone(id: id)
            } catch let CloudClientError.httpStatus(code, _) where code == 404 || code == 400 {
                store.clearRemoteTombstone(id: id)
            }
        }
    }

    func syncDeviceVaultNow(
        serialNumber: String,
        bleMac: String?,
        name: String,
        firmware: String?,
        auth: DeviceAuthCredentials?
    ) async {
        let cleanSN = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanSN.isEmpty else { return }
        store.upsertDevice(
            SavedBeanDevice(
                serialNumber: cleanSN,
                peripheralId: store.lastConnectedPeripheralId,
                bleMac: bleMac,
                name: name,
                firmware: firmware,
                accountId: auth?.accountId,
                hasBindingKey: auth?.isValid == true,
                updatedAt: .now
            )
        )
        guard let session, session.isValid else { return }
        try? await pushSingleDevice(
            serialNumber: cleanSN,
            bleMac: bleMac,
            name: name,
            firmware: firmware,
            auth: auth,
            session: session
        )
    }

    private func pushDeviceBindingVault(session: CloudSessionCredentials) async throws {
        for dev in store.devices where !dev.serialNumber.isEmpty {
            let auth = KeychainStore.loadDeviceAuth(serialNumber: dev.serialNumber, appSupportDirectory: store.baseDirectory)
            try await pushSingleDevice(
                serialNumber: dev.serialNumber,
                bleMac: dev.bleMac,
                name: dev.name,
                firmware: dev.firmware,
                auth: auth,
                session: session
            )
        }
    }

    private func pushSingleDevice(
        serialNumber: String,
        bleMac: String?,
        name: String,
        firmware: String?,
        auth: DeviceAuthCredentials?,
        session: CloudSessionCredentials
    ) async throws {
        var payload: [String: Any] = ["name": name]
        if let bleMac, !bleMac.isEmpty { payload["bleMac"] = bleMac }
        if let firmware, !firmware.isEmpty { payload["firmware"] = firmware }
        if let auth, auth.isValid {
            payload["accountId"] = auth.accountId
            payload["bindingKeyHex"] = auth.bindingKeyHex
        }
        let encodedSN = serialNumber.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? serialNumber
        _ = try await CloudHTTP.request(
            path: "/v1/devices/\(encodedSN)",
            method: "PUT",
            jsonObject: payload,
            session: session
        )
    }

    private func pushPendingRecordings(session: CloudSessionCredentials) async throws -> Bool {
        let pending = store.recordings.filter { $0.syncStatus == .pendingUpload || $0.syncStatus == .failed }
        if pending.isEmpty { return false }
        for item in pending {
            store.update(item.id, markPendingSync: false) { $0.syncStatus = .uploading }
            do {
                var s3Key = item.audioS3Key
                var format = item.audioFormat
                var byteSize = item.sizeBytes

                if s3Key == nil, let localURL = store.localAudioURL(for: item) {
                    let uploadSource = (try? OpusCodec.ensureOggURL(for: localURL)) ?? localURL
                    let ext = uploadSource.pathExtension.lowercased().isEmpty ? "ogg" : uploadSource.pathExtension.lowercased()
                    let fileData = try Data(contentsOf: uploadSource)
                    if !fileData.isEmpty {
                        struct PresignResp: Decodable {
                            let key: String
                            let ext: String
                            let uploadUrl: String
                        }
                        let presignRaw = try await CloudHTTP.request(
                            path: "/v1/recordings/\(item.id)/upload-url",
                            method: "POST",
                            jsonObject: ["ext": ext, "sizeBytes": fileData.count],
                            session: session
                        )
                        let presigned = try JSONDecoder().decode(PresignResp.self, from: presignRaw)
                        guard let putURL = URL(string: presigned.uploadUrl) else {
                            throw CloudClientError.invalidEndpoint
                        }
                        var putReq = URLRequest(url: putURL)
                        putReq.httpMethod = "PUT"
                        putReq.timeoutInterval = 180
                        let (_, putResp) = try await URLSession.shared.upload(for: putReq, from: fileData)
                        let putStatus = (putResp as? HTTPURLResponse)?.statusCode ?? 0
                        guard (200..<300).contains(putStatus) else {
                            throw CloudClientError.serverError("S3 音频上传失败 (HTTP \(putStatus))")
                        }
                        s3Key = presigned.key
                        format = presigned.ext
                        byteSize = fileData.count
                    }
                }

                let current = store.recording(byId: item.id) ?? item
                let iso = ISO8601DateFormatter()
                var upsertBody: [String: Any] = [
                    "source": current.source.rawValue,
                    "title": current.title,
                    "recordedAt": iso.string(from: current.recordedAt),
                    "durationMs": current.durationMs,
                    "sizeBytes": byteSize,
                    "highlightsMs": current.highlightsMs,
                    "speakerAliases": current.speakerAliases,
                    "transcriptText": current.transcriptText,
                    "translations": current.translations,
                    "baseRevision": current.cloudRevision,
                    "autoPushFeishu": store.preferences.autoPushFeishu,
                ]
                if let sn = current.deviceSn { upsertBody["deviceSn"] = sn }
                if let fid = current.deviceFileId { upsertBody["deviceFileId"] = Int(fid) }
                if let tk = current.feishuMinuteToken { upsertBody["feishuMinuteToken"] = tk }
                if let url = current.feishuMinuteUrl { upsertBody["feishuMinuteUrl"] = url }
                if let nid = current.feishuNoteId { upsertBody["feishuNoteId"] = nid }
                if let s3Key { upsertBody["audioS3Key"] = s3Key }
                if let format { upsertBody["audioFormat"] = format }
                if let prov = current.sttProvider { upsertBody["sttProvider"] = prov }
                if let lang = current.sourceLanguage { upsertBody["sourceLanguage"] = lang }

                if !current.transcriptSegments.isEmpty,
                   let segData = try? JSONEncoder().encode(current.transcriptSegments),
                   let segObj = try? JSONSerialization.jsonObject(with: segData) {
                    upsertBody["transcriptSegments"] = segObj
                }
                if let digest = current.aiDigest,
                   let digData = try? JSONEncoder().encode(digest),
                   let digObj = try? JSONSerialization.jsonObject(with: digData) {
                    upsertBody["aiDigest"] = digObj
                }

                let respData = try await CloudHTTP.request(
                    path: "/v1/recordings/\(current.id)",
                    method: "PUT",
                    jsonObject: upsertBody,
                    session: session
                )
                struct UpsertResp: Decodable {
                    let recording: RemoteSyncPayload.RemoteRecording
                }
                let saved = try JSONDecoder().decode(UpsertResp.self, from: respData).recording
                let canonicalId = saved.id.lowercased()
                if canonicalId != current.id.lowercased() {
                    store.rekeyRecording(from: current.id, to: canonicalId)
                }
                store.update(canonicalId, markPendingSync: false) { rec in
                    rec.title = saved.title
                    rec.feishuMinuteToken = saved.feishuMinuteToken ?? rec.feishuMinuteToken
                    rec.feishuMinuteUrl = saved.feishuMinuteUrl ?? rec.feishuMinuteUrl
                    rec.feishuNoteId = saved.feishuNoteId ?? rec.feishuNoteId
                    rec.audioS3Key = saved.audioS3Key ?? s3Key
                    rec.audioFormat = saved.audioFormat ?? format
                    rec.highlightsMs = saved.highlightsMs
                    rec.speakerAliases = saved.speakerAliases
                    rec.translations = saved.translations
                    if !saved.transcriptText.isEmpty { rec.transcriptText = saved.transcriptText }
                    if !saved.transcriptSegments.isEmpty { rec.transcriptSegments = saved.transcriptSegments }
                    if let digest = saved.aiDigest { rec.aiDigest = digest }
                    rec.cloudRevision = saved.revision
                    rec.syncStatus = .synced
                }
                if feishuStatus.connected && store.preferences.autoPushFeishu
                    && current.source == .d3200
                    && (saved.audioS3Key ?? s3Key) != nil
                    && (saved.feishuMinuteToken ?? current.feishuMinuteToken) == nil {
                    pendingFeishuAutoPushIds[canonicalId] = .now
                }
                store.pruneAudioCacheIfNeeded()
            } catch {
                store.update(item.id, markPendingSync: false) { $0.syncStatus = .failed }
                throw error
            }
        }
        return true
    }

    private func pullIncrementalChanges(session: CloudSessionCredentials) async throws {
        var cursor = store.lastSyncRevision
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()

        func parseDate(_ str: String) -> Date {
            isoFrac.date(from: str) ?? isoPlain.date(from: str) ?? .now
        }

        while true {
            let raw = try await CloudHTTP.request(
                path: "/v1/sync?since=\(cursor)&limit=100",
                method: "GET",
                session: session
            )
            let payload = try JSONDecoder().decode(RemoteSyncPayload.self, from: raw)
            feishuStatus = payload.feishu

            for dev in payload.devices {
                var importedKey = false
                if let acc = dev.accountId, let keyHex = dev.bindingKeyHex {
                    let creds = DeviceAuthCredentials(accountId: acc, bindingKeyHex: keyHex, email: nil)
                    if creds.isValid {
                        KeychainStore.saveDeviceAuth(creds, serialNumber: dev.serialNumber, appSupportDirectory: store.baseDirectory)
                        importedKey = true
                    }
                }
                store.upsertDevice(
                    SavedBeanDevice(
                        serialNumber: dev.serialNumber,
                        peripheralId: nil,
                        bleMac: dev.bleMac,
                        name: dev.name,
                        firmware: dev.firmware,
                        accountId: dev.accountId,
                        hasBindingKey: importedKey || (KeychainStore.loadDeviceAuth(serialNumber: dev.serialNumber, appSupportDirectory: store.baseDirectory)?.isValid == true),
                        updatedAt: parseDate(dev.updatedAt)
                    )
                )
            }

            for remote in payload.recordings {
                if remote.deletedAt != nil {
                    let existing = store.recording(byId: remote.id)
                    if let fid = remote.deviceFileId ?? existing?.deviceFileId {
                        store.markBeanFileCloudDeleted(deviceSn: remote.deviceSn ?? existing?.deviceSn, fileId: fid)
                    }
                    onRemoteDeleted?(remote.id.lowercased())
                    store.delete(id: remote.id, recordRemoteTombstone: false)
                    continue
                }
                let src = RecordingSource(rawValue: remote.source) ?? .d3200
                let incoming = RecordingItem(
                    id: remote.id,
                    source: src,
                    deviceSn: remote.deviceSn,
                    deviceFileId: remote.deviceFileId,
                    feishuMinuteToken: remote.feishuMinuteToken,
                    feishuMinuteUrl: remote.feishuMinuteUrl,
                    feishuNoteId: remote.feishuNoteId,
                    title: remote.title,
                    recordedAt: parseDate(remote.recordedAt),
                    durationMs: remote.durationMs,
                    sizeBytes: remote.sizeBytes,
                    localAudioFilename: nil,
                    audioS3Key: remote.audioS3Key,
                    audioFormat: remote.audioFormat,
                    highlightsMs: remote.highlightsMs,
                    speakerAliases: remote.speakerAliases,
                    transcriptText: remote.transcriptText,
                    transcriptSegments: remote.transcriptSegments,
                    translations: remote.translations,
                    aiDigest: remote.aiDigest,
                    sttProvider: remote.sttProvider,
                    sourceLanguage: remote.sourceLanguage,
                    syncStatus: .synced,
                    cloudRevision: remote.revision,
                    updatedAt: parseDate(remote.updatedAt)
                )
                store.upsert(incoming, markPendingSync: false)
            }

            cursor = max(cursor, payload.nextSince)
            store.lastSyncRevision = cursor
            if !payload.hasMore { break }
        }
    }

    // MARK: - Cloud Audio Playback & Local Caching

    /// Resolves a playable local file (downloading & caching S3 `.ogg` -> `.caf` automatically) or remote stream URL.
    func resolveAudioForPlayback(recordingId: String) async throws -> (localURL: URL?, remoteURL: URL?) {
        guard let item = store.recording(byId: recordingId) else {
            throw CloudClientError.serverError("找不到录音记录")
        }
        if let local = store.localAudioURL(for: item) {
            store.touchCachedAudio(for: item)
            return (local, nil)
        }
        guard let activeSession = session, activeSession.isValid else {
            throw CloudClientError.notPaired
        }

        struct PlayResp: Decodable {
            let source: String
            let playUrl: String
        }
        let raw = try await CloudHTTP.request(
            path: "/v1/recordings/\(item.id)/play-url",
            method: "GET",
            session: activeSession
        )
        let resp = try JSONDecoder().decode(PlayResp.self, from: raw)
        guard let remoteURL = URL(string: resp.playUrl) else {
            throw CloudClientError.invalidEndpoint
        }

        // For Railway S3 `.ogg` / `.opus`, cache locally and build `.caf` so AVAudioPlayer & WaveformAnalyzer work natively!
        let rawExt = (item.audioFormat ?? "ogg").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let ext = Self.allowedAudioFormats.contains(rawExt) ? rawExt : "ogg"
        if resp.source == "s3" || ext == "ogg" || ext == "opus" {
            let (downloaded, httpResp) = try await URLSession.shared.data(from: remoteURL)
            let code = (httpResp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code), !downloaded.isEmpty else {
                throw CloudClientError.serverError("下载云端音频失败 (HTTP \(code))")
            }
            let filename = "\(item.id).\(ext)"
            let localTarget = store.recordingsDirectory.appendingPathComponent(filename)
            try downloaded.write(to: localTarget, options: .atomic)
            _ = try? OpusCodec.ensurePlayableURL(for: localTarget)
            store.update(item.id, markPendingSync: false) { $0.localAudioFilename = filename }
            store.touchCachedAudio(for: store.recording(byId: item.id) ?? item)
            store.pruneAudioCacheIfNeeded()
            return (localTarget, nil)
        }

        return (nil, remoteURL)
    }
}
