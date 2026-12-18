import Foundation

/// Deterministic UI fixture showcase (`--ui-fixture` or 1-tap demo preview) so every screen can be inspected without live hardware.
@MainActor
enum ShowcaseFixtures {
    static func populate(into workspace: BeanWorkspace) {
        workspace.deviceInfo = DeviceInfoModel(
            connectStatus: 1,
            battery: 90,
            charging: false,
            firmwareVersion: "04.92",
            serialNumber: "d3200charlie8899",
            totalMemoryKB: 62_914_560,
            freeMemoryKB: 58_720_256,
            boxBattery: 100,
            boxCharging: true,
            boxMac: "F4:9D:8A:32:18:C0",
            boxFirmware: "01.18",
            wifiFirmware: "02.04",
            deviceColor: 0,
            autoPowerOffEnabled: true,
            autoPowerOffIndex: 2,
            pickupIndicatorLight: true,
            boxIndicatorLight: true,
            recording: false
        )
        workspace.authStatus = .authenticated
        workspace.encryptionReady = true

        let rec1 = RecordingItem(
            source: .d3200,
            deviceSn: "d3200charlie8899",
            deviceFileId: 1_735_100_000,
            title: "SoundBean 双端架构与录音豆硬件联调评审",
            recordedAt: Date.now.addingTimeInterval(-1800),
            durationMs: 284_000,
            sizeBytes: 2_272_000,
            highlightsMs: [42_000, 128_000, 215_000],
            speakerAliases: ["说话人 1": "Charlie", "说话人 2": "硬件顾问"],
            transcriptText: """
            说话人 1：今天我们确认安克录音豆 D3200 的独立绑定与 Railway 云端多端同步方案。
            说话人 2：固件 03.66 之后只要完成一次 0B/87 到 0B/88 协商，把 32 字节 bindingKey 存进 Keychain 并同步到云端，iPhone 和 Mac 都能直接通过 0B/8B 鉴权。
            说话人 1：太好了，机身双击的 0x01 重点标记也要在液态玻璃波形条上直接显示成星标，方便一键回跳。
            说话人 2：另外飞书妙记通过 OpenAPI 双向互通，既能拉取已有妙记，也能把录音豆音频一键推上妙记。
            """,
            transcriptSegments: [
                TranscriptSegment(startMs: 0, endMs: 14_000, speaker: "说话人 1", text: "今天我们确认安克录音豆 D3200 的独立绑定与 Railway 云端多端同步方案。"),
                TranscriptSegment(startMs: 14_500, endMs: 56_000, speaker: "说话人 2", text: "固件 03.66 之后只要完成一次 0B/87 到 0B/88 协商，把 32 字节 bindingKey 存进 Keychain 并同步到云端，iPhone 和 Mac 都能直接通过 0B/8B 鉴权。"),
                TranscriptSegment(startMs: 57_000, endMs: 140_000, speaker: "说话人 1", text: "太好了，机身双击的 0x01 重点标记也要在液态玻璃波形条上直接显示成星标，方便一键回跳。"),
                TranscriptSegment(startMs: 141_000, endMs: 220_000, speaker: "说话人 2", text: "另外飞书妙记通过 OpenAPI 双向互通，既能拉取已有妙记，也能把录音豆音频一键推上妙记。"),
            ],
            translations: [
                "en-US": "Today we confirmed the standalone D3200 hardware binding and Railway multi-device cloud sync architecture..."
            ],
            aiDigest: RecordingDigest(
                provider: "apple_intelligence",
                summary: "确立了安克录音豆脱离飞书客户端的独立 BLE 0B/8B 密钥绑定架构：32 字节 bindingKey 经 Railway 私密同步至 iPhone 与 Mac；音频采用 Ogg Opus 存 S3、本地零重编码转 CAF 播放，并通过 OpenAPI 与飞书妙记双向互通。",
                todos: [
                    "验证 iPhone 与 Mac 共享 0B/8B bindingKey 后的无感重连",
                    "测试机身双击 0x01 星标在波形进度条上的精准跳转",
                    "在设置页连接飞书妙记以拉取历史会议纪要"
                ],
                chapters: [
                    DigestChapter(title: "独立硬件绑定与 0B/8B 鉴权", startMs: 0, summary: "脱离飞书 App 直接完成 P-256 ECDH 绑定并多端共享密钥"),
                    DigestChapter(title: "机身双击重点与波形星标", startMs: 57_000, summary: "解析 1A/08 帧 flags=0x01 映射至 20ms 时间轴"),
                    DigestChapter(title: "飞书妙记双向同步", startMs: 141_000, summary: "通过 Railway 托管 OAuth 与本机 lark-cli 互通")
                ],
                keywords: ["D3200", "0B/8B", "Liquid Glass", "Railway", "飞书妙记"]
            ),
            sttProvider: "apple",
            sourceLanguage: "zh-CN",
            syncStatus: .synced,
            cloudRevision: 1
        )

        let rec2 = RecordingItem(
            source: .feishuMinutes,
            feishuMinuteToken: "obcn778899aabbccdd",
            feishuMinuteUrl: "https://feishu.cn/minutes/obcn778899aabbccdd",
            title: "Q2 产品体验与 AI 语音路线对齐（飞书妙记）",
            recordedAt: Date.now.addingTimeInterval(-86_400),
            durationMs: 1_420_000,
            transcriptText: "李德鑫：端侧优先，离线可用，云端无感同步，界面保持克制纯粹的 iOS 26 毛玻璃质感。",
            transcriptSegments: [
                TranscriptSegment(startMs: 0, endMs: 18_000, speaker: "李德鑫", text: "端侧优先，离线可用，云端无感同步，界面保持克制纯粹的 iOS 26 毛玻璃质感。")
            ],
            aiDigest: RecordingDigest(
                provider: "feishu_minutes",
                summary: "对齐了端侧离线转写优先与 Liquid Glass 极简交互准则。",
                todos: ["保持零第三方 Swift 依赖与严格并发安全"],
                chapters: [DigestChapter(title: "设计语言对齐", startMs: 0, summary: nil)],
                keywords: ["飞书妙记", "iOS 26", "端侧 AI"]
            ),
            sttProvider: "feishu",
            sourceLanguage: "zh-CN",
            syncStatus: .synced,
            cloudRevision: 2
        )

        let saved1 = workspace.store.upsert(rec1, markPendingSync: false)
        _ = workspace.store.upsert(rec2, markPendingSync: false)
        workspace.selectedRecordingId = saved1.id
    }
}
