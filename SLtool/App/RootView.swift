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
                Text(banner)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.78), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
                    .padding(.top, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            model.pendingImportURL = url
        }
        .onChange(of: model.banner) { _, value in
            guard value != nil else { return }
            Task {
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                withAnimation { model.banner = nil }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.banner)
    }
}