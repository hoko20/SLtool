import SwiftUI

enum RootTab: String, CaseIterable, Identifiable {
    case apps, container, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return "我的应用"
        case .container: return "APP"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "square.stack.3d.up.fill"
        case .container: return "shippingbox.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tab: RootTab = .apps

    var body: some View {
        TabView(selection: $tab) {
            Tab(RootTab.apps.title, systemImage: RootTab.apps.icon, value: .apps) {
                MyAppsView()
            }
            Tab(RootTab.container.title, systemImage: RootTab.container.icon, value: .container) {
                ContainerView()
            }
            Tab(RootTab.settings.title, systemImage: RootTab.settings.icon, value: .settings) {
                SettingsView()
            }
        }
        .tint(SLTheme.accent)
        .overlay(alignment: .top) {
            if let banner = model.banner {
                SLToast(text: banner)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    // 用 task(id:) 而不是 onChange：banner 可能在视图出现之前就被赋值
                    // （例如冷启动 load() 里的「已续签」提示），onChange 收不到那次变化，
                    // 提示就会一直挂在顶部不消失。
                    .task(id: banner) {
                        try? await Task.sleep(nanoseconds: 2_600_000_000)
                        withAnimation(.easeInOut(duration: 0.2)) { model.banner = nil }
                    }
            }
        }
        .onAppear {
            // guest 启动失败后进程被系统重拉，默认落在「我的应用」页。
            // 检测到失败标记就自动切回 APP 页，让 ContainerView 显示 LiveContainer 返回的具体错误。
            if SLContainerRuntime.guestLaunchDidFail() {
                tab = .container
            }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            model.pendingImportURL = url
        }
        .animation(.easeInOut(duration: 0.2), value: model.banner)
    }

}