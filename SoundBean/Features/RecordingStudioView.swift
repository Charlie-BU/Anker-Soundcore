import SwiftUI

private enum StudioContentMode: String, CaseIterable, Identifiable {
    case transcript = "逐字稿"
    case digest = "AI 纪要"
    case translation = "译文"

    var id: String { rawValue }
}

/// Editorial Recording Studio (Feishu Minutes primary + Apple on-device fallback & translation):
/// Single clean segmented bar, native toolbar/pure-circle overflow menu, tap-sentence-to-seek, and symmetric waveform player.
struct RecordingStudioView: View {
    @Bindable var workspace: BeanWorkspace
    let recordingId: String

    @State private var mode: StudioContentMode = .transcript
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var waveformBars: [Float] = []
    @State private var showingSpeakerSheet = false
    @State private var confirmingDeleteCloud = false
    @State private var confirmingDeleteFull = false
    @State private var confirmingOverwriteWithAppleStt = false
    @State private var confirmingOverwriteWithLocalDigest = false
    @State private var isExportingAudio = false
    @Environment(\.openURL) private var openURL
    @Environment(\.displayScale) private var scale

    private var item: RecordingItem? {
        workspace.store.recording(byId: recordingId)
    }

    private var isPlayingThis: Bool {
        workspace.playback.activeRecordingId == recordingId && workspace.playback.isPlaying
    }

    private var isLoadingThisPlayback: Bool {
        workspace.loadingPlaybackRecordingId?.caseInsensitiveCompare(recordingId) == .orderedSame
            || (workspace.playback.activeRecordingId == recordingId && workspace.playback.isBuffering)
    }

    private var currentPlayMs: Int {
        workspace.playback.activeRecordingId == recordingId ? workspace.playback.currentTimeMs : 0
    }

    private var effectiveDurationMs: Int {
        if workspace.playback.activeRecordingId == recordingId && workspace.playback.durationMs > 0 {
            return workspace.playback.durationMs
        }
        return max(1, item?.durationMs ?? 1)
    }

    private var languageOptions: [BeanSelectMenu<String>.Option] {
        LanguageOption.commonPresets.map { .init(value: $0.code, title: $0.name) }
    }

