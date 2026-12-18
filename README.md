# SoundBean · 安克录音豆（iOS 26 + macOS 26 二合一）

原生 **Swift 6 / SwiftUI** 双端（**iOS 26 + macOS 26**）安克 AI 录音豆（**soundcore Work / 型号 `D3200`**）全功能管理工作台。参考 [`tacshi/Soundcore`](https://github.com/tacshi/Soundcore) 的逆向协议规范从零原生实现，采用 **Charlie's MausBot** 的 **iOS 26 Liquid Glass（液态毛玻璃）** 设计语言，支持**脱离飞书 App 独立硬件绑定**、**Railway 多端云存储同步**与**飞书妙记双向互通**。

---

## 核心特性

1. **脱离飞书独立硬件绑定 + 多端密钥保险库**
   - 直接通过 BLE 完成 `0B/87 → 0B/88` P-256 ECDH 硬件绑定，派生 32 字节 `bindingKey` 并存入 Apple Keychain，每次重连自动通过 `0B/8B` 62 字节 AES-256-CTR 会话鉴权（兼容 `03.56 / 03.66 / 04.92+` 新固件）。
   - 同时支持从 Android `btsnoop_hci.log` 自动提取现有绑定密钥，并通过 Railway 私密同步，让 **iPhone 与 Mac 无感共享同一颗录音豆的鉴权权限**。

2. **覆盖 D3200 全量二进制协议（含 `PROTOCOL.md` 扩展指令）**
   - **设备与电量**：开放式 BLE 扫描（解决 macOS 服务过滤丢包）+ 系统已连接外设接管、录音豆与充电舱双电量环（`01/01`、`01/03`、`01/04`）、64GB 存储占用、UTC 时钟与时区校准（`01/A6`）。
   - **实时与离线音频**：BLE 实时加密音频流（`1A/07` `realtime=1` + `1A/06` 自动切文件）、BLE 离线单文件拉取（含活跃录音 `fileId` 错位保护）、**机身双击 `0x01` 重点星标（★）解析**。
   - **Wi-Fi SoftAP 高速批量快传**：`1A/05` 开启设备热点（逆序 IP 解析、10 秒启动等待、`/24` 子网无损探测不占 443 端口、大小写精确匹配的 OkHttp RFC 6455 TLS WebSocket 握手 + `:32003` UDP 保活 + `1A/02` 自动关热点）。
   - **扩展协议覆盖**：查找设备/提示音开关（`10/A2`）、固件诊断日志拉取（`FF/20..27`）、恢复出厂设置（`01/B8`）以及 **BES (`BEST`) 12 步蓝牙固件 OTA 升级**（`01/BB` + `0x80..0x99` 反射 CRC-32 校验）。

3. **零第三方 Swift 依赖的原生音频与端云 AI**
   - **原生 Opus / Ogg / CAF 管线**：基于 Apple `AudioToolbox` / `AVAudioConverter` 直接解码 D3200 裸 160B Opus 帧为 16kHz PCM16，纯 Swift 封装标准 `.ogg`（供云端 S3、飞书妙记、Soniox、MOSS 使用）并零重编码直封装 `.caf` 供 `AVAudioPlayer` 秒开播放与倍速定位。
   - **端侧离线优先 AI**：双端共享 iOS 26 / macOS 26 `SpeechAnalyzer`（远场拾音提示 + 句子毫秒级时间戳）、`TranslationSession` 离线翻译，以及 `FoundationModels` (`@Generable`) 端侧结构化会议纪要与智能标题提炼。
   - **可选云端多语种与说话人分离**：内置 **Soniox v5**（60+ 语种实时流式 + 面对面双向同传，支持 iPhone 对面 180° 翻转直读）与 **MOSS Pro**（`moss-transcribe-diarize-pro` 多人说话人分离持久化队列 + 说话人真实姓名映射）。

4. **Railway 云端存储 + 飞书妙记双向互通**
   - **云端架构**：Railway **Postgres**（单调 `revision` 增量同步、多端会话与配对邀请码、`0B/8B` 密钥保险库、飞书 OAuth 刷新）+ **Railway S3 Bucket**（`.ogg` 音频 Presigned `PUT` / HTTP `Range` `GET` 回放）。
   - **飞书妙记桥接**：独立于硬件绑定，支持通过飞书 OpenAPI 网页 OAuth、User Token、妙记链接导入，以及 macOS 本机 `lark-cli` 一键免配置同步上云；同时支持把录音豆录音一键推送生成飞书妙记。

---

## 目录结构

```text
SoundBean/
├── project.yml                  # XcodeGen 双端工程定义 (SoundBean iOS + SoundBeanMac + SoundBeanTests)
├── Config/                      # Personal Team 签名与 iOS/macOS Entitlements
├── SoundBean/
│   ├── Design/                  # Liquid Glass 毛玻璃材质、Palette、BeanGlyph 矢量录音豆、60fps 流式文字渐显
│   ├── Protocol/                # 08EE/09FF 帧协议、全量指令、ECDH + AES-256-CTR、0B/8B 鉴权、btsnoop 解析
│   ├── Transport/               # CoreBluetooth、实时流、BLE 拉取、SoftAP WebSocket 快传、BES 固件 OTA
│   ├── Audio/                   # AudioToolbox 原生 Opus 解码、Ogg/CAF 封装、波形分析、倍速星标播放器
│   ├── Storage/                 # Keychain 密钥保险库、本地优先原子化录音库、Markdown/SRT 导出
│   ├── Cloud/                   # Railway 扫码配对、10 秒静默容错增量同步引擎、飞书妙记双向客户端
│   ├── Intelligence/            # Apple SpeechAnalyzer / Translation / FoundationModels、Soniox、MOSS Pro
│   ├── Features/                # iOS 单手悬浮玻璃坞 + macOS 三栏工作台 + 菜单栏常驻控制
│   └── System/                  # App Intents (iPhone Action Button) + iOS Live Activity
├── Tests/ProtocolContracts.swift# 双模契约单测（支持 swiftc 秒级独立运行与 XCTest）
├── server/                      # Railway Bun + Hono + Postgres + S3 + 飞书 OpenAPI 服务端
└── scripts/                     # macOS 构建、iPhone 真机安装/7天续签与特定验收脚本
```

---

## 快速开始

### 1. macOS 编译与安装

```bash
chmod +x scripts/*.sh
bash scripts/build-mac.sh
open ~/Applications/SoundBean.app
```

### 2. iPhone 真机安装（免费 Apple ID Personal Team 签名）

在项目根目录创建 `.soundbean-iphone.local`（已被 `.gitignore` 忽略，切勿提交）：

```text
YOUR_10CHAR_TEAM_ID app.soundbean.yourname YOUR_IPHONE_DEVICE_UDID
```

连接并解锁 iPhone 后执行：

```bash
bash scripts/install-ios.sh
# Personal Team 7 天证书到期续签（保留手机端全部本地数据）：
bash scripts/renew-iphone.sh
```

打开 Mac 端「连接与设置 → 生成新设备扫码配对码」，在 iPhone 端输入 8 位邀请码或打开 `soundbean://pair` 链接，即可让双端实时共享所有录音、飞书妙记与录音豆 `0B/8B` 绑定密钥。

### 3. 运行特定验收与契约测试

```bash
bash scripts/verify.sh
```
