@preconcurrency import CoreBluetooth
import Foundation
import Observation

enum BleTransportError: LocalizedError {
    case bluetoothOff
    case unauthorized
    case unsupported
    case notConnected
    case peripheralNotFound
    case connectTimedOut
    case characteristicsMissing
    case otaCharacteristicMissing

    var errorDescription: String? {
        switch self {
        case .bluetoothOff:
            return "蓝牙已关闭，请在控制中心开启蓝牙后重试。"
        case .unauthorized:
            #if os(macOS)
            return "尚未获得蓝牙权限。请前往「系统设置 → 隐私与安全性 → 蓝牙」启用安克录音豆。"
            #else
            return "蓝牙权限被拒绝，请在系统设置中允许安克录音豆使用蓝牙。"
            #endif
        case .unsupported:
            return "当前设备不支持蓝牙低功耗（BLE）。"
        case .notConnected:
            return "尚未连接安克录音豆。"
        case .peripheralNotFound:
            return "未找到目标录音豆，请靠近设备或轻按机身唤醒后重新扫描。"
        case .connectTimedOut:
            return "连接录音豆超时，请确认未被其他手机/应用占用蓝牙连接。"
        case .characteristicsMissing:
            return "未发现 D3200 读写特征（7777 / 8888）。"
        case .otaCharacteristicMissing:
            return "未发现 BES OTA 特征（77777777-...），请先进入 OTA 模式。"
        }
    }
}

/// CoreBluetooth GATT central manager for soundcore Work / D3200.
/// All state lives on `@MainActor`; `CBCentralManager` runs on `DispatchQueue.main`.
@MainActor
@Observable
final class BleTransport {
    private(set) var adapterState: CBManagerState = .unknown
    private(set) var isScanning = false
    private(set) var isConnecting = false
    private(set) var isConnected = false
    private(set) var connectedDeviceId: String?
    private(set) var connectedDeviceName: String?
    private(set) var scannedDevices: [ScannedBeanDevice] = []
    private(set) var adsSeenCount = 0
    private(set) var diagnosticLogs: [String] = []
    private(set) var hasOtaCharacteristic = false
    var onDeviceDiscovered: (@MainActor (ScannedBeanDevice) -> Void)?
    var onRestoredPeripheral: (@MainActor (String, String?) -> Void)?

    private var central: CBCentralManager?
    private var proxy: CBDelegateProxy?
    private var peripheralsById: [UUID: CBPeripheral] = [:]
    private var foundByKey: [String: ScannedBeanDevice] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var otaCharacteristic: CBCharacteristic?
    private var pendingServiceDiscoveryCount = 0
    private var retriedEmptyServiceDiscovery = false
    private var rxBuffer = Data()

    private var stateWaiters: [UUID: CheckedContinuation<CBManagerState, Never>] = [:]
    private var connectWaiter: CheckedContinuation<Void, Error>?
    private var packetListeners: [UUID: @Sendable @MainActor (DecodedPacket) -> Void] = [:]
    private var otaListeners: [UUID: @Sendable @MainActor (Data) -> Void] = [:]
    private var connectionListeners: [UUID: @Sendable @MainActor (Bool) -> Void] = [:]
    private var lastWriteTime: ContinuousClock.Instant = .now - .seconds(1)
    private var scanStopTask: Task<Void, Never>?

    func subscribePackets(_ handler: @escaping @Sendable @MainActor (DecodedPacket) -> Void) -> UUID {
        let id = UUID()
        packetListeners[id] = handler
        return id
    }

    func unsubscribePackets(_ id: UUID) {
        packetListeners.removeValue(forKey: id)
    }

    func subscribeOtaData(_ handler: @escaping @Sendable @MainActor (Data) -> Void) -> UUID {
        let id = UUID()
        otaListeners[id] = handler
        return id
    }

    func unsubscribeOtaData(_ id: UUID) {
        otaListeners.removeValue(forKey: id)
    }

    func subscribeConnection(_ handler: @escaping @Sendable @MainActor (Bool) -> Void) -> UUID {
        let id = UUID()
        connectionListeners[id] = handler
        return id
    }

    func unsubscribeConnection(_ id: UUID) {
        connectionListeners.removeValue(forKey: id)
    }

