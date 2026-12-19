import SwiftUI
import UniformTypeIdentifiers

/// Complete D3200 Hardware Management Cockpit:
/// Dual battery rings, 64GB storage bar, offline file inventory (BLE queue + SoftAP batch Wi-Fi),
/// clock calibration & `10/A2` Find My, and structured collapsible hardware maintenance.
struct DevicePanelView: View {
    @Bindable var workspace: BeanWorkspace

    @State private var manualAccountId = ""
    @State private var manualBindingKeyHex = ""
    @State private var manualEmail = ""
    @State private var showingDeveloperKeyTools = false
    @State private var showingAdvanced = false
    @State private var importingBtsnoop = false
    @State private var importingFirmware = false
    @State private var otaSafetyConfirmed = false
    @State private var pendingDeleteFileId: UInt32?
    @State private var confirmingUnbind = false
    @State private var confirmingReset = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                hardwareHeroCard
                if workspace.ble.isConnected && (workspace.authStatus == .needsBinding || workspace.authStatus == .bindingPendingConfirm) {
                    urgentBindingPromptCard
                }
                if workspace.softAp.progress.phase != .idle && workspace.softAp.progress.phase != .done {
                    SoftApProgressCard(workspace: workspace)
                }
                offlineFilesCard
                quickControlsCard
                advancedSettingsAndOtaCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 48)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        #if os(iOS)
        .navigationTitle("录音豆硬件")
        .navigationBarTitleDisplayMode(.large)
        #endif
        .background(Palette.app.ignoresSafeArea())
        .confirmAction(
            "确定解绑当前安克录音豆？",
            isPresented: $confirmingUnbind,
            message: "将向录音豆发送解绑指令并清除本机保存的绑定密钥，机身离线录音文件不受影响。",
            confirm: "确认解绑",
            destructive: true
        ) {
            Task { @MainActor in await workspace.performStockUnbind() }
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

        return VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 13) {
                BeanGlyph(state: workspace.glyphState, size: 52)

                VStack(alignment: .leading, spacing: 5) {
                    Text(deviceTitle)
                        .font(Typo.cardTitle)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)

                    HStack(spacing: 7) {
                        StatusBadge(
                            text: workspace.isRecordingOnBean
                                ? "机身录音中"
                                : (workspace.isSoftApSessionActive ? "Wi-Fi 快传中" : (workspace.isAutoReconnecting ? "自动重连中" : workspace.glyphState.badgeText)),
                            tone: workspace.glyphState.statusColor,
                            dot: true
                        )
                        Text("D3200")
                            .font(Typo.badge.monospaced())
                            .foregroundStyle(Palette.inkTertiary)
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
                    title: workspace.ble.isConnected ? "断开" : (workspace.isSoftApSessionActive ? "取消" : "连接"),
                    variant: workspace.ble.isConnected ? .secondary : (workspace.isSoftApSessionActive ? .subtle : .primary),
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
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) {
                        BatteryRing(percent: info.battery, charging: info.charging, label: "录音豆", size: 60)
                        BatteryRing(percent: info.boxBattery, charging: info.boxCharging, label: "充电舱", size: 60)
                        storageMetricBlock(info)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            BatteryRing(percent: info.battery, charging: info.charging, label: "录音豆电量", size: 54)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Palette.inset, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                            BatteryRing(percent: info.boxBattery, charging: info.boxCharging, label: "充电舱电量", size: 54)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Palette.inset, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        storageMetricBlock(info)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 16)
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

    /// Shown ONLY when the connected D3200 firmware genuinely returned `0xFF` rejection or is awaiting hardware button confirmation.
    private var urgentBindingPromptCard: some View {
        let waitingButton = workspace.authStatus == .bindingPendingConfirm
        return SettingsGroupCard(
            waitingButton ? "请轻按机身按键" : "需完成首次绑定",
            subtitle: waitingButton
                ? "请在 60 秒内轻按录音豆实体按键确认，完成后双端自动共享权限"
                : "当前录音豆固件开启了导出鉴权保护，绑定一次后双端自动共享权限",
            systemImage: "key.radiowaves.forward"
        ) {
            StatusBadge(
                text: workspace.authStatus.label,
                tone: waitingButton ? Palette.accentText : Palette.warning,
                dot: true
            )
        } content: {
            HStack(spacing: 10) {
                BeanButton(
                    title: waitingButton ? "重新发送请求" : "绑定录音豆",
                    systemImage: "link.badge.plus",
                    variant: .primary,
                    size: .compact,
                    fullWidth: true
                ) {
                    Task { @MainActor in await workspace.performStandaloneHardwareBind() }
                }
                BeanButton(title: "解绑旧记录", variant: .secondary, size: .compact, fullWidth: true) {
                    confirmingUnbind = true
                }
            }
        }
    }

    // MARK: - Device Offline File Inventory (`1B/0E`)

    private var offlineFilesCard: some View {
        let hasWifiCandidates = !workspace.unpulledDeviceFiles.isEmpty || !workspace.deviceFiles.isEmpty

        return SettingsGroupCard(
            "机身存储录音",
            subtitle: "录音结束后连接蓝牙即自动排队上云并推送飞书妙记",
            systemImage: "internaldrive"
        ) {
            StatusBadge(text: "\(workspace.deviceFiles.count) 条", tone: Palette.inkSecondary)
        } content: {
            if workspace.ble.isConnected {
                HStack(spacing: 10) {
                    BeanButton(title: "刷新列表", systemImage: "arrow.clockwise", variant: .secondary, size: .compact, fullWidth: true) {
                        Task { @MainActor in await workspace.refreshDeviceFiles() }
                    }
                    if hasWifiCandidates {
                        BeanButton(title: "Wi-Fi 快传", systemImage: "wifi", variant: .primary, size: .compact, fullWidth: true) {
                            Task { @MainActor in await workspace.switchRemainingToWifiFastTransfer() }
                        }
                    }
                }
            }

            if workspace.deviceFiles.isEmpty {
                Text(workspace.ble.isConnected ? "录音豆机身暂无离线文件。" : "连接录音豆蓝牙后即可读取机身存储的全部录音。")
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
            } else {
                if workspace.ble.isConnected {
                    Rectangle().fill(Palette.hairlineSoft).frame(height: 1)
                }
                VStack(spacing: 12) {
                    ForEach(Array(workspace.deviceFiles.enumerated()), id: \.element.id) { idx, entry in
                        let syncState = workspace.fileSyncState(for: entry)
                        offlineFileRow(entry: entry, state: syncState)

                        if idx < workspace.deviceFiles.count - 1 {
                            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    private func offlineFileRow(entry: OfflineFileEntry, state: BeanFileSyncState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(entry.defaultTitle)
                    .font(Typo.rowTitle)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)

                Spacer(minLength: 6)

                switch state {
                case .syncedInCloud:
                    StatusBadge(text: "已上云", tone: Palette.success, dot: true)
                case .uploadingToCloud:
                    StatusBadge(text: "上传云端中", tone: Palette.accentText, dot: true)
                case .savedPendingCloud:
                    StatusBadge(text: "待上云", tone: Palette.inkSecondary)
                case .transferring(let progress, _, _):
                    StatusBadge(text: "同步中 \(Int((progress * 100).rounded()))%", tone: Palette.accentText, dot: true)
                case .queued(let pos):
                    StatusBadge(text: "排队 #\(pos)", tone: Palette.inkSecondary)
                case .paused(let received, let expected):
                    let pct = expected > 0 ? Int((Double(received) / Double(expected) * 100).rounded()) : 0
                    StatusBadge(text: "断点 \(pct)%", tone: Palette.warning)
                case .onBeanOnly:
                    StatusBadge(text: "仅在录音豆", tone: Palette.warning)
                }
            }

            HStack(alignment: .center, spacing: 10) {
                Text("\(RecordingItem.formatTimestamp(ms: entry.durationMs)) · \(entry.sizeLabel)")
                    .font(Typo.sublabel.monospacedDigit())
                    .foregroundStyle(Palette.inkTertiary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                switch state {
                case .syncedInCloud, .savedPendingCloud:
                    if workspace.ble.isConnected {
                        beanDeleteButton(entry: entry, alreadySynced: state == .syncedInCloud)
                    }
                case .uploadingToCloud:
                    ProgressView()
                        .controlSize(.mini)
                case .transferring:
                    BeanButton(title: "中止", variant: .subtle, size: .compact) {
                        workspace.pauseOrAbortFileSync(entry.fileId)
                    }
                case .queued:
                    BeanButton(title: "中止", variant: .subtle, size: .compact) {
                        workspace.pauseOrAbortFileSync(entry.fileId)
                    }
                case .paused:
                    BeanButton(title: "续传", systemImage: "play.fill", variant: .secondary, size: .compact) {
                        workspace.enqueueBleSync(entry)
                    }
                    .disabled(!workspace.ble.isConnected)
                    if workspace.ble.isConnected {
                        beanDeleteButton(entry: entry, alreadySynced: false)
                    }
                case .onBeanOnly:
                    BeanButton(title: "同步上云", variant: .secondary, size: .compact) {
                        workspace.enqueueBleSync(entry)
                    }
                    .disabled(!workspace.ble.isConnected)
                    if workspace.ble.isConnected {
                        beanDeleteButton(entry: entry, alreadySynced: false)
                    }
                }
            }

            if case .transferring(let progress, _, _) = state {
                ProgressView(value: progress)
                    .tint(Palette.accent)
            }
        }
    }

    private func beanDeleteButton(entry: OfflineFileEntry, alreadySynced: Bool) -> some View {
        CircleIconButton(
            symbol: "trash",
            label: "从机身删除该文件",
            diameter: 32,
            iconSize: 13,
            tint: Palette.danger
        ) {
            pendingDeleteFileId = entry.fileId
        }
        .confirmAction(
            "从录音豆机身删除「\(entry.defaultTitle)」？",
            isPresented: $pendingDeleteFileId.presenting(entry.fileId),
            message: alreadySynced ? "该录音已同步至云端，从机身删除仅释放录音豆存储空间。" : "该录音尚未同步至云端，从机身删除后将无法恢复。",
            confirm: "从机身删除",
            destructive: true
        ) {
            Task { @MainActor in await workspace.deleteDeviceFile(entry.fileId) }
        }
    }

    // MARK: - Quick Controls (`01/A6`, `10/A2`)

    private var quickControlsCard: some View {
        SettingsGroupCard("硬件偏好", subtitle: "机身时钟校准与蜂鸣查找", systemImage: "switch.2") {
            SettingRow(
                title: "校准机身时钟",
                subtitle: "同步当前时区与 UTC 时间戳，确保录音时间准确"
            ) {
                BeanButton(
                    title: "校准",
                    systemImage: "clock.badge.checkmark",
                    variant: .secondary,
                    size: .compact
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
                title: "查找录音豆与提示音",
                subtitle: "开启或关闭机身查找蜂鸣与硬件提示反馈"
            ) {
                Toggle("查找录音豆与提示音", isOn: Binding(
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
                    Label("拾音灯：\(pickup ? "开" : "关")", systemImage: "lightbulb")
                    Label("自动关机：\(autoOff ? "开" : "关")", systemImage: "power")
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

    // MARK: - Collapsible Advanced Maintenance (Hardware Binding, Diagnostic Logs & BES OTA)

    private var advancedSettingsAndOtaCard: some View {
        let sn = workspace.deviceInfo.serialNumber.isEmpty ? workspace.store.lastConnectedSerialNumber : workspace.deviceInfo.serialNumber
        let savedCreds = KeychainStore.loadDeviceAuth(serialNumber: sn, appSupportDirectory: workspace.store.baseDirectory)

        return SettingsGroupCard(
            "高级维护与固件",
            subtitle: "设备绑定管理、蓝牙诊断日志与固件升级",
            systemImage: "wrench.and.screwdriver"
        ) {
            StatusBadge(
                text: savedCreds != nil ? "已存密钥" : workspace.authStatus.label,
                tone: (workspace.authStatus == .authenticated || savedCreds != nil) ? Palette.success : Palette.inkSecondary,
                dot: true
            )
        } content: {
            BeanDisclosureRow(
                title: showingAdvanced ? "收起维护工具" : "展开绑定、日志与固件工具",
                systemImage: "slider.horizontal.3",
                isExpanded: $showingAdvanced
            )

            if showingAdvanced {
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                VStack(alignment: .leading, spacing: 10) {
                    Text("硬件绑定管理")
                        .font(Typo.sublabelStrong)
                        .foregroundStyle(Palette.ink)

                    Text("仅在新版强制鉴权固件提示需要绑定时使用；绑定一次后双端自动经云端共享权限。")
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)

                    HStack(spacing: 10) {
                        BeanButton(title: "绑定录音豆", systemImage: "link.badge.plus", variant: .primary, size: .compact, fullWidth: true) {
                            Task { @MainActor in await workspace.performStandaloneHardwareBind() }
                        }
                        .disabled(!workspace.ble.isConnected)

                        BeanButton(title: "解绑设备", variant: .secondary, size: .compact, fullWidth: true) {
                            confirmingUnbind = true
                        }
                        .disabled(!workspace.ble.isConnected)
                    }

                    BeanDisclosureRow(
                        title: "开发者密钥导入",
                        systemImage: "key",
                        isExpanded: $showingDeveloperKeyTools
                    )

                    if showingDeveloperKeyTools {
                        VStack(alignment: .leading, spacing: 10) {
                            BeanButton(title: "从 btsnoop 抓包导入密钥", systemImage: "doc.badge.gearshape", variant: .secondary, size: .compact, fullWidth: true) {
                                importingBtsnoop = true
                            }

                            TextField("账号标识 (accountId)", text: $manualAccountId)
                                .textFieldStyle(.plain)
                                .font(Typo.monoCode)
                                .fieldSurface(compact: true)

                            TextField("64 位十六进制绑定密钥 (bindingKey)", text: $manualBindingKeyHex)
                                .textFieldStyle(.plain)
                                .font(Typo.monoCode)
                                .fieldSurface(compact: true)

                            TextField("关联邮箱（可选）", text: $manualEmail)
                                .textFieldStyle(.plain)
                                .font(Typo.control)
                                .fieldSurface(compact: true)

                            BeanButton(title: "保存并同步密钥至云端", systemImage: "icloud.and.arrow.up", variant: .primary, size: .compact, fullWidth: true) {
                                Task { @MainActor in
                                    await workspace.saveManualAuthCredentials(
                                        accountId: manualAccountId,
                                        bindingKeyHex: manualBindingKeyHex,
                                        email: manualEmail.isEmpty ? nil : manualEmail
                                    )
                                    showingDeveloperKeyTools = false
                                }
                            }
                        }
                        .padding(12)
                        .background(Palette.inset, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                }

                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                VStack(alignment: .leading, spacing: 10) {
                    Text("诊断日志")
                        .font(Typo.sublabelStrong)
                        .foregroundStyle(Palette.ink)

                    HStack(spacing: 10) {
                        BeanButton(title: "拉取固件日志", systemImage: "doc.text.magnifyingglass", variant: .secondary, size: .compact, fullWidth: true) {
                            Task { @MainActor in await workspace.pullDeviceDiagnosticLogs() }
                        }
                        .disabled(!workspace.ble.isConnected)

                        BeanButton(title: "复制诊断日志", systemImage: "doc.on.doc", variant: .secondary, size: .compact, fullWidth: true) {
                            copyToPasteboard((workspace.ble.diagnosticLogs + workspace.deviceLogLines).joined(separator: "\n"))
                            workspace.showNotice("已复制完整 BLE 诊断日志")
                        }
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
                        .frame(maxHeight: 150)
                        .padding(12)
                        .background(Palette.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                SettingRow(
                    title: "BES 固件升级安全确认",
                    subtitle: "请确认电量 ≥ 50% 且 .bin 镜像适用于 D3200"
                ) {
                    Toggle("BES 固件升级安全确认", isOn: $otaSafetyConfirmed)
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
                        title: "选择 .bin 固件镜像并升级",
                        systemImage: "arrow.up.doc",
                        variant: .secondary,
                        size: .compact,
                        fullWidth: true
                    ) {
                        importingFirmware = true
                    }
                    .disabled(!workspace.ble.isConnected || !otaSafetyConfirmed)
                }

                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                BeanDestructiveRow(title: "恢复录音豆出厂设置", systemImage: "arrow.counterclockwise.circle") {
                    confirmingReset = true
                }
                .disabled(!workspace.ble.isConnected)
            }
        }
    }
}
