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

enum BeanFileSyncState: Equatable, Sendable {
    case syncedInCloud
    case uploadingToCloud
    case savedPendingCloud
    case transferring(progress: Double, receivedBytes: Int, expectedBytes: Int)
    case queued(position: Int)
    case paused(receivedBytes: Int, expectedBytes: Int)
    case onBeanOnly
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
    var activeBlePullFileId: UInt32?
    var bleSyncQueue: [UInt32] = []
    var blePullProgressByFileId: [UInt32: Double] = [:]
    var blePullReceivedBytesByFileId: [UInt32: Int] = [:]
    var blePausedBytesByFileId: [UInt32: Int] = [:]
    var isRecordingOnBean = false
    var recordingStartedAt: Date?
    var liveSpeech = LiveSpeechSnapshot()
    var isTranscribingIds: Set<String> = []
    var isGeneratingMinutesIds: Set<String> = []
    var isTranslatingIds: Set<String> = []
    var isPushingFeishuIds: Set<String> = []
    var isSyncingFeishu = false
    var isAutoReconnecting = false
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
    private var explicitUserDisconnect = false
    private var isPerformingHandshake = false
    private var handshakeGeneration: UInt64 = 0
    private var lastSyncedDeviceSignature = ""
    private var batteryKeepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var softApSubnetWatchTask: Task<Void, Never>?
    private var pendingSoftApTargets: [OfflineFileEntry] = []
    private var isRunningSoftApTransfer = false
    private var bleQueueTask: Task<Void, Never>?
    private var bleQueueGeneration: UInt64 = 0
    private var userPausedFileIds: Set<UInt32> = []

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
        self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: recordingStore.recordingsDirectory)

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

    func isDeviceFileSynced(_ entry: OfflineFileEntry) -> Bool {
        let sn = deviceInfo.serialNumber
        guard let rec = store.recording(deviceSn: sn, deviceFileId: entry.fileId) else { return false }
        return rec.audioS3Key != nil || rec.localAudioFilename != nil
    }

    var unpulledDeviceFiles: [OfflineFileEntry] {
        deviceFiles.filter { !isDeviceFileSynced($0) }
    }

    var isSyncingAnyBeanFile: Bool {
        activeBlePullFileId != nil || !bleSyncQueue.isEmpty
    }

    func fileSyncState(for entry: OfflineFileEntry) -> BeanFileSyncState {
        let sn = deviceInfo.serialNumber
        if let rec = store.recording(deviceSn: sn, deviceFileId: entry.fileId),
           (rec.audioS3Key != nil || rec.localAudioFilename != nil) {
            if rec.syncStatus == .synced && rec.audioS3Key != nil {
                return .syncedInCloud
            }
            if syncEngine.isPaired && (rec.syncStatus == .uploading || rec.syncStatus == .pendingUpload) {
                return .uploadingToCloud
            }
            return .savedPendingCloud
        }
        if activeBlePullFileId == entry.fileId {
            let received = blePullReceivedBytesByFileId[entry.fileId] ?? blePausedBytesByFileId[entry.fileId] ?? 0
            let expected = max(entry.payloadBytes, received)
            let progress = blePullProgressByFileId[entry.fileId] ?? (expected > 0 ? min(1.0, Double(received) / Double(expected)) : 0)
            return .transferring(progress: progress, receivedBytes: received, expectedBytes: expected)
        }
        if let idx = bleSyncQueue.firstIndex(of: entry.fileId) {
            return .queued(position: idx + 1)
        }
        if let pausedBytes = blePausedBytesByFileId[entry.fileId], pausedBytes > 0 {
            return .paused(receivedBytes: pausedBytes, expectedBytes: max(entry.payloadBytes, pausedBytes))
        }
        return .onBeanOnly
    }

    func isRecordingDeletableFromBean(_ item: RecordingItem) -> Bool {
        guard ble.isConnected, let fid = item.deviceFileId else { return false }
        if let recSn = item.deviceSn, !recSn.isEmpty,
           !deviceInfo.serialNumber.isEmpty,
           recSn.caseInsensitiveCompare(deviceInfo.serialNumber) != .orderedSame {
            return false
        }
        return deviceFiles.contains(where: { $0.fileId == fid })
    }

    var isSoftApSessionActive: Bool {
        softAp.progress.isActiveSession
    }

    var glyphState: BeanPresenceState {
        if isRecordingOnBean || realtimeStream.snapshot.active || isLocalMicStreaming {
            return .recording
        }
        if isSyncingAnyBeanFile || isSoftApSessionActive || syncEngine.isSyncing {
            return .syncing
        }
        if ble.isConnecting || ble.isScanning || isAutoReconnecting {
            return .scanning
        }
        return ble.isConnected ? .connected : .offline
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        ble.onDeviceDiscovered = { [weak self] dev in
            self?.handleDiscoveredDeviceForAutoReconnect(dev)
        }
        ble.onRestoredPeripheral = { [weak self] peripheralId, name in
            guard let self, !self.explicitUserDisconnect, !self.ble.isConnected, !self.ble.isConnecting else { return }
            Task { @MainActor in
                try? await self.connectToDevice(peripheralId: peripheralId, nameHint: name, cancelAutoReconnect: false)
            }
        }
        packetSubId = ble.subscribePackets { [weak self] pkt in
            self?.handleBlePacket(pkt)
        }
        connSubId = ble.subscribeConnection { [weak self] connected in
            guard let self else { return }
            self.handshakeGeneration &+= 1
            let gen = self.handshakeGeneration
            if connected {
                self.isAutoReconnecting = false
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                Task { @MainActor in
                    await self.performPostConnectHandshake(generation: gen)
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

    private var hasSavedBeanIdentity: Bool {
        if let savedId = store.lastConnectedPeripheralId, !savedId.isEmpty { return true }
        return store.devices.contains { ($0.peripheralId?.isEmpty == false) || ($0.bleMac?.isEmpty == false) }
    }

    private func matchesSavedBean(_ dev: ScannedBeanDevice) -> Bool {
        if let savedId = store.lastConnectedPeripheralId, !savedId.isEmpty,
           dev.peripheralId.caseInsensitiveCompare(savedId) == .orderedSame {
            return true
        }
        if store.devices.contains(where: { $0.peripheralId?.caseInsensitiveCompare(dev.peripheralId) == .orderedSame }) {
            return true
        }
        if let mac = dev.macAddress, !mac.isEmpty,
           store.devices.contains(where: { $0.bleMac?.caseInsensitiveCompare(mac) == .orderedSame }) {
            return true
        }
        return false
    }

    func autoReconnectIfPossible() async {
        guard !ble.isConnected, !ble.isConnecting, !explicitUserDisconnect, !isSoftApSessionActive else { return }
        guard hasSavedBeanIdentity else { return }
        if let savedId = store.lastConnectedPeripheralId, !savedId.isEmpty,
           ble.isSystemConnected(peripheralId: savedId) {
            try? await connectToDevice(peripheralId: savedId, nameHint: store.devices.first?.name)
            return
        }
        scheduleAutoReconnect(immediate: true)
    }

    func connectToDevice(peripheralId: String, nameHint: String? = nil, cancelAutoReconnect: Bool = true) async throws {
        explicitUserDisconnect = false
        if cancelAutoReconnect {
            isAutoReconnecting = false
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        if softAp.progress.phase == .error {
            softApSubnetWatchTask?.cancel()
            softApSubnetWatchTask = nil
            pendingSoftApTargets = []
            softAp.cancel()
        }
        if let prevId = store.lastConnectedPeripheralId,
           !prevId.isEmpty,
           prevId.caseInsensitiveCompare(peripheralId) != .orderedSame {
            deviceInfo = DeviceInfoModel()
            deviceFiles = []
            authStatus = .unknown
        }
        try await ble.connect(peripheralId: peripheralId, displayNameHint: nameHint)
        isAutoReconnecting = false
        if cancelAutoReconnect {
            reconnectTask = nil
        }
        store.lastConnectedPeripheralId = peripheralId
        if !deviceInfo.serialNumber.isEmpty {
            store.upsertDevice(
                SavedBeanDevice(
                    serialNumber: deviceInfo.serialNumber,
                    peripheralId: peripheralId,
                    bleMac: deviceInfo.boxMac.isEmpty ? nil : deviceInfo.boxMac,
                    name: ble.connectedDeviceName ?? nameHint ?? "soundcore Work",
                    firmware: deviceInfo.firmwareVersion.isEmpty ? nil : deviceInfo.firmwareVersion,
                    accountId: nil,
                    hasBindingKey: authStatus == .authenticated,
                    updatedAt: .now
                )
            )
        }
        errorBanner = nil
        isShowingScanner = false
    }

    func disconnectFromUser() {
        explicitUserDisconnect = true
        isAutoReconnecting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        stopBatteryKeepaliveTask()
        ble.disconnect()
    }

    private func handleDiscoveredDeviceForAutoReconnect(_ dev: ScannedBeanDevice) {
        guard isAutoReconnecting,
              !isShowingScanner,
              !explicitUserDisconnect,
              !isSoftApSessionActive,
              !ble.isConnected,
              !ble.isConnecting,
              matchesSavedBean(dev) else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.ble.stopScan()
            try? await self.connectToDevice(
                peripheralId: dev.peripheralId,
                nameHint: dev.displayName,
                cancelAutoReconnect: false
            )
            self.reconnectTask = nil
            if self.ble.isConnected {
                self.isAutoReconnecting = false
            } else if !self.explicitUserDisconnect && !self.isSoftApSessionActive {
                self.isAutoReconnecting = false
                self.scheduleAutoReconnect(immediate: false)
            } else {
                self.isAutoReconnecting = false
            }
        }
    }

    private func scheduleAutoReconnect(immediate: Bool) {
        guard !explicitUserDisconnect, !isSoftApSessionActive, !ble.isConnected, hasSavedBeanIdentity else { return }
        if isAutoReconnecting && reconnectTask != nil { return }
        reconnectTask?.cancel()
        isAutoReconnecting = true
        reconnectTask = Task { @MainActor [weak self] in
            let delays: [Double] = immediate ? [0.2, 3.0, 6.0, 12.0, 20.0] : [1.8, 4.0, 8.0, 15.0, 25.0]
            for delay in delays {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                if self.ble.isConnected || self.explicitUserDisconnect || self.isSoftApSessionActive {
                    self.isAutoReconnecting = false
                    self.reconnectTask = nil
                    return
                }
                if self.isShowingScanner || self.ble.isConnecting {
                    continue
                }
                if let savedId = self.store.lastConnectedPeripheralId, !savedId.isEmpty,
                   self.ble.isSystemConnected(peripheralId: savedId) {
                    try? await self.connectToDevice(
                        peripheralId: savedId,
                        nameHint: self.store.devices.first?.name,
                        cancelAutoReconnect: false
                    )
                    if self.ble.isConnected {
                        self.isAutoReconnecting = false
                        self.reconnectTask = nil
                        return
                    }
                }
                try? await self.ble.startScan(timeoutSeconds: 8)
                try? await Task.sleep(for: .seconds(8.4))
                guard !Task.isCancelled else { return }
                if self.ble.isConnected {
                    self.isAutoReconnecting = false
                    self.reconnectTask = nil
                    return
                }
            }
            self?.isAutoReconnecting = false
            self?.reconnectTask = nil
        }
    }

    private func handleDisconnected() {
        isPerformingHandshake = false
        stopBatteryKeepaliveTask()
        stopBleSyncQueue(keepBreakpoints: true)
        lastSyncedDeviceSignature = ""
        isRecordingOnBean = false
        recordingStartedAt = nil
        #if os(iOS)
        RecordingLiveActivityManager.stop()
        #endif
        if !isSoftApSessionActive {
            encryptionReady = false
            crypto.resetSession()
        }
        realtimeStream.onRecordingStopped(settle: .milliseconds(300))
        if !explicitUserDisconnect && !isSoftApSessionActive {
            scheduleAutoReconnect(immediate: false)
        }
    }

    private func sendAndWaitPacket(
        _ frame: Data,
        timeout: Duration = .milliseconds(2500),
        matching: @escaping @MainActor (DecodedPacket) -> Bool
    ) async -> DecodedPacket? {
        guard ble.isConnected else { return nil }
        @MainActor final class PacketWaitBox {
            private var done = false
            private var earlyResult: DecodedPacket??
            private var continuation: CheckedContinuation<DecodedPacket?, Never>?

            func attach(_ cont: CheckedContinuation<DecodedPacket?, Never>) {
                if done {
                    cont.resume(returning: earlyResult ?? nil)
                } else {
                    continuation = cont
                }
            }

            func finish(_ packet: DecodedPacket?) {
                guard !done else { return }
                done = true
                if let cont = continuation {
                    continuation = nil
                    cont.resume(returning: packet)
                } else {
                    earlyResult = packet
                }
            }
        }

        let box = PacketWaitBox()
        let subId = ble.subscribePackets { pkt in
            if matching(pkt) {
                box.finish(pkt)
            }
        }
        defer { ble.unsubscribePackets(subId) }

        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(for: timeout)
            box.finish(nil)
        }
        defer { timeoutTask.cancel() }

        let result = await withCheckedContinuation { cont in
            box.attach(cont)
            Task { @MainActor [weak self] in
                guard let self else {
                    box.finish(nil)
                    return
                }
                do {
                    try await self.ble.writeFrame(frame)
                } catch {
                    box.finish(nil)
                }
            }
        }
        await Task.yield()
        return result
    }

    @discardableResult
    func ensureEncryptionSession(timeout: Duration = .seconds(3)) async -> Bool {
        if encryptionReady && crypto.hasSession { return true }
        guard ble.isConnected else { return false }
        let appPub = crypto.ensureKeyPair()
        _ = await sendAndWaitPacket(
            DeviceCommands.notifyEncryptPublicKey(appPub),
            timeout: timeout
        ) { pkt in
            pkt.cmdType == RxCmd.encryptType && pkt.cmdId == RxCmd.encryptHandshakeId
        }
        return encryptionReady && crypto.hasSession
    }

    private func startBatteryKeepaliveTask() {
        stopBatteryKeepaliveTask()
        batteryKeepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { break }
                guard self.ble.isConnected,
                      !self.isPerformingHandshake,
                      !self.isSyncingAnyBeanFile,
                      !self.isSoftApSessionActive,
                      !self.otaUpdater.isUpdating,
                      !self.realtimeStream.snapshot.active else { continue }
                try? await self.ble.writeFrame(DeviceCommands.getDeviceInfo())
            }
        }
    }

    private func stopBatteryKeepaliveTask() {
        batteryKeepaliveTask?.cancel()
        batteryKeepaliveTask = nil
    }

    private func performPostConnectHandshake(generation: UInt64) async {
        isPerformingHandshake = true
        defer {
            if handshakeGeneration == generation {
                isPerformingHandshake = false
            }
        }
        crypto.resetSession()
        encryptionReady = false
        userPausedFileIds.removeAll()
        blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
        realtimeStream.attach()

        // Allow GATT CCCD notification state to settle before issuing the first D3200 command (`PROTOCOL.md §4.1`).
        try? await Task.sleep(for: .milliseconds(250))
        guard ble.isConnected, handshakeGeneration == generation else { return }

        // 1. Read 01/01 first so serialNumber, firmware, battery, and storage are known before 0B/8B key lookup.
        _ = await sendAndWaitPacket(DeviceCommands.getDeviceInfo(), timeout: .milliseconds(2200)) { pkt in
            pkt.cmdType == RxCmd.deviceInfoType && pkt.cmdId == RxCmd.deviceInfoId
        }
        guard ble.isConnected, handshakeGeneration == generation else { return }

        // 2. Authenticate 0B/8B sequentially if we hold a binding key locally or synced from Railway.
        try? await Task.sleep(for: .milliseconds(180))
        await send0B8BAuthIfAvailable(waitResponse: true)
        guard ble.isConnected, handshakeGeneration == generation else { return }

        if !deviceInfo.hasIdentity {
            try? await Task.sleep(for: .milliseconds(160))
            _ = await sendAndWaitPacket(DeviceCommands.getDeviceInfo(), timeout: .milliseconds(2000)) { pkt in
                pkt.cmdType == RxCmd.deviceInfoType && pkt.cmdId == RxCmd.deviceInfoId
            }
            guard ble.isConnected, handshakeGeneration == generation else { return }
        }

        // 3. Establish 2E/01 ECDH session key for offline/Wi-Fi file decryption (`PROTOCOL.md §4.2`).
        try? await Task.sleep(for: .milliseconds(180))
        _ = await ensureEncryptionSession(timeout: .seconds(3))
        guard ble.isConnected, handshakeGeneration == generation else { return }

        // 4. Sync UTC clock & timezone (01/A6). NOTE: Never send `1A/0F 00` on BLE GATT — it switches D3200 to Android Classic SPP!
        try? await Task.sleep(for: .milliseconds(180))
        try? await ble.writeFrame(DeviceCommands.syncTime())

        // 5. List offline files (`1B/0E`) and start 15s keepalive battery poll.
        try? await Task.sleep(for: .milliseconds(200))
        guard ble.isConnected, handshakeGeneration == generation else { return }
        _ = await sendAndWaitPacket(DeviceCommands.listFilesWithEndTime(page: 0), timeout: .milliseconds(2500)) { pkt in
            (pkt.cmdType == RxCmd.transportType || pkt.cmdType == RxCmd.transportTypeAlt) && pkt.cmdId == RxCmd.fileListId
        }
        if ble.isConnected, handshakeGeneration == generation {
            isPerformingHandshake = false
            startBatteryKeepaliveTask()
            autoEnqueueUnsyncedBeanFiles()
        }
    }

    func send0B8BAuthIfAvailable(waitResponse: Bool = false) async {
        let sn = deviceInfo.serialNumber.isEmpty ? store.lastConnectedSerialNumber : deviceInfo.serialNumber
        let creds = KeychainStore.loadDeviceAuth(serialNumber: sn, appSupportDirectory: store.baseDirectory)
        guard let creds, let bindingKey = creds.bindingKey else {
            if authStatus == .unknown { authStatus = .needsBinding }
            return
        }
        if let email = creds.email, !email.isEmpty {
            try? await ble.writeFrame(DeviceCommands.sendAccount(email: email))
            try? await Task.sleep(for: .milliseconds(150))
        }
        if let authPayload = DeviceCrypto.buildAuthPayload(accountId: creds.accountId, bindingKey: bindingKey) {
            ble.log("正在发送 0B/8B 独立会话鉴权 (\(creds.accountId.prefix(8))…)")
            if waitResponse {
                _ = await sendAndWaitPacket(DeviceCommands.authenticate(authPayload), timeout: .milliseconds(2500)) { pkt in
                    pkt.cmdType == RxCmd.bindType && pkt.cmdId == RxCmd.authResultId
                }
            } else {
                try? await ble.writeFrame(DeviceCommands.authenticate(authPayload))
            }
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
                // Only run standalone post-auth refresh when triggered outside `performPostConnectHandshake`!
                if !isPerformingHandshake {
                    Task { @MainActor in
                        if !self.deviceInfo.hasIdentity {
                            _ = await self.sendAndWaitPacket(DeviceCommands.getDeviceInfo(), timeout: .milliseconds(2000)) {
                                $0.cmdType == RxCmd.deviceInfoType && $0.cmdId == RxCmd.deviceInfoId
                            }
                        }
                        _ = await self.ensureEncryptionSession(timeout: .seconds(3))
                        try? await Task.sleep(for: .milliseconds(150))
                        await self.refreshDeviceFiles()
                    }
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
                let existingAuth = KeychainStore.loadDeviceAuth(serialNumber: parsed.serialNumber, appSupportDirectory: store.baseDirectory)
                let sig = "\(parsed.serialNumber)|\(ble.connectedDeviceId ?? "")|\(parsed.boxMac)|\(parsed.firmwareVersion)|\(existingAuth?.accountId ?? "")|\(existingAuth?.bindingKeyHex.prefix(8) ?? "")"
                if sig != lastSyncedDeviceSignature {
                    lastSyncedDeviceSignature = sig
                    store.lastConnectedSerialNumber = parsed.serialNumber
                    // Promote any pre-connect `"default"` key under the newly discovered serialNumber as well.
                    if let existingAuth {
                        KeychainStore.saveDeviceAuth(existingAuth, serialNumber: parsed.serialNumber, appSupportDirectory: store.baseDirectory)
                    }
                    store.upsertDevice(
                        SavedBeanDevice(
                            serialNumber: parsed.serialNumber,
                            peripheralId: ble.connectedDeviceId,
                            bleMac: parsed.boxMac.isEmpty ? nil : parsed.boxMac,
                            name: ble.connectedDeviceName ?? "soundcore Work",
                            firmware: parsed.firmwareVersion.isEmpty ? nil : parsed.firmwareVersion,
                            accountId: existingAuth?.accountId,
                            hasBindingKey: existingAuth?.isValid == true,
                            updatedAt: .now
                        )
                    )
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
                if encryptionReady && !deviceFiles.isEmpty {
                    autoEnqueueUnsyncedBeanFiles()
                }
            }

        case (RxCmd.transportType, RxCmd.fileListId), (RxCmd.transportTypeAlt, RxCmd.fileListId):
            let withEnd = (pkt.cmdType == RxCmd.transportTypeAlt)
            let parsedList = OfflineFileList.parse(pkt.payload, withEndTime: withEnd)
            deviceFiles = parsedList.files.sorted { $0.fileId > $1.fileId }
            blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
            ble.log("收到设备文件清单：\(deviceFiles.count) 条")
            if let activeTs = parsedList.currentTransportTimestamp, activeTs > 0, isRecordingOnBean {
                Task { @MainActor in
                    await self.realtimeStream.startForFile(activeTs)
                }
            }
            autoEnqueueUnsyncedBeanFiles()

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
        if isSyncingAnyBeanFile {
            stopBleSyncQueue(keepBreakpoints: true)
            try? await Task.sleep(for: .milliseconds(160))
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

    func deleteRecording(id: String, alsoDeleteFromBean: Bool = false) async {
        let lower = id.lowercased()
        let existing = store.recording(byId: lower)

        if alsoDeleteFromBean {
            guard let existing, isRecordingDeletableFromBean(existing), let fid = existing.deviceFileId else {
                showError("彻底删除需要连接对应的安克录音豆蓝牙。")
                return
            }
            let ok = await eraseDeviceFileOnHardware(fid)
            guard ok else {
                showError("录音豆拒绝删除该机身文件或指令超时，已中止操作。")
                return
            }
            store.clearBeanFileCloudDeleted(deviceSn: existing.deviceSn ?? deviceInfo.serialNumber, fileId: fid)
        } else if let fid = existing?.deviceFileId {
            // Remember cloud-only deletion so auto-sync on next reconnect does not resurrect this file from the Bean.
            store.markBeanFileCloudDeleted(deviceSn: existing?.deviceSn ?? deviceInfo.serialNumber, fileId: fid)
        }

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
        showNotice(alsoDeleteFromBean ? "已彻底删除（云端与录音豆机身）" : "已删除云端记录")
        if store.preferences.autoCloudSync {
            await syncEngine.syncNow()
        }
    }

    var clearableAudioCacheBytes: Int64 {
        let liveExclusions: Set<String> = Set([realtimeStream.snapshot.opusURL?.lastPathComponent].compactMap { $0 })
        return store.clearableAudioCacheBytes(excludingFilenames: liveExclusions)
    }

    @discardableResult
    func clearAudioCache() -> Int64 {
        if let activeId = playback.activeRecordingId,
           let rec = store.recording(byId: activeId),
           rec.syncStatus == .synced && rec.audioS3Key != nil {
            playback.stop()
        }
        let liveExclusions: Set<String> = Set([realtimeStream.snapshot.opusURL?.lastPathComponent].compactMap { $0 })
        let freed = store.clearSyncedAudioCache(excludingFilenames: liveExclusions)
        let mb = Double(freed) / 1_048_576.0
        showNotice(freed > 0 ? String(format: "已清除 %.1f MB 本地缓存", mb) : "当前没有可清理的缓存")
        return freed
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

    // MARK: - BLE Serial FIFO Sync Queue, Breakpoint Resume & SoftAP Batch Wi-Fi Export

    func enqueueBleSync(_ file: OfflineFileEntry, userInitiated: Bool = true) {
        guard ble.isConnected else {
            if userInitiated { showError("请先连接安克录音豆蓝牙。") }
            return
        }
        guard !isSoftApSessionActive else {
            if userInitiated { showNotice("当前正处于 Wi-Fi 快传模式，请先完成或取消快传。") }
            return
        }
        if userInitiated {
            userPausedFileIds.remove(file.fileId)
            store.clearBeanFileCloudDeleted(deviceSn: deviceInfo.serialNumber, fileId: file.fileId)
        }
        if activeBlePullFileId == file.fileId || bleSyncQueue.contains(file.fileId) {
            return
        }
        bleSyncQueue.append(file.fileId)
        startBleSyncQueueIfNeeded()
    }

    func autoEnqueueUnsyncedBeanFiles() {
        guard store.preferences.autoPullOnConnect,
              ble.isConnected,
              encryptionReady,
              !isPerformingHandshake,
              !isRecordingOnBean,
              !isSoftApSessionActive else { return }

        let sn = deviceInfo.serialNumber
        let candidates = unpulledDeviceFiles
            .filter {
                !userPausedFileIds.contains($0.fileId)
                    && !store.isBeanFileCloudDeleted(deviceSn: sn, fileId: $0.fileId)
            }
            .sorted { a, b in
                let aHasPart = (blePausedBytesByFileId[a.fileId] ?? 0) > 0
                let bHasPart = (blePausedBytesByFileId[b.fileId] ?? 0) > 0
                if aHasPart != bHasPart { return aHasPart && !bHasPart }
                return a.payloadBytes < b.payloadBytes
            }

        var added = false
        for file in candidates {
            if activeBlePullFileId != file.fileId && !bleSyncQueue.contains(file.fileId) {
                bleSyncQueue.append(file.fileId)
                added = true
            }
        }
        if added || (!bleSyncQueue.isEmpty && bleQueueTask == nil) {
            startBleSyncQueueIfNeeded()
        }
    }

    func pauseOrAbortFileSync(_ fileId: UInt32) {
        userPausedFileIds.insert(fileId)
        bleSyncQueue.removeAll { $0 == fileId }
        if activeBlePullFileId == fileId {
            blePuller.cancel(fileId: fileId)
        }
    }

    private func stopBleSyncQueue(keepBreakpoints: Bool) {
        bleQueueGeneration &+= 1
        bleQueueTask?.cancel()
        bleQueueTask = nil
        blePuller.cancel()
        bleSyncQueue.removeAll()
        activeBlePullFileId = nil
        blePullProgressByFileId.removeAll()
        blePullReceivedBytesByFileId.removeAll()
        if keepBreakpoints {
            blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
        }
    }

    private func startBleSyncQueueIfNeeded() {
        guard bleQueueTask == nil else { return }
        bleQueueGeneration &+= 1
        let myGen = bleQueueGeneration
        bleQueueTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.bleQueueGeneration == myGen {
                    self.bleQueueTask = nil
                    self.activeBlePullFileId = nil
                }
            }

            while !Task.isCancelled && self.bleQueueGeneration == myGen && !self.bleSyncQueue.isEmpty {
                guard self.ble.isConnected && !self.isSoftApSessionActive && !self.isRecordingOnBean else {
                    self.bleSyncQueue.removeAll()
                    break
                }
                let nextId = self.bleSyncQueue.removeFirst()
                guard let file = self.deviceFiles.first(where: { $0.fileId == nextId }) else { continue }
                if self.userPausedFileIds.contains(file.fileId) { continue }

                if !self.encryptionReady || !self.crypto.hasSession {
                    let ok = await self.ensureEncryptionSession(timeout: .seconds(4))
                    if !ok {
                        self.bleSyncQueue.removeAll()
                        self.showError(BlePullError.decryptionKeyUnavailable.localizedDescription)
                        break
                    }
                }

                let existingBytes = self.blePausedBytesByFileId[file.fileId] ?? 0
                let initialProgress = file.payloadBytes > 0
                    ? min(0.99, Double(existingBytes) / Double(file.payloadBytes))
                    : 0
                self.activeBlePullFileId = file.fileId
                self.blePullReceivedBytesByFileId[file.fileId] = existingBytes
                self.blePullProgressByFileId[file.fileId] = initialProgress

                do {
                    let pulled = try await self.blePuller.pullFile(file) { [weak self] received, expected in
                        guard let self, self.bleQueueGeneration == myGen else { return }
                        self.blePullReceivedBytesByFileId[file.fileId] = received
                        if expected > 0 {
                            self.blePullProgressByFileId[file.fileId] = min(1.0, Double(received) / Double(expected))
                        }
                    }

                    // Immediately clear progress bar BEFORE cloud upload / AI pipeline so completed items never show stuck bars!
                    if self.bleQueueGeneration == myGen {
                        self.activeBlePullFileId = nil
                        self.blePullProgressByFileId.removeValue(forKey: file.fileId)
                        self.blePullReceivedBytesByFileId.removeValue(forKey: file.fileId)
                    }
                    self.blePausedBytesByFileId.removeValue(forKey: file.fileId)

                    let saved = self.ingestPulledResult(pulled, entry: file)
                    self.showNotice("已同步「\(saved.title)」，正在后台上云")

                    Task { @MainActor [weak self] in
                        await self?.postIngestCloudAndAiPipeline(recordingIds: [saved.id])
                    }
                    guard self.bleQueueGeneration == myGen else { break }
                } catch is CancellationError {
                    self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: self.store.recordingsDirectory)
                    guard self.bleQueueGeneration == myGen else { break }
                    self.blePullProgressByFileId.removeValue(forKey: file.fileId)
                    self.blePullReceivedBytesByFileId.removeValue(forKey: file.fileId)
                    break
                } catch BlePullError.cancelled {
                    self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: self.store.recordingsDirectory)
                    guard self.bleQueueGeneration == myGen else { break }
                    self.activeBlePullFileId = nil
                    self.blePullProgressByFileId.removeValue(forKey: file.fileId)
                    self.blePullReceivedBytesByFileId.removeValue(forKey: file.fileId)
                    if self.userPausedFileIds.contains(file.fileId) {
                        self.showNotice("已中止「\(file.defaultTitle)」的同步，进度已保留")
                    }
                    // Brief settle before requesting the next queued file so stray packets from the cancelled pull drain cleanly.
                    try? await Task.sleep(for: .milliseconds(220))
                } catch let BlePullError.incompleteTransfer(received, _) {
                    self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: self.store.recordingsDirectory)
                    guard self.bleQueueGeneration == myGen else { break }
                    self.activeBlePullFileId = nil
                    self.blePullProgressByFileId.removeValue(forKey: file.fileId)
                    self.blePullReceivedBytesByFileId.removeValue(forKey: file.fileId)
                    if !self.ble.isConnected {
                        self.bleSyncQueue.removeAll()
                        break
                    }
                    self.showError("「\(file.defaultTitle)」同步中断（已保留 \(received / 1024) KB 断点），重连后自动续传。")
                } catch {
                    self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: self.store.recordingsDirectory)
                    guard self.bleQueueGeneration == myGen else { break }
                    self.activeBlePullFileId = nil
                    self.blePullProgressByFileId.removeValue(forKey: file.fileId)
                    self.blePullReceivedBytesByFileId.removeValue(forKey: file.fileId)
                    self.showError(error.localizedDescription)
                    if !self.ble.isConnected {
                        self.bleSyncQueue.removeAll()
                        break
                    }
                }
            }
        }
    }

    private func postIngestCloudAndAiPipeline(recordingIds: [String]) async {
        guard !recordingIds.isEmpty else { return }
        if store.preferences.autoCloudSync && syncEngine.isPaired {
            await syncEngine.syncNow()
        }
        // When Feishu is connected on Railway + autoPushFeishu is enabled, Railway pushes to Feishu Minutes
        // and polls back speaker-diarized transcript + real AI minutes automatically (don't overwrite with Apple Dictation!).
        if syncEngine.isPaired && syncEngine.feishuStatus.connected && store.preferences.autoPushFeishu {
            syncEngine.startFeishuArtifactPollerIfNeeded()
            return
        }
        if store.preferences.autoTranscribeAfterPull {
            for id in recordingIds.prefix(3) {
                await transcribeRecording(id)
            }
        }
    }

    func switchRemainingToWifiFastTransfer() async {
        stopBleSyncQueue(keepBreakpoints: true)
        try? await Task.sleep(for: .milliseconds(160))
        await openBatchSoftAp()
    }

    func openBatchSoftAp() async {
        let targets = unpulledDeviceFiles.isEmpty ? deviceFiles : unpulledDeviceFiles
        guard !targets.isEmpty else {
            showNotice("录音豆上没有待同步的离线录音。")
            return
        }
        guard !isRecordingOnBean else {
            showError("录音豆正在录音中，请先停止录音后再启动 Wi-Fi 快传。")
            return
        }
        if isSyncingAnyBeanFile {
            stopBleSyncQueue(keepBreakpoints: true)
            try? await Task.sleep(for: .milliseconds(150))
        }
        if ble.isConnected && (!encryptionReady || !crypto.hasSession) {
            let ready = await ensureEncryptionSession(timeout: .seconds(4))
            if !ready {
                showError(SoftApError.decryptionKeyUnavailable.localizedDescription)
                return
            }
        }
        pendingSoftApTargets = targets
        softApSubnetWatchTask?.cancel()
        softApSubnetWatchTask = nil
        errorBanner = nil

        do {
            let ep = try await softAp.openSoftAp { [weak self] in
                guard let self else { return }
                // Match Anker SDK `handleConfigSuccess()`: release BLE radio so D3200 2.4 GHz SoftAP boots without RF contention.
                self.isAutoReconnecting = false
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.stopBatteryKeepaliveTask()
                self.ble.log("已收到 1A/05 热点配置，主动挂起 BLE 以释放 2.4GHz 射频切换 Wi-Fi SoftAP")
                self.ble.disconnect()
            }
            copyToPasteboard(ep.password)
            showNotice("热点「\(ep.ssid)」已就绪，密码已自动复制，连接后将自动开始传输。")
            if softAp.isOnSoftApSubnet(ep) {
                await runBatchSoftApTransfer(endpoint: ep)
            } else {
                startSoftApSubnetWatcher(endpoint: ep)
            }
        } catch SoftApError.cancelled {
            pendingSoftApTargets = []
        } catch {
            pendingSoftApTargets = []
            showError(error.localizedDescription)
        }
    }

    private func startSoftApSubnetWatcher(endpoint: WifiEndpoint) {
        softApSubnetWatchTask?.cancel()
        softApSubnetWatchTask = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.Instant.now + .seconds(180)
            while !Task.isCancelled && ContinuousClock.Instant.now < deadline {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self else { return }
                guard self.softAp.progress.phase == .awaitingJoin else { return }
                if self.softAp.isOnSoftApSubnet(endpoint) {
                    // Clear watcher reference FIRST and spawn an independent Task so `runBatchSoftApTransfer`
                    // never cancels its own executing task (`Swift.CancellationError` code 1).
                    self.softApSubnetWatchTask = nil
                    Task { @MainActor [weak self] in
                        await self?.runBatchSoftApTransfer(endpoint: endpoint)
                    }
                    return
                }
            }
        }
    }

    func runBatchSoftApTransfer(endpoint: WifiEndpoint) async {
        guard !isRunningSoftApTransfer else { return }
        let targets = !pendingSoftApTargets.isEmpty
            ? pendingSoftApTargets
            : (unpulledDeviceFiles.isEmpty ? deviceFiles : unpulledDeviceFiles)
        guard !targets.isEmpty else {
            showError("未找到待同步的录音清单，请取消后等待蓝牙自动重连。")
            return
        }
        softApSubnetWatchTask?.cancel()
        softApSubnetWatchTask = nil
        isRunningSoftApTransfer = true
        errorBanner = nil
        defer { isRunningSoftApTransfer = false }

        var savedIds: [String] = []
        do {
            _ = try await softAp.transferFiles(endpoint: endpoint, files: targets) { [weak self] res in
                guard let self else { return }
                self.blePausedBytesByFileId.removeValue(forKey: res.fileId)
                if let entry = targets.first(where: { $0.fileId == res.fileId }) {
                    let item = self.ingestPulledResult(res, entry: entry)
                    savedIds.append(item.id)
                }
                self.pendingSoftApTargets.removeAll { $0.fileId == res.fileId }
            }
            guard softAp.progress.phase == .done else { return }
            pendingSoftApTargets = []
            blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
            if let firstId = savedIds.first, selectedTab == .library, selectedRecordingId == nil {
                selectedRecordingId = firstId
            }
            showNotice("Wi-Fi 高速同步完成（共 \(savedIds.count) 条录音），正在后台上云并恢复蓝牙…")
            scheduleAutoReconnect(immediate: false)

            let batchIds = savedIds
            Task { @MainActor [weak self] in
                await self?.postIngestCloudAndAiPipeline(recordingIds: batchIds)
            }
        } catch let SoftApError.notJoinedHotspot(ssid, _) {
            showError("尚未检测到接入热点「\(ssid)」（密码已复制），在系统 Wi-Fi 中连接后将自动开始。")
            startSoftApSubnetWatcher(endpoint: endpoint)
        } catch SoftApError.cancelled {
            pendingSoftApTargets = []
            blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
        } catch {
            blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
            showError(error.localizedDescription)
            if !savedIds.isEmpty {
                let batchIds = savedIds
                Task { @MainActor [weak self] in
                    await self?.postIngestCloudAndAiPipeline(recordingIds: batchIds)
                }
            }
        }
    }

    func cancelBatchSoftAp() {
        softApSubnetWatchTask?.cancel()
        softApSubnetWatchTask = nil
        pendingSoftApTargets = []
        softAp.cancel()
        blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
        if !ble.isConnected && !explicitUserDisconnect {
            scheduleAutoReconnect(immediate: false)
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

    @discardableResult
    private func eraseDeviceFileOnHardware(_ fileId: UInt32) async -> Bool {
        guard ble.isConnected else { return false }
        pauseOrAbortFileSync(fileId)
        try? await Task.sleep(for: .milliseconds(120))
        let ack = await sendAndWaitPacket(DeviceCommands.deleteFile(fileId), timeout: .seconds(3)) { pkt in
            (pkt.cmdType == RxCmd.transportType || pkt.cmdType == RxCmd.transportTypeAlt) && pkt.cmdId == RxCmd.deleteId
        }
        guard let ack, ack.isSuccess else {
            return false
        }
        AudioPartialResume.clearPartial(in: store.recordingsDirectory, fileId: fileId)
        blePausedBytesByFileId.removeValue(forKey: fileId)
        deviceFiles.removeAll { $0.fileId == fileId }
        try? await Task.sleep(for: .milliseconds(200))
        await refreshDeviceFiles()
        return true
    }

    func deleteDeviceFile(_ fileId: UInt32) async {
        guard ble.isConnected else { return }
        let ok = await eraseDeviceFileOnHardware(fileId)
        if ok {
            store.clearBeanFileCloudDeleted(deviceSn: deviceInfo.serialNumber, fileId: fileId)
        } else {
            showError("录音豆删除机身文件失败或超时，请保持蓝牙连接后重试。")
        }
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