    func log(_ message: String) {
        let stamp = Self.timeFormatter.string(from: .now)
        let line = "[\(stamp)] \(message)"
        diagnosticLogs.append(line)
        if diagnosticLogs.count > 300 {
            diagnosticLogs.removeFirst(diagnosticLogs.count - 300)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    // MARK: - Manager Setup

    private func ensureManager() -> CBCentralManager {
        if let central { return central }
        let delegate = CBDelegateProxy(owner: self)
        self.proxy = delegate
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        #if os(iOS)
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("bluetooth-central") {
            options[CBCentralManagerOptionRestoreIdentifierKey] = "app.soundbean.central"
        }
        #endif
        let manager = CBCentralManager(delegate: delegate, queue: .main, options: options)
        self.central = manager
        self.adapterState = manager.state
        return manager
    }

    func ensureBluetoothReady() async throws {
        let manager = ensureManager()
        adapterState = manager.state
        if adapterState == .unknown || adapterState == .resetting {
            adapterState = await waitForStableAdapterState(timeoutSeconds: 6)
        }
        switch adapterState {
        case .poweredOn, .unknown:
            return
        case .poweredOff:
            throw BleTransportError.bluetoothOff
        case .unauthorized:
            throw BleTransportError.unauthorized
        case .unsupported:
            throw BleTransportError.unsupported
        case .resetting:
            return
        @unknown default:
            return
        }
    }

    private func waitForStableAdapterState(timeoutSeconds: Double) async -> CBManagerState {
        let current = central?.state ?? .unknown
        if current != .unknown && current != .resetting {
            return current
        }
        let waiterId = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard let self, let cont = self.stateWaiters.removeValue(forKey: waiterId) else { return }
            cont.resume(returning: self.central?.state ?? .unknown)
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { cont in
            self.stateWaiters[waiterId] = cont
        }
    }

    // MARK: - Open Scan + System-Connected Adoption

    func startScan(timeoutSeconds: Double = 25) async throws {
        try await ensureBluetoothReady()
        let manager = ensureManager()
        await stopScanAndSettle()

        foundByKey.removeAll()
        scannedDevices = []
        adsSeenCount = 0

        // Adopt system-connected D3200 peripherals that stopped advertising!
        let d3200UUID = CBUUID(string: AnkerUUIDs.d3200ServiceString)
        var adoptedList: [ScannedBeanDevice] = []
        for sysPeripheral in manager.retrieveConnectedPeripherals(withServices: [d3200UUID]) {
            peripheralsById[sysPeripheral.identifier] = sysPeripheral
            let adopted = ScannedBeanDevice(
                peripheralId: sysPeripheral.identifier.uuidString,
                name: sysPeripheral.name ?? "soundcore Work（系统已连接）",
                rssi: -42,
                advName: sysPeripheral.name,
                productCode: "D3200",
                serviceUUID: AnkerUUIDs.d3200ServiceString,
                isD3200: true
            )
            foundByKey[adopted.id] = adopted
            adoptedList.append(adopted)
            log("发现系统已连接录音豆: \(adopted.displayName) (\(adopted.peripheralId))")
        }
        rebuildSortedScanList()
        for adopted in adoptedList {
            onDeviceDiscovered?(adopted)
        }

        // IMPORTANT: Always open-scan (`withServices: nil`) — macOS drops D3200 scan-response UUIDs otherwise.
        isScanning = true
        log("开启开放式 BLE 扫描（软件过滤 D3200 / F5DA）…")
        manager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        scanStopTask?.cancel()
        scanStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled, let self, self.isScanning else { return }
            self.stopScan()
            self.log("BLE 扫描完成（共捕获广播 \(self.adsSeenCount) 次，匹配 \(self.scannedDevices.count) 台）")
        }
    }

    func stopScan() {
        scanStopTask?.cancel()
        scanStopTask = nil
        if central?.isScanning == true {
            central?.stopScan()
        }
        isScanning = false
    }

    private func stopScanAndSettle() async {
        let wasScanning = isScanning || (central?.isScanning == true)
        stopScan()
        if wasScanning {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    // MARK: - Connect & GATT Discovery

    func isSystemConnected(peripheralId: String) -> Bool {
        let manager = ensureManager()
        guard manager.state == .poweredOn else { return false }
        let target = peripheralId.lowercased()
        if activePeripheral?.identifier.uuidString.lowercased() == target, isConnected {
            return true
        }
        let d3200UUID = CBUUID(string: AnkerUUIDs.d3200ServiceString)
        let sys = manager.retrieveConnectedPeripherals(withServices: [d3200UUID])
        if sys.contains(where: { $0.identifier.uuidString.lowercased() == target }) {
            return true
        }
        if let uuid = UUID(uuidString: peripheralId),
           let known = manager.retrievePeripherals(withIdentifiers: [uuid]).first,
           known.state == .connected {
            return true
        }
        return false
    }

    func connect(peripheralId: String, displayNameHint: String? = nil) async throws {
        if isConnected, connectedDeviceId?.caseInsensitiveCompare(peripheralId) == .orderedSame {
            return
        }
        if isConnecting {
            let waitLimit = ContinuousClock.Instant.now + .seconds(16)
            while isConnecting && ContinuousClock.Instant.now < waitLimit {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if isConnected, connectedDeviceId?.caseInsensitiveCompare(peripheralId) == .orderedSame {
                return
            }
            guard !isConnecting else { throw BleTransportError.connectTimedOut }
        }
        try await ensureBluetoothReady()
        let manager = ensureManager()
        await stopScanAndSettle()

        if activePeripheral != nil {
            disconnect(silent: !isConnected)
            try? await Task.sleep(for: .milliseconds(250))
        }

        let targetPeripheral: CBPeripheral? = {
            if let uuid = UUID(uuidString: peripheralId) {
                if let cached = peripheralsById[uuid] { return cached }
                if let retrieved = manager.retrievePeripherals(withIdentifiers: [uuid]).first {
                    peripheralsById[uuid] = retrieved
                    return retrieved
                }
            }
            let d3200UUID = CBUUID(string: AnkerUUIDs.d3200ServiceString)
            if let sys = manager.retrieveConnectedPeripherals(withServices: [d3200UUID]).first(where: {
                $0.identifier.uuidString.caseInsensitiveCompare(peripheralId) == .orderedSame
            }) {
                peripheralsById[sys.identifier] = sys
                return sys
            }
            return nil
        }()

        guard let peripheral = targetPeripheral else {
            throw BleTransportError.peripheralNotFound
        }

        isConnecting = true
        var lastError: Error = BleTransportError.connectTimedOut
        defer { isConnecting = false }

        for attempt in 1...4 {
            do {
                try await connectOnce(manager: manager, peripheral: peripheral, attempt: attempt)
                isConnected = true
                connectedDeviceId = peripheral.identifier.uuidString
                connectedDeviceName = displayNameHint ?? peripheral.name ?? "soundcore Work"
                log("GATT 就绪: \(connectedDeviceName ?? "") (\(peripheral.identifier.uuidString))")
                notifyConnectionChanged(true)
                return
            } catch is CancellationError {
                cleanupSession(cancelLink: true, emitDisconnect: false)
                throw CancellationError()
            } catch {
                lastError = error
                log("连接尝试 \(attempt)/4 失败: \(error.localizedDescription)")
                cleanupSession(cancelLink: true, emitDisconnect: false)
                if case BleTransportError.characteristicsMissing = error {
                    throw error
                }
                if attempt < 4 {
                    try? await Task.sleep(for: .milliseconds(600 * attempt))
                }
            }
        }
        throw lastError
    }

    private func connectOnce(manager: CBCentralManager, peripheral: CBPeripheral, attempt: Int) async throws {
        rxBuffer.removeAll(keepingCapacity: true)
        writeCharacteristic = nil
        notifyCharacteristic = nil
        otaCharacteristic = nil
        hasOtaCharacteristic = false
        retriedEmptyServiceDiscovery = false
        activePeripheral = peripheral
        peripheral.delegate = proxy

        log("正在建立 BLE 连接（第 \(attempt) 次）…")
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(14))
            guard let self, let waiter = self.connectWaiter else { return }
            self.connectWaiter = nil
            waiter.resume(throwing: BleTransportError.connectTimedOut)
        }
        defer { timeoutTask.cancel() }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if let stale = self.connectWaiter {
                stale.resume(throwing: CancellationError())
            }
            self.connectWaiter = cont
            if peripheral.state == .connected {
                self.handleDidConnect(peripheral)
            } else {
                manager.connect(peripheral, options: nil)
            }
        }
    }

    func disconnect(silent: Bool = false) {
        let wasConnected = isConnected
        cleanupSession(cancelLink: true, emitDisconnect: wasConnected && !silent)
    }

    private func cleanupSession(cancelLink: Bool, emitDisconnect: Bool) {
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
        if cancelLink, let p = activePeripheral, let central {
            central.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        otaCharacteristic = nil
        hasOtaCharacteristic = false
        isConnected = false
        rxBuffer.removeAll(keepingCapacity: false)
        if emitDisconnect {
            log("BLE 已断开连接")
            notifyConnectionChanged(false)
        }
    }

    // MARK: - Write TX Frames & BES OTA Raw Messages

    func writeFrame(_ data: Data) async throws {
        guard isConnected, let peripheral = activePeripheral, let char = writeCharacteristic else {
            throw BleTransportError.notConnected
        }
        try await writeChunked(data, to: char, on: peripheral)
    }

    func ensureOtaCharacteristicReady(timeout: Duration = .seconds(6)) async throws {
        guard let peripheral = activePeripheral, isConnected else {
            throw BleTransportError.notConnected
        }
        if let ota = otaCharacteristic, (!ota.properties.contains(.notify) || ota.isNotifying) {
            return
        }
        peripheral.discoverServices([CBUUID(string: AnkerUUIDs.otaServiceString)])
        peripheral.discoverServices(nil)
        let deadline = ContinuousClock.Instant.now + timeout
        while ContinuousClock.Instant.now < deadline {
            if let ota = otaCharacteristic, (!ota.properties.contains(.notify) || ota.isNotifying) {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw BleTransportError.otaCharacteristicMissing
    }

    func writeOtaRaw(_ data: Data) async throws {
        guard isConnected, let peripheral = activePeripheral, let char = otaCharacteristic else {
            throw BleTransportError.otaCharacteristicMissing
        }
        try await writeChunked(data, to: char, on: peripheral)
    }

    private func writeChunked(_ data: Data, to characteristic: CBCharacteristic, on peripheral: CBPeripheral) async throws {
        // Space consecutive commands by at least 35ms so D3200 BLE FIFO never drops back-to-back writes.
        let elapsed = lastWriteTime.duration(to: .now)
        if elapsed < .milliseconds(35) {
            try? await Task.sleep(for: .milliseconds(35) - elapsed)
        }
        lastWriteTime = .now

        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let maxChunk = max(20, min(509, peripheral.maximumWriteValueLength(for: writeType)))

        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + maxChunk)
            let chunk = data.subdata(in: offset..<end)
            peripheral.writeValue(chunk, for: characteristic, type: writeType)
            offset = end
            if offset < data.count {
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    // MARK: - Delegate Callbacks (MainActor)

    fileprivate func handleStateUpdate(_ state: CBManagerState) {
        adapterState = state
        log("蓝牙适配器状态: \(state.rawValue)")
        if state != .unknown && state != .resetting {
            let waiters = stateWaiters.values
            stateWaiters.removeAll()
            for w in waiters { w.resume(returning: state) }
        }
        if state == .poweredOff || state == .unauthorized {
            isScanning = false
            cleanupSession(cancelLink: false, emitDisconnect: isConnected)
        }
    }

    fileprivate func handleRestoredPeripherals(_ peripherals: [CBPeripheral]) {
        for p in peripherals {
            peripheralsById[p.identifier] = p
            log("恢复后台 BLE 外设句柄: \(p.identifier.uuidString) (state=\(p.state.rawValue))")
            if p.state == .connected || p.state == .connecting {
                onRestoredPeripheral?(p.identifier.uuidString, p.name)
            }
        }
    }

    fileprivate func handleDiscovered(peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        adsSeenCount += 1
        let rssiInt = rssi.intValue
        guard rssiInt < 0 && rssiInt > -115 else { return }
        peripheralsById[peripheral.identifier] = peripheral

        if let parsed = AdvertisementParser.tryParse(
            peripheral: peripheral,
            advertisementData: advertisementData,
            rssi: rssi
        ) {
            foundByKey[parsed.id] = parsed
            rebuildSortedScanList()
            onDeviceDiscovered?(parsed)
        }
    }

    private func rebuildSortedScanList() {
        scannedDevices = foundByKey.values.sorted { a, b in
            if a.isD3200 != b.isD3200 { return a.isD3200 && !b.isD3200 }
            return a.rssi > b.rssi
        }
    }

    fileprivate func handleDidConnect(_ peripheral: CBPeripheral) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        log("底层链路已连接，等待 450ms 稳定后发现 GATT 服务…")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, self.activePeripheral?.identifier == peripheral.identifier else { return }
            peripheral.discoverServices(nil)
        }
    }

    fileprivate func handleDidFailToConnect(_ peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(throwing: error ?? BleTransportError.connectTimedOut)
        }
    }

    fileprivate func handleDidDisconnect(_ peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(throwing: error ?? BleTransportError.notConnected)
            return
        }
        cleanupSession(cancelLink: false, emitDisconnect: isConnected)
    }

    fileprivate func handleDidDiscoverServices(_ peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            connectWaiter?.resume(throwing: error)
            connectWaiter = nil
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            if !retriedEmptyServiceDiscovery {
                retriedEmptyServiceDiscovery = true
                log("首次 GATT 服务列表为空，500ms 后重试发现服务…")
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self, self.activePeripheral?.identifier == peripheral.identifier else { return }
                    peripheral.discoverServices(nil)
                }
                return
            }
            connectWaiter?.resume(throwing: BleTransportError.characteristicsMissing)
            connectWaiter = nil
            return
        }
        pendingServiceDiscoveryCount = services.count
        for svc in services {
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    fileprivate func handleDidModifyServices(_ peripheral: CBPeripheral) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        log("外设 GATT 服务表已更新，重新发现特征…")
        peripheral.discoverServices(nil)
    }

