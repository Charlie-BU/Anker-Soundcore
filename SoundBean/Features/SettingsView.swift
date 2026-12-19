import SwiftUI

struct SettingsView: View {
    @Bindable var workspace: BeanWorkspace

    // Cloud Pairing State
    @State private var endpointInput = KeychainStore.defaultRailwayEndpoint
    @State private var pairCodeOrURLInput = ""
    @State private var generatedInvite: PairingInvite?
    @State private var activeSessions: [ActiveClientSession] = []
    @State private var isLoadingInvite = false
    @State private var isRefreshingSessions = false
    @State private var confirmingSignOut = false
    @State private var pendingRevokeClient: ActiveClientSession?

    // Feishu Integration State
    @State private var feishuAppId = ""
    @State private var feishuAppSecret = ""
    @State private var feishuAccessTokenInput = ""
    @State private var feishuMinuteUrlInput = ""
    @State private var showingFeishuConfig = false
    @State private var confirmingDisconnectFeishu = false

    // Apple On-Device Translation & Fallback Speech State
    @State private var showingAppleFallback = false
    @State private var appleCaps = AppleSpeechCapabilities()
    @State private var isDownloadingAssets = false
    @State private var confirmingClearCache = false

    @Environment(\.openURL) private var openURL

    private var languageOptions: [BeanSelectMenu<String>.Option] {
        LanguageOption.commonPresets.map { .init(value: $0.code, title: $0.name) }
    }

    private func friendlySessionName(_ client: ActiveClientSession) -> String {
        HostNameHelper.friendlyDisplayName(client.deviceName, fallback: client.platform == "macos" ? "Mac" : "iPhone")
    }

