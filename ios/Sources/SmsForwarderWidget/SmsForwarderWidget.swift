import ActivityKit
import WidgetKit
import SwiftUI

// MARK: - Widget Bundle 入口

@main
struct SmsForwarderWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodeLiveActivity()
    }
}

// MARK: - 验证码灵动岛 / Live Activity

struct CodeLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CodeActivityAttributes.self) { context in
            // 锁屏 / 通知中心 Live Activity
            if context.state.standby {
                StandbyLockScreenView(state: context.state)
            } else {
                LockScreenView(state: context.state)
            }
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                // 展开模式
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: s.standby ? "shield.lefthalf.filled" : "number.circle.fill")
                            .foregroundStyle(.green)
                        Text(s.standby ? "短信守护" : s.projectName)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if s.standby {
                        Text("待命")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                            .foregroundStyle(.green)
                    } else {
                        Text(s.code)
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.green)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if s.standby {
                        HStack(spacing: 10) {
                            Label("收到验证码立即显示", systemImage: "bolt.fill")
                            Spacer()
                            Label(s.deviceName, systemImage: "iphone")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 10) {
                            Label(s.sender, systemImage: "person.crop.circle")
                                .lineLimit(1)
                            Spacer()
                            Label(s.deviceName, systemImage: "iphone")
                                .lineLimit(1)
                            Text(s.receivedTime, style: .time)
                            Link(destination: copyURL(s.code)) {
                                Label("复制", systemImage: "doc.on.doc")
                                    .labelStyle(.iconOnly)
                                    .padding(6)
                                    .background(Color.green.opacity(0.18), in: Circle())
                            }
                            .foregroundStyle(.green)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: s.standby ? "shield.lefthalf.filled" : "number.circle.fill")
                    .foregroundStyle(.green)
            } compactTrailing: {
                if s.standby {
                    EmptyView()
                } else {
                    Text(s.code)
                        .font(.system(.caption, design: .rounded).weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(.green)
                }
            } minimal: {
                Image(systemName: s.standby ? "shield.lefthalf.filled" : "number.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }

}

/// 复制验证码：点按灵动岛 / 锁屏卡片后由 App 写入剪贴板
private func copyURL(_ code: String) -> URL {
    let encoded = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
    return URL(string: "smsforwarder://code/copy?code=\(encoded)") ?? URL(string: "smsforwarder://")!
}

// MARK: - 锁屏 Live Activity 视图

private struct LockScreenView: View {
    let state: CodeActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 14) {
            // 左：项目名
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "number.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    Text(state.projectName)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text("验证码")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label(state.sender, systemImage: "person.crop.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            // 右：验证码
            VStack(alignment: .trailing, spacing: 4) {
                Text(state.code)
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.green)
                Link(destination: copyURL(state.code)) {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.18), in: Capsule())
                }
                .foregroundStyle(.green)
                HStack(spacing: 4) {
                    Image(systemName: "iphone")
                        .font(.caption2)
                    Text(state.deviceName)
                        .font(.caption2)
                    Text(state.receivedTime, style: .time)
                        .font(.caption2)
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

// MARK: - 待命态锁屏视图

private struct StandbyLockScreenView: View {
    let state: CodeActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.title2)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 3) {
                Text("短信守护中")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("收到匹配规则的验证码立即在这里显示")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: "iphone")
                    .font(.caption2)
                Text(state.deviceName)
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}
