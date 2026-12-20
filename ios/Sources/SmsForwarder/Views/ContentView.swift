import SwiftUI
import Observation

/// TabView 主容器
///
/// 短信改由系统「快捷指令」命中关键字后通过 URL Scheme 调起本 App 处理，
/// 通话能力不再提供，因此只保留：仪表盘 / 联系人 / 更多。
struct ContentView: View {
    @Environment(AppStateManager.self) private var appState
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            DashboardView(selectedTab: $selectedTab)
                .tabItem {
                    Label("仪表盘", systemImage: "house.fill")
                }
                .tag(0)

            ContactsView()
                .tabItem {
                    Label("联系人", systemImage: "person.fill")
                }
                .tag(1)

            MoreView()
                .tabItem {
                    Label("更多", systemImage: "ellipsis.circle.fill")
                }
                .tag(2)
        }
        .tint(.blue)
        .task {
            // 确保设备列表已加载
            if !appState.deviceStore.isLoaded {
                try? await appState.deviceStore.fetch()
            }
        }
    }
}

#Preview {
    ContentView()
        .environment(AppStateManager())
}
