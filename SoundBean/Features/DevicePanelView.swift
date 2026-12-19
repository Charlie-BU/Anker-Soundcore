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
    @State private var showingAdvanced = false
    @State private var importingBtsnoop = false
    @State private var importingFirmware = false
    @State private var otaSafetyConfirmed = false
    @State private var pendingDeleteFileId: UInt32?
    @State private var confirmingUnbind = false
    @State private var confirmingReset = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                #if os(iOS)
                Text("录音豆硬件")
                    .font(Typo.pageTitle)
                    .foregroundStyle(Palette.ink)
                    .padding(.top, 4)
                #endif

                hardwareHeroCard
                if workspace.softAp.progress.phase != .idle && workspace.softAp.progress.phase != .done {
                    SoftApProgressCard(workspace: workspace)
                }
                quickControlsCard
                bindingAndAuthCard
                offlineFilesCard
                advancedDiagnosticsAndOtaCard
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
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

    // MARK: - Hardware Overview Card

    private var hardwareHeroCard: some View {
        let info = workspace.deviceInfo
        let deviceTitle = workspace.ble.isConnected ? (workspace.ble.connectedDeviceName ?? "soundcore Work") : "安克 AI 录音豆"

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                BeanGlyph(state: workspace.glyphState, size: 54)

                VStack(alignment: .leading, spacing: 6) {
                    Text(deviceTitle)
                        .font(Typo.cardTitle)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)

                    HStack(spacing: 7) {
                        StatusBadge(
                            text: workspace.isSoftApSessionActive ? "Wi-Fi 快传中" : (workspace.isAutoReconnecting ? "自动重连中" : workspace.glyphState.badgeText),
                            tone: workspace.glyphState.statusColor,
                            dot: true
                        )
                        Text("D3200")
                            .font(Typo.sublabel.monospaced())
                            .foregroundStyle(Palette.inkSecondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if !info.serialNumber.isEmpty {
                        Text("SN \(info.serialNumber.uppercased())")
                            .font(Typo.badge.monospaced())
                            .foregroundStyle(Palette.inkTertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                BeanButton(
                    title: workspace.ble.isConnected ? "断开" : (workspace.isSoftApSessionActive ? "取消快传" : "连接"),
                    variant: workspace.ble.isConnected ? .secondary : (workspace.isSoftApSessionActive ? .danger : .primary),
                    size: .compact
                ) {
                    if workspace.ble.isConnected {
                        workspace.disconnectFromUser()
                    } else if workspace.isSoftApSessionActive {
                        workspace.cancelBatchSoftAp()
                    } else {
                        workspace.isShowingScanner = true
                    }
                }
            }

            if workspace.ble.isConnected || info.hasIdentity {
                Rectangle().fill(Palette.hairline).frame(height: 1)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) {
                        BatteryRing(percent: info.battery, charging: info.charging, label: "录音豆", size: 60)
                        BatteryRing(percent: info.boxBattery, charging: info.boxCharging, label: "充电舱", size: 60)
                        storageMetricBlock(info)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 28) {
                            BatteryRing(percent: info.battery, charging: info.charging, label: "录音豆", size: 58)
                            BatteryRing(percent: info.boxBattery, charging: info.boxCharging, label: "充电舱", size: 58)
                            Spacer()
                        }
                        storageMetricBlock(info)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 14)
    }

    private func storageMetricBlock(_ info: DeviceInfoModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("机身存储")
                    .font(Typo.sublabelStrong)
                    .foregroundStyle(Palette.ink)
                Spacer()
                Text(info.storageLabel)
                    .font(Typo.sublabel.monospacedDigit())
                    .foregroundStyle(Palette.inkSecondary)
            }
            ProgressView(value: info.storageUsedFraction)
                .tint(Palette.accent)
            Text("豆固件 \(info.firmwareVersion.isEmpty ? "—" : info.firmwareVersion) · 舱固件 \(info.boxFirmware.isEmpty ? "—" : info.boxFirmware)\(info.wifiFirmware.isEmpty ? "" : " · Wi-Fi \(info.wifiFirmware)")")
                .font(Typo.badge.monospacedDigit())
                .foregroundStyle(Palette.inkTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Quick Controls (`18/82`, `01/A6`, `10/A2`)

    private var quickControlsCard: some View {
        SettingsGroupCard("硬件控制", subtitle: "实时启停机身录音、时钟校准与蜂鸣查找", systemImage: "switch.2") {
            FlowRow(spacing: 10, lineSpacing: 10) {
                BeanButton(
                    title: workspace.isRecordingOnBean ? "停止机身录音" : "开始机身录音",
                    systemImage: workspace.isRecordingOnBean ? "stop.fill" : "record.circle",
                    variant: workspace.isRecordingOnBean ? .recording : .primary
                ) {
                    Task { @MainActor in
                        if workspace.isRecordingOnBean {
                            await workspace.stopBeanRecording()
                        } else {
                            await workspace.startBeanRecording()
                        }
                    }
                }
                .disabled(!workspace.ble.isConnected)

                BeanButton(
                    title: "校准机身时钟",
                    systemImage: "clock.badge.checkmark",
                    variant: .secondary
                ) {
                    Task { @MainActor in
                        try? await workspace.ble.writeFrame(DeviceCommands.syncTime())
                        workspace.showNotice("已校准录音豆 UTC 时钟与本地时区")
                    }
                }
                .disabled(!workspace.ble.isConnected)
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(
                title: "查找录音豆与提示音 (10/A2)",
                subtitle: "开启或关闭机身查找蜂鸣与硬件状态提示"
            ) {
                Toggle("", isOn: Binding(
                    get: { workspace.store.preferences.findMyEnabled },
                    set: { val in Task { @MainActor in await workspace.toggleFindMy(val) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!workspace.ble.isConnected)
            }

            if let pickup = workspace.deviceInfo.pickupIndicatorLight,
               let autoOff = workspace.deviceInfo.autoPowerOffEnabled {
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)
                FlowRow(spacing: 14, lineSpacing: 6) {
                    Label("拾音指示灯：\(pickup ? "开启" : "关闭")", systemImage: "lightbulb")
                    Label("自动关机：\(autoOff ? "开启" : "关闭")", systemImage: "power")
                    if !workspace.deviceInfo.boxMac.isEmpty {
                        Text("MAC \(workspace.deviceInfo.boxMac)")
                            .monospaced()
                    }
                }
                .font(Typo.sublabel)
                .foregroundStyle(Palette.inkSecondary)
            }
        }
    }

    // MARK: - Standalone Hardware Binding & `0B/8B` Key Vault

    private var bindingAndAuthCard: some View {
        let sn = workspace.deviceInfo.serialNumber.isEmpty ? workspace.store.lastConnectedSerialNumber : workspace.deviceInfo.serialNumber
        let savedCreds = KeychainStore.loadDeviceAuth(serialNumber: sn, appSupportDirectory: workspace.store.baseDirectory)

        return SettingsGroupCard(
            "硬件绑定与密钥",
            subtitle: "脱离飞书客户端完成 P-256 ECDH 绑定，经 Railway 在 iPhone 与 Mac 间私密漫游",
            systemImage: "key.radiowaves.forward"
        ) {
            StatusBadge(
                text: workspace.authStatus.label,
                tone: workspace.authStatus == .authenticated ? Palette.success : (savedCreds != nil ? Palette.accentText : Palette.inkSecondary),
                dot: true
            )
        } content: {
            if let savedCreds {
                Text("已保存 32 字节 bindingKey（账号 \(savedCreds.accountId.prefix(12))…），双端重连时自动完成 0B/8B 鉴权。")
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineSpacing(3)
            } else {
                Text("当前本机尚未保存硬件绑定密钥。首次连接录音豆时点击「独立绑定录音豆」，或从抓包文件导入。")
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineSpacing(3)
            }

            FlowRow(spacing: 8, lineSpacing: 8) {
                BeanButton(title: "独立绑定录音豆", systemImage: "link.badge.plus", variant: .primary, size: .compact) {
                    Task { @MainActor in await workspace.performStandaloneHardwareBind() }
                }
                .disabled(!workspace.ble.isConnected)

                if savedCreds != nil {
                    BeanButton(title: "重发 0B/8B 鉴权", systemImage: "checkmark.shield", variant: .secondary, size: .compact) {
                        Task { @MainActor in await workspace.send0B8BAuthIfAvailable() }
                    }
                    .disabled(!workspace.ble.isConnected)
                }

                BeanButton(title: "导入 btsnoop 抓包", systemImage: "doc.badge.gearshape", variant: .secondary, size: .compact) {
                    importingBtsnoop = true
                }

                BeanButton(
                    title: showingManualKeyForm ? "收起手动录入" : "手动录入密钥",
                    systemImage: "keyboard",
                    variant: .subtle,
                    size: .compact
                ) {
                    showingManualKeyForm.toggle()
                }

                if workspace.ble.isConnected {
                    BeanButton(title: "解绑设备", variant: .danger, size: .compact) {
                        confirmingUnbind = true
                    }
                }
            }
            .confirmAction(
                "确定解绑当前安克录音豆？",
                isPresented: $confirmingUnbind,
                message: "将发送 0B/87 00 解绑指令并移除本机缓存的绑定密钥，机身离线录音文件不受影响。",
                confirm: "确认解绑",
                destructive: true
            ) {
                Task { @MainActor in await workspace.performStockUnbind() }
            }

            if showingManualKeyForm {
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                VStack(alignment: .leading, spacing: 11) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("账号标识 (accountId)")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("40 位十六进制或用户 ID", text: $manualAccountId)
                            .textFieldStyle(.plain)
                            .font(Typo.monoCode)
                            .fieldSurface(compact: true)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("绑定密钥 (bindingKey，32 字节 Hex)")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("64 位十六进制字符串", text: $manualBindingKeyHex)
                            .textFieldStyle(.plain)
                            .font(Typo.monoCode)
                            .fieldSurface(compact: true)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("关联邮箱（可选，0B/03）")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("name@example.com", text: $manualEmail)
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface(compact: true)
                    }

                    BeanButton(title: "保存并同步至云端保险库", systemImage: "icloud.and.arrow.up", variant: .primary) {
                        Task { @MainActor in
                            await workspace.saveManualAuthCredentials(
                                accountId: manualAccountId,
                                bindingKeyHex: manualBindingKeyHex,
                                email: manualEmail.isEmpty ? nil : manualEmail
                            )
                            showingManualKeyForm = false
                        }
                    }
                }
            }
        }
    }

    // MARK: - Device Offline File Inventory (`1B/0E`)

    private var offlineFilesCard: some View {
        SettingsGroupCard(
            "机身离线录音 (\(workspace.deviceFiles.count))",
            subtitle: "查看录音豆 64GB 存储内的原始文件，支持单条蓝牙拉取与 Wi-Fi 批量快传",
            systemImage: "internaldrive"
        ) {
            if workspace.ble.isConnected {
                HStack(spacing: 6) {
                    BeanButton(title: "刷新", systemImage: "arrow.clockwise", variant: .subtle, size: .compact) {
                        Task { @MainActor in await workspace.refreshDeviceFiles() }
                    }
                    if !workspace.deviceFiles.isEmpty {
                        BeanButton(title: "Wi-Fi 快传", systemImage: "wifi", variant: .primary, size: .compact) {
                            Task { @MainActor in await workspace.openBatchSoftAp() }
                        }
                    }
                }
            }
        } content: {
            if workspace.deviceFiles.isEmpty {
                Text(workspace.ble.isConnected ? "录音豆机身暂无未清理的离线文件。" : "连接录音豆蓝牙后即可读取机身存储的全部录音。")
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
            } else {
                VStack(spacing: 11) {
                    ForEach(Array(workspace.deviceFiles.enumerated()), id: \.element.id) { idx, entry in
                        let alreadyPulled = workspace.store.recording(
                            deviceSn: workspace.deviceInfo.serialNumber,
                            deviceFileId: entry.fileId
                        )?.localAudioFilename != nil
                        let isPulling = workspace.pullingFileIds.contains(entry.fileId)

                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(entry.defaultTitle)
                                        .font(Typo.rowTitle)
                                        .lineLimit(1)
                                    if alreadyPulled {
                                        StatusBadge(text: "已导出", tone: Palette.success)
                                    }
                                }
                                Text("\(RecordingItem.formatTimestamp(ms: entry.durationMs)) · \(entry.sizeLabel) · ID \(entry.fileId)")
                                    .font(Typo.sublabel.monospacedDigit())
                                    .foregroundStyle(Palette.inkTertiary)
                            }

                            Spacer(minLength: 8)

                            if isPulling {
                                ProgressView(value: workspace.pullProgressByFileId[entry.fileId] ?? 0)
                                    .frame(width: 72)
                            } else {
                                BeanButton(
                                    title: alreadyPulled ? "重新拉取" : "蓝牙拉取",
                                    variant: alreadyPulled ? .subtle : .secondary,
                                    size: .compact
                                ) {
                                    Task { @MainActor in await workspace.pullSingleDeviceFile(entry) }
                                }
                                .disabled(!workspace.ble.isConnected)

                                if workspace.ble.isConnected {
                                    CircleIconButton(
                                        symbol: "trash",
                                        label: "从机身删除该文件",
                                        diameter: 30,
                                        iconSize: 12.5,
                                        tint: Palette.danger
                                    ) {
                                        pendingDeleteFileId = entry.fileId
                                    }
                                    .confirmAction(
                                        "从录音豆机身删除文件 \(entry.fileId)？",
                                        isPresented: $pendingDeleteFileId.presenting(entry.fileId),
                                        message: alreadyPulled ? "该录音已保存在本地与云端，机身删除后不可恢复。" : "该录音尚未导出到本地，机身删除后无法恢复。",
                                        confirm: "从机身删除",
                                        destructive: true
                                    ) {
                                        Task { @MainActor in await workspace.deleteDeviceFile(entry.fileId) }
                                    }
                                }
                            }
                        }

                        if idx < workspace.deviceFiles.count - 1 {
                            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Advanced Diagnostics (`FF/*`) & BES Firmware OTA (`01/BB`)

    private var advancedDiagnosticsAndOtaCard: some View {
        SettingsGroupCard(
            "诊断与固件升级",
            subtitle: "拉取 FF/21 硬件日志、恢复出厂设置与 BEST 12 步 CRC32 固件更新",
            systemImage: "wrench.and.screwdriver"
        ) {
            BeanButton(
                title: showingAdvanced ? "收起" : "展开",
                variant: .subtle,
                size: .compact
            ) {
                showingAdvanced.toggle()
            }
        } content: {
            if showingAdvanced {
                FlowRow(spacing: 8, lineSpacing: 8) {
                    BeanButton(title: "拉取固件日志 (FF/21)", systemImage: "doc.text.magnifyingglass", variant: .secondary, size: .compact) {
                        Task { @MainActor in await workspace.pullDeviceDiagnosticLogs() }
                    }
                    .disabled(!workspace.ble.isConnected)

                    BeanButton(title: "复制 BLE 诊断日志", systemImage: "doc.on.doc", variant: .secondary, size: .compact) {
                        copyToPasteboard((workspace.ble.diagnosticLogs + workspace.deviceLogLines).joined(separator: "\n"))
                        workspace.showNotice("已复制完整 BLE 诊断日志")
                    }

                    BeanButton(title: "恢复出厂设置 (01/B8)", variant: .danger, size: .compact) {
                        confirmingReset = true
                    }
                    .disabled(!workspace.ble.isConnected)
                }
                .confirmAction(
                    "恢复录音豆出厂设置？",
                    isPresented: $confirmingReset,
                    message: "将清除录音豆全部硬件设置及机身未导出的原始数据，操作不可撤销。",
                    confirm: "确认恢复出厂",
                    destructive: true
                ) {
                    Task { @MainActor in await workspace.factoryResetDevice() }
                }

                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                SettingRow(
                    title: "BES 固件升级安全确认",
                    subtitle: "请确认录音豆电量 ≥ 50% 且 .bin 镜像适用于 D3200"
                ) {
                    Toggle("", isOn: $otaSafetyConfirmed)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                if workspace.otaUpdater.isUpdating {
                    ProgressView(value: workspace.otaUpdater.fraction)
                        .tint(Palette.accent)
                    Text(workspace.otaUpdater.statusText)
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)
                } else {
                    if !workspace.otaUpdater.statusText.isEmpty {
                        Text(workspace.otaUpdater.statusText)
                            .font(Typo.sublabel)
                            .foregroundStyle(Palette.inkSecondary)
                    }
                    BeanButton(
                        title: "选择 .bin 固件镜像并开始升级",
                        systemImage: "arrow.up.doc",
                        variant: .secondary,
                        size: .compact
                    ) {
                        importingFirmware = true
                    }
                    .disabled(!workspace.ble.isConnected || !otaSafetyConfirmed)
                }

                let combinedLogs = workspace.ble.diagnosticLogs + workspace.deviceLogLines
                if !combinedLogs.isEmpty {
                    ScrollView {
                        Text(combinedLogs.suffix(60).joined(separator: "\n"))
                            .font(Typo.monoCode)
                            .foregroundStyle(Palette.inkSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .padding(12)
                    .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            } else {
                Text("需要排查蓝牙握手日志或刷写 D3200 固件镜像时点击右上角「展开」。")
                    .font(Typo.sublabel)
                    .foregroundStyle(Palette.inkTertiary)
            }
        }
    }
}
