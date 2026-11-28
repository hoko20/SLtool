import SwiftUI

enum RootTab: String, CaseIterable, Identifiable {
    case apps, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return "我的应用"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "square.stack.3d.up.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tab: RootTab = .apps

    var body: some View {
        ZStack(alignment: .bottom) {
            SLTheme.background.ignoresSafeArea()

            Group {
                switch tab {
                case .apps: MyAppsView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 74)

            SLTabBar(selection: $tab)
        }
        .overlay(alignment: .top) {
            if let banner = model.banner {
                Text(banner)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .darkGray).opacity(0.95), in: Capsule())
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onChange(of: model.banner) { value in
            guard value != nil else { return }
            Task {
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                withAnimation { model.banner = nil }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.banner)
    }
}

struct SLTabBar: View {
    @Binding var selection: RootTab

    var body: some View {
        HStack(spacing: 6) {
            ForEach(RootTab.allCases) { tab in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { selection = tab }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 15, weight: .semibold))
                        if selection == tab {
                            Text(tab.title)
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .foregroundStyle(selection == tab ? Color.white : Color.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background {
                        if selection == tab {
                            Capsule().fill(SLTheme.accent)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
        .padding(.bottom, 10)
    }
}