import AVFoundation
import Foundation
import Observation

enum DeviceAuthStatus: String, Sendable, Equatable {
    case ready
    case authenticated
    case bindingPendingConfirm
    case needsBinding
    case failed

    var label: String {
        switch self {
        case .ready: return "已就绪"
        case .authenticated: return "已鉴权"
        case .bindingPendingConfirm: return "请按机身键确认"
        case .needsBinding: return "需绑定鉴权"
        case .failed: return "鉴权未通过"
        }
    }
}

enum ActiveWorkspaceTab: String, Sendable, CaseIterable, Identifiable {
    case library
    case device
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .library: return "录音库"
        case .device: return "录音豆硬件"
        case .settings: return "连接与设置"
        }
    }

    var shortTitle: String {
        switch self {
        case .library: return "录音库"
        case .device: return "录音豆"
        case .settings: return "设置"
        }
    }

    var symbol: String {
        switch self {
        case .library: return "waveform"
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
/// Opus/M4A/CAF playback, Railway cloud sync, Feishu Minutes pipeline, and Apple on-device fallback AI.
@MainActor
@Observable
final class BeanWorkspace {
    static let shared = BeanWorkspace()

    var store: RecordingStore
    let ble: BleTransport
    let crypto: DeviceCrypto
    let blePuller: BleFilePuller
    let softAp: SoftApExporter
    let otaUpdater: BesOtaUpdater
    let playback: PlaybackController
    let syncEngine: SyncEngine
    let feishuClient: FeishuMinutesClient
    let appleSpeech: AppleSpeechEngine

    // UI Navigation & Transient Banners
    var selectedTab: ActiveWorkspaceTab = .library {
        didSet {
            if selectedTab != oldValue {
                errorBanner = nil
                if loadingPlaybackRecordingId != nil || playback.isBuffering {
                    cancelAndStopPlayback()
                }
            }
        }
    }
    var selectedRecordingId: String? {
        didSet {
            if selectedRecordingId != oldValue {
                errorBanner = nil
                if !isRekeyingSelectedRecording {
                    cancelAndStopPlayback()
                }
            }
        }
    }
    private(set) var loadingPlaybackRecordingId: String?
    private(set) var playbackGeneration: UInt64 = 0
    var audioResolverOverrideForTesting: (@MainActor (String) async throws -> (localURL: URL?, remoteURL: URL?))?
    var isShowingScanner = false
    var pendingPairConfirmation: PendingPairConfirmation?
    var bannerMessage: String?
    var errorBanner: String?

    // Hardware & Transfer Queue State
    var deviceInfo = DeviceInfoModel()
    var authStatus: DeviceAuthStatus = .ready
    var encryptionReady = false
    var deviceFiles: [OfflineFileEntry] = []
    var activeBlePullFileId: UInt32?
    var bleSyncQueue: [UInt32] = []
    var blePullProgressByFileId: [UInt32: Double] = [:]
    var blePullReceivedBytesByFileId: [UInt32: Int] = [:]
    var blePausedBytesByFileId: [UInt32: Int] = [:]
    /// Read-only reflection of whether the user pressed the physical record button on the D3200 hardware.
    var isRecordingOnBean = false
    var isTranscribingIds: Set<String> = []
    var isGeneratingMinutesIds: Set<String> = []
    var isTranslatingIds: Set<String> = []
    var isPushingFeishuIds: Set<String> = []
    var isSyncingFeishu = false
    var isAutoReconnecting = false
    var deviceLogLines: [String] = []

    private var packetSubId: UUID?
    private var connSubId: UUID?
    private var bannerClearTask: Task<Void, Never>?
    private var playbackLoadTask: Task<Void, Never>?
    private var isRekeyingSelectedRecording = false
    private var bindConfirmTimeoutTask: Task<Void, Never>?
    var isAwaitingBindAck = false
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
        self.feishuClient = FeishuMinutesClient(syncEngine: sync)
        self.appleSpeech = AppleSpeechEngine()
        self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: recordingStore.recordingsDirectory)

        wireCallbacks()

        if enableNetworkMonitor {
            sync.startMonitoring()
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

    func isRepresentedByUnpulledBeanFile(_ rec: RecordingItem) -> Bool {
        guard rec.audioS3Key == nil && rec.localAudioFilename == nil,
              let fid = rec.deviceFileId else { return false }
        if let recSn = rec.deviceSn, !recSn.isEmpty,
           !deviceInfo.serialNumber.isEmpty,
           recSn.caseInsensitiveCompare(deviceInfo.serialNumber) != .orderedSame {
            return false
        }
        return unpulledDeviceFiles.contains(where: { $0.fileId == fid })
    }

    var deduplicatedAllLibraryCount: Int {
        unpulledDeviceFiles.count + store.recordings.filter { !isRepresentedByUnpulledBeanFile($0) }.count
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
        if isRecordingOnBean {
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
        store.onRecordingRekeyed = { [weak self] oldId, newId in
            guard let self else { return }
            self.playback.rekeyActiveRecording(from: oldId, to: newId)
            if self.loadingPlaybackRecordingId?.caseInsensitiveCompare(oldId) == .orderedSame {
                self.loadingPlaybackRecordingId = newId.lowercased()
            }
            if self.selectedRecordingId?.caseInsensitiveCompare(oldId) == .orderedSame {
                self.isRekeyingSelectedRecording = true
                self.selectedRecordingId = newId
                self.isRekeyingSelectedRecording = false
            }
        }
        playback.onPlaybackFailed = { [weak self] msg in
            self?.showError("播放失败：\(msg)")
        }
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
            if self.playback.activeRecordingId == deletedId || self.loadingPlaybackRecordingId == deletedId {
                self.cancelAndStopPlayback()
            }
            if self.selectedRecordingId == deletedId {
                self.selectedRecordingId = nil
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
            authStatus = .ready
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
        bindConfirmTimeoutTask?.cancel()
        bindConfirmTimeoutTask = nil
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
        isAwaitingBindAck = false
        bindConfirmTimeoutTask?.cancel()
        bindConfirmTimeoutTask = nil
        stopBatteryKeepaliveTask()
        stopBleSyncQueue(keepBreakpoints: true)
        lastSyncedDeviceSignature = ""
        isRecordingOnBean = false
        if authStatus == .bindingPendingConfirm {
            authStatus = .ready
        }
        if !isSoftApSessionActive {
            encryptionReady = false
            crypto.resetSession()
        }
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
                      !self.otaUpdater.isUpdating else { continue }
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
        isAwaitingBindAck = false
        encryptionReady = false
        authStatus = .ready
        userPausedFileIds.removeAll()
        blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)

        // Allow GATT CCCD notification state to settle before issuing the first D3200 command (`PROTOCOL.md §4.1`).
        try? await Task.sleep(for: .milliseconds(250))
        guard ble.isConnected, handshakeGeneration == generation else { return }

        // 1. Read 01/01 first so serialNumber, firmware, battery, and storage are known before optional 0B/8B key lookup.
        _ = await sendAndWaitPacket(DeviceCommands.getDeviceInfo(), timeout: .milliseconds(2200)) { pkt in
            pkt.cmdType == RxCmd.deviceInfoType && pkt.cmdId == RxCmd.deviceInfoId
        }
        guard ble.isConnected, handshakeGeneration == generation else { return }

        // 2. Authenticate 0B/8B ONLY if we hold a saved binding key (never flag `.needsBinding` preemptively!).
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

        // 5. List offline files (`1B/0E`) and start 15s keepalive battery/recording-state poll.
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
        guard let creds = KeychainStore.loadDeviceAuth(serialNumber: sn, appSupportDirectory: store.baseDirectory),
              let bindingKey = creds.bindingKey else {
            // Do NOT preemptively flag `.needsBinding`: non-enforcing firmwares work purely via `2E/01` session encryption!
            return
        }
        if let email = creds.email, !email.isEmpty {
            try? await ble.writeFrame(DeviceCommands.sendAccount(email: email))
            try? await Task.sleep(for: .milliseconds(150))
        }
        if let authPayload = DeviceCrypto.buildAuthPayload(accountId: creds.accountId, bindingKey: bindingKey) {
            ble.log("正在发送 0B/8B 会话鉴权 (\(creds.accountId.prefix(8))…)")
            if waitResponse {
                _ = await sendAndWaitPacket(DeviceCommands.authenticate(authPayload), timeout: .milliseconds(2500)) { pkt in
                    pkt.cmdType == RxCmd.bindType && pkt.cmdId == RxCmd.authResultId
                }
            } else {
                try? await ble.writeFrame(DeviceCommands.authenticate(authPayload))
            }
        }
    }

    /// Performs standalone hardware binding (`0B/87 -> 0B/88` ECDH) when required by firmware 03.56+
    /// and syncs the derived 32-byte `bindingKey` to Railway for multi-device sharing.
    func performStandaloneHardwareBind() async {
        guard ble.isConnected else {
            showError("请先通过蓝牙连接录音豆后再执行绑定。")
            return
        }
        bindConfirmTimeoutTask?.cancel()
        let session = crypto.startBindSession()
        do {
            isAwaitingBindAck = true
            authStatus = .bindingPendingConfirm
            errorBanner = nil
            try await ble.writeFrame(
                DeviceCommands.bindWithKey(accountId: session.accountId, publicKey65Bytes: session.publicKey)
            )
            showNotice("已发起绑定请求，请在 60 秒内轻按一次录音豆机身实体按键确认…")
            bindConfirmTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, self.authStatus == .bindingPendingConfirm else { return }
                self.isAwaitingBindAck = false
                self.crypto.clearBindSession()
                self.authStatus = .needsBinding
                self.showError("等待机身按键确认超时（未收到 0B/88）；若此前已绑定官方应用，请先点「先解绑旧账号」后再试。")
            }
        } catch {
            isAwaitingBindAck = false
            authStatus = .needsBinding
            crypto.clearBindSession()
            showError("发送绑定指令失败：\(error.localizedDescription)")
        }
    }

    func performStockUnbind() async {
        guard ble.isConnected else { return }
        bindConfirmTimeoutTask?.cancel()
        bindConfirmTimeoutTask = nil
        isAwaitingBindAck = false
        crypto.clearBindSession()
        do {
            try await ble.writeFrame(DeviceCommands.unbind())
            let sn = deviceInfo.serialNumber.isEmpty ? store.lastConnectedSerialNumber : deviceInfo.serialNumber
            KeychainStore.clearDeviceAuth(serialNumber: sn, appSupportDirectory: store.baseDirectory)
            authStatus = .ready
            showNotice("已向录音豆发送解绑指令（机身离线录音不会被清除）。")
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
        showNotice("成功从蓝牙抓包提取并启用 32 字节绑定密钥，已同步至云端共享。")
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
        showNotice("已保存并应用绑定凭证。")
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
            await send0B8BAuthIfAvailable(waitResponse: true)
            _ = await ensureEncryptionSession(timeout: .seconds(3))
            try? await Task.sleep(for: .milliseconds(150))
            await refreshDeviceFiles()
        }
    }

    func refreshDeviceFiles() async {
        guard ble.isConnected else { return }
        try? await ble.writeFrame(DeviceCommands.listFilesWithEndTime(page: 0))
    }

    // MARK: - BLE RX Packet Dispatch

    func handleBlePacket(_ pkt: DecodedPacket) {
        // Handle 0B/8B auth result BEFORE generic `isRejected`, since 0B/8B reports bad key as `[0xFF]`!
        if pkt.cmdType == RxCmd.bindType && pkt.cmdId == RxCmd.authResultId {
            let code = pkt.payload.first ?? (pkt.isSuccess ? 0x00 : 0xFF)
            if code == 0x00 {
                authStatus = .authenticated
                ble.log("0B/8B 会话鉴权通过")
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
                ble.log(String(format: "0B/8B 鉴权未通过 (0x%02X)，等待后续指令是否受限", code))
            }
            return
        }

        // Handle 0B/87 bind/unbind ACK BEFORE generic `isRejected` (both bindWithKey and unbind use cmd 0B/87!)
        if pkt.cmdType == RxCmd.bindType && pkt.cmdId == RxCmd.bindResultId {
            guard isAwaitingBindAck else {
                ble.log("0B/87 解绑指令回包 ok=\(pkt.isSuccess) rejected=\(pkt.isRejected)")
                return
            }
            isAwaitingBindAck = false
            ble.log("0B/87 绑定请求回包 ok=\(pkt.isSuccess) rejected=\(pkt.isRejected)")
            if pkt.isRejected || !pkt.isSuccess {
                bindConfirmTimeoutTask?.cancel()
                bindConfirmTimeoutTask = nil
                crypto.clearBindSession()
                authStatus = .needsBinding
                showError("录音豆拒绝绑定请求；若设备曾绑定官方应用，请先点「先解绑旧账号」后再绑定。")
            } else {
                authStatus = .bindingPendingConfirm
                showNotice("录音豆已收到绑定请求，请轻按一次机身实体按键完成确认…")
            }
            return
        }

        // Handle 0B/88 bind confirmation (both >= 100B 03.56+ ECDH payload and < 100B legacy short ACK)
        if pkt.cmdType == RxCmd.bindType && pkt.cmdId == RxCmd.bindConfirmId {
            isAwaitingBindAck = false
            bindConfirmTimeoutTask?.cancel()
            bindConfirmTimeoutTask = nil
            if pkt.isRejected || !pkt.isSuccess {
                crypto.clearBindSession()
                authStatus = .needsBinding
                showError("录音豆未通过绑定确认，请重试。")
                return
            }
            if pkt.payload.count >= 100 {
                if let confirm = BindConfirmPayload.parse(pkt.payload),
                   let completed = crypto.completeBindSession(confirm) {
                    let creds = DeviceAuthCredentials(
                        accountId: completed.accountId,
                        bindingKeyHex: completed.bindingKey.hexString(uppercase: false),
                        email: nil
                    )
                    authStatus = .authenticated
                    ble.log("0B/88 ECDH 绑定完成并校验通过")
                    Task { @MainActor in
                        await self.saveAndApplyAuthCredentials(creds)
                        self.showNotice("录音豆绑定成功，密钥已同步至云端供双端共享。")
                    }
                } else {
                    crypto.clearBindSession()
                    authStatus = .needsBinding
                    ble.log("0B/88 ECDH 共享密钥校验未通过")
                    showError("录音豆绑定密钥校验未通过，请先点击「先解绑旧账号」后重试。")
                }
            } else {
                // Non-enforcing / older firmware sends a short 0B/88 confirmation without 100B ECDH key material.
                crypto.clearBindSession()
                authStatus = .authenticated
                ble.log("收到短格式 0B/88 绑定确认 (\(pkt.payload.count)B)，当前固件无需扩展绑定密钥")
                showNotice("当前录音豆固件已确认就绪（无需扩展绑定密钥），可正常同步录音。")
                Task { @MainActor in
                    _ = await self.ensureEncryptionSession(timeout: .seconds(3))
                    await self.refreshDeviceFiles()
                }
            }
            return
        }

        if pkt.isRejected {
            ble.log(String(format: "指令 %02X/%02X 被固件拒绝 (0xFF) — 该固件要求 0B/8B 绑定鉴权", pkt.cmdType, pkt.cmdId))
            if authStatus != .authenticated {
                authStatus = .needsBinding
            }
            return
        }

        switch (pkt.cmdType, pkt.cmdId) {
        case (RxCmd.deviceInfoType, RxCmd.deviceInfoId):
            let wasRecording = isRecordingOnBean
            let parsed = DeviceInfoModel.parsePacket(pkt.raw)
            deviceInfo = parsed
            isRecordingOnBean = parsed.recording
            if parsed.recording && isSyncingAnyBeanFile {
                stopBleSyncQueue(keepBreakpoints: true)
            } else if wasRecording && !parsed.recording {
                // Physical recording on the Bean just ended: refresh file list so it auto-enqueues to cloud!
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    await self.refreshDeviceFiles()
                }
            }
            if !parsed.serialNumber.isEmpty {
                let existingAuth = KeychainStore.loadDeviceAuth(serialNumber: parsed.serialNumber, appSupportDirectory: store.baseDirectory)
                let sig = "\(parsed.serialNumber)|\(ble.connectedDeviceId ?? "")|\(parsed.boxMac)|\(parsed.firmwareVersion)|\(existingAuth?.accountId ?? "")|\(existingAuth?.bindingKeyHex.prefix(8) ?? "")"
                if sig != lastSyncedDeviceSignature {
                    lastSyncedDeviceSignature = sig
                    store.lastConnectedSerialNumber = parsed.serialNumber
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
            autoEnqueueUnsyncedBeanFiles()

        case (RxCmd.transportType, RxCmd.recordStatusId), (RxCmd.transportTypeAlt, RxCmd.recordStatusId):
            // Hardware button started/stopped an active recording file on the Bean.
            if pkt.payload.count >= 4 {
                if pkt.payload.readU32LE(at: 0) > 0 {
                    isRecordingOnBean = true
                    if isSyncingAnyBeanFile {
                        stopBleSyncQueue(keepBreakpoints: true)
                    }
                } else {
                    Task { @MainActor in
                        _ = try? await self.ble.writeFrame(DeviceCommands.getDeviceInfo())
                    }
                }
            }

        case (RxCmd.audioType, RxCmd.audioControlId):
            Task { @MainActor in
                _ = try? await self.ble.writeFrame(DeviceCommands.getDeviceInfo())
            }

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

    // MARK: - Highlights, Deletion & Audio Cache

    func markPlaybackHighlight(for explicitRecordingId: String? = nil) {
        guard let targetId = explicitRecordingId ?? playback.activeRecordingId ?? selectedRecordingId else { return }
        let atMs = (playback.activeRecordingId == targetId) ? playback.currentTimeMs : 0
        store.update(targetId, markPendingSync: true) { rec in
            rec.highlightsMs.append(max(0, atMs))
        }
        showNotice("已在 \(RecordingItem.formatTimestamp(ms: atMs)) 添加重点 ★")
        if store.preferences.autoCloudSync {
            Task { @MainActor in await self.syncEngine.syncNow() }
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
            store.markBeanFileCloudDeleted(deviceSn: existing?.deviceSn ?? deviceInfo.serialNumber, fileId: fid)
        }

        syncEngine.cancelInFlightCacheDownloads(recordingId: lower)
        if playback.activeRecordingId == lower || loadingPlaybackRecordingId == lower {
            cancelAndStopPlayback()
        }
        if selectedRecordingId == lower {
            selectedRecordingId = nil
        }
        store.delete(id: lower)
        showNotice(alsoDeleteFromBean ? "已彻底删除（云端与录音豆机身）" : "已删除云端记录")
        if store.preferences.autoCloudSync {
            await syncEngine.syncNow()
        }
    }

    var clearableAudioCacheBytes: Int64 {
        store.clearableAudioCacheBytes()
    }

    @discardableResult
    func clearAudioCache() -> Int64 {
        syncEngine.cancelInFlightCacheDownloads()
        if let activeId = playback.activeRecordingId,
           let rec = store.recording(byId: activeId),
           rec.syncStatus == .synced && rec.audioS3Key != nil {
            cancelAndStopPlayback()
        }
        let freed = store.clearSyncedAudioCache()
        let mb = Double(freed) / 1_048_576.0
        showNotice(freed > 0 ? String(format: "已清除 %.1f MB 本地缓存", mb) : "当前没有可清理的缓存")
        return freed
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
              authStatus != .needsBinding,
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
                    try? await Task.sleep(for: .milliseconds(220))
                } catch BlePullError.rejectedByDevice {
                    self.blePausedBytesByFileId = AudioPartialResume.listPartials(in: self.store.recordingsDirectory)
                    guard self.bleQueueGeneration == myGen else { break }
                    self.activeBlePullFileId = nil
                    self.blePullProgressByFileId.removeValue(forKey: file.fileId)
                    self.blePullReceivedBytesByFileId.removeValue(forKey: file.fileId)
                    self.authStatus = .needsBinding
                    self.bleSyncQueue.removeAll()
                    self.showError("当前录音豆固件要求完成一次硬件绑定鉴权，请前往「录音豆 → 高级设置」点击绑定。")
                    break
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
        // Feishu-primary pipeline: when Feishu is connected on Railway + autoPushFeishu is enabled,
        // Railway pushes to Feishu Minutes and polls back speaker-diarized transcript + AI minutes automatically.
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
            showError("录音豆正在机身录音中，请等录音结束后再启动 Wi-Fi 快传。")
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
        } catch SoftApError.rejectedByDevice {
            pendingSoftApTargets = []
            authStatus = .needsBinding
            showError("当前录音豆固件要求完成一次硬件绑定鉴权，请前往「录音豆 → 高级设置」点击绑定。")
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
        } catch SoftApError.rejectedByDevice {
            blePausedBytesByFileId = AudioPartialResume.listPartials(in: store.recordingsDirectory)
            authStatus = .needsBinding
            showError("当前录音豆固件要求完成一次硬件绑定鉴权，请取消快传并在重连蓝牙后前往高级设置绑定。")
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
        if ack?.isRejected == true {
            authStatus = .needsBinding
            return false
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
        } else if authStatus == .needsBinding {
            showError("当前录音豆固件要求完成一次硬件绑定鉴权后才可删除机身文件。")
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

    // MARK: - Playback (Generation-Guarded, Re-Entrant Safe) & Apple On-Device Fallback

    func cancelAndStopPlayback() {
        playbackGeneration &+= 1
        playbackLoadTask?.cancel()
        playbackLoadTask = nil
        loadingPlaybackRecordingId = nil
        playback.stop()
    }

    func requestTogglePlayback(for item: RecordingItem) {
        errorBanner = nil
        if loadingPlaybackRecordingId?.caseInsensitiveCompare(item.id) == .orderedSame {
            cancelAndStopPlayback()
            return
        }
        if playback.activeRecordingId?.caseInsensitiveCompare(item.id) == .orderedSame {
            playbackLoadTask?.cancel()
            playbackLoadTask = nil
            loadingPlaybackRecordingId = nil
            playback.togglePlayPause()
            return
        }
        startGuardedPlaybackTask(for: item, initialSeekMs: 0, autoPlay: true)
    }

    func requestSeekAndPlay(for item: RecordingItem, targetMs: Int, autoStart: Bool = true) {
        errorBanner = nil
        if playback.activeRecordingId?.caseInsensitiveCompare(item.id) == .orderedSame,
           loadingPlaybackRecordingId == nil {
            playback.seek(toMs: targetMs)
            if autoStart && !playback.isPlaying {
                playback.resume()
            }
            return
        }
        startGuardedPlaybackTask(for: item, initialSeekMs: targetMs, autoPlay: autoStart)
    }

    private func startGuardedPlaybackTask(for item: RecordingItem, initialSeekMs: Int, autoPlay: Bool) {
        playbackGeneration &+= 1
        let gen = playbackGeneration
        playbackLoadTask?.cancel()
        playback.stop()
        loadingPlaybackRecordingId = item.id
        playbackLoadTask = Task { @MainActor [weak self] in
            await self?.runGuardedPlaybackLoad(
                item: item,
                generation: gen,
                initialSeekMs: initialSeekMs,
                autoPlay: autoPlay
            )
        }
    }

    private func runGuardedPlaybackLoad(
        item: RecordingItem,
        generation: UInt64,
        initialSeekMs: Int,
        autoPlay: Bool
    ) async {
        let targetId = item.id
        defer {
            if playbackGeneration == generation {
                loadingPlaybackRecordingId = nil
                playbackLoadTask = nil
            }
        }
        do {
            let resolved: (localURL: URL?, remoteURL: URL?)
            if let override = audioResolverOverrideForTesting {
                resolved = try await override(targetId)
            } else {
                resolved = try await syncEngine.resolveAudioForPlayback(recordingId: targetId)
            }
            let currentItem = store.recording(byId: targetId)
                ?? (selectedRecordingId.flatMap { store.recording(byId: $0) }.flatMap { cand in
                    (cand.feishuMinuteToken != nil && cand.feishuMinuteToken == item.feishuMinuteToken)
                        || (cand.deviceFileId != nil && cand.deviceFileId == item.deviceFileId) ? cand : nil
                })
            let effectiveId = currentItem?.id ?? targetId
            guard !Task.isCancelled,
                  playbackGeneration == generation,
                  selectedRecordingId?.caseInsensitiveCompare(effectiveId) == .orderedSame else {
                return
            }
            try playback.loadAndPlay(
                recordingId: effectiveId,
                title: currentItem?.title ?? item.title,
                localURL: resolved.localURL,
                remoteURL: resolved.remoteURL,
                fallbackDurationMs: currentItem?.durationMs ?? item.durationMs,
                initialSeekMs: initialSeekMs,
                autoPlay: autoPlay
            )
        } catch is CancellationError {
            return
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, playbackGeneration == generation else { return }
            playback.stop()
            showError("播放失败：\(error.localizedDescription)")
        }
    }

    /// Apple on-device offline fallback transcription (used only when Feishu is disconnected or user explicitly confirms fallback).
    func transcribeRecording(_ id: String) async {
        guard !isTranscribingIds.contains(id), let existing = store.recording(byId: id) else { return }
        isTranscribingIds.insert(id)
        defer { isTranscribingIds.remove(id) }

        do {
            let resolved = try await syncEngine.resolveAudioForPlayback(recordingId: id, requireLocalFile: true)
            guard let localURL = resolved.localURL else {
                showError("飞书妙记正在后台转存音频，完成后即可离线转写。")
                return
            }

            let sourceLang = existing.sourceLanguage ?? store.preferences.sourceLanguage
            let outcome = try await appleSpeech.transcribeAudioFile(url: localURL, sourceLanguage: sourceLang)

            store.update(id, markPendingSync: true) { rec in
                rec.transcriptText = outcome.text
                rec.transcriptSegments = outcome.segments
                if let d = outcome.durationMs, d > 0 && rec.durationMs <= 0 {
                    rec.durationMs = d
                }
                rec.sttProvider = "apple"
                rec.sourceLanguage = outcome.language ?? sourceLang
            }

            if store.preferences.autoTranscribeAfterPull && !(store.recording(byId: id)?.hasDigest == true) {
                await generateMinutes(for: id)
            }
            if store.preferences.autoCloudSync {
                await syncEngine.syncNow()
            }
        } catch {
            showError("端侧转写失败：\(error.localizedDescription)")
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
            if rec.feishuMinuteToken == nil && (rec.title.hasPrefix("20") || rec.title.hasPrefix("录音 ")) {
                rec.title = outcome.suggestedTitle
            }
        }
        if store.preferences.autoCloudSync {
            await syncEngine.syncNow()
        }
    }

    func syncFeishuMinutes(query: String? = nil, urlOrToken: String? = nil) async {
        guard !isSyncingFeishu else { return }
        guard syncEngine.isPaired else {
            selectedTab = .settings
            showError("请先在设置中配对连接 Railway 云端工作区。")
            return
        }
        guard syncEngine.feishuStatus.connected else {
            selectedTab = .settings
            showError("尚未连接飞书账号，请在「设置 → 飞书妙记互通」中完成网页 OAuth 授权。")
            return
        }
        isSyncingFeishu = true
        defer { isSyncingFeishu = false }

        do {
            let res = try await feishuClient.syncFromCloud(query: query, minuteUrlOrToken: urlOrToken)
            if !res.permissionDeniedTokens.isEmpty {
                showNotice("已同步 \(res.syncedCount) 条妙记（\(res.permissionDeniedTokens.count) 条需申请查看权限），音频正在后台转存云端")
            } else {
                showNotice("已同步 \(res.syncedCount) 条飞书妙记，纯音频正在后台转存云端")
            }
        } catch {
            showError("飞书妙记同步失败：\(error.localizedDescription)")
        }
    }

    func pushRecordingToFeishu(_ id: String) async {
        guard !isPushingFeishuIds.contains(id) else { return }
        guard syncEngine.feishuStatus.connected else {
            selectedTab = .settings
            showError("请先在「设置 → 飞书妙记互通」中完成飞书网页 OAuth 授权。")
            return
        }
        isPushingFeishuIds.insert(id)
        defer { isPushingFeishuIds.remove(id) }

        do {
            let url = try await feishuClient.pushRecordingToFeishu(recordingId: id)
            showNotice(url.isEmpty ? "已推送至飞书妙记，正在后台生成说话人逐字稿与 AI 纪要…" : "已推送至飞书妙记，正在后台生成逐字稿与纪要")
        } catch {
            showError("推送到飞书妙记失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Deep Link Routing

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
                self.showNotice("飞书妙记账号已连接，双端现可自动同步逐字稿、AI 纪要与音频。")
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
}
