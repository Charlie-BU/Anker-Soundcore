import SwiftUI

struct LibraryView: View {
    @Bindable var workspace: BeanWorkspace
    @Binding var filter: LibraryFilter
    @Binding var searchText: String
    let embeddedInSplit: Bool

    @State private var pendingDeleteId: String?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.displayScale) private var scale

    private var filteredRecordings: [RecordingItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspace.store.recordings.filter { rec in
            let passFilter: Bool = {
                switch filter {
                case .all: true
                case .bean: rec.source == .d3200
                case .feishu: rec.source == .feishuMinutes
                case .pendingSync: rec.syncStatus != .synced
                case .highlighted: rec.hasHighlights
                }
            }()
            guard passFilter else { return false }
            guard !query.isEmpty else { return true }
            return rec.title.localizedCaseInsensitiveContains(query)
                || rec.displayTranscriptText.localizedCaseInsensitiveContains(query)
                || rec.transcriptSegments.contains { seg in
                    seg.text.localizedCaseInsensitiveContains(query)
                        || (rec.displaySpeaker(for: seg.speaker)?.localizedCaseInsensitiveContains(query) == true)
                }
                || (rec.aiDigest?.summary.localizedCaseInsensitiveContains(query) == true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if embeddedInSplit {
                macListHeader
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !embeddedInSplit {
                        iosTopBar
                        beanHeroCard
                        searchFieldBar
                        filterPillsBar
                    }

                    if workspace.ble.isConnected && !workspace.unpulledDeviceFiles.isEmpty {
                        unpulledBanner
                    }
                    if workspace.softAp.progress.phase != .idle && workspace.softAp.progress.phase != .done {
                        SoftApProgressCard(workspace: workspace)
                    }

                    if filteredRecordings.isEmpty {
                        emptyLibraryState
                    } else {
                        ForEach(filteredRecordings) { item in
                            recordingRow(item)
                        }
                    }
                }
                .padding(.horizontal, embeddedInSplit ? 12 : 16)
                .padding(.top, embeddedInSplit ? 10 : 6)
                .padding(.bottom, 24)
            }
            .refreshable {
                if workspace.ble.isConnected {
                    await workspace.refreshDeviceFiles()
                }
                await workspace.syncEngine.syncNow()
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .background(Palette.app.ignoresSafeArea())
    }

    // MARK: - Headers & Search

    private var macListHeader: some View {
        VStack(spacing: 11) {
            HStack(alignment: .center, spacing: 8) {
                Text(filter.rawValue)
                    .font(Typo.sectionTitle)
                    .foregroundStyle(Palette.ink)
                Text("\(filteredRecordings.count)")
                    .font(Typo.badgeStrong.monospacedDigit())
                    .foregroundStyle(Palette.inkTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(Palette.canvas, in: Capsule())

                Spacer()

                if workspace.syncEngine.isSyncing || workspace.isSyncingFeishu {
                    ProgressView()
                        .controlSize(.small)
                }

                Menu {
                    Button("扫描连接录音豆", systemImage: "dot.radiowaves.left.and.right") {
                        workspace.isShowingScanner = true
                    }
                    Button("同步飞书妙记", systemImage: "sparkles.rectangle.stack") {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    }
                    Button("同步 Railway 云端", systemImage: "arrow.triangle.2.circlepath") {
                        Task { @MainActor in await workspace.syncEngine.syncNow() }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .frame(width: 32, height: 32)
                        .background(Palette.surface, in: Circle())
                        .overlay(Circle().strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .frame(width: 32, height: 32)
                .help("快捷导入与同步")
            }

            searchFieldBar
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 11)
        .background(Palette.app)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
        }
    }

    private var iosTopBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("录音库")
                .font(Typo.pageTitle)
                .foregroundStyle(Palette.ink)
            Spacer()
            if workspace.syncEngine.isSyncing || workspace.isSyncingFeishu {
                ProgressView()
                    .controlSize(.small)
            }
            Menu {
                Button("扫描连接录音豆", systemImage: "dot.radiowaves.left.and.right") {
                    workspace.isShowingScanner = true
                }
                Button("同步飞书妙记", systemImage: "sparkles.rectangle.stack") {
                    Task { @MainActor in await workspace.syncFeishuMinutes() }
                }
                Button("同步 Railway 云端", systemImage: "arrow.triangle.2.circlepath") {
                    Task { @MainActor in await workspace.syncEngine.syncNow() }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 40, height: 40)
                    .background(Palette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: 40, height: 40)
            .accessibilityLabel("快捷操作")
        }
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private var searchFieldBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Palette.inkTertiary)
            TextField("搜索标题、逐字稿或纪要摘要", text: $searchText)
                .textFieldStyle(.plain)
                .font(Typo.control)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Palette.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .fieldSurface(compact: embeddedInSplit)
    }

    // MARK: - Hero Card & Sync Banners

    private var beanHeroCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                BeanGlyph(state: workspace.glyphState, size: 54)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(
                            workspace.ble.isConnected
                                ? (workspace.ble.connectedDeviceName ?? "soundcore Work")
                                : (workspace.isSoftApSessionActive ? "Wi-Fi 快传模式" : "安克 AI 录音豆")
                        )
                        .font(Typo.cardTitle)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        Circle()
                            .fill(workspace.glyphState.statusColor)
                            .frame(width: 7.5, height: 7.5)
                    }
                    if workspace.ble.isConnected {
                        Text("豆 \(workspace.deviceInfo.displayBatteryPercent)%\(workspace.deviceInfo.boxBattery.map { " · 舱 \($0)%" } ?? "") · \(workspace.deviceInfo.freeStorageLabel)")
                            .font(Typo.sublabel.monospacedDigit())
                            .foregroundStyle(Palette.inkSecondary)
                            .lineLimit(1)
                    } else if workspace.isSoftApSessionActive {
                        Text("蓝牙暂挂以释放 2.4GHz 射频 · 完成后自动恢复")
                            .font(Typo.sublabel)
                            .foregroundStyle(Palette.accentText)
                            .lineLimit(1)
                    } else if workspace.isAutoReconnecting || workspace.ble.isConnecting {
                        Text("正在自动恢复蓝牙连接…")
                            .font(Typo.sublabel)
                            .foregroundStyle(Palette.inkSecondary)
                            .lineLimit(1)
                    } else {
                        Text(workspace.syncEngine.isPaired ? "云端已配对 · 支持蓝牙直连" : "独立蓝牙绑定 · 双端云同步")
                            .font(Typo.sublabel)
                            .foregroundStyle(Palette.inkSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                BeanButton(
                    title: (workspace.ble.isConnected || workspace.isSoftApSessionActive) ? "硬件" : "连接",
                    variant: (workspace.ble.isConnected || workspace.isSoftApSessionActive) ? .secondary : .primary,
                    size: .compact
                ) {
                    if workspace.ble.isConnected || workspace.isSoftApSessionActive {
                        workspace.selectedTab = .device
                    } else {
                        workspace.isShowingScanner = true
                    }
                }
            }

            if workspace.ble.isConnected && workspace.authStatus == .needsBinding {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.warning)
                    Text("需完成一次 0B/8B 独立绑定以解锁音频导出")
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    BeanButton(title: "立即绑定", variant: .primary, size: .compact) {
                        Task { @MainActor in await workspace.performStandaloneHardwareBind() }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Palette.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(15)
        .cardSurface(radius: 14)
    }

    private var unpulledBanner: some View {
        let count = workspace.unpulledDeviceFiles.count
        return HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 21))
                .foregroundStyle(Palette.accentText)
            VStack(alignment: .leading, spacing: 3) {
                Text("录音豆有 \(count) 条新录音待导出")
                    .font(Typo.cardTitle)
                Text(count >= 2 ? "推荐使用 Wi-Fi 快传批量导出" : "可通过蓝牙直接拉取并自动转写")
                    .font(Typo.sublabel)
                    .foregroundStyle(Palette.inkSecondary)
            }
            Spacer(minLength: 8)
            if count == 1, let single = workspace.unpulledDeviceFiles.first {
                BeanButton(title: "蓝牙拉取", variant: .primary, size: .compact) {
                    Task { @MainActor in await workspace.pullSingleDeviceFile(single) }
                }
            } else {
                BeanButton(title: "Wi-Fi 快传", variant: .primary, size: .compact) {
                    Task { @MainActor in await workspace.openBatchSoftAp() }
                }
            }
        }
        .padding(14)
        .cardSurface(radius: 13)
    }

    /// Filter chips sized with legible `.subheadline` (14–15pt) typography and crisp hairline rings.
    private var filterPillsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryFilter.allCases) { item in
                    let active = filter == item
                    Button {
                        withAnimation(reduced ? nil : BeanMotion.press) {
                            filter = item
                        }
                    } label: {
                        HStack(spacing: 5.5) {
                            if item == .highlighted {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            Text(item.rawValue)
                                .font(active ? Typo.controlStrong : Typo.control)
                                .lineLimit(1)
                        }
                        .foregroundStyle(active ? Palette.onInk : Palette.inkSecondary)
                        .padding(.horizontal, 15)
                        .frame(height: 38)
                        .background(active ? Palette.ink : Palette.surface, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(active ? Color.clear : Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale))
                        )
                    }
                    .buttonStyle(TactilePressStyle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .padding(.horizontal, -16)
    }

    private var emptyLibraryState: some View {
        VStack(spacing: 14) {
            BlankSlate(
                symbol: "waveform",
                title: searchText.isEmpty ? "暂无录音或飞书妙记" : "没有找到匹配的内容",
                hint: searchText.isEmpty ? "连接安克录音豆导出录音，或从飞书妙记同步历史会议记录。" : "尝试更换搜索关键词或切换筛选分类。"
            )
            if searchText.isEmpty {
                HStack(spacing: 10) {
                    BeanButton(title: "扫描录音豆", systemImage: "dot.radiowaves.left.and.right", variant: .primary) {
                        workspace.isShowingScanner = true
                    }
                    BeanButton(title: "同步飞书妙记", systemImage: "sparkles.rectangle.stack", variant: .secondary) {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: - Recording Card

    private func recordingRow(_ item: RecordingItem) -> some View {
        let isSelected = workspace.selectedRecordingId == item.id
        let isTranscribing = workspace.isTranscribingIds.contains(item.id) || workspace.mossQueue.jobsByRecordingId[item.id] != nil
        let previewText: String = {
            if isTranscribing {
                return workspace.mossQueue.jobsByRecordingId[item.id]?.stage ?? "正在转写并提炼结构化纪要…"
            }
            if let summary = item.aiDigest?.summary, !summary.isEmpty { return summary }
            if !item.transcriptText.isEmpty { return item.displayTranscriptText.replacingOccurrences(of: "\n", with: " ") }
            return item.localAudioFilename != nil ? "音频已就绪 · 点击播放或转写文字" : "云端记录 · 点击在线回放与查看"
        }()

        return Button {
            workspace.selectedRecordingId = item.id
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.title)
                        .font(Typo.cardTitle)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Text(item.durationFormatted)
                        .font(Typo.sublabel.monospacedDigit())
                        .foregroundStyle(Palette.inkSecondary)
                }

                Text(previewText)
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
                    .workingShimmer(isTranscribing)
                    .lineLimit(2)
                    .lineSpacing(3)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 8) {
                    Text(item.source.badgeTitle)
                        .font(Typo.badgeStrong)
                        .foregroundStyle(item.source == .feishuMinutes ? Palette.feishu : Palette.inkSecondary)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 2.5)
                        .background(
                            item.source == .feishuMinutes ? Palette.feishu.opacity(0.12) : Palette.canvas,
                            in: RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        )

                    Text(Self.dateFormatter.string(from: item.recordedAt))
                        .font(Typo.badge.monospacedDigit())
                        .foregroundStyle(Palette.inkTertiary)

                    if item.hasHighlights {
                        HStack(spacing: 2.5) {
                            Image(systemName: "star.fill")
                            Text("\(item.highlightsMs.count)")
                        }
                        .font(Typo.badgeStrong.monospacedDigit())
                        .foregroundStyle(Palette.highlight)
                    }

                    if item.hasDigest {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkles")
                            Text("纪要")
                        }
                        .font(Typo.badge)
                        .foregroundStyle(Palette.accentText)
                    }

                    Spacer(minLength: 4)

                    Circle()
                        .fill(item.syncStatus == .synced ? Palette.success : Palette.warning)
                        .frame(width: 6, height: 6)
                    Text(item.syncStatus.label)
                        .font(Typo.badge)
                        .foregroundStyle(Palette.inkTertiary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(radius: 14, selected: isSelected && embeddedInSplit)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("播放 / 暂停", systemImage: "play.fill") {
                Task { @MainActor in await workspace.togglePlayback(for: item) }
            }
            Button("端侧离线转写", systemImage: "waveform.badge.mic") {
                Task { @MainActor in await workspace.transcribeRecording(item.id, overrideProvider: .apple) }
            }
            Button("提炼 AI 纪要", systemImage: "sparkles") {
                Task { @MainActor in await workspace.generateMinutes(for: item.id) }
            }
            .disabled(!item.hasTranscript)
            Button("复制 Markdown 纪要", systemImage: "doc.on.doc") {
                copyToPasteboard(RecordingStore.exportMarkdown(for: item))
                workspace.showNotice("已复制 Markdown 纪要")
            }
            if item.source == .d3200 {
                Button("推送到飞书妙记", systemImage: "paperplane") {
                    Task { @MainActor in await workspace.pushRecordingToFeishu(item.id) }
                }
            }
            Divider()
            Button("删除记录", systemImage: "trash", role: .destructive) {
                pendingDeleteId = item.id
            }
        }
        .confirmAction(
            "删除「\(item.title)」？",
            isPresented: $pendingDeleteId.presenting(item.id),
            message: "将移除本地音频及云端同步记录，录音豆机身原文件不受影响。",
            confirm: "删除",
            destructive: true
        ) {
            workspace.deleteRecording(id: item.id)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}

struct SoftApProgressCard: View {
    @Bindable var workspace: BeanWorkspace

    var body: some View {
        let p = workspace.softAp.progress
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Wi-Fi 高速快传", systemImage: "wifi")
                    .font(Typo.cardTitle)
                if p.phase == .openingSoftAp || p.phase == .connectingWebSocket {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                BeanButton(title: "取消", variant: .danger, size: .compact) {
                    workspace.cancelBatchSoftAp()
                }
            }

            Text(p.phase == .error ? (p.errorMessage ?? p.message) : p.message)
                .font(Typo.secondaryBody)
                .foregroundStyle(p.phase == .error ? Palette.danger : Palette.inkSecondary)

            if let ep = p.endpoint, (p.phase == .awaitingJoin || p.phase == .error) {
                FlowRow(spacing: 8, lineSpacing: 8) {
                    Text("热点：\(ep.ssid)")
                        .font(Typo.monoCode)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    BeanButton(title: "复制密码", systemImage: "doc.on.doc", variant: .secondary, size: .compact) {
                        copyToPasteboard(ep.password)
                        workspace.showNotice("已复制热点密码")
                    }
                    BeanButton(
                        title: p.phase == .error ? "重试传输" : "已连接热点，开始传输",
                        systemImage: p.phase == .error ? "arrow.clockwise" : nil,
                        variant: .primary,
                        size: .compact
                    ) {
                        Task { @MainActor in await workspace.runBatchSoftApTransfer(endpoint: ep) }
                    }
                }
            }

            if p.phase == .transferring {
                ProgressView(value: p.batchFraction)
                    .tint(Palette.accent)
            }
        }
        .padding(13)
        .cardSurface(radius: 13)
    }
}
