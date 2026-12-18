import SwiftUI

struct LibraryView: View {
    @Bindable var workspace: BeanWorkspace
    @Binding var filter: LibraryFilter
    @Binding var searchText: String
    let embeddedInSplit: Bool

    @State private var pendingDeleteId: String?
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var filteredRecordings: [RecordingItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspace.store.recordings.filter { rec in
            let passFilter: Bool = {
                switch filter {
                case .all: return true
                case .bean: return rec.source == .d3200
                case .feishu: return rec.source == .feishuMinutes
                case .pendingSync: return rec.syncStatus != .synced
                case .highlighted: return rec.hasHighlights
                }
            }()
            guard passFilter else { return false }
            guard !query.isEmpty else { return true }
            return rec.title.localizedCaseInsensitiveContains(query)
                || rec.transcriptText.localizedCaseInsensitiveContains(query)
                || (rec.aiDigest?.summary.localizedCaseInsensitiveContains(query) == true)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if !embeddedInSplit {
                    beanHeroCard
                }
                if workspace.ble.isConnected && !workspace.unpulledDeviceFiles.isEmpty {
                    unpulledBanner
                }
                if workspace.softAp.progress.phase != .idle && workspace.softAp.progress.phase != .done {
                    softApProgressCard
                }

                filterPillsBar

                if filteredRecordings.isEmpty {
                    emptyLibraryState
                } else {
                    ForEach(filteredRecordings) { item in
                        recordingRow(item)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .searchable(text: $searchText, prompt: "搜索标题、逐字稿或纪要摘要")
        .refreshable {
            if workspace.ble.isConnected {
                await workspace.refreshDeviceFiles()
            }
            await workspace.syncEngine.syncNow()
        }
        #if os(iOS)
        .floatingBar(.top) {
            iosTopHeader
        }
        #endif
        .background(Palette.app.ignoresSafeArea())
    }

    #if os(iOS)
    private var iosTopHeader: some View {
        HStack(spacing: 10) {
            Text("安克录音豆")
                .font(.title3.bold())
                .padding(.leading, 6)
            Spacer()
            if workspace.syncEngine.isSyncing || workspace.isSyncingFeishu {
                ProgressView()
                    .controlSize(.small)
            }
            IconMenu(symbol: "plus", label: "快捷操作") {
                Button("扫描连接录音豆", systemImage: "dot.radiowaves.left.and.right") {
                    workspace.isShowingScanner = true
                }
                Button("同步飞书妙记", systemImage: "sparkles.rectangle.stack") {
                    Task { @MainActor in await workspace.syncFeishuMinutes() }
                }
                Button("立即同步 Railway 云端", systemImage: "icloud.and.arrow.up") {
                    Task { @MainActor in await workspace.syncEngine.syncNow() }
                }
                if workspace.store.recordings.isEmpty {
                    Divider()
                    Button("载入演示样例数据", systemImage: "wand.and.stars") {
                        ShowcaseFixtures.populate(into: workspace)
                    }
                }
            }
            .plate(interactive: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
    #endif

    // MARK: - Hero Card & Sync Banners

    private var beanHeroCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                BeanGlyph(state: workspace.glyphState, size: 70)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(workspace.ble.isConnected ? (workspace.ble.connectedDeviceName ?? "soundcore Work") : "安克 AI 录音豆")
                            .font(.headline)
                            .lineLimit(1)
                        Circle()
                            .fill(workspace.glyphState.statusColor)
                            .frame(width: 7, height: 7)
                    }
                    if workspace.ble.isConnected {
                        Text("豆 \(workspace.deviceInfo.displayBatteryPercent)%\(workspace.deviceInfo.boxBattery.map { " · 舱 \($0)%" } ?? "") · \(workspace.deviceInfo.freeStorageLabel)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(Palette.inkSecondary)
                        Text("\(workspace.authStatus.label) · 固件 \(workspace.deviceInfo.firmwareVersion.isEmpty ? "—" : workspace.deviceInfo.firmwareVersion)")
                            .font(.caption)
                            .foregroundStyle(Palette.inkTertiary)
                    } else {
                        Text(workspace.syncEngine.isPaired ? "云端已就绪 · 轻触右侧连接录音豆蓝牙" : "支持脱离飞书独立绑定 · 双端云同步")
                            .font(.footnote)
                            .foregroundStyle(Palette.inkSecondary)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    if workspace.ble.isConnected {
                        workspace.selectedTab = .device
                    } else {
                        workspace.isShowingScanner = true
                    }
                } label: {
                    Text(workspace.ble.isConnected ? "管理" : "连接")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                }
                .plate(18, interactive: true)
            }

            if workspace.ble.isConnected && workspace.authStatus == .needsBinding {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(Palette.warning)
                    Text("新固件需执行一次 0B/8B 独立绑定以解锁录音拉取")
                        .font(.caption)
                        .foregroundStyle(Palette.inkSecondary)
                    Spacer()
                    Button("立即绑定") {
                        Task { @MainActor in await workspace.performStandaloneHardwareBind() }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.accentText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Palette.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(16)
        .plate(22)
    }

    private var unpulledBanner: some View {
        let count = workspace.unpulledDeviceFiles.count
        return HStack(spacing: 10) {
            Image(systemName: "wifi.circle.fill")
                .font(.title3)
                .foregroundStyle(Palette.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("录音豆上有 \(count) 条新录音待导出")
                    .font(.subheadline.weight(.semibold))
                Text(count >= 2 ? "推荐使用 Wi-Fi 热点高速批量拉取，或单条蓝牙拉取" : "可一键通过蓝牙直接拉取并自动转写")
                    .font(.caption)
                    .foregroundStyle(Palette.inkSecondary)
            }
            Spacer(minLength: 6)
            if count == 1, let single = workspace.unpulledDeviceFiles.first {
                Button("蓝牙拉取") {
                    Task { @MainActor in await workspace.pullSingleDeviceFile(single) }
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .plate(17, interactive: true)
            } else {
                Button("Wi-Fi 快传") {
                    Task { @MainActor in await workspace.openBatchSoftAp() }
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .plate(17, interactive: true)
            }
        }
        .padding(14)
        .plate(18)
    }

    private var softApProgressCard: some View {
        let p = workspace.softAp.progress
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Wi-Fi 高速快传", systemImage: "bolt.horizontal.circle.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("取消") { workspace.softAp.cancel() }
                    .font(.caption)
                    .foregroundStyle(Palette.danger)
            }
            Text(p.message)
                .font(.footnote)
                .foregroundStyle(Palette.inkSecondary)

            if let ep = p.endpoint, p.phase == .awaitingJoin {
                HStack(spacing: 8) {
                    Text("热点：\(ep.ssid)")
                        .font(.caption.monospaced())
                    Spacer()
                    Button("复制密码") {
                        copyToPasteboard(ep.password)
                        workspace.showNotice("已复制热点密码 \(ep.password)")
                    }
                    .font(.caption.weight(.medium))
                    Button("我已连接热点，开始传输") {
                        Task { @MainActor in await workspace.runBatchSoftApTransfer(endpoint: ep) }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.accentText)
                }
            }

            if p.phase == .transferring {
                ProgressView(value: p.batchFraction)
                    .tint(Palette.accent)
            }
        }
        .padding(14)
        .plate(18)
    }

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
                        Text(item.rawValue)
                            .font(.footnote.weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? Palette.app : Palette.inkSecondary)
                            .padding(.horizontal, 13)
                            .frame(height: 32)
                            .background(active ? Palette.ink : Palette.panel, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var emptyLibraryState: some View {
        VStack(spacing: 14) {
            BlankSlate(
                symbol: "waveform.and.mic",
                title: searchText.isEmpty ? "暂无录音或飞书妙记" : "没有找到匹配的内容",
                hint: searchText.isEmpty ? "连接安克录音豆一键拉取录音，或从飞书妙记双向同步。" : "尝试更换搜索关键词或切换筛选标签。"
            )
            if searchText.isEmpty {
                HStack(spacing: 10) {
                    Button("同步飞书妙记") {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    .plate(19, interactive: true)

                    Button("预览演示样片") {
                        ShowcaseFixtures.populate(into: workspace)
                    }
                    .font(.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                }
            }
        }
        .padding(.vertical, 28)
    }

    // MARK: - Recording Row

    private func recordingRow(_ item: RecordingItem) -> some View {
        let isSelected = workspace.selectedRecordingId == item.id
        let isTranscribing = workspace.isTranscribingIds.contains(item.id) || workspace.mossQueue.jobsByRecordingId[item.id] != nil
        let previewText: String = {
            if isTranscribing {
                return workspace.mossQueue.jobsByRecordingId[item.id]?.stage ?? "正在端侧转写与生成纪要…"
            }
            if let summary = item.aiDigest?.summary, !summary.isEmpty { return summary }
            if !item.transcriptText.isEmpty { return item.displayTranscriptText.replacingOccurrences(of: "\n", with: " ") }
            return item.localAudioFilename != nil ? "音频已就绪 · 点击播放或一键转写" : "云端记录 · 点击在线回放与查看"
        }()

        return Button {
            workspace.selectedRecordingId = item.id
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(item.source.badgeTitle)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(item.source == .feishuMinutes ? Palette.feishu : Palette.accentText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            (item.source == .feishuMinutes ? Palette.feishu : Palette.accent).opacity(0.13),
                            in: Capsule()
                        )

                    Text(item.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if item.hasHighlights {
                        HStack(spacing: 2) {
                            Image(systemName: "star.fill")
                            Text("\(item.highlightsMs.count)")
                        }
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Palette.highlight)
                    }

                    Text(item.durationFormatted)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Palette.inkSecondary)
                }

                Text(previewText)
                    .font(.subheadline)
                    .foregroundStyle(Palette.inkSecondary)
                    .workingShimmer(isTranscribing)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 10) {
                    Text(Self.dateFormatter.string(from: item.recordedAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Palette.inkTertiary)

                    if item.hasDigest {
                        Label("AI 纪要", systemImage: "sparkles")
                            .font(.caption2)
                            .foregroundStyle(Palette.accentText)
                    }

                    Spacer()

                    Text(item.syncStatus.label)
                        .font(.caption2)
                        .foregroundStyle(item.syncStatus == .synced ? Palette.success : Palette.inkTertiary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected && embeddedInSplit ? Palette.raised : Palette.panel,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(isSelected && embeddedInSplit ? Palette.accent.opacity(0.45) : Palette.hairline.opacity(0.4), lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("播放 / 暂停", systemImage: "play.fill") {
                Task { @MainActor in await workspace.togglePlayback(for: item) }
            }
            Button("端侧离线转写", systemImage: "waveform.badge.mic") {
                Task { @MainActor in await workspace.transcribeRecording(item.id, overrideProvider: .apple) }
            }
            Button("生成 AI 纪要", systemImage: "sparkles") {
                Task { @MainActor in await workspace.generateMinutes(for: item.id) }
            }
            .disabled(!item.hasTranscript)
            Button("复制 Markdown 纪要", systemImage: "doc.on.doc") {
                copyToPasteboard(RecordingStore.exportMarkdown(for: item))
                workspace.showNotice("已复制 Markdown 纪要与逐字稿")
            }
            if item.source == .d3200 {
                Button("推送到飞书妙记", systemImage: "paperplane") {
                    Task { @MainActor in await workspace.pushRecordingToFeishu(item.id) }
                }
            }
            Divider()
            Button("删除录音", systemImage: "trash", role: .destructive) {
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