    var body: some View {
        if let rec = item {
            let speakers = SpeechTextNormalizer.uniqueSpeakers(segments: rec.transcriptSegments, text: rec.transcriptText)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerSection(rec, speakers: speakers)
                    feishuContextBanner(rec)

                    BeanSegmentedTabs(
                        selection: $mode,
                        segments: [
                            .init(value: .transcript, title: "逐字稿", count: rec.transcriptSegments.count),
                            .init(value: .digest, title: "AI 纪要"),
                            .init(value: .translation, title: "译文"),
                        ],
                        expandEqually: true
                    )

                    switch mode {
                    case .transcript:
                        transcriptSection(rec)
                    case .digest:
                        digestSection(rec)
                    case .translation:
                        translationSection(rec)
                    }

                    Color.clear.frame(height: 20)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 28)
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            #if os(iOS)
            .navigationTitle("录音详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !speakers.isEmpty {
                        Button {
                            showingSpeakerSheet = true
                        } label: {
                            Image(systemName: "person.2")
                        }
                        .accessibilityLabel("说话人 (\(speakers.count))")
                    }

                    Menu {
                        studioMoreMenuItems(rec, speakers: speakers)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多操作")
                }
            }
            #endif
            .floatingBar(.bottom) {
                scrubberDock(rec)
            }
            .background(Palette.app.ignoresSafeArea())
            .sheet(isPresented: $showingSpeakerSheet) {
                SpeakerAliasSheet(workspace: workspace, recording: rec)
                    #if os(macOS)
                    .frame(minWidth: 400, idealWidth: 440, minHeight: 320, idealHeight: 420)
                    #endif
            }
            .confirmAction(
                "使用端侧离线转写覆盖飞书妙记逐字稿？",
                isPresented: $confirmingOverwriteWithAppleStt,
                message: "Apple 端侧离线转写不支持说话人分离，执行后将覆盖当前飞书妙记逐字稿。",
                confirm: "仍然覆盖",
                destructive: true
            ) {
                Task { @MainActor in await workspace.transcribeRecording(rec.id) }
            }
            .confirmAction(
                "使用端侧模型覆盖飞书妙记 AI 纪要？",
                isPresented: $confirmingOverwriteWithLocalDigest,
                message: "当前已有飞书妙记生成的结构化纪要，确认要用本机端侧提炼结果覆盖吗？",
                confirm: "确认覆盖",
                destructive: true
            ) {
                mode = .digest
                Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
            }
            .confirmAction(
                "删除云端记录「\(rec.title)」？",
                isPresented: $confirmingDeleteCloud,
                message: "将移除云端录音及多端同步记录，录音豆机身原文件不受影响。",
                confirm: "删除云端记录",
                destructive: true
            ) {
                Task { @MainActor in await workspace.deleteRecording(id: rec.id, alsoDeleteFromBean: false) }
            }
            .confirmAction(
                "彻底删除「\(rec.title)」？",
                isPresented: $confirmingDeleteFull,
                message: "将同时删除云端记录与录音豆机身存储的原始录音文件，操作不可恢复。",
                confirm: "彻底删除",
                destructive: true
            ) {
                Task { @MainActor in await workspace.deleteRecording(id: rec.id, alsoDeleteFromBean: true) }
            }
            .task(id: rec.localAudioFilename) {
                loadWaveform(for: rec)
            }
            .task(id: rec.id) {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                workspace.syncEngine.prefetchAudioInBackground(recordingId: rec.id)
            }
        } else {
            BlankSlate(symbol: "waveform.slash", title: "该记录不存在或已被移除")
        }
    }

    // MARK: - Editorial Header & Native Overflow Menu

    private func headerSection(_ rec: RecordingItem, speakers: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if editingTitle {
                HStack(spacing: 8) {
                    TextField("输入录音标题", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(Typo.sectionTitle)
                        .fieldSurface(compact: true)
                        .onSubmit { commitTitle(for: rec) }
                    BeanButton(title: "保存", variant: .primary, size: .compact) {
                        commitTitle(for: rec)
                    }
                    BeanButton(title: "取消", variant: .subtle, size: .compact) {
                        editingTitle = false
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(rec.title)
                            .font(Typo.heroTitle)
                            .foregroundStyle(Palette.ink)
                        Button {
                            titleDraft = rec.title
                            editingTitle = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(Palette.inkTertiary)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("重命名录音")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    #if os(macOS)
                    HStack(spacing: 8) {
                        if !speakers.isEmpty {
                            BeanButton(
                                title: "说话人 · \(speakers.count)",
                                systemImage: "person.2",
                                variant: .secondary,
                                size: .compact
                            ) {
                                showingSpeakerSheet = true
                            }
                        }

                        CircleMenuButton(
                            symbol: "ellipsis",
                            label: "更多操作",
                            diameter: 32,
                            iconSize: 13.5
                        ) {
                            studioMoreMenuItems(rec, speakers: speakers)
                        }
                    }
                    #endif
                }
            }

            FlowRow(spacing: 8, lineSpacing: 6) {
                StatusBadge(
                    text: rec.source.badgeTitle,
                    tone: rec.source == .feishuMinutes ? Palette.feishu : Palette.accentText
                )

                Text(rec.recordedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(Typo.sublabel.monospacedDigit())
                    .foregroundStyle(Palette.inkSecondary)
                    .padding(.vertical, 3.5)

                Text("·")
                    .font(Typo.sublabel)
                    .foregroundStyle(Palette.inkTertiary)
                    .padding(.vertical, 3.5)

                Text(rec.syncStatus.label)
                    .font(Typo.sublabel)
                    .foregroundStyle(rec.syncStatus == .synced ? Palette.success : Palette.inkSecondary)
                    .padding(.vertical, 3.5)

                if let feishuURLStr = rec.feishuMinuteUrl, let fURL = URL(string: feishuURLStr) {
                    Button {
                        openURL(fURL)
                    } label: {
                        HStack(spacing: 3) {
                            Text("打开飞书妙记")
                            Image(systemName: "arrow.up.right")
                        }
                        .font(Typo.sublabelStrong)
                        .foregroundStyle(Palette.feishu)
                        .padding(.vertical, 3.5)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func feishuContextBanner(_ rec: RecordingItem) -> some View {
        let isTranscribing = workspace.isTranscribingIds.contains(rec.id)
        let isSummarizing = workspace.isGeneratingMinutesIds.contains(rec.id)

        if isTranscribing || isSummarizing || isExportingAudio {
            let statusCopy = isExportingAudio
                ? "正在从云端准备音频文件…"
                : (isTranscribing ? "正在使用 Apple 端侧离线引擎转写逐字稿…" : "正在使用端侧模型提炼本地 AI 纪要…")
            let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(statusCopy)
                    .font(Typo.sublabel)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .background(Palette.inset, in: shape)
            .overlay(shape.strokeBorder(Palette.hairline, lineWidth: max(0.75, 1 / scale)))
        } else if rec.source == .d3200 {
            let emptyTabAlreadyPrompts = (mode == .transcript && !rec.hasTranscript) || (mode == .digest && rec.aiDigest == nil)
            if !emptyTabAlreadyPrompts {
                let awaitingFeishu = workspace.syncEngine.isAwaitingFeishuArtifacts(rec)
                let feishuConnected = workspace.syncEngine.feishuStatus.connected
                let isPushing = workspace.isPushingFeishuIds.contains(rec.id)

                if awaitingFeishu {
                    feishuBannerBar(
                        text: "飞书妙记正在提取说话人逐字稿与 AI 纪要…",
                        spinning: true,
                        buttonTitle: "刷新",
                        buttonIcon: "arrow.clockwise",
                        variant: .secondary
                    ) {
                        Task { @MainActor in await workspace.syncEngine.syncNow() }
                    }
                } else if !feishuConnected && !rec.hasTranscript {
                    feishuBannerBar(
                        text: "连接飞书账号可自动生成说话人逐字稿与纪要",
                        buttonTitle: "去连接",
                        variant: .primary
                    ) {
                        workspace.selectedRecordingId = nil
                        workspace.selectedTab = .settings
                    }
                } else if feishuConnected && rec.feishuMinuteToken == nil {
                    feishuBannerBar(
                        text: "该录音尚未推送至飞书妙记",
                        buttonTitle: isPushing ? "推送中…" : "推至妙记",
                        buttonIcon: "paperplane",
                        variant: .primary,
                        busy: isPushing
                    ) {
                        Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                    }
                    .disabled(isPushing)
                }
            }
        }
    }

    private func feishuBannerBar(
        text: String,
        spinning: Bool = false,
        buttonTitle: String,
        buttonIcon: String? = nil,
        variant: BeanButtonVariant,
        busy: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return HStack(spacing: 10) {
            if spinning {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Palette.feishu)
            }
            Text(text)
                .font(Typo.sublabel)
                .foregroundStyle(Palette.inkSecondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            BeanButton(title: buttonTitle, systemImage: buttonIcon, variant: variant, size: .compact, busy: busy, action: action)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(Palette.inset, in: shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: max(0.75, 1 / scale)))
    }

    @ViewBuilder
    private func studioMoreMenuItems(_ rec: RecordingItem, speakers: [String]) -> some View {
        let isTranscribing = workspace.isTranscribingIds.contains(rec.id)
        let isSummarizing = workspace.isGeneratingMinutesIds.contains(rec.id)
        let canDeleteFromBean = workspace.isRecordingDeletableFromBean(rec)

        let localURL = workspace.store.localAudioURL(for: rec)
        let hasAudio = localURL != nil || rec.audioS3Key != nil

        Button("复制 Markdown 完整纪要", systemImage: "doc.richtext") {
            copyToPasteboard(RecordingStore.exportMarkdown(for: rec))
            workspace.showNotice("已复制 Markdown 纪要")
        }
        Button("复制 SRT 时间轴字幕", systemImage: "captions.bubble") {
            copyToPasteboard(RecordingStore.exportSRT(for: rec))
            workspace.showNotice("已复制 SRT 字幕")
        }
        if hasAudio {
            #if os(iOS)
            Button(isExportingAudio ? "准备音频中…" : "分享音频文件", systemImage: "square.and.arrow.up") {
                exportOrShareAudio(rec)
            }
            .disabled(isExportingAudio)
            #else
            Button(isExportingAudio ? "准备音频中…" : "导出音频文件…", systemImage: "square.and.arrow.up") {
                exportOrShareAudio(rec)
            }
            .disabled(isExportingAudio)
            if let localURL {
                Button("在访达中显示音频", systemImage: "folder") {
                    revealAudioInFinder(localURL)
                }
            }
            #endif
        }

        Divider()

        Button("重命名标题", systemImage: "pencil") {
            titleDraft = rec.title
            editingTitle = true
        }
        if !speakers.isEmpty {
            Button("管理说话人 (\(speakers.count))", systemImage: "person.2") {
                showingSpeakerSheet = true
            }
        }

        Divider()

        Button(isTranscribing ? "端侧离线转写中…" : "Apple 端侧离线兜底转写", systemImage: "waveform.badge.mic") {
            if rec.feishuMinuteToken != nil && rec.hasTranscript {
                confirmingOverwriteWithAppleStt = true
            } else {
                Task { @MainActor in await workspace.transcribeRecording(rec.id) }
            }
        }
        .disabled(isTranscribing)

        Button(isSummarizing ? "端侧纪要提炼中…" : "Apple 端侧提炼本地纪要", systemImage: "sparkles") {
            if rec.feishuMinuteToken != nil && rec.hasDigest {
                confirmingOverwriteWithLocalDigest = true
            } else {
                mode = .digest
                Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
            }
        }
        .disabled(!rec.hasTranscript || isSummarizing)

        Divider()

        Button("删除云端记录", systemImage: "trash", role: .destructive) {
            confirmingDeleteCloud = true
        }
        if rec.deviceFileId != nil {
            Button(
                canDeleteFromBean ? "彻底删除（云端 + 录音豆）" : "彻底删除（需连接录音豆）",
                systemImage: "trash.slash",
                role: .destructive
            ) {
                confirmingDeleteFull = true
            }
            .disabled(!canDeleteFromBean)
        }
    }

    private func exportOrShareAudio(_ rec: RecordingItem) {
        if let localURL = workspace.store.localAudioURL(for: rec) {
            do {
                try shareOrExportAudioFile(localURL, suggestedTitle: rec.title)
            } catch {
                workspace.showError(error.localizedDescription)
            }
            return
        }
        isExportingAudio = true
        Task { @MainActor in
            defer { isExportingAudio = false }
            do {
                let resolved = try await workspace.syncEngine.resolveAudioForPlayback(recordingId: rec.id, requireLocalFile: true)
                guard let localURL = resolved.localURL else {
                    workspace.showError("未能获取可导出的本地音频文件")
                    return
                }
                try shareOrExportAudioFile(localURL, suggestedTitle: rec.title)
            } catch {
                workspace.showError(error.localizedDescription)
            }
        }
    }

    private func commitTitle(for rec: RecordingItem) {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard !trimmed.isEmpty, trimmed != rec.title else { return }
        workspace.store.update(rec.id, markPendingSync: true) { $0.title = trimmed }
        if workspace.store.preferences.autoCloudSync {
            Task { @MainActor in await workspace.syncEngine.syncNow() }
        }
    }

    // MARK: - Content Sections

    @ViewBuilder
    private func transcriptSection(_ rec: RecordingItem) -> some View {
        if !rec.highlightsMs.isEmpty {
            FlowRow(spacing: 7, lineSpacing: 7) {
                ForEach(rec.highlightsMs, id: \.self) { pinMs in
                    Button {
                        workspace.requestSeekAndPlay(for: rec, targetMs: pinMs)
                    } label: {
                        HStack(spacing: 4.5) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11))
                            Text(RecordingItem.formatTimestamp(ms: pinMs))
                                .monospacedDigit()
                        }
                        .font(Typo.sublabelStrong)
                        .foregroundStyle(Palette.highlight)
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(Palette.highlight.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(TactilePressStyle())
                }
            }
        }

        if !rec.transcriptSegments.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rec.transcriptSegments.enumerated()), id: \.element.id) { index, seg in
                    let isActiveSeg = workspace.playback.activeRecordingId == rec.id
                        && currentPlayMs >= seg.startMs && currentPlayMs < max(seg.startMs + 600, seg.endMs)
                    Button {
                        workspace.requestSeekAndPlay(for: rec, targetMs: seg.startMs)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text(RecordingItem.formatTimestamp(ms: seg.startMs))
                                .font(Typo.sublabel.monospacedDigit())
                                .foregroundStyle(isActiveSeg ? Palette.accentText : Palette.inkTertiary)
                                .frame(width: 52, alignment: .leading)

                            VStack(alignment: .leading, spacing: 5) {
                                if let spk = rec.displaySpeaker(for: seg.speaker) {
                                    Text(spk)
                                        .font(Typo.controlCompactStrong)
                                        .foregroundStyle(Palette.speakerColor(for: spk))
                                }
                                Text(seg.text)
                                    .font(Typo.readingBody)
                                    .foregroundStyle(Palette.ink)
                                    .multilineTextAlignment(.leading)
                                    .lineSpacing(5.5)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .background(isActiveSeg ? Palette.accent.opacity(0.08) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < rec.transcriptSegments.count - 1 {
                        Rectangle()
                            .fill(Palette.hairlineSoft)
                            .frame(height: 1)
                            .padding(.leading, 84)
                    }
                }
            }
            .cardSurface(radius: 14)
        } else if !rec.transcriptText.isEmpty {
            Text(rec.displayTranscriptText)
                .font(Typo.readingBody)
                .lineSpacing(6.5)
                .textSelection(.enabled)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface(radius: 14)
        } else if workspace.syncEngine.isAwaitingFeishuArtifacts(rec) {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles.rectangle.stack",
                    title: "飞书妙记生成中…",
                    hint: "音频已推送至飞书妙记，正在后台提取说话人分离逐字稿与 AI 纪要，完成后自动同步至双端。"
                )
                BeanButton(title: "立即刷新结果", systemImage: "arrow.triangle.2.circlepath", variant: .secondary) {
                    Task { @MainActor in await workspace.syncEngine.syncNow() }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else if !workspace.syncEngine.feishuStatus.connected {
            let isTranscribing = workspace.isTranscribingIds.contains(rec.id)
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles.rectangle.stack",
                    title: "请连接飞书妙记",
                    hint: "连接飞书账号后，录音上云将自动生成说话人分离逐字稿与 AI 纪要；未连飞书时也可使用端侧离线兜底。"
                )
                HStack(spacing: 10) {
                    BeanButton(title: "连接飞书", systemImage: "link", variant: .primary, fullWidth: true) {
                        workspace.selectedRecordingId = nil
                        workspace.selectedTab = .settings
                    }
                    BeanButton(
                        title: isTranscribing ? "转写中…" : "端侧离线转写",
                        systemImage: "waveform.badge.mic",
                        variant: .secondary,
                        busy: isTranscribing,
                        fullWidth: true
                    ) {
                        Task { @MainActor in await workspace.transcribeRecording(rec.id) }
                    }
                    .disabled(isTranscribing)
                }
                .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            let isTranscribing = workspace.isTranscribingIds.contains(rec.id)
            let isPushing = workspace.isPushingFeishuIds.contains(rec.id)
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "waveform.badge.mic",
                    title: "尚无逐字稿",
                    hint: "可一键推送至飞书妙记获取说话人识别与 AI 纪要，或使用本机端侧离线转写。"
                )
                HStack(spacing: 10) {
                    if rec.source == .d3200 {
                        BeanButton(
                            title: isPushing ? "推送中…" : "推至飞书妙记",
                            systemImage: "paperplane",
                            variant: .primary,
                            busy: isPushing,
                            fullWidth: true
                        ) {
                            Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                        }
                        .disabled(isPushing)
                    }
                    BeanButton(
                        title: isTranscribing ? "转写中…" : "端侧离线转写",
                        systemImage: "waveform.badge.mic",
                        variant: .secondary,
                        busy: isTranscribing,
                        fullWidth: rec.source == .d3200
                    ) {
                        Task { @MainActor in await workspace.transcribeRecording(rec.id) }
                    }
                    .disabled(isTranscribing)
                }
                .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    @ViewBuilder
    private func digestSection(_ rec: RecordingItem) -> some View {
        if let digest = rec.aiDigest {
            VStack(alignment: .leading, spacing: 14) {
                if !digest.summary.isEmpty {
                    SettingsGroupCard("核心结论摘要", systemImage: "sparkles") {
                        Text(digest.summary)
                            .font(Typo.readingBody)
                            .lineSpacing(6)
                            .textSelection(.enabled)
                    }
                }

                if !digest.todos.isEmpty {
                    SettingsGroupCard("待办事项", systemImage: "checklist") {
                        VStack(alignment: .leading, spacing: 11) {
                            ForEach(digest.todos, id: \.self) { todo in
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Image(systemName: "circle")
                                        .font(Typo.sublabel)
                                        .foregroundStyle(Palette.accentText)
                                    Text(todo)
                                        .font(Typo.readingBody)
                                        .foregroundStyle(Palette.ink)
                                        .lineSpacing(4)
                                }
                            }
                        }
                    }
                }

                if !digest.chapters.isEmpty {
                    SettingsGroupCard("章节提纲", systemImage: "list.bullet.indent") {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(digest.chapters) { ch in
                                Button {
                                    if let ms = ch.startMs {
                                        workspace.requestSeekAndPlay(for: rec, targetMs: ms)
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 8) {
                                            if let ms = ch.startMs {
                                                Text(RecordingItem.formatTimestamp(ms: ms))
                                                    .font(Typo.badgeStrong.monospacedDigit())
                                                    .foregroundStyle(Palette.accentText)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2.5)
                                                    .background(Palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 5.5))
                                            }
                                            Text(ch.title)
                                                .font(Typo.rowTitle)
                                                .foregroundStyle(Palette.ink)
                                        }
                                        if let sub = ch.summary, !sub.isEmpty {
                                            Text(sub)
                                                .font(Typo.secondaryBody)
                                                .foregroundStyle(Palette.inkSecondary)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        } else if workspace.syncEngine.isAwaitingFeishuArtifacts(rec) {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles.rectangle.stack",
                    title: "飞书妙记 AI 纪要生成中…",
                    hint: "飞书妙记正在提炼核心摘要、待办清单与章节提纲，完成后将自动同步。"
                )
                BeanButton(title: "立即刷新结果", systemImage: "arrow.triangle.2.circlepath", variant: .secondary) {
                    Task { @MainActor in await workspace.syncEngine.syncNow() }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else if !workspace.syncEngine.feishuStatus.connected {
            let isSummarizing = workspace.isGeneratingMinutesIds.contains(rec.id)
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles",
                    title: "请连接飞书妙记获取 AI 纪要",
                    hint: "连接飞书账号后将自动生成结构化会议总结、待办与章节；也可使用本机端侧模型提炼兜底纪要。"
                )
                HStack(spacing: 10) {
                    BeanButton(title: "连接飞书", systemImage: "link", variant: .primary, fullWidth: rec.hasTranscript) {
                        workspace.selectedRecordingId = nil
                        workspace.selectedTab = .settings
                    }
                    if rec.hasTranscript {
                        BeanButton(
                            title: isSummarizing ? "提炼中…" : "端侧提炼兜底",
                            systemImage: "sparkles",
                            variant: .secondary,
                            busy: isSummarizing,
                            fullWidth: true
                        ) {
                            Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
                        }
                        .disabled(isSummarizing)
                    }
                }
                .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            let canPush = rec.source == .d3200 && rec.feishuMinuteToken == nil
            let isPushing = workspace.isPushingFeishuIds.contains(rec.id)
            let isSummarizing = workspace.isGeneratingMinutesIds.contains(rec.id)
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles",
                    title: "尚未生成 AI 纪要",
                    hint: "可推送至飞书妙记生成完整结构化纪要，或基于现有逐字稿用本机端侧模型提炼。"
                )
                HStack(spacing: 10) {
                    if canPush {
                        BeanButton(
                            title: isPushing ? "推送中…" : "推至飞书妙记",
                            systemImage: "paperplane",
                            variant: .primary,
                            busy: isPushing,
                            fullWidth: rec.hasTranscript
                        ) {
                            Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                        }
                        .disabled(isPushing)
                    }
                    if rec.hasTranscript {
                        BeanButton(
                            title: isSummarizing ? "提炼中…" : "端侧提炼兜底",
                            systemImage: "sparkles",
                            variant: .secondary,
                            busy: isSummarizing,
                            fullWidth: canPush
                        ) {
                            Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
                        }
                        .disabled(isSummarizing)
                    }
                }
                .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    @ViewBuilder
    private func translationSection(_ rec: RecordingItem) -> some View {
        let targetLang = workspace.store.preferences.targetLanguage
        let isTranslating = workspace.isTranslatingIds.contains(rec.id)
        let exactTranslation = rec.translations[targetLang]
        let displayedPair: (lang: String, text: String)? = {
            if let exact = exactTranslation, !exact.isEmpty {
                return (targetLang, exact)
            }
            if let fallback = rec.translations.first(where: { !$0.value.isEmpty }) {
                return (fallback.key, fallback.value)
            }
            return nil
        }()

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("译至")
                    .font(Typo.sublabelStrong)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()

                BeanSelectMenu(
                    label: "译文目标语言",
                    selection: $workspace.store.preferences.targetLanguage,
                    options: languageOptions
                )

                Spacer(minLength: 6)

                BeanButton(
                    title: isTranslating ? "翻译中…" : (exactTranslation?.isEmpty == false ? "重新翻译" : "开始翻译"),
                    systemImage: "character.bubble",
                    variant: exactTranslation?.isEmpty == false ? .secondary : .primary,
                    size: .compact,
                    busy: isTranslating
                ) {
                    Task { @MainActor in await workspace.translateRecording(rec.id, targetLanguage: targetLang) }
                }
                .disabled(!rec.hasTranscript || isTranslating)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .cardSurface(radius: 13)

            if let pair = displayedPair {
                let langTitle = LanguageOption.commonPresets.first(where: { $0.code == pair.lang })?.name ?? pair.lang
                SettingsGroupCard("全文译文 · \(langTitle)", systemImage: "character.bubble") {
                    Text(pair.text)
                        .font(Typo.readingBody)
                        .lineSpacing(6)
                        .textSelection(.enabled)
                }
            } else {
                BlankSlate(
                    symbol: "character.bubble",
                    title: rec.hasTranscript ? "暂无译文" : "请先获取逐字稿",
                    hint: rec.hasTranscript
                        ? "选择上方目标语种并点击「开始翻译」，由本机离线翻译整篇逐字稿。"
                        : "逐字稿同步完成后即可一键离线翻译为任意目标语言。"
                )
                .padding(.vertical, 20)
            }
        }
    }

    // MARK: - Symmetric Waveform & Pure-Circle Audio Player Dock

    private func scrubberDock(_ rec: RecordingItem) -> some View {
        let fraction = workspace.playback.activeRecordingId == rec.id ? workspace.playback.progressFraction : 0
        let bars = waveformBars.isEmpty ? Self.syntheticBars(seed: rec.id) : waveformBars

        return VStack(spacing: 8) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    HStack(alignment: .center, spacing: 2.5) {
                        ForEach(Array(bars.enumerated()), id: \.offset) { idx, amp in
                            let barFrac = Double(idx) / Double(max(1, bars.count - 1))
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(barFrac <= fraction ? Palette.ink : Palette.inkTertiary.opacity(0.28))
                                .frame(height: max(4, CGFloat(amp) * 26))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    ForEach(rec.highlightsMs, id: \.self) { pinMs in
                        let pinX = min(width - 6, max(6, width * CGFloat(Double(pinMs) / Double(effectiveDurationMs))))
                        Image(systemName: "star.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Palette.highlight)
                            .position(x: pinX, y: 5)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = min(1.0, max(0.0, value.location.x / width))
                            let targetMs = Int(ratio * Double(effectiveDurationMs))
                            if workspace.playback.activeRecordingId == rec.id {
                                workspace.playback.seek(toMs: targetMs)
                            }
                        }
                        .onEnded { value in
                            let ratio = min(1.0, max(0.0, value.location.x / width))
                            let targetMs = Int(ratio * Double(effectiveDurationMs))
                            workspace.requestSeekAndPlay(for: rec, targetMs: targetMs, autoStart: false)
                        }
                )
            }
            .frame(height: 30)

            HStack {
                Text(RecordingItem.formatTimestamp(ms: currentPlayMs))
                Spacer()
                Text(RecordingItem.formatTimestamp(ms: effectiveDurationMs))
            }
            .font(Typo.badge.monospacedDigit())
            .foregroundStyle(Palette.inkTertiary)

            HStack(spacing: 16) {
                Button {
                    workspace.playback.cycleRate()
                } label: {
                    Text(String(format: "%.2gx", workspace.playback.rate))
                        .font(Typo.sublabelStrong.monospacedDigit())
                        .foregroundStyle(Palette.ink)
                        .frame(width: 52, height: 32)
                        .background(Palette.canvas, in: Capsule())
                        .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: max(0.75, 1 / scale)))
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityLabel("切换播放倍速")

                Spacer(minLength: 4)

                CircleIconButton(symbol: "gobackward.15", label: "后退 15 秒", diameter: 38, iconSize: 16) {
                    skipInStudio(rec: rec, deltaMs: -15_000)
                }

                CircleIconButton(
                    symbol: isPlayingThis ? "pause.fill" : "play.fill",
                    label: isLoadingThisPlayback ? "正在缓冲（点击取消）" : (isPlayingThis ? "暂停" : "播放"),
                    diameter: 48,
                    iconSize: 18,
                    prominent: true,
                    busy: isLoadingThisPlayback
                ) {
                    workspace.requestTogglePlayback(for: rec)
                }

                CircleIconButton(symbol: "goforward.15", label: "前进 15 秒", diameter: 38, iconSize: 16) {
                    skipInStudio(rec: rec, deltaMs: 15_000)
                }

                Spacer(minLength: 4)

                CircleIconButton(
                    symbol: "star.fill",
                    label: "在当前位置标记重点",
                    diameter: 38,
                    iconSize: 14,
                    tint: Palette.highlight
                ) {
                    workspace.markPlaybackHighlight(for: rec.id)
                }
                .frame(width: 52, alignment: .trailing)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .cardSurface(radius: 18, selected: true)
        .frame(maxWidth: 720)
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func skipInStudio(rec: RecordingItem, deltaMs: Int) {
        if workspace.playback.activeRecordingId?.caseInsensitiveCompare(rec.id) == .orderedSame {
            workspace.playback.skip(deltaMs: deltaMs)
        } else {
            workspace.requestSeekAndPlay(for: rec, targetMs: max(0, deltaMs), autoStart: true)
        }
    }

    private func loadWaveform(for rec: RecordingItem) {
        guard let url = workspace.store.localAudioURL(for: rec) else {
            waveformBars = []
            return
        }
        Task.detached(priority: .utility) {
            let analyzed = WaveformAnalyzer.analyze(url: url, bucketCount: 68)
            await MainActor.run {
                waveformBars = analyzed
            }
        }
    }

    private static func syntheticBars(seed: String) -> [Float] {
        var h: UInt64 = 1469598103934665603
        for b in seed.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return (0..<68).map { i in
            h = h &* 6364136223846793005 &+ 1
            let wave = Float((h >> 33) & 0xFF) / 255.0
            let env = 0.25 + 0.70 * abs(sin(Float(i) * 0.19))
            return min(1.0, max(0.14, wave * env))
        }
    }
}

private struct SpeakerAliasSheet: View {
    @Bindable var workspace: BeanWorkspace
    let recording: RecordingItem
    @State private var drafts: [String: String] = [:]
    @Environment(\.dismiss) private var dismiss

    private var speakers: [String] {
        SpeechTextNormalizer.uniqueSpeakers(segments: recording.transcriptSegments, text: recording.transcriptText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetTitle("重命名说话人") {
                BeanButton(title: "保存", variant: .primary, size: .compact) {
                    saveAliases()
                    dismiss()
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(speakers, id: \.self) { spk in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(spk)
                                .font(Typo.sublabelStrong)
                                .foregroundStyle(Palette.speakerColor(for: spk))
                            TextField("输入真实姓名", text: Binding(
                                get: { drafts[spk] ?? recording.speakerAliases[spk] ?? "" },
                                set: { drafts[spk] = $0 }
                            ))
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface()
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 6)
                .padding(.bottom, 18)
            }
        }
        .sheetSurface()
        .onAppear {
            drafts = recording.speakerAliases
        }
    }

    private func saveAliases() {
        workspace.store.update(recording.id, markPendingSync: true) { rec in
            for (k, v) in drafts {
                let clean = v.trimmingCharacters(in: .whitespacesAndNewlines)
                rec.speakerAliases[k] = clean
            }
        }
        if workspace.store.preferences.autoCloudSync {
            Task { @MainActor in await workspace.syncEngine.syncNow() }
        }
    }
}
