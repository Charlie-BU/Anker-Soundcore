import SwiftUI

private enum StudioContentMode: String, CaseIterable, Identifiable {
    case transcript = "逐字稿"
    case digest = "AI 纪要"
    case translation = "译文"

    var id: String { rawValue }
}

/// Editorial Recording Studio (Feishu Minutes primary + Apple on-device fallback & translation):
/// Sliding Beautiful UI mode switcher, tap-sentence-to-seek, speaker alias sheet, and symmetric pure-circle waveform player.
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

    var body: some View {
        if let rec = item {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerSection(rec)
                    studioToolbar(rec)

                    switch mode {
                    case .transcript:
                        transcriptSection(rec)
                    case .digest:
                        digestSection(rec)
                    case .translation:
                        translationSection(rec)
                    }

                    Color.clear.frame(height: 16)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 24)
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            #if os(iOS)
            .navigationTitle("录音详情")
            .navigationBarTitleDisplayMode(.inline)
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

    // MARK: - Header & Studio Toolbar

    private func headerSection(_ rec: RecordingItem) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if editingTitle {
                HStack(spacing: 8) {
                    TextField("输入录音标题", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(Typo.sectionTitle)
                        .fieldSurface()
                        .onSubmit { commitTitle(for: rec) }
                    BeanButton(title: "保存", variant: .primary) {
                        commitTitle(for: rec)
                    }
                    BeanButton(title: "取消", variant: .subtle) {
                        editingTitle = false
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(rec.title)
                        .font(Typo.heroTitle)
                        .foregroundStyle(Palette.ink)
                    Button {
                        titleDraft = rec.title
                        editingTitle = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Palette.inkTertiary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重命名录音")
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

    private func commitTitle(for rec: RecordingItem) {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard !trimmed.isEmpty, trimmed != rec.title else { return }
        workspace.store.update(rec.id, markPendingSync: true) { $0.title = trimmed }
        if workspace.store.preferences.autoCloudSync {
            Task { @MainActor in await workspace.syncEngine.syncNow() }
        }
    }

    private func studioToolbar(_ rec: RecordingItem) -> some View {
        let isTranscribing = workspace.isTranscribingIds.contains(rec.id)
        let isSummarizing = workspace.isGeneratingMinutesIds.contains(rec.id)
        let isTranslating = workspace.isTranslatingIds.contains(rec.id)
        let isPushing = workspace.isPushingFeishuIds.contains(rec.id)
        let awaitingFeishu = workspace.syncEngine.isAwaitingFeishuArtifacts(rec)
        let feishuConnected = workspace.syncEngine.feishuStatus.connected
        let speakers = SpeechTextNormalizer.uniqueSpeakers(segments: rec.transcriptSegments, text: rec.transcriptText)

        return VStack(alignment: .leading, spacing: 12) {
            FlowRow(spacing: 8, lineSpacing: 8) {
                if rec.source == .d3200 {
                    if awaitingFeishu {
                        BeanButton(
                            title: "飞书妙记生成中…",
                            systemImage: "sparkles.rectangle.stack",
                            variant: .secondary,
                            size: .compact,
                            busy: true
                        ) {
                            Task { @MainActor in await workspace.syncEngine.syncNow() }
                        }
                    } else if !feishuConnected {
                        BeanButton(
                            title: "连接飞书妙记",
                            systemImage: "sparkles.rectangle.stack",
                            variant: .primary,
                            size: .compact
                        ) {
                            workspace.selectedRecordingId = nil
                            workspace.selectedTab = .settings
                        }
                    } else if rec.feishuMinuteToken == nil {
                        BeanButton(
                            title: isPushing ? "推送飞书中…" : "推至飞书妙记",
                            systemImage: "paperplane",
                            variant: .primary,
                            size: .compact,
                            busy: isPushing
                        ) {
                            Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                        }
                        .disabled(isPushing)
                    }
                }

                BeanButton(
                    title: isTranslating ? "翻译中…" : "翻译",
                    systemImage: "character.bubble",
                    variant: .secondary,
                    size: .compact,
                    busy: isTranslating
                ) {
                    mode = .translation
                    Task { @MainActor in await workspace.translateRecording(rec.id) }
                }
                .disabled(!rec.hasTranscript || isTranslating)

                if !speakers.isEmpty {
                    BeanButton(
                        title: "说话人 (\(speakers.count))",
                        systemImage: "person.2",
                        variant: .secondary,
                        size: .compact
                    ) {
                        showingSpeakerSheet = true
                    }
                }

                let canDeleteFromBean = workspace.isRecordingDeletableFromBean(rec)
                Menu {
                    Button("复制 Markdown 完整纪要", systemImage: "doc.richtext") {
                        copyToPasteboard(RecordingStore.exportMarkdown(for: rec))
                        workspace.showNotice("已复制 Markdown 纪要")
                    }
                    Button("复制 SRT 时间轴字幕", systemImage: "captions.bubble") {
                        copyToPasteboard(RecordingStore.exportSRT(for: rec))
                        workspace.showNotice("已复制 SRT 字幕")
                    }
                    if let audioURL = workspace.store.localAudioURL(for: rec) {
                        ShareLink(item: audioURL) {
                            Label("分享音频文件", systemImage: "square.and.arrow.up")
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
                } label: {
                    menuChipLabel(
                        title: (isTranscribing || isSummarizing) ? "端侧处理中…" : "更多",
                        symbol: "ellipsis.circle",
                        busy: isTranscribing || isSummarizing
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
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
            }

            BeanSegmentedTabs(
                selection: $mode,
                segments: [
                    .init(value: .transcript, title: "逐字稿", count: rec.transcriptSegments.count),
                    .init(value: .digest, title: "AI 纪要"),
                    .init(value: .translation, title: "译文"),
                ],
                expandEqually: true
            )
        }
    }

    private func menuChipLabel(title: String, symbol: String, busy: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let h = BeanControlSize.compact.height
        return HStack(spacing: 6) {
            if busy {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: BeanControlSize.compact.iconSize, weight: .medium))
            }
            Text(title)
                .font(Typo.controlCompact)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.inkTertiary)
        }
        .foregroundStyle(Palette.ink)
        .padding(.horizontal, 13)
        .frame(minHeight: h)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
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
            .padding(.vertical, 24)
        } else if !workspace.syncEngine.feishuStatus.connected {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles.rectangle.stack",
                    title: "请连接飞书妙记",
                    hint: "连接飞书账号后，录音上云将自动生成高精度说话人分离逐字稿与结构化 AI 纪要；未连飞书时也可使用 Apple 端侧离线兜底。"
                )
                FlowRow(spacing: 10, lineSpacing: 10) {
                    BeanButton(title: "前往设置连接飞书", systemImage: "link", variant: .primary) {
                        workspace.selectedRecordingId = nil
                        workspace.selectedTab = .settings
                    }
                    BeanButton(title: "Apple 端侧离线兜底", systemImage: "waveform.badge.mic", variant: .secondary) {
                        Task { @MainActor in await workspace.transcribeRecording(rec.id) }
                    }
                }
            }
            .padding(.vertical, 24)
        } else {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "waveform.badge.mic",
                    title: "尚无逐字稿",
                    hint: "可一键推送至飞书妙记获取高精度说话人识别与 AI 纪要，或使用 Apple 端侧离线兜底转写。"
                )
                FlowRow(spacing: 10, lineSpacing: 10) {
                    if rec.source == .d3200 {
                        BeanButton(title: "推至飞书妙记生成", systemImage: "paperplane", variant: .primary) {
                            Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                        }
                    }
                    BeanButton(title: "Apple 端侧离线兜底", systemImage: "waveform.badge.mic", variant: .secondary) {
                        Task { @MainActor in await workspace.transcribeRecording(rec.id) }
                    }
                }
            }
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
            .padding(.vertical, 24)
        } else if !workspace.syncEngine.feishuStatus.connected {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles",
                    title: "请连接飞书妙记获取 AI 纪要",
                    hint: "连接飞书账号后将自动生成高质量会议总结、待办与章节；也可使用本机 Apple 端侧模型提炼兜底纪要。"
                )
                FlowRow(spacing: 10, lineSpacing: 10) {
                    BeanButton(title: "前往设置连接飞书", systemImage: "link", variant: .primary) {
                        workspace.selectedRecordingId = nil
                        workspace.selectedTab = .settings
                    }
                    if rec.hasTranscript {
                        BeanButton(title: "Apple 端侧提炼兜底", systemImage: "sparkles", variant: .secondary) {
                            Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
                        }
                    }
                }
            }
            .padding(.vertical, 24)
        } else {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles",
                    title: "尚未生成 AI 纪要",
                    hint: "可推送至飞书妙记生成完整结构化纪要，或基于现有逐字稿用 Apple 端侧模型提炼。"
                )
                FlowRow(spacing: 10, lineSpacing: 10) {
                    if rec.source == .d3200 && rec.feishuMinuteToken == nil {
                        BeanButton(title: "推至飞书妙记生成", systemImage: "paperplane", variant: .primary) {
                            Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                        }
                    }
                    if rec.hasTranscript {
                        BeanButton(title: "Apple 端侧提炼兜底", systemImage: "sparkles", variant: .secondary) {
                            Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
                        }
                    }
                }
            }
            .padding(.vertical, 24)
        }
    }

    @ViewBuilder
    private func translationSection(_ rec: RecordingItem) -> some View {
        let targetLang = workspace.store.preferences.targetLanguage
        if let translated = rec.translations[targetLang] ?? rec.translations.values.first, !translated.isEmpty {
            SettingsGroupCard("全文译文 (\(targetLang))", systemImage: "character.bubble") {
                Text(translated)
                    .font(Typo.readingBody)
                    .lineSpacing(6)
                    .textSelection(.enabled)
            }
        } else {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "character.bubble",
                    title: "暂无译文",
                    hint: "调用设备端 Apple TranslationSession 离线翻译整篇逐字稿。"
                )
                if rec.hasTranscript {
                    BeanButton(title: "翻译为 \(targetLang)", systemImage: "character.bubble", variant: .primary) {
                        Task { @MainActor in await workspace.translateRecording(rec.id, targetLanguage: targetLang) }
                    }
                }
            }
            .padding(.vertical, 24)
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
