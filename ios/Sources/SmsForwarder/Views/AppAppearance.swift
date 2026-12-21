import SwiftUI
import UIKit

/// 启动时统一配置系统原生控件外观。
///
/// 不做这一步时，TabView / 导航栏 / 输入区在「滚到边缘」「页面切换」「键盘弹出」
/// 这些瞬间会露出 UIKit 默认底色（深色模式下就是一块纯黑），
/// 看起来像界面被黑块咬掉一角。
enum AppAppearance {

    static func apply() {
        // 底部 Tab 栏：毛玻璃材质，任何滚动位置都不再出现纯黑底条
        let tab = UITabBarAppearance()
        tab.configureWithDefaultBackground()
        tab.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab
        UITabBar.appearance().isTranslucent = true

        // 导航栏：三态统一，避免大标题收起时闪一下白/黑底
        let nav = UINavigationBarAppearance()
        nav.configureWithDefaultBackground()
        nav.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        nav.shadowColor = .clear
        let navbar = UINavigationBar.appearance()
        navbar.standardAppearance = nav
        navbar.compactAppearance = nav
        navbar.scrollEdgeAppearance = nav
        navbar.isTranslucent = true

        // 多行输入框默认白底方块，跟上分组背景后不再是硬白块
        UITextView.appearance().backgroundColor = .clear

        // 列表/滚动容器的兜底底色：避免内容不满一屏时底部露黑
        UITableView.appearance().backgroundColor = .clear
        UICollectionView.appearance().backgroundColor = .clear
    }
}
