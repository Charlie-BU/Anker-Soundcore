import SwiftUI

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case onBean = "仅在录音豆"
    case inCloud = "已上云"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .onBean: "dot.radiowaves.left.and.right"
        case .inCloud: "icloud"
        }
    }
}

/// Adaptive root workspace shell:
/// - **macOS 26**: 2-column `NavigationSplitView` (keeps native `toggleSidebar` pure circle) with an internal master-detail split for Library and full-canvas layouts for Communication, Device, and Settings.
/// - **iOS 26**: Single-hand `NavigationStack` with cohesive floating Liquid Glass bottom bar.
struct WorkspaceShell: View {
    @Bindable var workspace: BeanWorkspace
    @State private var filter: LibraryFilter = .all
    @State private var searchText = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let pendingPair = workspace.pendingPairConfirmation
        Group {
            #if os(macOS)
            macDesktopShell
            #else
            iosMobileShell
            #endif
        }
        .beanStyle()
        .background(Palette.app.ignoresSafeArea())
        .overlay(alignment: .top) {
            statusBanners
        }
        .sheet(isPresented: $workspace.isShowingScanner) {
            ScanSheetView(workspace: workspace)
                #if os(macOS)
                .frame(minWidth: 440, idealWidth: 480, minHeight: 460, idealHeight: 540)
                #endif
        }
        .confirmAction(
            "配对并连接云端工作区？",
            isPresented: Binding(
                get: { workspace.pendingPairConfirmation != nil },
                set: { if !$0 { workspace.pendingPairConfirmation = nil } }
            ),
            message: pendingPair.map {
                "即将连接服务器 \($0.endpoint)（邀请码 \($0.inviteCode)）并同步本机录音库与设备绑定凭证。"
            },
            confirm: "确认配对"
        ) {
            guard let pending = pendingPair ?? workspace.pendingPairConfirmation else { return }
            workspace.pendingPairConfirmation = nil
            Task { @MainActor in
                do {
                    let creds = try await CloudPairing.pair(endpoint: pending.endpoint, inviteCode: pending.inviteCode)
                    workspace.syncEngine.adoptSession(creds)
                    workspace.showNotice("已连接云端工作区")
                } catch {
                    workspace.showError(error.localizedDescription)
                }
            }
        }
        .task {
            await workspace.autoReconnectIfPossible()
        }
        .onChange(of: scenePhase) { _, next in
            if next == .active {
                Task { @MainActor in
                    await workspace.autoReconnectIfPossible()
                    if workspace.syncEngine.isPaired && workspace.store.preferences.autoCloudSync {
                        await workspace.syncEngine.syncNow()
                    }
                }
            }
        }
    }

    // MARK: - macOS 26 Desktop Workspace

    #if os(macOS)
    private var macDesktopShell: some View {
        NavigationSplitView {
            macSidebar
                .navigationSplitViewColumnWidth(min: 236, ideal: 256, max: 292)
        } detail: {
            Group {
                switch workspace.selectedTab {
                case .library:
                    HStack(spacing: 0) {
                        LibraryView(
                            workspace: workspace,
                            filter: $filter,
                            searchText: $searchText,
                            embeddedInSplit: true
                        )
                        .frame(width: 376)

                        Rectangle()
                            .fill(Palette.hairline)
                            .frame(width: 1)
                            .ignoresSafeArea()

                        if let selectedId = workspace.selectedRecordingId,
                           workspace.store.recording(byId: selectedId) != nil {
                            RecordingStudioView(workspace: workspace, recordingId: selectedId)
                                .id(selectedId)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            BlankSlate(
                                symbol: "waveform",
                                title: "选择一条录音或飞书妙记",
                                hint: "支持句子级毫秒回跳、星标重点定位、端侧 AI 结构化纪要与飞书妙记双向同步。"
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Palette.app)
                        }
                    }
                case .communication:
                    CommunicationView(workspace: workspace)
                case .device:
                    DevicePanelView(workspace: workspace)
                case .settings:
                    SettingsView(workspace: workspace)
                }
            }
            .navigationTitle(macDetailTitle)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    let capturing = workspace.isCapturingAudio
                    Button {
                        Task { @MainActor in
                            if capturing {
                                await workspace.stopActiveCapture()
                            } else if workspace.ble.isConnected {
                                await workspace.startBeanRecording()
                            } else {
                                workspace.isShowingScanner = true
                            }
                        }
                    } label: {
                        Label(
                            capturing ? "停止收音" : (workspace.ble.isConnected ? "开始录音" : "连接录音豆"),
                            systemImage: capturing ? "stop.circle.fill" : "record.circle"
                        )
                    }
                    .help(capturing ? "停止当前录音/同传 (⌘R)" : (workspace.ble.isConnected ? "开始录音 (⌘R)" : "扫描连接录音豆 (⌘R)"))
                    .keyboardShortcut("r", modifiers: [.command])

                    Button {
                        workspace.markLiveHighlight()
                    } label: {
                        Label("标记重点", systemImage: "star")
                    }
                    .help("在当前时间点添加重点星标 (⌘M)")
                    .disabled(!workspace.isRecordingOnBean && workspace.playback.activeRecordingId == nil)
                    .keyboardShortcut("m", modifiers: [.command])

                    Button {
                        Task { @MainActor in await workspace.syncEngine.syncNow() }
                    } label: {
                        Label("云端同步", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .help("立即同步 Railway 云端工作区 (⇧⌘S)")
                    .disabled(workspace.syncEngine.isSyncing)
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                }
            }
        }
    }

    private var macDetailTitle: String {
        switch workspace.selectedTab {
        case .library: "安克录音豆"
        case .communication: "双语面对面同传"
        case .device: "录音豆硬件管理"
        case .settings: "连接与偏好设置"
        }
    }

    private var macSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                macSidebarDeviceCard

                VStack(alignment: .leading, spacing: 3) {
                    macSidebarGroupHeader("录音库")
                    ForEach(LibraryFilter.allCases) { item in
                        macSidebarRow(
                            title: item.rawValue,
                            symbol: item.symbol,
                            active: workspace.selectedTab == .library && filter == item,
                            badgeCount: count(for: item)
                        ) {
                            workspace.selectedTab = .library
                            filter = item
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    macSidebarGroupHeader("工作台")
                    ForEach([ActiveWorkspaceTab.communication, .device, .settings]) { tab in
                        macSidebarRow(
                            title: tab.title,
                            symbol: tab.symbol,
                            active: workspace.selectedTab == tab,
                            badgeCount: nil
                        ) {
                            workspace.selectedTab = tab
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .background(Palette.inset.opacity(0.65))
    }

    private var macSidebarDeviceCard: some View {
        HStack(spacing: 10) {
            Button {
                if workspace.ble.isConnected || workspace.isSoftApSessionActive {
                    workspace.selectedTab = .device
                } else {
                    workspace.isShowingScanner = true
                }
            } label: {
                HStack(spacing: 11) {
                    BeanGlyph(state: workspace.glyphState, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(macSidebarDeviceTitle)
                            .font(Typo.controlStrong)
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                        if workspace.ble.isConnected {
                            Text(
                                workspace.isSyncingAnyBeanFile
                                    ? "队列同步中 · 剩余 \(workspace.unpulledDeviceFiles.count) 条"
                                    : "豆 \(workspace.deviceInfo.displayBatteryPercent)% · \(workspace.deviceInfo.freeStorageLabel)"
                            )
                            .font(Typo.badge.monospacedDigit())
                            .foregroundStyle(workspace.isSyncingAnyBeanFile ? Palette.accentText : Palette.inkSecondary)
                            .lineLimit(1)
                        } else if workspace.isSoftApSessionActive {
                            Text("蓝牙暂挂 · 完成后自动恢复")
                                .font(Typo.badge)
                                .foregroundStyle(Palette.accentText)
                                .lineLimit(1)
                        } else if workspace.isAutoReconnecting || workspace.ble.isConnecting {
                            Text("正在自动恢复蓝牙连接…")
                                .font(Typo.badge)
                                .foregroundStyle(Palette.inkSecondary)
                                .lineLimit(1)
                        } else {
                            Text("点击扫描连接蓝牙")
                                .font(Typo.badge)
                                .foregroundStyle(Palette.accentText)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if !workspace.ble.isConnected {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if workspace.ble.isConnected {
                CircleIconButton(
                    symbol: "bolt.slash",
                    label: "一键断开蓝牙",
                    diameter: 28,
                    iconSize: 12,
                    tint: Palette.inkSecondary
                ) {
                    workspace.disconnectFromUser()
                }
            }
        }
        .padding(12)
        .cardSurface(radius: 13)
    }

    private var macSidebarDeviceTitle: String {
        if workspace.ble.isConnected {
            return workspace.ble.connectedDeviceName ?? "soundcore Work"
        }
        if workspace.isSoftApSessionActive {
            return "Wi-Fi 快传模式"
        }
        if workspace.isAutoReconnecting || workspace.ble.isConnecting {
            return workspace.store.devices.first?.name ?? "正在重连录音豆"
        }
        return "未连接录音豆"
    }

    private func macSidebarGroupHeader(_ title: String) -> some View {
        Text(title)
            .font(Typo.badgeStrong)
            .foregroundStyle(Palette.inkTertiary)
            .padding(.horizontal, 11)
            .padding(.bottom, 4)
    }

    private func macSidebarRow(
        title: String,
        symbol: String,
        active: Bool,
        badgeCount: Int?,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 15.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? Palette.ink : Palette.inkSecondary)
                    .frame(width: 22, alignment: .center)

                Text(title)
                    .font(Typo.sidebarItem(active: active))
                    .foregroundStyle(active ? Palette.ink : Palette.inkSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badgeCount {
                    Text("\(badgeCount)")
                        .font(Typo.sublabel.monospacedDigit())
                        .foregroundStyle(active ? Palette.ink : Palette.inkTertiary)
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background(active ? Palette.hover : Color.clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
    }
    #endif

    // MARK: - iOS 26 Single-Hand Stack + Cohesive Floating Liquid Glass Dock

    #if os(iOS)
    private var iosMobileShell: some View {
        NavigationStack {
            Group {
                switch workspace.selectedTab {
                case .library:
                    LibraryView(
                        workspace: workspace,
                        filter: $filter,
                        searchText: $searchText,
                        embeddedInSplit: false
                    )
                case .communication:
                    CommunicationView(workspace: workspace)
                case .device:
                    DevicePanelView(workspace: workspace)
                case .settings:
                    SettingsView(workspace: workspace)
                }
            }
            .navigationDestination(item: $workspace.selectedRecordingId) { recId in
                RecordingStudioView(workspace: workspace, recordingId: recId)
            }
            .floatingBar(.bottom) {
                iosFloatingGlassDock
            }
        }
    }

    private var iosFloatingGlassDock: some View {
        HStack(spacing: 4) {
            iosDockTabItem(.library)
            iosDockTabItem(.communication)

            iosCenterRecordButton
                .padding(.horizontal, 4)

            iosDockTabItem(.device)
            iosDockTabItem(.settings)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassCapsule(interactive: false)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var iosCenterRecordButton: some View {
        let recording = workspace.isCapturingAudio
        return Button {
            Task { @MainActor in
                if recording {
                    await workspace.stopActiveCapture()
                } else if workspace.ble.isConnected {
                    await workspace.startBeanRecording()
                } else {
                    workspace.isShowingScanner = true
                }
            }
        } label: {
            Group {
                if recording, let started = workspace.recordingStartedAt {
                    TimelineView(.periodic(from: started, by: 1)) { tick in
                        let sec = max(0, Int(tick.date.timeIntervalSince(started)))
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color.white)
                                .frame(width: 8, height: 8)
                            Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                                .font(Typo.sublabelStrong.monospacedDigit())
                                .foregroundStyle(Color.white)
                        }
                        .padding(.horizontal, 13)
                        .frame(height: 44)
                        .background(Palette.recording, in: Capsule())
                    }
                } else {
                    ZStack {
                        Circle()
                            .fill(Palette.ink)
                            .frame(width: 46, height: 46)
                        if workspace.ble.isConnected {
                            Circle()
                                .fill(Palette.recording)
                                .frame(width: 15, height: 15)
                        } else {
                            Image(systemName: "waveform")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Palette.onInk)
                        }
                    }
                }
            }
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityLabel(recording ? "停止录音" : (workspace.ble.isConnected ? "开始录音" : "扫描连接录音豆"))
        .sensoryFeedback(.impact(weight: .medium), trigger: recording)
    }

    private func iosDockTabItem(_ tab: ActiveWorkspaceTab) -> some View {
        let active = workspace.selectedTab == tab
        return Button {
            withAnimation(reduced ? nil : BeanMotion.menu) {
                workspace.selectedRecordingId = nil
                workspace.selectedTab = tab
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 17.5, weight: active ? .semibold : .medium))
                Text(tab.shortTitle)
                    .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? Palette.ink : Palette.inkSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(active ? Palette.hover : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .sensoryFeedback(.selection, trigger: active)
    }
    #endif

    // MARK: - Top Floating Status & Toast Banners

    @ViewBuilder
    private var statusBanners: some View {
        VStack(spacing: 6) {
            if let err = workspace.errorBanner {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Palette.danger)
                    Text(err)
                        .font(Typo.secondaryBody)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    CircleIconButton(symbol: "xmark", label: "关闭提示", diameter: 28, iconSize: 12, glass: true) {
                        workspace.errorBanner = nil
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 9)
                .plate(16)
                .frame(maxWidth: 480)
                .transition(.unfold)
            } else if let notice = workspace.bannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Palette.success)
                    Text(notice)
                        .font(Typo.secondaryBody)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .plate(16)
                .transition(.unfold)
            } else if workspace.syncEngine.reachability == .offline {
                HStack(spacing: 6) {
                    Image(systemName: "icloud.slash")
                        .font(Typo.sublabel)
                    Text("云端暂不可达，所有录音与修改已保存在本地")
                        .font(Typo.sublabel)
                }
                .foregroundStyle(Palette.inkSecondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .plate(14)
                .transition(.unfold)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 16)
        .animation(reduced ? nil : BeanMotion.menu, value: workspace.errorBanner)
        .animation(reduced ? nil : BeanMotion.menu, value: workspace.bannerMessage)
    }

    private func count(for filter: LibraryFilter) -> Int {
        switch filter {
        case .all:
            return workspace.unpulledDeviceFiles.count + workspace.store.recordings.count
        case .onBean:
            return workspace.unpulledDeviceFiles.count
        case .inCloud:
            return workspace.store.recordings.count
        }
    }
}