    var body: some View {
        let revokeTarget = pendingRevokeClient
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                railwayCloudCard
                feishuMinutesCard
                automationPreferencesCard
                translationAndFallbackCard
                storageCacheCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 48)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        #if os(iOS)
        .navigationTitle("连接与设置")
        .navigationBarTitleDisplayMode(.large)
        #endif
        .background(Palette.app.ignoresSafeArea())
        .confirmAction(
            "退出本机云端配对？",
            isPresented: $confirmingSignOut,
            message: "本机已缓存的录音仍会保留在本地，可随时重新扫码连接。",
            confirm: "退出配对",
            destructive: true
        ) {
            generatedInvite = nil
            activeSessions = []
            workspace.syncEngine.signOut()
            workspace.showNotice("已退出本机云端配对")
        }
        .confirmAction(
            "移除设备「\(revokeTarget.map { friendlySessionName($0) } ?? "该设备")」？",
            isPresented: Binding(
                get: { pendingRevokeClient != nil },
                set: { if !$0 { pendingRevokeClient = nil } }
            ),
            message: "移除后该设备将断开云端同步，需重新扫码配对才能访问工作区。",
            confirm: "移除设备",
            destructive: true
        ) {
            guard let target = revokeTarget ?? pendingRevokeClient,
                  let session = workspace.syncEngine.session else { return }
            pendingRevokeClient = nil
            Task { @MainActor in
                do {
                    try await CloudPairing.revokeSession(id: target.id, session: session)
                    activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
                    workspace.showNotice("已移除设备「\(friendlySessionName(target))」")
                } catch {
                    workspace.showError(error.localizedDescription)
                }
            }
        }
        .confirmAction(
            "断开飞书账号连接？",
            isPresented: $confirmingDisconnectFeishu,
            message: "断开后新上传的录音将不再自动推送飞书妙记，已同步至云端的录音与纪要不受影响。",
            confirm: "断开连接",
            destructive: true
        ) {
            Task { @MainActor in
                do {
                    try await workspace.feishuClient.disconnect()
                    workspace.showNotice("已断开云端飞书妙记连接")
                } catch {
                    workspace.showError(error.localizedDescription)
                }
            }
        }
        .confirmAction(
            "清除本地音频缓存？",
            isPresented: $confirmingClearCache,
            message: "仅清除已安全同步至云端的本地临时音频缓存，未上传的记录与断点进度不受影响。",
            confirm: "确认清除",
            destructive: true
        ) {
            _ = workspace.clearAudioCache()
        }
        .task(id: workspace.syncEngine.session?.sessionId) {
            if let existingEndpoint = workspace.syncEngine.session?.normalizedEndpoint {
                endpointInput = existingEndpoint
            }
            if let cloudAppId = workspace.syncEngine.feishuStatus.appId, !cloudAppId.isEmpty, feishuAppId.isEmpty {
                feishuAppId = cloudAppId
            }
            if let session = workspace.syncEngine.session {
                activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
            } else {
                activeSessions = []
            }
        }
        .task(id: "\(workspace.store.preferences.sourceLanguage)|\(workspace.store.preferences.targetLanguage)") {
            appleCaps = await workspace.appleSpeech.inspectCapabilities(
                sourceLanguage: workspace.store.preferences.sourceLanguage,
                targetLanguage: workspace.store.preferences.targetLanguage
            )
        }
    }

    // MARK: - 1. Railway Cloud & Multi-Device QR Pairing

    private var railwayCloudCard: some View {
        let sync = workspace.syncEngine
        let statusTone: Color = sync.isPaired
            ? (sync.reachability == .offline ? Palette.warning : Palette.success)
            : Palette.inkTertiary
        let statusText: String = sync.isPaired
            ? (sync.reachability == .offline ? "离线缓存" : "已连接")
            : "未配对"

        return SettingsGroupCard(
            "云端同步与设备",
            subtitle: "在 iPhone 与 Mac 间私密同步录音、逐字稿与归档音频",
            systemImage: "icloud"
        ) {
            StatusBadge(text: statusText, tone: statusTone, dot: true)
        } content: {
            if sync.isPaired, let session = sync.session {
                let endpointHost = URL(string: session.normalizedEndpoint)?.host ?? session.normalizedEndpoint
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Palette.inkSecondary)
                        .frame(width: 28, height: 28)
                        .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Railway 云端节点")
                            .font(Typo.controlStrong)
                            .foregroundStyle(Palette.ink)
                        Text(endpointHost)
                            .font(Typo.badge.monospaced())
                            .foregroundStyle(Palette.inkTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                }

                HStack(spacing: 10) {
                    BeanButton(
                        title: sync.isSyncing ? "同步中…" : "立即同步",
                        systemImage: "arrow.triangle.2.circlepath",
                        variant: .secondary,
                        size: .compact,
                        busy: sync.isSyncing,
                        fullWidth: true
                    ) {
                        Task { @MainActor in await sync.syncNow() }
                    }
                    .disabled(sync.isSyncing)

                    BeanButton(
                        title: isLoadingInvite ? "生成中…" : "配对新设备",
                        systemImage: "qrcode",
                        variant: .primary,
                        size: .compact,
                        busy: isLoadingInvite,
                        fullWidth: true
                    ) {
                        generatePairingQR(session: session)
                    }
                    .disabled(isLoadingInvite)
                }

                if let invite = generatedInvite {
                    VStack(spacing: 12) {
                        HStack {
                            Text("新设备扫码配对")
                                .font(Typo.sublabelStrong)
                                .foregroundStyle(Palette.ink)
                            Spacer()
                            Button("收起") {
                                generatedInvite = nil
                            }
                            .font(Typo.sublabel)
                            .foregroundStyle(Palette.inkSecondary)
                            .buttonStyle(.plain)
                        }

                        if let cgImage = CloudPairing.generateQRCodeImage(from: invite.pairUrl, scale: 7) {
                            Image(decorative: cgImage, scale: 1.0)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 168, height: 168)
                                .padding(12)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Palette.hairline, lineWidth: 1)
                                )
                        }
                        Text("邀请码 \(invite.code) · 10 分钟内有效")
                            .font(Typo.sublabelStrong.monospaced())
                            .foregroundStyle(Palette.inkSecondary)

                        HStack(spacing: 10) {
                            BeanButton(title: "复制邀请码", systemImage: "doc.on.doc", variant: .secondary, size: .compact, fullWidth: true) {
                                copyToPasteboard(invite.code)
                                workspace.showNotice("已复制邀请码 \(invite.code)")
                            }
                            BeanButton(title: "复制链接", systemImage: "link", variant: .secondary, size: .compact, fullWidth: true) {
                                copyToPasteboard(invite.pairUrl)
                                workspace.showNotice("已复制 soundbean:// 配对链接")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(14)
                    .background(Palette.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !activeSessions.isEmpty {
                    Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("已授权设备 (\(activeSessions.count))")
                                .font(Typo.sublabelStrong)
                                .foregroundStyle(Palette.inkSecondary)
                            Spacer()
                            Button {
                                isRefreshingSessions = true
                                Task { @MainActor in
                                    defer { isRefreshingSessions = false }
                                    activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if isRefreshingSessions {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 11.5, weight: .semibold))
                                    }
                                    Text("刷新")
                                        .font(Typo.badgeStrong)
                                }
                                .foregroundStyle(Palette.inkSecondary)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(activeSessions) { client in
                            HStack(spacing: 10) {
                                Image(systemName: client.platform == "macos" ? "laptopcomputer" : "iphone")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(Palette.inkSecondary)
                                    .frame(width: 28, height: 28)
                                    .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))

                                Text(friendlySessionName(client))
                                    .font(client.isCurrent ? Typo.controlStrong : Typo.control)
                                    .foregroundStyle(Palette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                Spacer(minLength: 6)

                                if client.isCurrent {
                                    StatusBadge(text: "本机", tone: Palette.accentText)
                                } else {
                                    Button {
                                        pendingRevokeClient = client
                                    } label: {
                                        Text("移除")
                                            .font(Typo.sublabelStrong)
                                            .foregroundStyle(Palette.danger)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Palette.danger.opacity(0.09), in: Capsule())
                                    }
                                    .buttonStyle(TactilePressStyle())
                                }
                            }
                        }
                    }
                }

                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                BeanDestructiveRow(title: "退出本机云端配对", systemImage: "rectangle.portrait.and.arrow.right") {
                    confirmingSignOut = true
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Railway 服务地址")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("https://...", text: $endpointInput)
                            .textFieldStyle(.plain)
                            .font(Typo.monoCode)
                            .fieldSurface()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("配对邀请码或 soundbean://pair 链接")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("输入 8 位邀请码（首次留空可初始化）", text: $pairCodeOrURLInput)
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface()
                    }

                    BeanButton(title: "连接云端工作区", systemImage: "link", variant: .primary, fullWidth: true) {
                        Task { @MainActor in
                            do {
                                let trimmedPair = pairCodeOrURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmedPair.isEmpty {
                                    guard let parsed = CloudPairing.parsePairInput(trimmedPair, fallbackEndpoint: endpointInput) else {
                                        workspace.showError("请输入有效的 8 位邀请码或 soundbean://pair 配对链接")
                                        return
                                    }
                                    let creds = try await CloudPairing.pair(endpoint: parsed.endpoint, inviteCode: parsed.inviteCode)
                                    sync.adoptSession(creds)
                                    pairCodeOrURLInput = ""
                                    workspace.showNotice("已成功配对 Railway 云端")
                                } else {
                                    let creds = try await CloudPairing.pair(endpoint: endpointInput, bootstrap: true)
                                    sync.adoptSession(creds)
                                    workspace.showNotice("已初始化云端主会话")
                                }
                            } catch {
                                workspace.showError(error.localizedDescription)
                            }
                        }
                    }
                }
            }
        }
    }

    private func generatePairingQR(session: CloudSessionCredentials) {
        isLoadingInvite = true
        Task { @MainActor in
            defer { isLoadingInvite = false }
            do {
                generatedInvite = try await CloudPairing.createInvite(session: session)
            } catch {
                workspace.showError(error.localizedDescription)
            }
        }
    }

    // MARK: - 2. Feishu Minutes Primary AI & Cloud Audio Archiver

    private var feishuMinutesCard: some View {
        let fStatus = workspace.syncEngine.feishuStatus
        let trimmedMinuteInput = feishuMinuteUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)

        return SettingsGroupCard(
            "飞书妙记",
            subtitle: "自动同步会议说话人逐字稿、AI 纪要与归档音频",
            systemImage: "sparkles.rectangle.stack"
        ) {
            StatusBadge(
                text: fStatus.connected ? (fStatus.userName ?? "已连接") : "未连接",
                tone: fStatus.connected ? Palette.success : Palette.warning,
                dot: true
            )
        } content: {
            if fStatus.connected {
                HStack(spacing: 10) {
                    BeanButton(
                        title: workspace.isSyncingFeishu ? "同步中…" : "同步飞书妙记",
                        systemImage: "arrow.triangle.2.circlepath",
                        variant: .primary,
                        size: .compact,
                        busy: workspace.isSyncingFeishu,
                        fullWidth: true
                    ) {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    }
                    .disabled(workspace.isSyncingFeishu)

                    BeanButton(
                        title: "重新授权",
                        systemImage: "globe",
                        variant: .secondary,
                        size: .compact,
                        fullWidth: true
                    ) {
                        openFeishuOAuth()
                    }
                }

                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                VStack(alignment: .leading, spacing: 7) {
                    Text("按链接导入单条妙记")
                        .font(Typo.sublabelStrong)
                        .foregroundStyle(Palette.inkSecondary)

                    HStack(spacing: 8) {
                        TextField("粘贴飞书妙记链接或 Token", text: $feishuMinuteUrlInput)
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface(compact: true)

                        if !trimmedMinuteInput.isEmpty {
                            BeanButton(
                                title: workspace.isSyncingFeishu ? "导入中…" : "导入",
                                variant: .primary,
                                size: .compact,
                                busy: workspace.isSyncingFeishu
                            ) {
                                Task { @MainActor in
                                    await workspace.syncFeishuMinutes(urlOrToken: trimmedMinuteInput)
                                    feishuMinuteUrlInput = ""
                                }
                            }
                            .disabled(workspace.isSyncingFeishu)
                        }
                    }

                    if !trimmedMinuteInput.isEmpty, let tk = FeishuMinutesClient.extractMinuteToken(trimmedMinuteInput) {
                        Button {
                            Task { @MainActor in
                                do {
                                    try await workspace.feishuClient.applyPermission(minuteToken: tk)
                                    workspace.showNotice("已向妙记所有者发送查看权限申请")
                                } catch {
                                    workspace.showError(error.localizedDescription)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "lock.open")
                                Text("无查看权限？点此向所有者申请权限")
                            }
                            .font(Typo.badgeStrong)
                            .foregroundStyle(Palette.accentText)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                BeanButton(
                    title: "网页授权连接飞书账号",
                    systemImage: "globe",
                    variant: .primary,
                    fullWidth: true
                ) {
                    openFeishuOAuth()
                }
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            BeanDisclosureRow(
                title: "应用凭证与高级授权",
                detail: fStatus.appId,
                systemImage: "key",
                isExpanded: $showingFeishuConfig
            )

            if showingFeishuConfig {
                VStack(alignment: .leading, spacing: 11) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("飞书自建应用 App ID（纯用户 OAuth，无需开启机器人）")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("cli_xxxxxxxxxxxxxxxx", text: $feishuAppId)
                            .textFieldStyle(.plain)
                            .font(Typo.monoCode)
                            .fieldSurface(compact: true)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("飞书 App Secret")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        SecureField("输入 App Secret", text: $feishuAppSecret)
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface(compact: true)
                    }

                    if !feishuAppId.isEmpty && !feishuAppSecret.isEmpty {
                        BeanButton(title: "保存凭证并打开网页授权", systemImage: "arrow.up.right.square", variant: .primary, size: .compact, fullWidth: true) {
                            Task { @MainActor in
                                do {
                                    try await workspace.feishuClient.configureApp(appId: feishuAppId, appSecret: feishuAppSecret)
                                    let url = try await workspace.feishuClient.startOAuth()
                                    openURL(url)
                                } catch {
                                    workspace.showError(error.localizedDescription)
                                }
                            }
                        }
                    }

                    Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("或直接导入 user_access_token")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        HStack(spacing: 8) {
                            SecureField("u-...", text: $feishuAccessTokenInput)
                                .textFieldStyle(.plain)
                                .font(Typo.monoCode)
                                .fieldSurface(compact: true)
                            if !feishuAccessTokenInput.isEmpty {
                                BeanButton(title: "导入", variant: .primary, size: .compact) {
                                    Task { @MainActor in
                                        do {
                                            try await workspace.feishuClient.importUserToken(accessToken: feishuAccessTokenInput, appId: feishuAppId)
                                            feishuAccessTokenInput = ""
                                            workspace.showNotice("飞书用户令牌已存入云端")
                                        } catch {
                                            workspace.showError(error.localizedDescription)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(13)
                .background(Palette.inset, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }

            if fStatus.connected {
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                BeanDestructiveRow(title: "断开飞书账号连接", systemImage: "xmark.circle") {
                    confirmingDisconnectFeishu = true
                }
            }
        }
    }

    private func openFeishuOAuth() {
        Task { @MainActor in
            do {
                let authURL = try await workspace.feishuClient.startOAuth()
                openURL(authURL)
            } catch {
                showingFeishuConfig = true
                workspace.showError("请先填入飞书自建应用的 App ID 与 App Secret")
            }
        }
    }

    // MARK: - 3. Automation Workflow Switches

    private var automationPreferencesCard: some View {
        SettingsGroupCard(
            "自动同步",
            subtitle: "录音结束后静默上云并自动生成飞书妙记",
            systemImage: "bolt.badge.clock"
        ) {
            SettingRow(
                title: "连接录音豆后自动同步上云",
                subtitle: "蓝牙按序排队传输，支持断点续传与随时切换 Wi-Fi 快传"
            ) {
                Toggle("连接录音豆后自动同步上云", isOn: $workspace.store.preferences.autoPullOnConnect)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(
                title: "上云同时自动推送飞书妙记",
                subtitle: "云端自动推送音频并在生成完成后拉回逐字稿与纪要"
            ) {
                Toggle("上云同时自动推送飞书妙记", isOn: $workspace.store.preferences.autoPushFeishu)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(
                title: "多端自动增量同步",
                subtitle: "在 iPhone 与 Mac 间保持录音库、星标与说话人姓名一致"
            ) {
                Toggle("多端自动增量同步", isOn: $workspace.store.preferences.autoCloudSync)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }

    // MARK: - 4. Apple On-Device Translation & Offline Fallback

    private var translationAndFallbackCard: some View {
        let speechReady = appleCaps.speechStatus == .ready
        let speechNeedsDownload = appleCaps.speechStatus == .needsDownload

        return SettingsGroupCard(
            "翻译与离线语音",
            subtitle: "全文译文由设备端离线模型驱动，无网时可启用本地转写兜底",
            systemImage: "character.bubble"
        ) {
            SettingRow(title: "默认译文语言", subtitle: "详情页「译文」分栏默认输出的目标语种") {
                BeanSelectMenu(
                    label: "默认译文语言",
                    selection: $workspace.store.preferences.targetLanguage,
                    options: languageOptions
                )
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            BeanDisclosureRow(
                title: "Apple 端侧离线语音兜底",
                systemImage: "waveform.badge.mic",
                isExpanded: $showingAppleFallback
            )

            if showingAppleFallback {
                VStack(alignment: .leading, spacing: 12) {
                    SettingRow(
                        title: "未连飞书时自动离线转写",
                        subtitle: "仅在未连接飞书妙记时自动调用本机离线识别（无说话人分离）"
                    ) {
                        Toggle("未连飞书时自动离线转写", isOn: $workspace.store.preferences.autoTranscribeAfterPull)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                    SettingRow(
                        title: "录音源语言",
                        subtitle: speechReady ? "离线语音资产已就绪" : "主要会议与录音发言语种"
                    ) {
                        BeanSelectMenu(
                            label: "录音源语言",
                            selection: $workspace.store.preferences.sourceLanguage,
                            options: languageOptions
                        )
                        .onChange(of: workspace.store.preferences.sourceLanguage) { _, newSource in
                            if workspace.store.preferences.targetLanguage == newSource {
                                workspace.store.preferences.targetLanguage = (newSource == "zh-CN") ? "en-US" : "zh-CN"
                            }
                        }
                    }

                    if speechNeedsDownload {
                        Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                        SettingRow(title: "离线语音包", subtitle: "下载当前源语言的离线识别资产") {
                            BeanButton(
                                title: isDownloadingAssets ? "下载中…" : "下载",
                                systemImage: "arrow.down.circle",
                                variant: .secondary,
                                size: .compact,
                                busy: isDownloadingAssets
                            ) {
                                isDownloadingAssets = true
                                Task { @MainActor in
                                    defer { isDownloadingAssets = false }
                                    do {
                                        try await workspace.appleSpeech.downloadSpeechAssets(sourceLanguage: workspace.store.preferences.sourceLanguage)
                                        appleCaps = await workspace.appleSpeech.inspectCapabilities(
                                            sourceLanguage: workspace.store.preferences.sourceLanguage,
                                            targetLanguage: workspace.store.preferences.targetLanguage
                                        )
                                    } catch {
                                        workspace.showError(error.localizedDescription)
                                    }
                                }
                            }
                            .disabled(isDownloadingAssets)
                        }
                    }
                }
                .padding(13)
                .background(Palette.inset, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
    }

    // MARK: - 5. Local Cache Management

    private var storageCacheCard: some View {
        let cacheBytes = workspace.clearableAudioCacheBytes
        let formattedSize = ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
        return SettingsGroupCard(
            "本地存储",
            subtitle: "录音与妙记音频以云端为准，本机自动维护最近播放缓存（上限 500 MB）",
            systemImage: "internaldrive"
        ) {
            SettingRow(
                title: "本地音频缓存",
                subtitle: "已占用 \(formattedSize) · 清除后不影响云端原文件"
            ) {
                BeanButton(title: "清除缓存", systemImage: "trash", variant: .secondary, size: .compact) {
                    confirmingClearCache = true
                }
                .disabled(cacheBytes == 0)
            }
        }
    }
}
