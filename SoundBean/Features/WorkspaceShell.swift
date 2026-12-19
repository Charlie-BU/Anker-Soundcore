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

/// Adaptive 3-tab root workspace shell (`录音库` / `录音豆` / `设置`):
/// - **macOS 26**: 2-column `NavigationSplitView` with master-detail Library and full-canvas Device & Settings panels.
/// - **iOS 26**: Single-hand `NavigationStack` with cohesive 3-tab floating Liquid Glass bottom bar.
struct WorkspaceShell: View {
    @Bindable var workspace: BeanWorkspace
    @State private var filter: LibraryFilter = .all
    @State private var searchText = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.displayScale) private var scale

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
                                hint: "支持句子级毫秒回跳、星标重点定位、飞书妙记说话人分离逐字稿与 AI 纪要同步。"
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Palette.app)
                        }
                    }
                case .device:
                    DevicePanelView(workspace: workspace)
                case .settings:
                    SettingsView(workspace: workspace)
                }
            }
            .navigationTitle(macDetailTitle)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        workspace.markPlaybackHighlight()
                    } label: {
                        Label("标记重点", systemImage: "star")
                    }
                    .help("在当前回放时间点添加重点星标 (⌘M)")
                    .disabled(workspace.playback.activeRecordingId == nil)
                    .keyboardShortcut("m", modifiers: [.command])

                    Button {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    } label: {
                        Label("同步妙记", systemImage: "sparkles.rectangle.stack")
                    }
                    .help("立即拉取飞书妙记列表、逐字稿与音频")
                    .disabled(workspace.isSyncingFeishu)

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
                    ForEach([ActiveWorkspaceTab.device, .settings]) { tab in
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
                                workspace.isRecordingOnBean
                                    ? "机身录音中 · 结束后自动上云"
                                    : (workspace.isSyncingAnyBeanFile
                                        ? "队列同步中 · 剩余 \(workspace.unpulledDeviceFiles.count) 条"
                                        : "豆 \(workspace.deviceInfo.displayBatteryPercent)% · \(workspace.deviceInfo.freeStorageLabel)")
                            )
                            .font(Typo.badge.monospacedDigit())
                            .foregroundStyle(workspace.isRecordingOnBean ? Palette.recording : (workspace.isSyncingAnyBeanFile ? Palette.accentText : Palette.inkSecondary))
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
        .accessibilityAddTraits(active ? .isSelected : [])
    }
    #endif

    // MARK: - iOS 26 Single-Hand Stack + Cohesive 3-Tab Floating Liquid Glass Dock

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
            iosDockTabItem(.device)
            iosDockTabItem(.settings)
        }
        .padding(5)
        .glassCapsule(interactive: false)
        .padding(.horizontal, 24)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private func iosDockTabItem(_ tab: ActiveWorkspaceTab) -> some View {
        let active = workspace.selectedTab == tab
        return Button {
            withAnimation(reduced ? nil : BeanMotion.menu) {
                workspace.selectedRecordingId = nil
                workspace.selectedTab = tab
            }
        } label: {
            VStack(spacing: 2.5) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 17.5, weight: active ? .semibold : .medium))
                Text(tab.shortTitle)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? Palette.ink : Palette.inkSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background {
                if active {
                    Capsule()
                        .fill(Palette.surfaceRaised)
                        .overlay(Capsule().strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(active ? .isSelected : [])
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
            return workspace.deduplicatedAllLibraryCount
        case .onBean:
            return workspace.unpulledDeviceFiles.count
        case .inCloud:
            return workspace.store.recordings.filter { $0.syncStatus == .synced }.count
        }
    }
}
