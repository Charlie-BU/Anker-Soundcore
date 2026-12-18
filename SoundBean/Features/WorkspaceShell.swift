import SwiftUI

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case bean = "录音豆"
    case feishu = "飞书妙记"
    case pendingSync = "待同步"
    case highlighted = "★ 重点"

    var id: String { rawValue }
}

/// Adaptive root shell:
/// - **iOS / iPadOS compact**: Single-hand `NavigationStack` with floating Liquid Glass bottom dock.
/// - **macOS & wide iPad**: 3-column `NavigationSplitView` desktop workspace with keyboard shortcuts.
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
            macSplitShell
            #else
            iosSingleHandShell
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
                .frame(minWidth: 420, idealWidth: 460, minHeight: 460, idealHeight: 560)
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
                    workspace.showNotice("已成功配对并连接云端工作区！")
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

    // MARK: - macOS 3-Column Workspace

    #if os(macOS)
    private var macSplitShell: some View {
        NavigationSplitView {
            List {
                Section {
                    macSidebarDeviceCard
                }
                Section("录音库") {
                    ForEach(LibraryFilter.allCases) { item in
                        Button {
                            workspace.selectedTab = .library
                            filter = item
                        } label: {
                            HStack {
                                Text(item.rawValue)
                                    .fontWeight(workspace.selectedTab == .library && filter == item ? .semibold : .regular)
                                Spacer()
                                Text("\(count(for: item))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Palette.inkSecondary)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            workspace.selectedTab == .library && filter == item
                                ? Palette.raised.opacity(0.75)
                                : Color.clear
                        )
                    }
                }
                Section("工作台") {
                    sidebarTabRow(.communication)
                    sidebarTabRow(.device)
                    sidebarTabRow(.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 210, ideal: 235, max: 280)
        } content: {
            Group {
                switch workspace.selectedTab {
                case .library:
                    LibraryView(
                        workspace: workspace,
                        filter: $filter,
                        searchText: $searchText,
                        embeddedInSplit: true
                    )
                case .communication:
                    CommunicationView(workspace: workspace)
                case .device:
                    DevicePanelView(workspace: workspace)
                case .settings:
                    SettingsView(workspace: workspace)
                }
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 370, max: 480)
        } detail: {
            if workspace.selectedTab == .library {
                if let selectedId = workspace.selectedRecordingId,
                   workspace.store.recording(byId: selectedId) != nil {
                    RecordingStudioView(workspace: workspace, recordingId: selectedId)
                        .id(selectedId)
                } else {
                    BlankSlate(
                        symbol: "waveform",
                        title: "选择一条录音或妙记",
                        hint: "支持点击任意句子毫秒级回跳、星标重点定位、AI 结构化纪要与飞书妙记推送。"
                    )
                }
            } else {
                if let selectedId = workspace.selectedRecordingId,
                   workspace.store.recording(byId: selectedId) != nil {
                    RecordingStudioView(workspace: workspace, recordingId: selectedId)
                        .id(selectedId)
                } else {
                    BlankSlate(
                        symbol: "sparkles",
                        title: "安克录音豆工作台",
                        hint: "快捷键：⌘R 开始/停止录音 · ⌘M 标记重点 ★ · ⌘⇧S 云端同步"
                    )
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    Task { @MainActor in
                        if workspace.isRecordingOnBean {
                            await workspace.stopBeanRecording()
                        } else if workspace.ble.isConnected {
                            await workspace.startBeanRecording()
                        } else {
                            workspace.isShowingScanner = true
                        }
                    }
                } label: {
                    Label(
                        workspace.isRecordingOnBean ? "停止录音" : (workspace.ble.isConnected ? "开始录音" : "连接录音豆"),
                        systemImage: workspace.isRecordingOnBean ? "stop.circle.fill" : "record.circle"
                    )
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button {
                    workspace.markLiveHighlight()
                } label: {
                    Label("标记重点", systemImage: "star.fill")
                }
                .keyboardShortcut("m", modifiers: [.command])

                Button {
                    Task { @MainActor in await workspace.syncEngine.syncNow() }
                } label: {
                    Label("云端同步", systemImage: "arrow.triangle.2.circlepath")
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }
        }
    }

    private var macSidebarDeviceCard: some View {
        Button {
            if workspace.ble.isConnected {
                workspace.selectedTab = .device
            } else {
                workspace.isShowingScanner = true
            }
        } label: {
            HStack(spacing: 10) {
                BeanGlyph(state: workspace.glyphState, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(workspace.ble.isConnected ? (workspace.ble.connectedDeviceName ?? "soundcore Work") : "未连接录音豆")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if workspace.ble.isConnected {
                        Text("豆 \(workspace.deviceInfo.displayBatteryPercent)% · \(workspace.deviceInfo.freeStorageLabel)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Palette.inkSecondary)
                    } else {
                        Text("点击扫描连接 BLE")
                            .font(.caption2)
                            .foregroundStyle(Palette.accentText)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sidebarTabRow(_ tab: ActiveWorkspaceTab) -> some View {
        Button {
            workspace.selectedTab = tab
        } label: {
            Label(tab.title, systemImage: tab.symbol)
                .fontWeight(workspace.selectedTab == tab ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(workspace.selectedTab == tab ? Palette.raised.opacity(0.75) : Color.clear)
    }
    #endif

    // MARK: - iOS Single-Hand Stack + Floating Liquid Glass Dock

    #if os(iOS)
    private var iosSingleHandShell: some View {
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
        HStack(spacing: 8) {
            dockTabButton(.library)
            dockTabButton(.communication)

            // Primary tactile Record / Stop / Connect pill in center
            Button {
                Task { @MainActor in
                    if workspace.isRecordingOnBean || workspace.isLocalMicStreaming {
                        await workspace.stopBeanRecording()
                    } else if workspace.ble.isConnected {
                        await workspace.startBeanRecording()
                    } else {
                        workspace.isShowingScanner = true
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(workspace.isRecordingOnBean ? Color.white : Palette.recording)
                        .frame(width: 9, height: 9)
                    if workspace.isRecordingOnBean, let started = workspace.recordingStartedAt {
                        TimelineView(.periodic(from: started, by: 1)) { tick in
                            let sec = max(0, Int(tick.date.timeIntervalSince(started)))
                            Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .contentTransition(.numericText())
                        }
                    } else {
                        Text(workspace.ble.isConnected ? "录音" : "连接")
                            .font(.footnote.weight(.semibold))
                    }
                }
                .foregroundStyle(workspace.isRecordingOnBean ? Color.white : Palette.ink)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(
                    workspace.isRecordingOnBean ? Palette.recording : Color.clear,
                    in: Capsule()
                )
            }
            .plate(22, interactive: true)
            .sensoryFeedback(.impact(weight: .medium), trigger: workspace.isRecordingOnBean)

            dockTabButton(.device)
            dockTabButton(.settings)
        }
        .glassGroup(spacing: 6)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func dockTabButton(_ tab: ActiveWorkspaceTab) -> some View {
        let active = workspace.selectedTab == tab
        return Button {
            withAnimation(reduced ? nil : BeanMotion.menu) {
                workspace.selectedRecordingId = nil
                workspace.selectedTab = tab
            }
        } label: {
            Image(systemName: tab.symbol)
                .font(.system(size: 17, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Palette.accentText : Palette.inkSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .plate(22, interactive: true, tint: active ? Palette.accent.opacity(0.14) : nil)
        .accessibilityLabel(tab.title)
        .sensoryFeedback(.selection, trigger: active)
    }
    #endif

    // MARK: - Top Floating Status & Toast Banners

    @ViewBuilder
    private var statusBanners: some View {
        VStack(spacing: 6) {
            if let err = workspace.errorBanner {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.danger)
                    Text(err)
                        .font(.footnote.weight(.medium))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        workspace.errorBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.bold())
                            .padding(6)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .plate(18, interactive: true)
                .frame(maxWidth: 460)
                .transition(.unfold)
            } else if let notice = workspace.bannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Palette.success)
                    Text(notice)
                        .font(.footnote.weight(.medium))
                        .lineLimit(2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .plate(18)
                .transition(.unfold)
            } else if workspace.syncEngine.reachability == .offline {
                HStack(spacing: 6) {
                    Image(systemName: "icloud.slash")
                        .font(.caption)
                    Text("云端暂不可达，所有录音与编辑已安全保存在本地")
                        .font(.caption)
                }
                .foregroundStyle(Palette.inkSecondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .plate(16)
                .transition(.unfold)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 14)
        .animation(reduced ? nil : BeanMotion.menu, value: workspace.errorBanner)
        .animation(reduced ? nil : BeanMotion.menu, value: workspace.bannerMessage)
    }

    private func count(for filter: LibraryFilter) -> Int {
        workspace.store.recordings.filter { matches($0, filter: filter) }.count
    }

    private func matches(_ item: RecordingItem, filter: LibraryFilter) -> Bool {
        switch filter {
        case .all: return true
        case .bean: return item.source == .d3200
        case .feishu: return item.source == .feishuMinutes
        case .pendingSync: return item.syncStatus != .synced
        case .highlighted: return item.hasHighlights
        }
    }
}
