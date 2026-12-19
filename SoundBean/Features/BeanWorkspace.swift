import AVFoundation
import Foundation
import Observation

enum DeviceAuthStatus: String, Sendable, Equatable {
    case unknown
    case authenticated
    case needsBinding
    case failed

    var label: String {
        switch self {
        case .unknown: return "待校验"
        case .authenticated: return "已鉴权"
        case .needsBinding: return "待绑定"
        case .failed: return "鉴权失败"
        }
    }
}

enum ActiveWorkspaceTab: String, Sendable, CaseIterable, Identifiable {
    case library
    case communication
    case device
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .library: return "录音库"
        case .communication: return "双语同传"
        case .device: return "录音豆硬件"
        case .settings: return "连接与设置"
        }
    }

    var shortTitle: String {
        switch self {
        case .library: return "录音库"
        case .communication: return "同传"
        case .device: return "录音豆"
        case .settings: return "设置"
        }
    }

    var symbol: String {
        switch self {
        case .library: return "waveform"
        case .communication: return "bubble.left.and.text.bubble.right"
        case .device: return "dot.radiowaves.left.and.right"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct PendingPairConfirmation: Sendable, Equatable, Identifiable {
    let endpoint: String
    let inviteCode: String
    var id: String { "\(endpoint)|\(inviteCode)" }
}

/// Central `@MainActor @Observable` workspace orchestrator uniting D3200 BLE/SoftAP/OTA,
/// Opus/CAF audio, Local/Railway cloud sync, Feishu Minutes, and Apple/Soniox/MOSS AI engines.
@MainActor
@Observable
final class BeanWorkspace {
    static let shared = BeanWorkspace()

    var store: RecordingStore
    let ble: BleTransport
    let crypto: DeviceCrypto
    let realtimeStream: RealtimeBleStream
    let blePuller: BleFilePuller
    let softAp: SoftApExporter
    let otaUpdater: BesOtaUpdater
    let playback: PlaybackController
    let syncEngine: SyncEngine
    let feishuClient: FeishuMinutesClient
    let appleSpeech: AppleSpeechEngine
    let soniox: SonioxEngine
    let mossQueue: MossDiarizeQueue

    // UI Navigation & Transient Banners
    var selectedTab: ActiveWorkspaceTab = .library
    var selectedRecordingId: String?
    var isShowingScanner = false
    var pendingPairConfirmation: PendingPairConfirmation?
    var bannerMessage: String?
    var errorBanner: String?

    // Live Hardware & Audio State
    var deviceInfo = DeviceInfoModel()
    var authStatus: DeviceAuthStatus = .unknown
    var encryptionReady = false
    var deviceFiles: [OfflineFileEntry] = []
    var pullingFileIds: Set<UInt32> = []
    var pullProgressByFileId: [UInt32: Double] = [:]
    var isRecordingOnBean = false
    var recordingStartedAt: Date?
    var liveSpeech = LiveSpeechSnapshot()
    var isTranscribingIds: Set<String> = []
    var isGeneratingMinutesIds: Set<String> = []
    var isTranslatingIds: Set<String> = []
    var isPushingFeishuIds: Set<String> = []
    var isSyncingFeishu = false
    var deviceLogLines: [String] = []

    // Standalone Microphone Capture (for Face-to-Face Communication when D3200 is not streaming)
    private var localMicEngine: AVAudioEngine?
    private(set) var isLocalMicStreaming = false
    private var liveOpusDecoder: StreamingOpusDecoder?
    private(set) var activeLiveRecordingId: String?
    private var activeLiveTranslationTarget: String?
    private var packetSubId: UUID?
    private var connSubId: UUID?
    private var bannerClearTask: Task<Void, Never>?

    init(baseDirectory: URL? = nil, enableNetworkMonitor: Bool = true) {
        let recordingStore = RecordingStore(baseDirectory: baseDirectory)
        let transport = BleTransport()
        let deviceCrypto = DeviceCrypto()
        let sync = SyncEngine(store: recordingStore)

        self.store = recordingStore
        self.ble = transport
        self.crypto = deviceCrypto
        self.realtimeStream = RealtimeBleStream(
            transport: transport,
            crypto: deviceCrypto,
            recordingsDirectory: recordingStore.recordingsDirectory
        )
        self.blePuller = BleFilePuller(
            transport: transport,
            crypto: deviceCrypto,
            recordingsDirectory: recordingStore.recordingsDirectory
        )
        self.softAp = SoftApExporter(
            transport: transport,
            crypto: deviceCrypto,
            recordingsDirectory: recordingStore.recordingsDirectory
        )
        self.otaUpdater = BesOtaUpdater(transport: transport)
        self.playback = PlaybackController()
        self.syncEngine = sync
        self.feishuClient = FeishuMinutesClient(store: recordingStore, syncEngine: sync)
        self.appleSpeech = AppleSpeechEngine()
        self.soniox = SonioxEngine()
        self.mossQueue = MossDiarizeQueue(store: recordingStore)

        wireCallbacks()

        if enableNetworkMonitor {
            sync.startMonitoring()
            let keys = KeychainStore.loadProviderKeys(appSupportDirectory: recordingStore.baseDirectory)
            if !keys.mossApiKey.isEmpty {
                mossQueue.resumePendingJobs(apiKey: keys.mossApiKey) { [weak self] _ in
                    Task { @MainActor in await self?.syncEngine.syncNow() }
                }
            }
        }
    }

    var isCapturingAudio: Bool {
        isRecordingOnBean || isLocalMicStreaming
    }

    func stopActiveCapture() async {
        if isRecordingOnBean {
            await stopBeanRecording()
        }
        if isLocalMicStreaming {
            await stopStandaloneMicConversation()
        }
    }

    var unpulledDeviceFiles: [OfflineFileEntry] {
        let sn = deviceInfo.serialNumber
        return deviceFiles.filter { entry in
            store.recording(deviceSn: sn, deviceFileId: entry.fileId)?.localAudioFilename == nil
        }
    }

    var glyphState: BeanPresenceState {
        if isRecordingOnBean || realtimeStream.snapshot.active || isLocalMicStreaming {
            return .recording
        }
        if !pullingFileIds.isEmpty || softAp.progress.phase == .transferring || syncEngine.isSyncing {
            return .syncing
        }
        if ble.isConnecting || ble.isScanning {
            return .scanning
        }
        return ble.isConnected ? .connected : .offline
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        packetSubId = ble.subscribePackets { [weak self] pkt in
            self?.handleBlePacket(pkt)
        }
        connSubId = ble.subscribeConnection { [weak self] connected in
            guard let self else { return }
            if connected {
                Task { @MainActor in
                    await self.performPostConnectHandshake()
                }
            } else {
                self.handleDisconnected()
            }
        }

        syncEngine.onRemoteDeleted = { [weak self] deletedId in
            guard let self else { return }
            if self.playback.activeRecordingId == deletedId {
                self.playback.stop()
            }
            if self.selectedRecordingId == deletedId {
                self.selectedRecordingId = nil
            }
            if self.activeLiveRecordingId == deletedId {
                self.activeLiveRecordingId = nil
            }
        }

        appleSpeech.onLiveSnapshot = { [weak self] snap in
            self?.handleLiveSpeechUpdate(snap)
        }
        soniox.onLiveSnapshot = { [weak self] snap in
            self?.handleLiveSpeechUpdate(snap)
        }

        realtimeStream.onDecryptedOpusFrame = { [weak self] opusFrame in
            guard let self else { return }
            if self.liveOpusDecoder == nil {
                self.liveOpusDecoder = try? StreamingOpusDecoder(targetSampleRate: 16_000)
            }
            if let pcm16 = self.liveOpusDecoder?.decodeFrame(opusFrame) {
                self.feedLivePCM16(pcm16)
            }
        }

        realtimeStream.onFinalizedFile = { [weak self] fileId, oggURL, highlights in
            guard let self else { return }
            Task { @MainActor in
                await self.finalizeLiveRecording(fileId: fileId, oggURL: oggURL, highlights: highlights)
            }
        }
    }

    func showNotice(_ text: String) {
        bannerMessage = text
        bannerClearTask?.cancel()
        bannerClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.6))
            guard !Task.isCancelled else { return }
            if self?.bannerMessage == text {
                self?.bannerMessage = nil
            }
        }
    }

    func showError(_ text: String) {
        errorBanner = text
    }

    // MARK: - BLE Lifecycle & Handshake

    func autoReconnectIfPossible() async {
        guard !ble.isConnected, !ble.isConnecting,
              let savedId = store.lastConnectedPeripheralId, !savedId.isEmpty else { return }
        if ble.isSystemConnected(peripheralId: savedId) {
            try? await connectToDevice(peripheralId: savedId, nameHint: store.devices.first?.name)
        }
    }

    func connectToDevice(peripheralId: String, nameHint: String? = nil) async throws {
        try await ble.connect(peripheralId: peripheralId, displayNameHint: nameHint)
        store.lastConnectedPeripheralId = peripheralId
        isShowingScanner = false
    }

    private func handleDisconnected() {
        encryptionReady = false
        isRecordingOnBean = false
        recordingStartedAt = nil
        #if os(iOS)
        RecordingLiveActivityManager.stop()
        #endif
        let softApBusy = softAp.progress.phase == .awaitingJoin
            || softAp.progress.phase == .connectingWebSocket
            || softAp.progress.phase == .transferring
        if !softApBusy {
            crypto.resetSession()
        }
        realtimeStream.onRecordingStopped(settle: .milliseconds(300))
    }

    private func performPostConnectHandshake() async {
        crypto.resetSession()
        realtimeStream.attach()

        // 1. Read 01/01 first (works even pre-0B/8B on most firmwares so we know SN!)
        try? await ble.writeFrame(DeviceCommands.getDeviceInfo())
        try? await Task.sleep(for: .milliseconds(160))

        // 2. Authenticate 0B/8B if we already hold a binding key in Keychain (or synced from Railway!)
        await send0B8BAuthIfAvailable()
        try? await Task.sleep(for: .milliseconds(160))

        // 3. Sync UTC clock & timezone (01/A6)
        try? await ble.writeFrame(DeviceCommands.syncTime())
        try? await Task.sleep(for: .milliseconds(120))

        // 4. Establish 2E/01 ECDH session key for file decryption
        let appPub = crypto.ensureKeyPair()
        try? await ble.writeFrame(DeviceCommands.notifyEncryptPublicKey(appPub))
        try? await Task.sleep(for: .milliseconds(160))

        // 5. Enable BT transport status & list offline files (`1B/0E`)
        #if os(iOS)
        let isIOS = true
        #else
        let isIOS = false
        #endif
        try? await ble.writeFrame(DeviceCommands.startBtTransport(isIOS: isIOS))
        try? await Task.sleep(for: .milliseconds(100))
        await refreshDeviceFiles()
    }

    func send0B8BAuthIfAvailable() async {
        let sn = deviceInfo.serialNumber.isEmpty ? store.lastConnectedSerialNumber : deviceInfo.serialNumber
        let creds = KeychainStore.loadDeviceAuth(serialNumber: sn, appSupportDirectory: store.baseDirectory)
        guard let creds, let bindingKey = creds.bindingKey else {
            if authStatus == .unknown { authStatus = .needsBinding }
            return
        }
        if let email = creds.email, !email.isEmpty {
            try? await ble.writeFrame(DeviceCommands.sendAccount(email: email))
            try? await Task.sleep(for: .milliseconds(80))
        }
        if let authPayload = DeviceCrypto.buildAuthPayload(accountId: creds.accountId, bindingKey: bindingKey) {
            try? await ble.writeFrame(DeviceCommands.authenticate(authPayload))
            ble.log("已发送 0B/8B 独立会话鉴权 (\(creds.accountId.prefix(8))…)")
        }
    }

    /// Performs standalone hardware binding (`0B/87 -> 0B/88` ECDH) directly with SoundBean (detached from Feishu app)
    /// and syncs the derived 32-byte `bindingKey` to Railway for instant multi-device access.
    func performStandaloneHardwareBind() async {
        guard ble.isConnected else {
            showError("请先通过蓝牙连接录音豆后再执行绑定。")
            return
        }
        let session = crypto.startBindSession()
        do {
            try await ble.writeFrame(
                DeviceCommands.bindWithKey(accountId: session.accountId, publicKey65Bytes: session.publicKey)
            )
            showNotice("已发起独立密钥绑定请求，若录音豆指示灯闪烁请轻按机身确认…")
        } catch {
            showError("发送绑定指令失败：\(error.localizedDescription)")
        }
    }

    func performStockUnbind() async {
        guard ble.isConnected else { return }
        do {
            try await ble.writeFrame(DeviceCommands.unbind())
            KeychainStore.clearDeviceAuth(serialNumber: deviceInfo.serialNumber, appSupportDirectory: store.baseDirectory)
            authStatus = .needsBinding
            showNotice("已向录音豆发送解绑指令（离线录音不会被清除）。")
        } catch {
            showError("解绑失败：\(error.localizedDescription)")
        }
    }

    func importBtsnoopData(_ data: Data) async {
        let extracted = BtsnoopParser.extract(from: data)
        guard let creds = extracted.toAuthCredentials() else {
            showError("未在日志包中找到完整的 0B/87 accountId 与 0B/88 密钥协商记录。")
            return
        }
        await saveAndApplyAuthCredentials(creds)
        showNotice("成功从蓝牙抓包提取并启用 32 字节绑定密钥，已同步至云端保险库。")
    }

    func saveManualAuthCredentials(accountId: String, bindingKeyHex: String, email: String? = nil) async {
        let creds = DeviceAuthCredentials(
            accountId: accountId.trimmingCharacters(in: .whitespacesAndNewlines),
            bindingKeyHex: bindingKeyHex.trimmingCharacters(in: .whitespacesAndNewlines),
            email: email
        )
        guard creds.isValid else {
            showError("请输入有效的 accountId 与 64 位十六进制（32 字节）bindingKey。")
            return
        }
        await saveAndApplyAuthCredentials(creds)
        showNotice("已保存并应用 0B/8B 绑定凭证。")
    }

    private func saveAndApplyAuthCredentials(_ creds: DeviceAuthCredentials) async {
        let sn = deviceInfo.serialNumber.isEmpty ? store.lastConnectedSerialNumber : deviceInfo.serialNumber
        KeychainStore.saveDeviceAuth(creds, serialNumber: sn, appSupportDirectory: store.baseDirectory)
        if let sn, !sn.isEmpty {
            await syncEngine.syncDeviceVaultNow(
                serialNumber: sn,
                bleMac: deviceInfo.boxMac,
                name: ble.connectedDeviceName ?? "soundcore Work",
                firmware: deviceInfo.firmwareVersion,
                auth: creds
            )
        }
        if ble.isConnected {
            await send0B8BAuthIfAvailable()
            try? await Task.sleep(for: .milliseconds(150))
            await refreshDeviceFiles()
        }
    }

    func refreshDeviceFiles() async {
        guard ble.isConnected else { return }
        try? await ble.writeFrame(DeviceCommands.listFilesWithEndTime(page: 0))
    }

    // MARK: - BLE RX Packet Dispatch

    private func handleBlePacket(_ pkt: DecodedPacket) {
        // Handle 0B/8B auth result BEFORE generic `isRejected`, since 0B/8B reports bad key as `[0xFF]`!
        if pkt.cmdType == RxCmd.bindType && pkt.cmdId == RxCmd.authResultId {
            let code = pkt.payload.first ?? (pkt.isSuccess ? 0x00 : 0xFF)
            if code == 0x00 {
                authStatus = .authenticated
                ble.log("0B/8B 会话鉴权通过")
                Task { @MainActor in
                    if !self.deviceInfo.hasIdentity {
                        try? await self.ble.writeFrame(DeviceCommands.getDeviceInfo())
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    let pub = self.crypto.ensureKeyPair()
                    try? await self.ble.writeFrame(DeviceCommands.notifyEncryptPublicKey(pub))
                    try? await Task.sleep(for: .milliseconds(100))
                    await self.refreshDeviceFiles()
                }
            } else {
                authStatus = .failed
                ble.log(String(format: "0B/8B 鉴权失败 (0x%02X)", code))
            }
            return
        }

        if pkt.isRejected {
            ble.log(String(format: "指令 %02X/%02X 被固件拒绝 (0xFF) — 需要 0B/8B 鉴权", pkt.cmdType, pkt.cmdId))
            if authStatus != .authenticated {
                authStatus = .needsBinding
            }
            return
        }

        switch (pkt.cmdType, pkt.cmdId) {
        case (RxCmd.deviceInfoType, RxCmd.deviceInfoId):
            let parsed = DeviceInfoModel.parsePacket(pkt.raw)
            deviceInfo = parsed
            isRecordingOnBean = parsed.recording
            if !parsed.serialNumber.isEmpty {
                store.lastConnectedSerialNumber = parsed.serialNumber
                let existingAuth = KeychainStore.loadDeviceAuth(serialNumber: parsed.serialNumber, appSupportDirectory: store.baseDirectory)
                // Promote any pre-connect `"default"` key under the newly discovered serialNumber as well.
                if let existingAuth {
                    KeychainStore.saveDeviceAuth(existingAuth, serialNumber: parsed.serialNumber, appSupportDirectory: store.baseDirectory)
                }
                Task { @MainActor in
                    await self.syncEngine.syncDeviceVaultNow(
                        serialNumber: parsed.serialNumber,
                        bleMac: parsed.boxMac,
                        name: self.ble.connectedDeviceName ?? "soundcore Work",
                        firmware: parsed.firmwareVersion,
                        auth: existingAuth
                    )
                }
            }

        case (RxCmd.deviceInfoType, RxCmd.batteryId):
            if pkt.payload.count >= 1 {
                deviceInfo.battery = DeviceInfoModel.batteryRemaining(Int(pkt.payload[0]))
            }
            if pkt.payload.count >= 2 {
                deviceInfo.boxBattery = DeviceInfoModel.batteryRemaining(Int(pkt.payload[1]))
            }

        case (RxCmd.deviceInfoType, RxCmd.chargingId):
            if pkt.payload.count >= 1 { deviceInfo.charging = pkt.payload[0] == 1 }
            if pkt.payload.count >= 2 { deviceInfo.boxCharging = pkt.payload[1] == 1 }

        case (RxCmd.bindType, RxCmd.bindResultId):
            ble.log("0B/87 绑定响应 ok=\(pkt.isSuccess)")
            if pkt.isSuccess && crypto.hasSession {
                showNotice("设备已响应绑定请求。")
            }

        case (RxCmd.bindType, RxCmd.bindConfirmId):
            if let confirm = BindConfirmPayload.parse(pkt.payload),
               let completed = crypto.completeBindSession(confirm) {
                let creds = DeviceAuthCredentials(
                    accountId: completed.accountId,
                    bindingKeyHex: completed.bindingKey.hexString(uppercase: false),
                    email: nil
                )
                ble.log("0B/88 ECDH 绑定完成并校验通过")
                Task { @MainActor in
                    await self.saveAndApplyAuthCredentials(creds)
                    self.showNotice("录音豆独立绑定成功，密钥已存入本机 Keychain 与 Railway 云端。")
                }
            } else {
                ble.log("0B/88 ECDH 共享密钥校验未通过，已忽略该响应")
            }

        case (RxCmd.encryptType, RxCmd.encryptHandshakeId):
            if pkt.raw.count >= 106 {
                let devPub = pkt.raw.subdata(in: 9..<74)
                let devShared = pkt.raw.subdata(in: 74..<106)
                encryptionReady = crypto.completeHandshake(devicePublicKey: devPub, deviceSharedKey: devShared)
                ble.log("2E/01 ECDH 文件解密握手: \(encryptionReady ? "成功" : "失败")")
            }

        case (RxCmd.transportType, RxCmd.fileListId), (RxCmd.transportTypeAlt, RxCmd.fileListId):
            let withEnd = (pkt.cmdType == RxCmd.transportTypeAlt)
            let parsedList = OfflineFileList.parse(pkt.payload, withEndTime: withEnd)
            deviceFiles = parsedList.files.sorted { $0.fileId > $1.fileId }
            ble.log("收到设备文件清单：\(deviceFiles.count) 条")
            if let activeTs = parsedList.currentTransportTimestamp, activeTs > 0, isRecordingOnBean {
                Task { @MainActor in
                    await self.realtimeStream.startForFile(activeTs)
                }
            }
            if store.preferences.autoPullOnConnect, !isRecordingOnBean, encryptionReady {
                let smallUnpulled = unpulledDeviceFiles.filter { $0.payloadBytes <= 2_500_000 }.prefix(2)
                if !smallUnpulled.isEmpty {
                    Task { @MainActor in
                        for f in smallUnpulled {
                            await self.pullSingleDeviceFile(f, deleteFromBeanAfterVerify: false)
                        }
                    }
                }
            }

        case (RxCmd.audioType, RxCmd.audioControlId):
            ble.log("18/82 录音状态确认 ok=\(pkt.isSuccess)")

        case (RxCmd.moreSettingsType, RxCmd.findMyId):
            showNotice(store.preferences.findMyEnabled ? "已开启录音豆查找提示音" : "已关闭录音豆查找提示音")

        case (RxCmd.logType, _):
            let ascii = String(decoding: pkt.payload, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
            let entry = ascii.isEmpty ? pkt.payload.hexString(separator: " ") : ascii
            deviceLogLines.append("[\(String(format: "FF/%02X", pkt.cmdId))] \(entry)")
            if deviceLogLines.count > 200 {
                deviceLogLines.removeFirst(deviceLogLines.count - 200)
            }

        default:
            break
        }
    }

    // MARK: - Live Recording & Real-Time Streaming

    func startBeanRecording() async {
        guard ble.isConnected else {
            showError("请先连接安克录音豆。")
            return
        }
        do {
            liveOpusDecoder = try? StreamingOpusDecoder(targetSampleRate: 16_000)
            isRecordingOnBean = true
            recordingStartedAt = .now

            let liveItem = RecordingItem(
                source: .d3200,
                deviceSn: deviceInfo.serialNumber.isEmpty ? nil : deviceInfo.serialNumber,
                title: "实时录音 \(Self.shortTimeFormatter.string(from: .now))",
                recordedAt: .now,
                sttProvider: store.preferences.sttProvider,
                sourceLanguage: store.preferences.sourceLanguage,
                syncStatus: .localOnly
            )
            let saved = store.upsert(liveItem, markPendingSync: false)
            activeLiveRecordingId = saved.id
            if selectedTab == .library {
                selectedRecordingId = saved.id
            }
            #if os(iOS)
            RecordingLiveActivityManager.startIfSupported(deviceName: ble.connectedDeviceName ?? "soundcore Work")
            #endif

            await startPreferredLiveSpeechEngine(twoWayConversation: selectedTab == .communication)
            try await ble.writeFrame(DeviceCommands.startRecord())
            try? await Task.sleep(for: .milliseconds(350))
            await refreshDeviceFiles()
        } catch {
            isRecordingOnBean = false
            if let placeholderId = activeLiveRecordingId {
                activeLiveRecordingId = nil
                store.delete(id: placeholderId, recordRemoteTombstone: false)
            }
            showError("启动录音失败：\(error.localizedDescription)")
        }
    }

    func stopBeanRecording() async {
        if isLocalMicStreaming {
            await stopStandaloneMicConversation()
            return
        }
        guard ble.isConnected else {
            isRecordingOnBean = false
            return
        }
        isRecordingOnBean = false
        recordingStartedAt = nil
        #if os(iOS)
        RecordingLiveActivityManager.stop()
        #endif
        try? await ble.writeFrame(DeviceCommands.pauseRecord())
        if realtimeStream.snapshot.active {
            // Let finalizeLiveRecording finish live speech AFTER the 1.6s BLE slice settle!
            realtimeStream.onRecordingStopped(settle: .milliseconds(1600))
        } else {
            let outcome = await finishActiveLiveSpeechEngine()
            if let placeholderId = activeLiveRecordingId {
                activeLiveRecordingId = nil
                if let outcome, !outcome.text.isEmpty {
                    store.update(placeholderId, markPendingSync: true) { rec in
                        rec.transcriptText = outcome.text
                        rec.transcriptSegments = outcome.segments
                    }
                } else if store.recording(byId: placeholderId)?.localAudioFilename == nil {
                    store.delete(id: placeholderId, recordRemoteTombstone: false)
                }
            }
        }
        try? await Task.sleep(for: .milliseconds(600))
        await refreshDeviceFiles()
    }

    func markLiveHighlight(for explicitRecordingId: String? = nil) {
        realtimeStream.markManualHighlight()
        if let liveId = activeLiveRecordingId, (explicitRecordingId == nil || explicitRecordingId == liveId) {
            let elapsedMs = recordingStartedAt.map { Int(Date.now.timeIntervalSince($0) * 1000) } ?? 0
            store.update(liveId, markPendingSync: false) { rec in
                rec.highlightsMs.append(max(0, elapsedMs))
            }
            showNotice("已标记重点 ★ \(RecordingItem.formatTimestamp(ms: elapsedMs))")
        } else if let targetId = explicitRecordingId ?? playback.activeRecordingId ?? selectedRecordingId {
            let atMs = (playback.activeRecordingId == targetId) ? playback.currentTimeMs : 0
            store.update(targetId, markPendingSync: true) { rec in
                rec.highlightsMs.append(max(0, atMs))
            }
            showNotice("已在 \(RecordingItem.formatTimestamp(ms: atMs)) 添加重点 ★")
            if store.preferences.autoCloudSync {
                Task { @MainActor in await self.syncEngine.syncNow() }
            }
        }
    }

    func deleteRecording(id: String) {
        let lower = id.lowercased()
        if playback.activeRecordingId == lower {
            playback.stop()
        }
        if selectedRecordingId == lower {
            selectedRecordingId = nil
        }
        if activeLiveRecordingId == lower {
            activeLiveRecordingId = nil
        }
        store.delete(id: lower)
        if store.preferences.autoCloudSync {
            Task { @MainActor in await self.syncEngine.syncNow() }
        }
    }

    private func finalizeLiveRecording(fileId: UInt32, oggURL: URL, highlights: [Int]) async {
        let speechOutcome = await finishActiveLiveSpeechEngine()
        let transTarget = activeLiveTranslationTarget ?? store.preferences.targetLanguage
        activeLiveTranslationTarget = nil
        let size = (try? oggURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let playerDurMs: Int = {
            if let caf = try? OpusCodec.ensurePlayableURL(for: oggURL),
               let p = try? AVAudioPlayer(contentsOf: caf) {
                return Int(p.duration * 1000)
            }
            return speechOutcome?.durationMs ?? 0
        }()

        let targetId = activeLiveRecordingId ?? UUID().uuidString.lowercased()
        activeLiveRecordingId = nil

        let item = RecordingItem(
            id: targetId,
            source: .d3200,
            deviceSn: deviceInfo.serialNumber.isEmpty ? nil : deviceInfo.serialNumber,
            deviceFileId: fileId,
            title: store.recording(byId: targetId)?.title ?? "实时录音",
            recordedAt: store.recording(byId: targetId)?.recordedAt ?? .now,
            durationMs: playerDurMs,
            sizeBytes: size,
            localAudioFilename: oggURL.lastPathComponent,
            audioFormat: "ogg",
            highlightsMs: highlights,
            transcriptText: speechOutcome?.text ?? liveSpeech.transcriptText,
            transcriptSegments: speechOutcome?.segments ?? liveSpeech.segments,
            translations: liveSpeech.translatedText.isEmpty ? [:] : [transTarget: liveSpeech.translatedText],
            sttProvider: store.preferences.sttProvider,
            sourceLanguage: store.preferences.sourceLanguage,
            syncStatus: .pendingUpload
        )
        let merged = store.upsert(item, markPendingSync: true)

        if store.preferences.autoTranscribeAfterPull {
            if !merged.hasTranscript {
                await transcribeRecording(merged.id)
            } else {
                await generateMinutes(for: merged.id)
            }
        }
        if store.preferences.autoCloudSync {
            await syncEngine.syncNow()
        }
    }

    // MARK: - Face-to-Face Standalone Mic Stream (when D3200 is not streaming)

    func toggleConversationListening() async {
        if isRecordingOnBean {
            await stopBeanRecording()
        } else if isLocalMicStreaming {
            await stopStandaloneMicConversation()
        } else if ble.isConnected {
            await startBeanRecording()
        } else {
            await startStandaloneMicConversation()
        }
    }

    func startStandaloneMicConversation() async {
        guard !isLocalMicStreaming else { return }
        await startPreferredLiveSpeechEngine(twoWayConversation: true)

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0,
              let targetFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hwFormat, to: targetFmt) else {
            showError("无法初始化麦克风音频输入。")
            return
        }

        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif

        Self.installRealtimeMicTap(
            on: inputNode,
            hardwareFormat: hwFormat,
            targetFormat: targetFmt,
            converter: converter
        ) { [weak self] pcm in
            Task { @MainActor [weak self] in
                self?.feedLivePCM16(pcm)
            }
        }

        do {
            try engine.start()
            localMicEngine = engine
            isLocalMicStreaming = true
            recordingStartedAt = .now
        } catch {
            inputNode.removeTap(onBus: 0)
            showError("无法启动本机麦克风：\(error.localizedDescription)")
        }
    }

    nonisolated private static func installRealtimeMicTap(
        on inputNode: AVAudioInputNode,
        hardwareFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        onPCM16: @escaping @Sendable (Data) -> Void
    ) {
        final class UnsafeAudioBox: @unchecked Sendable {
            let targetFormat: AVAudioFormat
            let converter: AVAudioConverter
            let hwRate: Double
            init(targetFormat: AVAudioFormat, converter: AVAudioConverter, hwRate: Double) {
                self.targetFormat = targetFormat
                self.converter = converter
                self.hwRate = hwRate
            }
        }
        let box = UnsafeAudioBox(targetFormat: targetFormat, converter: converter, hwRate: hardwareFormat.sampleRate)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hardwareFormat) { buffer, _ in
            let outCap = AVAudioFrameCount(Double(buffer.frameLength) * 16_000.0 / box.hwRate + 64)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: box.targetFormat, frameCapacity: outCap) else { return }
            var supplied = false
            var err: NSError?
            _ = box.converter.convert(to: outBuf, error: &err) { _, st in
                if supplied { st.pointee = .noDataNow; return nil }
                supplied = true; st.pointee = .haveData; return buffer
            }
            let frames = Int(outBuf.frameLength)
            guard frames > 0, let ch = outBuf.int16ChannelData?[0] else { return }
            onPCM16(Data(bytes: ch, count: frames * 2))
        }
    }

    func stopStandaloneMicConversation() async {
        localMicEngine?.inputNode.removeTap(onBus: 0)
        localMicEngine?.stop()
        localMicEngine = nil
        isLocalMicStreaming = false
        recordingStartedAt = nil
        _ = await finishActiveLiveSpeechEngine()
    }

    private func startPreferredLiveSpeechEngine(twoWayConversation: Bool) async {
        let targetLang = twoWayConversation ? store.preferences.guestLanguage : store.preferences.targetLanguage
        activeLiveTranslationTarget = targetLang
        liveSpeech = LiveSpeechSnapshot(isActive: true)
        let provider = SttProviderKind(rawValue: store.preferences.sttProvider) ?? .apple
        let keys = KeychainStore.loadProviderKeys(appSupportDirectory: store.baseDirectory)

        if (provider == .soniox || twoWayConversation), !keys.sonioxApiKey.isEmpty {
            let mode: SonioxTranslationMode = twoWayConversation
                ? .twoWay(languageA: store.preferences.sourceLanguage, languageB: store.preferences.guestLanguage)
                : .oneWay(target: store.preferences.targetLanguage)
            do {
                try await soniox.startLiveStream(
                    apiKey: keys.sonioxApiKey,
                    sourceLanguage: store.preferences.sourceLanguage,
                    translation: mode
                )
                return
            } catch {
                ble.log("Soniox 实时流回退至 Apple 端侧: \(error.localizedDescription)")
            }
        }

        do {
            try await appleSpeech.startLiveStream(sourceLanguage: store.preferences.sourceLanguage, targetLanguage: targetLang)
        } catch {
            liveSpeech.errorMessage = error.localizedDescription
        }
    }

    private func feedLivePCM16(_ pcm16: Data) {
        appleSpeech.appendLivePCM16(pcm16)
        soniox.appendLivePCM16(pcm16)
    }

    private func finishActiveLiveSpeechEngine() async -> CompletedSpeechResult? {
        async let a = appleSpeech.finishLiveStream()
        async let s = soniox.finishLiveStream()
        let (appleRes, sonioxRes) = await (a, s)
        liveSpeech.isActive = false
        if let sonioxRes, !sonioxRes.text.isEmpty { return sonioxRes }
        return appleRes
    }

    private func handleLiveSpeechUpdate(_ snap: LiveSpeechSnapshot) {
        liveSpeech = snap
        #if os(iOS)
        if isRecordingOnBean, let started = recordingStartedAt {
            let count = activeLiveRecordingId.flatMap { store.recording(byId: $0)?.highlightsMs.count } ?? 0
            RecordingLiveActivityManager.update(
                elapsedSeconds: max(0, Int(Date.now.timeIntervalSince(started))),
                highlightCount: count,
                snippet: snap.transcriptText
            )
        }
        #endif
        if let liveId = activeLiveRecordingId, !snap.transcriptText.isEmpty {
            let transTarget = activeLiveTranslationTarget ?? store.preferences.targetLanguage
            store.update(liveId, markPendingSync: false) { rec in
                rec.transcriptText = snap.transcriptText
                rec.transcriptSegments = snap.segments
                if !snap.translatedText.isEmpty {
                    rec.translations[transTarget] = snap.translatedText
                }
            }
        }
    }

    // MARK: - BLE Offline Pull & SoftAP Batch Wi-Fi Export

    func pullSingleDeviceFile(_ file: OfflineFileEntry, deleteFromBeanAfterVerify: Bool = false) async {
        guard !pullingFileIds.contains(file.fileId) else { return }
        pullingFileIds.insert(file.fileId)
        pullProgressByFileId[file.fileId] = 0
        defer {
            pullingFileIds.remove(file.fileId)
            pullProgressByFileId.removeValue(forKey: file.fileId)
        }

        do {
            let pulled = try await blePuller.pullFile(file) { [weak self] received, expected in
                guard let self, expected > 0 else { return }
                self.pullProgressByFileId[file.fileId] = min(1.0, Double(received) / Double(expected))
            }
            let saved = ingestPulledResult(pulled, entry: file)
            if selectedTab == .library {
                selectedRecordingId = saved.id
            }
            showNotice("已导出「\(saved.title)」")

            if deleteFromBeanAfterVerify, FileManager.default.fileExists(atPath: pulled.playableURL.path) {
                await deleteDeviceFile(file.fileId)
            }
            if store.preferences.autoTranscribeAfterPull {
                await transcribeRecording(saved.id)
            }
            if store.preferences.autoCloudSync {
                await syncEngine.syncNow()
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    func openBatchSoftAp() async {
        guard !unpulledDeviceFiles.isEmpty || !deviceFiles.isEmpty else {
            showNotice("录音豆上没有待导出的离线录音。")
            return
        }
        do {
            let ep = try await softAp.openSoftAp()
            if softAp.isOnSoftApSubnet(ep) {
                await runBatchSoftApTransfer(endpoint: ep)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    func runBatchSoftApTransfer(endpoint: WifiEndpoint) async {
        let targets = unpulledDeviceFiles.isEmpty ? deviceFiles : unpulledDeviceFiles
        guard !targets.isEmpty else { return }
        do {
            let pulledList = try await softAp.transferFiles(endpoint: endpoint, files: targets)
            var savedIds: [String] = []
            for res in pulledList {
                if let entry = targets.first(where: { $0.fileId == res.fileId }) {
                    let item = ingestPulledResult(res, entry: entry)
                    savedIds.append(item.id)
                }
            }
            showNotice("Wi-Fi 高速导出完成（共 \(savedIds.count) 条录音）")
            if store.preferences.autoTranscribeAfterPull {
                for id in savedIds.prefix(3) {
                    await transcribeRecording(id)
                }
            }
            if store.preferences.autoCloudSync {
                await syncEngine.syncNow()
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func ingestPulledResult(_ pulled: PulledAudioResult, entry: OfflineFileEntry) -> RecordingItem {
        let item = RecordingItem(
            source: .d3200,
            deviceSn: deviceInfo.serialNumber.isEmpty ? nil : deviceInfo.serialNumber,
            deviceFileId: entry.fileId,
            title: entry.defaultTitle,
            recordedAt: entry.recordedDate ?? .now,
            durationMs: entry.durationMs,
            sizeBytes: pulled.bytesReceived,
            localAudioFilename: pulled.oggURL.lastPathComponent,
            audioFormat: "ogg",
            highlightsMs: pulled.highlightsMs,
            syncStatus: .pendingUpload
        )
        return store.upsert(item, markPendingSync: true)
    }

    func deleteDeviceFile(_ fileId: UInt32) async {
        guard ble.isConnected else { return }
        try? await ble.writeFrame(DeviceCommands.deleteFile(fileId))
        try? await Task.sleep(for: .milliseconds(220))
        await refreshDeviceFiles()
    }

    func toggleFindMy(_ enabled: Bool) async {
        store.preferences.findMyEnabled = enabled
        guard ble.isConnected else { return }
        try? await ble.writeFrame(DeviceCommands.setFindMy(enabled: enabled))
    }

    func factoryResetDevice() async {
        guard ble.isConnected else { return }
        try? await ble.writeFrame(DeviceCommands.resetDevice())
        showNotice("已发送恢复出厂设置指令。")
    }

    func pullDeviceDiagnosticLogs() async {
        guard ble.isConnected else { return }
        try? await ble.writeFrame(DeviceCommands.configureDeviceLogs(enabled: true))
        try? await Task.sleep(for: .milliseconds(120))
        try? await ble.writeFrame(DeviceCommands.listDeviceLogs())
    }

    // MARK: - Playback, Transcription, Translation, Minutes & Feishu

    func togglePlayback(for item: RecordingItem) async {
        do {
            if playback.activeRecordingId == item.id {
                playback.togglePlayPause()
                return
            }
            let resolved = try await syncEngine.resolveAudioForPlayback(recordingId: item.id)
            try playback.loadAndPlay(
                recordingId: item.id,
                title: item.title,
                localURL: resolved.localURL,
                remoteURL: resolved.remoteURL,
                fallbackDurationMs: item.durationMs
            )
        } catch {
            showError("播放失败：\(error.localizedDescription)")
        }
    }

    func transcribeRecording(_ id: String, overrideProvider: SttProviderKind? = nil) async {
        guard !isTranscribingIds.contains(id), let existing = store.recording(byId: id) else { return }
        isTranscribingIds.insert(id)
        defer { isTranscribingIds.remove(id) }

        do {
            let resolved = try await syncEngine.resolveAudioForPlayback(recordingId: id)
            guard let localURL = resolved.localURL else {
                showError("该录音暂无可离线读取的本地音频文件。")
                return
            }

            let provider = overrideProvider ?? (SttProviderKind(rawValue: store.preferences.sttProvider) ?? .apple)
            let sourceLang = existing.sourceLanguage ?? store.preferences.sourceLanguage
            let keys = KeychainStore.loadProviderKeys(appSupportDirectory: store.baseDirectory)
            let outcome: CompletedSpeechResult

            switch provider {
            case .apple:
                outcome = try await appleSpeech.transcribeAudioFile(url: localURL, sourceLanguage: sourceLang)
            case .soniox:
                outcome = try await SonioxEngine.transcribeAudioFile(
                    url: localURL,
                    apiKey: keys.sonioxApiKey,
                    sourceLanguage: sourceLang
                )
            case .moss:
                outcome = try await mossQueue.transcribeRecording(recordingId: id, audioURL: localURL, apiKey: keys.mossApiKey)
            }

            store.update(id, markPendingSync: true) { rec in
                rec.transcriptText = outcome.text
                rec.transcriptSegments = outcome.segments
                if let d = outcome.durationMs, d > 0 && rec.durationMs <= 0 {
                    rec.durationMs = d
                }
                rec.sttProvider = provider.rawValue
                rec.sourceLanguage = outcome.language ?? sourceLang
            }

            if store.preferences.autoTranscribeAfterPull {
                await generateMinutes(for: id)
            }
            if store.preferences.autoCloudSync {
                await syncEngine.syncNow()
            }
        } catch {
            showError("转写失败：\(error.localizedDescription)")
        }
    }

    func translateRecording(_ id: String, targetLanguage: String? = nil) async {
        guard !isTranslatingIds.contains(id), let item = store.recording(byId: id), item.hasTranscript else { return }
        let target = targetLanguage ?? store.preferences.targetLanguage
        isTranslatingIds.insert(id)
        defer { isTranslatingIds.remove(id) }

        do {
            let translated = try await appleSpeech.translateText(
                item.displayTranscriptText,
                sourceLanguage: item.sourceLanguage ?? store.preferences.sourceLanguage,
                targetLanguage: target
            )
            store.update(id, markPendingSync: true) { rec in
                rec.translations[target] = translated
            }
            if store.preferences.autoCloudSync {
                await syncEngine.syncNow()
            }
        } catch {
            showError("翻译失败：\(error.localizedDescription)")
        }
    }

    func generateMinutes(for id: String) async {
        guard !isGeneratingMinutesIds.contains(id), let item = store.recording(byId: id), item.hasTranscript else { return }
        isGeneratingMinutesIds.insert(id)
        defer { isGeneratingMinutesIds.remove(id) }

        let outcome = await LocalMinutesEngine.generate(
            from: item.displayTranscriptText,
            segments: item.transcriptSegments,
            currentTitle: item.title
        )
        store.update(id, markPendingSync: true) { rec in
            rec.aiDigest = outcome.digest
            if rec.title.hasPrefix("20") || rec.title.hasPrefix("实时录音") || rec.title.hasPrefix("录音 ") {
                rec.title = outcome.suggestedTitle
            }
        }
        if store.preferences.autoCloudSync {
            await syncEngine.syncNow()
        }
    }

    func syncFeishuMinutes(query: String? = nil, urlOrToken: String? = nil, preferLocalCli: Bool = false) async {
        guard !isSyncingFeishu else { return }
        isSyncingFeishu = true
        defer { isSyncingFeishu = false }

        do {
            #if os(macOS)
            if preferLocalCli || (!syncEngine.feishuStatus.connected && FeishuMinutesClient.detectLocalLarkCliPath() != nil) {
                let res = try await feishuClient.syncViaLocalLarkCli(query: query, minuteUrlOrToken: urlOrToken)
                showNotice("已通过飞书同步 \(res.syncedCount) 条妙记，并上传至 Railway 多端共享。")
                return
            }
            #endif
            let res = try await feishuClient.syncFromCloud(query: query, minuteUrlOrToken: urlOrToken)
            if !res.permissionDeniedTokens.isEmpty {
                showNotice("已同步 \(res.syncedCount) 条妙记（\(res.permissionDeniedTokens.count) 条需申请查看权限）")
            } else {
                showNotice("已同步 \(res.syncedCount) 条飞书妙记")
            }
        } catch {
            showError("飞书妙记同步失败：\(error.localizedDescription)")
        }
    }

    func pushRecordingToFeishu(_ id: String) async {
        guard !isPushingFeishuIds.contains(id) else { return }
        isPushingFeishuIds.insert(id)
        defer { isPushingFeishuIds.remove(id) }

        do {
            let url = try await feishuClient.pushRecordingToFeishu(recordingId: id)
            showNotice(url.isEmpty ? "已推送至飞书妙记后台转写" : "已生成飞书妙记：\(url)")
        } catch {
            showError("推送到飞书妙记失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Deep Link & AppIntent Routing

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "soundbean" else { return }
        let host = url.host?.lowercased() ?? ""
        if host == "pair" {
            guard let parsed = CloudPairing.parsePairInput(url.absoluteString) else {
                showError("配对链接无效或未使用安全的 https:// 服务地址。")
                return
            }
            selectedTab = .settings
            pendingPairConfirmation = PendingPairConfirmation(endpoint: parsed.endpoint, inviteCode: parsed.inviteCode)
        } else if host == "feishu-connected" {
            Task { @MainActor in
                await self.syncEngine.syncNow()
                self.showNotice("飞书妙记账号已连接，双端现可随时同步。")
            }
        } else if host == "record" {
            if url.path.contains("stop") {
                Task { @MainActor in await self.stopBeanRecording() }
            } else {
                Task { @MainActor in await self.startBeanRecording() }
            }
        } else if host == "tab" {
            let slug = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if let target = ActiveWorkspaceTab(rawValue: slug) {
                selectedRecordingId = nil
                selectedTab = target
            }
        } else if host == "recording" {
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if store.recording(byId: id) != nil {
                selectedTab = .library
                selectedRecordingId = id
            }
        }
    }

    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}