    fileprivate func handleDidDiscoverCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if pendingServiceDiscoveryCount > 0 {
            pendingServiceDiscoveryCount -= 1
        }
        if let error, writeCharacteristic == nil, pendingServiceDiscoveryCount == 0 {
            connectWaiter?.resume(throwing: error)
            connectWaiter = nil
            return
        }
        if let chars = service.characteristics {
            for c in chars {
                let uuidStr = c.uuid.uuidString
                if AnkerUUIDs.isWriteCharacteristic(uuidStr) {
                    writeCharacteristic = c
                } else if AnkerUUIDs.isNotifyCharacteristic(uuidStr) {
                    notifyCharacteristic = c
                    if !c.isNotifying {
                        peripheral.setNotifyValue(true, for: c)
                    }
                } else if uuidStr.caseInsensitiveCompare(AnkerUUIDs.otaCharacteristicString) == .orderedSame {
                    otaCharacteristic = c
                    hasOtaCharacteristic = true
                    if c.properties.contains(.notify) && !c.isNotifying {
                        peripheral.setNotifyValue(true, for: c)
                    }
                }
            }
        }
        checkHandshakeReady()
    }

    fileprivate func handleDidUpdateNotificationState(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            log("订阅 Notify 异常 (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            if AnkerUUIDs.isNotifyCharacteristic(characteristic.uuid.uuidString), let waiter = connectWaiter {
                connectWaiter = nil
                waiter.resume(throwing: error)
                return
            }
        }
        checkHandshakeReady()
    }

    private func checkHandshakeReady() {
        if let waiter = connectWaiter,
           writeCharacteristic != nil,
           let notify = notifyCharacteristic,
           notify.isNotifying {
            connectWaiter = nil
            waiter.resume(returning: ())
            return
        }
        if pendingServiceDiscoveryCount == 0,
           (writeCharacteristic == nil || notifyCharacteristic == nil),
           let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(throwing: BleTransportError.characteristicsMissing)
        }
    }

    fileprivate func handleDidUpdateValue(_ characteristic: CBCharacteristic, data: Data) {
        guard !data.isEmpty else { return }
        if characteristic.uuid.uuidString.caseInsensitiveCompare(AnkerUUIDs.otaCharacteristicString) == .orderedSame {
            for listener in otaListeners.values {
                listener(data)
            }
            return
        }
        rxBuffer.append(data)
        let packets = ProtocolFrame.processBuffer(&rxBuffer)
        for pkt in packets {
            for listener in packetListeners.values {
                listener(pkt)
            }
        }
    }

    private func notifyConnectionChanged(_ connected: Bool) {
        for listener in connectionListeners.values {
            listener(connected)
        }
    }
}

@MainActor
private final class CBDelegateProxy: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    weak var owner: BleTransport?

    init(owner: BleTransport) {
        self.owner = owner
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        owner?.handleStateUpdate(central.state)
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? []
        owner?.handleRestoredPeripherals(peripherals)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        owner?.handleDiscovered(peripheral: peripheral, advertisementData: advertisementData, rssi: RSSI)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        owner?.handleDidConnect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        owner?.handleDidFailToConnect(peripheral, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        owner?.handleDidDisconnect(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        owner?.handleDidDiscoverServices(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        owner?.handleDidModifyServices(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        owner?.handleDidDiscoverCharacteristics(peripheral, service: service, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        owner?.handleDidUpdateNotificationState(peripheral, characteristic: characteristic, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        owner?.handleDidUpdateValue(characteristic, data: Data(value))
    }
}
