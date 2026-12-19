import SwiftUI
#if os(macOS)
import AppKit

final class SoundBeanMacAppDelegate: NSObject, NSApplicationDelegate {
    /// Keep background process & BLE link alive in the menu bar when the user closes the main window (`⌘W` / red button);
    /// only explicit Quit (`⌘Q`) or tapping "断开" releases the D3200 BLE session.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
#endif

@main
struct SoundBeanApp: App {
    private static let isUnitTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    @State private var workspace: BeanWorkspace? = SoundBeanApp.isUnitTesting ? nil : BeanWorkspace.shared
    #if os(macOS)
    @NSApplicationDelegateAdaptor(SoundBeanMacAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some Scene {
        WindowGroup("安克录音豆", id: "main") {
            if let workspace {
                WorkspaceShell(workspace: workspace)
                    #if os(macOS)
                    .frame(minWidth: 980, idealWidth: 1200, minHeight: 640, idealHeight: 780)
                    #endif
                    .onOpenURL { url in
                        workspace.handleIncomingURL(url)
                    }
            } else {
                EmptyView()
            }
        }
        #if os(macOS)
        .defaultSize(width: 1200, height: 780)
        #endif

        #if os(macOS)
        MenuBarExtra(isInserted: .constant(!Self.isUnitTesting)) {
            if let workspace {
                VStack(alignment: .leading, spacing: 6) {
                    Text(workspace.ble.isConnected
                        ? "\(workspace.ble.connectedDeviceName ?? "soundcore Work") · 豆 \(workspace.deviceInfo.displayBatteryPercent)%"
                        : "安克录音豆（未连接蓝牙）")
                        .font(.headline)

                    if workspace.isRecordingOnBean {
                        Text("机身正在录音中 · 结束后自动上云")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    Button("在当前播放处标记重点 ★") {
                        workspace.markPlaybackHighlight()
                    }
                    .disabled(workspace.playback.activeRecordingId == nil)

                    Button(workspace.syncEngine.isSyncing ? "云端同步中…" : "立即同步 Railway 云端") {
                        Task { @MainActor in await workspace.syncEngine.syncNow() }
                    }

                    Button(workspace.isSyncingFeishu ? "飞书妙记同步中…" : "同步飞书妙记") {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    }

                    if workspace.ble.isConnected {
                        Button("一键断开录音豆蓝牙") {
                            workspace.disconnectFromUser()
                        }
                    } else if !workspace.isSoftApSessionActive {
                        Button("连接录音豆") {
                            NSApplication.shared.activate(ignoringOtherApps: true)
                            openWindow(id: "main")
                            workspace.isShowingScanner = true
                        }
                    }

                    Divider()

                    Button("打开主工作台") {
                        NSApplication.shared.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                    }

                    Button("退出安克录音豆") {
                        NSApplication.shared.terminate(nil)
                    }
                    .keyboardShortcut("q", modifiers: [.command])
                }
            }
        } label: {
            let hwRecording = workspace?.isRecordingOnBean == true
            HStack(spacing: 4) {
                Image(systemName: hwRecording ? "record.circle.fill" : "waveform")
                if workspace?.ble.isConnected == true, let pct = workspace?.deviceInfo.displayBatteryPercent {
                    Text("\(pct)%")
                        .monospacedDigit()
                }
            }
        }
        #endif
    }
}
