import SwiftUI

struct ScanSheetView: View {
    @Bindable var workspace: BeanWorkspace
    @State private var scanError: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetTitle("扫描安克录音豆", busy: workspace.ble.isConnecting) {
                Button(workspace.ble.isScanning ? "停止" : "重扫") {
                    if workspace.ble.isScanning {
                        workspace.ble.stopScan()
                    } else {
                        triggerScan()
                    }
                }
                .font(.footnote.weight(.semibold))
                .padding(.trailing, 6)
            }

            VStack(spacing: 8) {
                BeanGlyph(state: workspace.ble.isScanning ? .scanning : .offline, size: 68)
                Text(workspace.ble.isConnecting
                    ? "正在建立 GATT 连接与 0B/8B 握手…"
                    : (workspace.ble.isScanning ? "正在开放扫描 D3200 广播（已捕获 \(workspace.ble.adsSeenCount) 次广播）…" : "扫描已暂停"))
                    .font(.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                if let scanError {
                    Text(scanError)
                        .font(.caption)
                        .foregroundStyle(Palette.danger)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            ScrollView {
                VStack(spacing: 10) {
                    if workspace.ble.scannedDevices.isEmpty {
                        BlankSlate(
                            symbol: "dot.radiowaves.left.and.right",
                            title: "正在寻找附近的安克录音豆",
                            hint: "请打开充电舱或轻按录音豆机身唤醒蓝牙，并确保未被其他手机软件独占连接。"
                        )
                    } else {
                        ForEach(workspace.ble.scannedDevices) { dev in
                            Button {
                                connect(dev)
                            } label: {
                                HStack(spacing: 12) {
                                    BeanGlyph(state: .connected, size: 42)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(dev.displayName)
                                                .font(.body.weight(.semibold))
                                            if dev.isD3200 {
                                                Text("D3200")
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(Palette.accentText)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Palette.accent.opacity(0.14), in: Capsule())
                                            }
                                        }
                                        Text(dev.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(Palette.inkSecondary)
                                    }
                                    Spacer()
                                    Text("\(dev.rssi) dBm")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Palette.inkTertiary)
                                }
                                .padding(14)
                                .cardSurface()
                            }
                            .buttonStyle(.plain)
                            .disabled(workspace.ble.isConnecting)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }
        }
        .sheetSurface()
        .task {
            triggerScan()
        }
        .onDisappear {
            workspace.ble.stopScan()
        }
    }

    private func triggerScan() {
        scanError = nil
        Task { @MainActor in
            do {
                try await workspace.ble.startScan()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    private func connect(_ dev: ScannedBeanDevice) {
        scanError = nil
        Task { @MainActor in
            do {
                try await workspace.connectToDevice(peripheralId: dev.peripheralId, nameHint: dev.displayName)
                dismiss()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }
}
