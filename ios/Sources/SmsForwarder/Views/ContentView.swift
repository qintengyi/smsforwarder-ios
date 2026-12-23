import SwiftUI
import Observation

/// TabView 主容器
///
/// 短信改由系统「快捷指令」命中关键字后通过 URL Scheme 调起本 App 处理，
/// 通话与通讯录能力已下线，因此只保留：仪表盘 / 更多。
struct ContentView: View {
    @Environment(AppStateManager.self) private var appState
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            DashboardView(selectedTab: $selectedTab)
                .tabItem {
                    Label("仪表盘", systemImage: "square.grid.2x2")
                }
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(.ultraThinMaterial, for: .tabBar)
                .tag(0)

            // 服务端下发的功能页：加功能 / 改界面只改服务端 JSON，不用重新装 App
            DynamicPagesView()
                .tabItem {
                    Label("功能页", systemImage: "square.stack.3d.up")
                }
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(.ultraThinMaterial, for: .tabBar)
                .tag(1)

            // 远控文件管理：浏览被控机目录、上传图片、下载文件（/file/list、/file/upload、/file/download）
            FilesView()
                .tabItem {
                    Label("文件", systemImage: "folder")
                }
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(.ultraThinMaterial, for: .tabBar)
                .tag(2)

            // 文件与扫码：选一张图喂给被控机识别 / 喂虚拟摄像头（/qr/decode、/qr/scan、/url/open）
            ScanView()
                .tabItem {
                    Label("扫码", systemImage: "qrcode.viewfinder")
                }
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(.ultraThinMaterial, for: .tabBar)
                .tag(3)

            MoreView()
                .tabItem {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(.ultraThinMaterial, for: .tabBar)
                .tag(4)
        }
        .tint(Theme.accent)
        .background(AuroraBackground())
        .task {
            // 确保设备列表已加载
            if !appState.deviceStore.isLoaded {
                try? await appState.deviceStore.fetch()
            }
            // 页面包提前拉好（有磁盘缓存就先上缓存），进「功能页」不用等网络
            await DynamicPagesStore.shared.loadIfNeeded()
            // 静默查一次新版本，不打扰使用
            await UpdateChecker.shared.check()
        }
    }
}

#Preview {
    ContentView()
        .environment(AppStateManager())
}
