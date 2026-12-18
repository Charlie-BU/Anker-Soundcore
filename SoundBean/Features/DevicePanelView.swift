import SwiftUI
import UniformTypeIdentifiers

/// Complete D3200 Hardware Management Cockpit:
/// Dual battery rings, 64GB storage bar, standalone `0B/87 -> 0B/88` ECDH binding & `0B/8B` auth,
/// `btsnoop` key extractor, offline file inventory (BLE pull + SoftAP batch Wi-Fi), `10/A2` Find My, `FF/*` logs, and BES OTA.
struct DevicePanelView: View {
    @Bindable var workspace: BeanWorkspace

    @State private var manualAccountId = ""
    @State private var manualBindingKeyHex = ""
    @State private var manualEmail = ""
    @State private var showingManualKeyForm = false
    @State private var importingBtsnoop = false
    @State private var importingFirmware = false
    @State private var otaSafetyConfirmed = false
    @State private var pendingDeleteFileId: UInt32?
    @State private var confirmingUnbind = false
    @State private var confirmingReset = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                hardwareHeroCard
                quickControlsCard
                bindingAndAuthCard
                offlineFilesCard
                advancedDiagnosticsAndOtaCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 30)
        }
        .background(Palette.app.ignoresSafeArea())
        .fileImporter(
            isPresented: $importingBtsnoop,
            allowedContentTypes: [.data, .log, .item],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                Task { @MainActor in await workspace.importBtsnoopData(data) }
            }
        }
        .fileImporter(
            isPresented: $importingFirmware,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let image = try? Data(contentsOf: url) {
                Task { @MainActor in
                    do {
                        try await workspace.otaUpdater.performOtaUpgrade(
                            firmwareImage: image,
                            userConfirmedSafety: otaSafetyConfirmed
                        )
                    } catch {
                        workspace.showError(error.localizedDescription)
                    }
                }
            }
        }
    }

    // MARK: - Hardware Overview

    private var hardwareHeroCard: some View {
        let info = workspace.deviceInfo
        return VStack(spacing: 16) {
            HStack(spacing: 18) {
                BeanGlyph(state: workspace.glyphState, size: 76)

                VStack(alignment: .leading, spacing: 4) {
                    Text(workspace.ble.isConnected ? (workspace.ble.connectedDeviceName ?? "soundcore Work") : "安克录音豆未连接")
                        .font(.title3.bold())
                    Text("型号 D3200 · \(workspace.ble.isConnected ? "蓝牙 GATT 已就绪" : "蓝牙离线")")
                        .font(.footnote)
                        .foregroundStyle(Palette.inkSecondary)
                    if !info.serialNumber.isEmpty {
                        Text("SN: \(info.serialNumber.uppercased())")
                            .font(.caption.monospaced())
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }

                Spacer()

                Button {
                    if workspace.ble.isConnected {
                        workspace.ble.disconnect()
                    } else {
                        workspace.isShowingScanner = true
                    }
                } label: {
                    Text(workspace.ble.isConnected ? "断开" : "扫描连接")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                }
                .plate(18, interactive: true)
            }

            if workspace.ble.isConnected || info.hasIdentity {
                HStack(spacing: 28) {
                    BatteryRing(percent: info.battery, charging: info.charging, label: "录音豆", size: 66)
                    BatteryRing(percent: info.boxBattery, charging: info.boxCharging, label: "充电舱", size: 66)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("机身存储")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(info.storageLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Palette.inkSecondary)
                        }
                        ProgressView(value: info.storageUsedFraction)
                            .tint(Palette.accent)
                        Text("豆固件 \(info.firmwareVersion.isEmpty ? "—" : info.firmwareVersion) · 舱 \(info.boxFirmware.isEmpty ? "—" : info.boxFirmware)\(info.wifiFirmware.isEmpty ? "" : " · Wi-Fi \(info.wifiFirmware)")")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }
            }
        }
        .padding(18)
        .plate(22)
    }

    // MARK: - Quick Controls (`18/82`, `01/A6`, `10/A2`)

    private var quickControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLabel("硬件控制", systemImage: "switch.2")

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in
                        if workspace.isRecordingOnBean {
                            await workspace.stopBeanRecording()
                        } else {
                            await workspace.startBeanRecording()
                        }
                    }
                } label: {
                    Label(
                        workspace.isRecordingOnBean ? "停止录音" : "开始录音",
                        systemImage: workspace.isRecordingOnBean ? "stop.circle.fill" : "record.circle.fill"
                    )
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                }
                .plate(18, interactive: true, tint: workspace.isRecordingOnBean ? Palette.recording.opacity(0.22) : nil)
                .disabled(!workspace.ble.isConnected)

                Button {
                    Task { @MainActor in
                        try? await workspace.ble.writeFrame(DeviceCommands.syncTime())
                        workspace.showNotice("已校准录音豆 UTC 时钟与本地时区")
                    }
                } label: {
                    Label("校准时钟", systemImage: "clock.badge.checkmark")
                        .font(.footnote.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .plate(18, interactive: true)
                .disabled(!workspace.ble.isConnected)
            }

            Toggle(isOn: Binding(
                get: { workspace.store.preferences.findMyEnabled },
                set: { val in Task { @MainActor in await workspace.toggleFindMy(val) } }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("查找录音豆 / 提示音 (10/A2)")
                        .font(.subheadline.weight(.medium))
                    Text("开启或关闭机身查找蜂鸣与状态提示")
                        .font(.caption)
                        .foregroundStyle(Palette.inkSecondary)
                }
            }
            .disabled(!workspace.ble.isConnected)
            .padding(.top, 4)

            if let pickup = workspace.deviceInfo.pickupIndicatorLight,
               let autoOff = workspace.deviceInfo.autoPowerOffEnabled {
                HStack(spacing: 12) {
                    Label("拾音灯：\(pickup ? "开" : "关")", systemImage: "lightbulb")
                    Label("自动关机：\(autoOff ? "开" : "关")", systemImage: "power")
                    if !workspace.deviceInfo.boxMac.isEmpty {
                        Text("MAC \(workspace.deviceInfo.boxMac)")
                            .monospaced()
                    }
                }
                .font(.caption2)
                .foregroundStyle(Palette.inkTertiary)
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Standalone Hardware Binding & `0B/8B` Key Vault

    private var bindingAndAuthCard: some View {
        let sn = workspace.deviceInfo.serialNumber.isEmpty ? workspace.store.lastConnectedSerialNumber : workspace.deviceInfo.serialNumber
        let savedCreds = KeychainStore.loadDeviceAuth(serialNumber: sn)

        return VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLabel("独立硬件绑定与 0B/8B 密钥保险库", systemImage: "key.radiowaves.forward.fill")

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("当前状态：\(workspace.authStatus.label)")
                        .font(.subheadline.weight(.semibold))
                    Text(savedCreds != nil
                        ? "已持有 32 字节 bindingKey（账号 \(savedCreds!.accountId.prefix(10))…），已与 Railway 多端同步"
                        : "脱离飞书客户端独立生成 P-256 ECDH 绑定密钥，iPhone 与 Mac 自动共享")
                        .font(.caption)
                        .foregroundStyle(Palette.inkSecondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button("独立绑定录音豆") {
                    Task { @MainActor in await workspace.performStandaloneHardwareBind() }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .plate(17, interactive: true)
                .disabled(!workspace.ble.isConnected)

                if savedCreds != nil {
                    Button("重发 0B/8B 鉴权") {
                        Task { @MainActor in await workspace.send0B8BAuthIfAvailable() }
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .plate(17, interactive: true)
                    .disabled(!workspace.ble.isConnected)
                }

                Button("导入 btsnoop 抓包") {
                    importingBtsnoop = true
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .plate(17, interactive: true)

                Button(showingManualKeyForm ? "收起手动输入" : "手动密钥") {
                    showingManualKeyForm.toggle()
                }
                .font(.caption)
                .foregroundStyle(Palette.inkSecondary)
            }

            if showingManualKeyForm {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("accountId (40位十六进制或用户ID)", text: $manualAccountId)
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .fieldSurface()
                    TextField("bindingKey (64位十六进制 / 32字节)", text: $manualBindingKeyHex)
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .fieldSurface()
                    TextField("可选邮箱 (0B/03)", text: $manualEmail)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .fieldSurface()
                    Button("保存并同步至云端保险库") {
                        Task { @MainActor in
                            await workspace.saveManualAuthCredentials(
                                accountId: manualAccountId,
                                bindingKeyHex: manualBindingKeyHex,
                                email: manualEmail.isEmpty ? nil : manualEmail
                            )
                            showingManualKeyForm = false
                        }
                    }
                    .buttonStyle(InkButton())
                }
                .padding(.top, 4)
            }

            if workspace.ble.isConnected {
                Button("解绑录音豆（保留机身录音）", role: .destructive) {
                    confirmingUnbind = true
                }
                .font(.caption)
                .foregroundStyle(Palette.danger)
                .confirmAction(
                    "确定解绑当前安克录音豆？",
                    isPresented: $confirmingUnbind,
                    message: "发送 0B/87 00 解绑指令并清除本机缓存的绑定密钥，机身离线录音文件不会被抹除。",
                    confirm: "解绑",
                    destructive: true
                ) {
                    Task { @MainActor in await workspace.performStockUnbind() }
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Device Offline File Inventory (`1B/0E`)

    private var offlineFilesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeaderLabel("机身离线录音清单 (\(workspace.deviceFiles.count))", systemImage: "internaldrive")
                Spacer()
                if workspace.ble.isConnected {
                    Button("刷新") {
                        Task { @MainActor in await workspace.refreshDeviceFiles() }
                    }
                    .font(.caption.weight(.medium))

                    if !workspace.deviceFiles.isEmpty {
                        Button("Wi-Fi 批量快传") {
                            Task { @MainActor in await workspace.openBatchSoftAp() }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accentText)
                    }
                }
            }

            if workspace.deviceFiles.isEmpty {
                Text(workspace.ble.isConnected ? "录音豆机身暂无未清理的离线文件。" : "连接录音豆后可查看机身存储的全部录音文件。")
                    .font(.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(workspace.deviceFiles) { entry in
                    let alreadyPulled = workspace.store.recording(
                        deviceSn: workspace.deviceInfo.serialNumber,
                        deviceFileId: entry.fileId
                    )?.localAudioFilename != nil
                    let isPulling = workspace.pullingFileIds.contains(entry.fileId)

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.defaultTitle)
                                    .font(.subheadline.weight(.medium))
                                if alreadyPulled {
                                    Text("已导出")
                                        .font(.caption2)
                                        .foregroundStyle(Palette.success)
                                }
                            }
                            Text("\(RecordingItem.formatTimestamp(ms: entry.durationMs)) · \(entry.sizeLabel) · ID \(entry.fileId)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Palette.inkTertiary)
                        }

                        Spacer()

                        if isPulling {
                            ProgressView(value: workspace.pullProgressByFileId[entry.fileId] ?? 0)
                                .frame(width: 64)
                        } else {
                            Button(alreadyPulled ? "重拉" : "蓝牙拉取") {
                                Task { @MainActor in await workspace.pullSingleDeviceFile(entry) }
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .plate(15, interactive: true)

                            Button {
                                pendingDeleteFileId = entry.fileId
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(Palette.danger)
                                    .frame(width: 30, height: 30)
                            }
                            .confirmAction(
                                "从录音豆机身删除文件 \(entry.fileId)？",
                                isPresented: $pendingDeleteFileId.presenting(entry.fileId),
                                message: alreadyPulled ? "该录音已保存在本地与云端，机身删除后不可恢复。" : "该录音尚未导出到本地！删除后无法恢复。",
                                confirm: "从机身删除",
                                destructive: true
                            ) {
                                Task { @MainActor in await workspace.deleteDeviceFile(entry.fileId) }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - Advanced Diagnostics (`FF/*`) & BES Firmware OTA (`01/BB`)

    private var advancedDiagnosticsAndOtaCard: some View {
        DisclosureGroup("高级诊断、硬件日志与 BES 固件升级") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Button("拉取固件日志 (FF/21)") {
                        Task { @MainActor in await workspace.pullDeviceDiagnosticLogs() }
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .plate(16, interactive: true)
                    .disabled(!workspace.ble.isConnected)

                    Button("复制 BLE 诊断日志") {
                        copyToPasteboard((workspace.ble.diagnosticLogs + workspace.deviceLogLines).joined(separator: "\n"))
                        workspace.showNotice("已复制完整 BLE 诊断日志")
                    }
                    .font(.caption)

                    Spacer()

                    Button("恢复出厂设置 (01/B8)", role: .destructive) {
                        confirmingReset = true
                    }
                    .font(.caption)
                    .foregroundStyle(Palette.danger)
                    .disabled(!workspace.ble.isConnected)
                    .confirmAction(
                        "恢复录音豆出厂设置？",
                        isPresented: $confirmingReset,
                        message: "将清除录音豆所有设置与机身未导出数据，操作不可撤销。",
                        confirm: "确认重置",
                        destructive: true
                    ) {
                        Task { @MainActor in await workspace.factoryResetDevice() }
                    }
                }

                Divider()

                Text("BES 蓝牙固件 OTA 升级 (BEST 12 步校验)")
                    .font(.caption.weight(.semibold))
                Toggle("我已确认录音豆电量 ≥ 50% 且固件镜像适用于 D3200", isOn: $otaSafetyConfirmed)
                    .font(.caption)
                if workspace.otaUpdater.isUpdating {
                    ProgressView(value: workspace.otaUpdater.fraction)
                    Text(workspace.otaUpdater.statusText)
                        .font(.caption2)
                        .foregroundStyle(Palette.inkSecondary)
                } else {
                    if !workspace.otaUpdater.statusText.isEmpty {
                        Text(workspace.otaUpdater.statusText)
                            .font(.caption2)
                            .foregroundStyle(Palette.inkSecondary)
                    }
                    Button("选择 .bin 固件镜像并开始升级") {
                        importingFirmware = true
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .plate(16, interactive: true)
                    .disabled(!workspace.ble.isConnected || !otaSafetyConfirmed)
                }

                let combinedLogs = workspace.ble.diagnosticLogs + workspace.deviceLogLines
                if !combinedLogs.isEmpty {
                    ScrollView {
                        Text(combinedLogs.suffix(50).joined(separator: "\n"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Palette.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                    .padding(10)
                    .background(Palette.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(.top, 10)
        }
        .font(.subheadline.weight(.medium))
        .padding(16)
        .cardSurface()
    }
}
