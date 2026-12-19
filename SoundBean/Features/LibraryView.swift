import SwiftUI

struct LibraryView: View {
    @Bindable var workspace: BeanWorkspace
    @Binding var filter: LibraryFilter
    @Binding var searchText: String
    let embeddedInSplit: Bool

    @State private var pendingDeleteCloudId: String?
    @State private var pendingDeleteFullId: String?
    @State private var pendingDeleteBeanFileId: UInt32?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.displayScale) private var scale

    private var filteredBeanFiles: [OfflineFileEntry] {
        guard filter == .all || filter == .onBean else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = workspace.unpulledDeviceFiles
        guard !query.isEmpty else { return list }
        return list.filter { entry in
            entry.defaultTitle.localizedCaseInsensitiveContains(query)
                || "\(entry.fileId)".localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredRecordings: [RecordingItem] {
        guard filter == .all || filter == .inCloud else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspace.store.recordings.filter { rec in
            if filter == .all && workspace.isRepresentedByUnpulledBeanFile(rec) {
                return false
            }
            if filter == .inCloud && rec.syncStatus != .synced {
                return false
            }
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

    private var totalFilteredCount: Int {
        filteredBeanFiles.count + filteredRecordings.count
    }

    var body: some View {
        VStack(spacing: 0) {
            if embeddedInSplit {
                macListHeader
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 11) {
                    if !embeddedInSplit {
                        beanHeroCard
                        searchFieldBar
                        filterTabsBar
                    }

                    if workspace.ble.isConnected && !workspace.unpulledDeviceFiles.isEmpty {
                        unpulledBanner
                    }
                    if workspace.softAp.progress.phase != .idle && workspace.softAp.progress.phase != .done {
                        SoftApProgressCard(workspace: workspace)
                    }

                    if filteredBeanFiles.isEmpty && filteredRecordings.isEmpty {
                        emptyLibraryState
                    } else {
                        ForEach(filteredBeanFiles) { entry in
                            beanOnlyRow(entry)
                        }
                        ForEach(filteredRecordings) { item in
                            recordingRow(item)
                        }
                    }
                }
                .padding(.horizontal, embeddedInSplit ? 12 : 16)
                .padding(.top, embeddedInSplit ? 10 : 8)
                .padding(.bottom, embeddedInSplit ? 24 : 32)
            }
            .refreshable {
                if workspace.ble.isConnected {
                    await workspace.refreshDeviceFiles()
                }
                await workspace.syncEngine.syncNow()
            }
        }
        #if os(iOS)
        .navigationTitle("录音库")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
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
                }
                .accessibilityLabel("快捷操作")
            }
        }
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
                Text("\(totalFilteredCount)")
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
                        Text(
                            workspace.isRecordingOnBean
                                ? "机身正在录音中 · 结束后自动同步上云"
                                : "豆 \(workspace.deviceInfo.displayBatteryPercent)%\(workspace.deviceInfo.boxBattery.map { " · 舱 \($0)%" } ?? "") · \(workspace.deviceInfo.freeStorageLabel)"
                        )
                        .font(Typo.sublabel.monospacedDigit())
                        .foregroundStyle(workspace.isRecordingOnBean ? Palette.recording : Palette.inkSecondary)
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
                HStack(spacing: 6) {
                    if workspace.ble.isConnected {
                        BeanButton(title: "断开", variant: .subtle, size: .compact) {
                            workspace.disconnectFromUser()
                        }
                    } else {
                        BeanButton(
                            title: workspace.isSoftApSessionActive ? "硬件" : "连接",
                            variant: workspace.isSoftApSessionActive ? .secondary : .primary,
                            size: .compact
                        ) {
                            if workspace.isSoftApSessionActive {
                                workspace.selectedTab = .device
                            } else {
                                workspace.isShowingScanner = true
                            }
                        }
                    }
                }
            }

            // Only shown when firmware genuinely rejected a command with 0xFF (`authStatus == .needsBinding`).
            if workspace.ble.isConnected && workspace.authStatus == .needsBinding {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.warning)
                    Text("该录音豆固件要求完成一次绑定确认，发起后轻按机身按键即可解锁导出")
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    BeanButton(title: "前往绑定", variant: .primary, size: .compact) {
                        workspace.selectedTab = .device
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
        let syncing = workspace.isSyncingAnyBeanFile
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                unpulledBannerSummary(count: count, syncing: syncing)
                Spacer(minLength: 8)
                BeanButton(title: "改用 Wi-Fi 快传", systemImage: "wifi", variant: .primary, size: .compact) {
                    Task { @MainActor in await workspace.switchRemainingToWifiFastTransfer() }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                unpulledBannerSummary(count: count, syncing: syncing)
                BeanButton(title: "剩余改为 Wi-Fi 快传", systemImage: "wifi", variant: .primary, size: .compact, fullWidth: true) {
                    Task { @MainActor in await workspace.switchRemainingToWifiFastTransfer() }
                }
            }
        }
        .padding(14)
        .cardSurface(radius: 14)
    }

    private func unpulledBannerSummary(count: Int, syncing: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: syncing ? "arrow.triangle.2.circlepath.circle.fill" : "dot.radiowaves.left.and.right")
                .font(.system(size: 20))
                .foregroundStyle(Palette.accentText)
            VStack(alignment: .leading, spacing: 3) {
                Text(syncing ? "蓝牙自动同步中（剩余 \(count) 条）" : "录音豆有 \(count) 条录音待同步上云")
                    .font(Typo.cardTitle)
                    .fixedSize(horizontal: false, vertical: true)
                Text("大文件可随时切换 Wi-Fi 快传，中断后自动保留断点续传")
                    .font(Typo.sublabel)
                    .foregroundStyle(Palette.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var filterTabsBar: some View {
        let syncedCount = workspace.store.recordings.filter { $0.syncStatus == .synced }.count
        return BeanSegmentedTabs(
            selection: $filter,
            segments: [
                .init(value: .all, title: "全部", count: workspace.deduplicatedAllLibraryCount),
                .init(value: .onBean, title: "仅在录音豆", count: workspace.unpulledDeviceFiles.count),
                .init(value: .inCloud, title: "已上云", count: syncedCount),
            ],
            expandEqually: true
        )
    }

    private func beanOnlyRow(_ entry: OfflineFileEntry) -> some View {
        let state = workspace.fileSyncState(for: entry)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.defaultTitle)
                    .font(Typo.cardTitle)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(RecordingItem.formatTimestamp(ms: entry.durationMs))
                    .font(Typo.sublabel.monospacedDigit())
                    .foregroundStyle(Palette.inkSecondary)
            }

            switch state {
            case .transferring(let progress, let received, let expected):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress)
                        .tint(Palette.accent)
                    HStack(spacing: 8) {
                        Text("正在同步上云 \(Int((progress * 100).rounded()))%（\(received / 1024) / \(max(1, expected / 1024)) KB）")
                            .font(Typo.badge.monospacedDigit())
                            .foregroundStyle(Palette.accentText)
                        Spacer()
                        BeanButton(title: "中止", variant: .danger, size: .compact) {
                            workspace.pauseOrAbortFileSync(entry.fileId)
                        }
                    }
                }
            case .queued(let position):
                HStack(spacing: 8) {
                    StatusBadge(text: "排队同步 #\(position)", tone: Palette.accentText, dot: true)
                    Text(entry.sizeLabel)
                        .font(Typo.badge.monospacedDigit())
                        .foregroundStyle(Palette.inkTertiary)
                    Spacer()
                    BeanButton(title: "中止", variant: .subtle, size: .compact) {
                        workspace.pauseOrAbortFileSync(entry.fileId)
                    }
                }
            case .paused(let received, let expected):
                let pct = expected > 0 ? Int((Double(received) / Double(expected) * 100).rounded()) : 0
                HStack(spacing: 8) {
                    StatusBadge(text: "已暂停 · 断点 \(pct)%", tone: Palette.warning, dot: true)
                    Text(entry.sizeLabel)
                        .font(Typo.badge.monospacedDigit())
                        .foregroundStyle(Palette.inkTertiary)
                    Spacer()
                    BeanButton(title: "续传", systemImage: "play.fill", variant: .secondary, size: .compact) {
                        workspace.enqueueBleSync(entry)
                    }
                }
            default:
                HStack(spacing: 8) {
                    StatusBadge(text: "仅在录音豆", tone: Palette.warning, dot: true)
                    Text("\(entry.sizeLabel) · ID \(entry.fileId)")
                        .font(Typo.badge.monospacedDigit())
                        .foregroundStyle(Palette.inkTertiary)
                        .lineLimit(1)
                    Spacer()
                    BeanButton(title: "同步上云", variant: .secondary, size: .compact) {
                        workspace.enqueueBleSync(entry)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 14)
        .contextMenu {
            Button("蓝牙同步上云", systemImage: "icloud.and.arrow.up") {
                workspace.enqueueBleSync(entry)
            }
            Button("改用 Wi-Fi 快传", systemImage: "wifi") {
                Task { @MainActor in await workspace.switchRemainingToWifiFastTransfer() }
            }
            Divider()
            Button("从录音豆删除", systemImage: "trash", role: .destructive) {
                pendingDeleteBeanFileId = entry.fileId
            }
        }
        .confirmAction(
            "从录音豆删除「\(entry.defaultTitle)」？",
            isPresented: $pendingDeleteBeanFileId.presenting(entry.fileId),
            message: "该录音尚未同步到云端，从录音豆机身删除后将无法恢复。",
            confirm: "从录音豆删除",
            destructive: true
        ) {
            Task { @MainActor in await workspace.deleteDeviceFile(entry.fileId) }
        }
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
        let isFeishuProcessing = workspace.syncEngine.isAwaitingFeishuArtifacts(item) && !item.hasTranscript
        let isTranscribing = workspace.isTranscribingIds.contains(item.id) || isFeishuProcessing
        let previewText: String = {
            if isFeishuProcessing {
                return "飞书妙记生成中：正在后台提取说话人逐字稿与 AI 纪要…"
            }
            if isTranscribing {
                return "正在使用端侧离线引擎转写并提炼纪要…"
            }
            if let summary = item.aiDigest?.summary, !summary.isEmpty { return summary }
            if !item.transcriptText.isEmpty { return item.displayTranscriptText.replacingOccurrences(of: "\n", with: " ") }
            let storagePrefix = item.syncStatus == .synced ? "音频已上云" : "音频待同步上云"
            if !workspace.syncEngine.feishuStatus.connected {
                return "\(storagePrefix) · 请在设置中连接飞书妙记以生成说话人逐字稿与 AI 纪要"
            }
            return "\(storagePrefix) · 点击播放或推至飞书妙记生成纪要"
        }()
        let canDeleteFromBean = workspace.isRecordingDeletableFromBean(item)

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
                if workspace.selectedRecordingId?.caseInsensitiveCompare(item.id) != .orderedSame {
                    workspace.selectedRecordingId = item.id
                }
                workspace.requestTogglePlayback(for: item)
            }
            if item.source == .d3200 {
                Button(
                    workspace.syncEngine.feishuStatus.connected ? "推送到飞书妙记" : "连接飞书妙记（前往设置）",
                    systemImage: "sparkles.rectangle.stack"
                ) {
                    Task { @MainActor in await workspace.pushRecordingToFeishu(item.id) }
                }
            }
            Button("复制 Markdown 纪要", systemImage: "doc.on.doc") {
                copyToPasteboard(RecordingStore.exportMarkdown(for: item))
                workspace.showNotice("已复制 Markdown 纪要")
            }
            Button("Apple 端侧离线兜底转写", systemImage: "waveform.badge.mic") {
                Task { @MainActor in await workspace.transcribeRecording(item.id) }
            }
            .disabled(item.feishuMinuteToken != nil && item.hasTranscript)
            Divider()
            Button("删除云端记录", systemImage: "trash", role: .destructive) {
                pendingDeleteCloudId = item.id
            }
            if item.deviceFileId != nil {
                Button(
                    canDeleteFromBean ? "彻底删除（云端 + 录音豆）" : "彻底删除（需连接录音豆）",
                    systemImage: "trash.slash",
                    role: .destructive
                ) {
                    pendingDeleteFullId = item.id
                }
                .disabled(!canDeleteFromBean)
            }
        }
        .confirmAction(
            "删除云端记录「\(item.title)」？",
            isPresented: $pendingDeleteCloudId.presenting(item.id),
            message: "将移除云端录音及多端同步记录，录音豆机身原文件不受影响。",
            confirm: "删除云端记录",
            destructive: true
        ) {
            Task { @MainActor in await workspace.deleteRecording(id: item.id, alsoDeleteFromBean: false) }
        }
        .confirmAction(
            "彻底删除「\(item.title)」？",
            isPresented: $pendingDeleteFullId.presenting(item.id),
            message: "将同时删除云端记录与录音豆机身存储的原始录音文件，操作不可恢复。",
            confirm: "彻底删除",
            destructive: true
        ) {
            Task { @MainActor in await workspace.deleteRecording(id: item.id, alsoDeleteFromBean: true) }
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
