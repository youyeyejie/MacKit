import SwiftUI

struct BongoClickerView: View {
    let model: AppModel
    @Environment(\.locale) private var locale
    @AppStorage(BongoClickerService.intervalDefaultsKey) private var savedInterval = String(
        BongoClickerService.defaultInterval)
    @State private var editedInterval: String?
    private var service: BongoClickerService { model.bongoClicker }
    private var interval: Double? {
        BongoClickerService.interval(from: editedInterval ?? savedInterval, decimalSeparator: locale.decimalSeparator)
    }

    var body: some View {
        PageLayout {
            SettingsRows(title: "连点设置") {
                SettingsRow(
                    title: "点击间隔",
                    subtitle: interval == nil ? "请输入至少 0.01 秒的有效间隔。" : nil
                ) {
                    HStack(spacing: 6) {
                        TextField(
                            "点击间隔（秒）",
                            text: Binding(
                                get: { editedInterval ?? savedInterval },
                                set: { editedInterval = $0 }),
                            prompt: Text(String(BongoClickerService.defaultInterval))
                        )
                        .onChange(of: editedInterval) { previous, current in
                            guard let current else { return }
                            guard
                                BongoClickerService.numericIntervalText(
                                    current, decimalSeparator: locale.decimalSeparator)
                                    != nil
                            else {
                                editedInterval = previous
                                return
                            }
                            if let interval { savedInterval = String(interval) }
                        }
                        .labelsHidden()
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 76)
                        Text("秒").foregroundStyle(.secondary)
                    }
                    .disabled(service.isActive)
                }
                Divider()
                SettingsRow(title: "连点控制", subtitle: "三秒内把鼠标移到桌面空白处。开始连点后，移动鼠标即可停止。") {
                    if service.isActive {
                        Button("停止") { service.stop() }
                    } else if !model.permissions.accessibility {
                        Button("授予辅助功能权限") { model.permissions.requestAccessibility() }
                    } else {
                        Button("开始连点") {
                            if let interval { service.start(intervalSeconds: interval) }
                        }
                        .disabled(model.cleaning.active || interval == nil)
                    }
                }
            }
            SettingsRows(title: "运行状态") {
                SettingsRow(title: "当前状态", subtitle: service.message) {
                    switch service.phase {
                    case .idle: StatusPill(text: "已停止")
                    case .countdown(let seconds): StatusPill(text: "\(seconds) 秒后开始", color: .orange)
                    case .clicking: StatusPill(text: "连点中", color: .green)
                    }
                }
                Divider()
                SettingsRow(title: "本轮已发送") {
                    Text(service.sentClicks.formatted()).monospacedDigit()
                }
            }
        }
    }
}
