import Foundation
import SwiftUI
import UIKit
import Darwin

/// 快捷栏窗口默认整屏透明；这个容器只允许快捷栏那一小块接收点击，
/// 其余区域必须把触摸透传给下面的 guest 窗口，否则 guest 整个界面都点不动。
private final class SLDockHitView: UIView {
    var hitFrame: CGRect = .zero
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        hitFrame.contains(point)
    }
}

private final class SLDockContainerViewController: UIViewController {
    let hitView = SLDockHitView()
    override func loadView() { view = hitView }
}

/// 多任务快捷栏（对应 LiveContainer 的 MultitaskDockManager / MultitaskDockView）。
///
/// 与 LiveContainer 一致：点「在新窗口打开」的那一刻就把图标挂到快捷栏，
/// 启动中显示占位（半透明 + 转圈），成功后再绑定真实进程，失败则移除。
/// 这样启动过程也有可见反馈，窗口一旦被盖住也随时能从快捷栏找回来。
@MainActor
final class SLMultitaskDock: ObservableObject {

    struct Entry: Identifiable {
        /// 用 bundle id 作稳定 key：同一个容器只开一个窗口，且启动前就已知。
        let id: String
        let name: String
        let icon: Data?
        var launcher: LiveProcessLauncher?
        var minimized = false
        var pending = false
    }

    static let shared = SLMultitaskDock()

    @Published private(set) var apps: [Entry] = []
    @Published var isCollapsed = false

    private var window: UIWindow?
    private var container: SLDockContainerViewController?
    private var hosting: UIHostingController<AnyView>?
    private var watchdog: Timer?

    /// 点击启动即占位显示。同一个 id 重复调用会被忽略。
    func addPending(id: String, name: String, icon: Data?) {
        guard !apps.contains(where: { $0.id == id }) else { return }
        apps.append(Entry(id: id, name: name, icon: icon, launcher: nil, pending: true))
        ensureWindow()
        layout()
        startWatchdog()
    }

    /// 启动成功后把占位条目绑定到真实进程。
    func bind(id: String, launcher: LiveProcessLauncher) {
        if let index = apps.firstIndex(where: { $0.id == id }) {
            apps[index].launcher = launcher
            apps[index].pending = false
        } else {
            // 兜底：占位若已被移除，直接补一条真实条目
            apps.append(Entry(id: id, name: id, icon: nil, launcher: launcher, pending: false))
        }
        installCallbacks(id: id, launcher: launcher)
        layout()
    }

    private func installCallbacks(id: String, launcher: LiveProcessLauncher) {
        launcher.onTerminated = { [weak self] in
            Task { @MainActor in self?.remove(id: id) }
        }
        // 装饰窗口自己的「-」按钮最小化 / 恢复时，同步图标角标状态。
        launcher.onMinimized = { [weak self] minimized in
            Task { @MainActor in
                guard let self, let index = self.apps.firstIndex(where: { $0.id == id }) else { return }
                self.apps[index].minimized = minimized
            }
        }
    }

    func remove(id: String) {
        apps.removeAll { $0.id == id }
        layout()
    }

    /// 点图标：恢复并提到前面。已经在前面时再点一次会收起，和 LiveContainer 的 dock 一致。
    func activate(id: String) {
        guard let index = apps.firstIndex(where: { $0.id == id }),
              let launcher = apps[index].launcher else { return }  // 启动中占位不可切
        if apps[index].minimized {
            apps[index].minimized = false
            launcher.setMinimized(false)
        }
        launcher.bringToFront()
    }

    /// 全部收起：进程继续跑，再点图标即可恢复。
    func minimizeAll() {
        for index in apps.indices {
            guard let launcher = apps[index].launcher else { continue }
            apps[index].minimized = true
            launcher.setMinimized(true)
        }
        if let front = UIApplication.shared.windows.first(where: { $0.windowLevel == UIWindow.Level.normal }) {
            front.makeKeyAndVisible()
        }
    }

    func close(id: String) {
        guard let launcher = apps.first(where: { $0.id == id })?.launcher else {
            remove(id: id)  // 启动中占位：直接移除（进程由启动链路自己收尾）
            return
        }
        launcher.terminate()
    }

    /// 拖动后重新贴边：只改 y，x 始终吸在最近的左右边缘。
    func move(by translation: CGSize) {
        guard let hosting else { return }
        var frame = hosting.view.frame
        let screen = window?.bounds ?? UIScreen.main.bounds
        let minY: CGFloat = 60
        let maxY = max(minY, screen.height - frame.height - 30)
        frame.origin.y = min(maxY, max(minY, frame.origin.y + translation.height))
        let onRight = frame.midX > screen.width / 2
        frame.origin.x = onRight ? screen.width - frame.width - 4 : 4
        UIView.animate(withDuration: 0.18) { hosting.view.frame = frame }
    }

    /// 重新计算窗口尺寸/位置。没有窗口时（全部关闭）直接隐藏。
    func layout() {
        guard let hosting, let window else { return }
        let icon: CGFloat = 44
        let button: CGFloat = 34
        let spacing: CGFloat = 6
        let iconCount = isCollapsed ? 0 : apps.count
        let buttons = isCollapsed ? 1 : 2
        let height = 16 + CGFloat(buttons) * button
            + CGFloat(max(0, buttons + iconCount - 1)) * spacing
            + CGFloat(iconCount) * icon
        let width: CGFloat = 74
        let screen = window.bounds
        var frame = hosting.view.frame
        let x: CGFloat = frame.isEmpty || frame.midX >= screen.width / 2
            ? screen.width - width - 4 : 4
        let y = min(max(56, screen.height - height - 24),
                   max(56, frame.isEmpty ? (screen.height - height) / 2 : frame.midY - height / 2))
        let targetFrame = CGRect(x: x, y: y, width: width, height: height)
        hosting.view.frame = targetFrame
        container?.hitView.hitFrame = targetFrame
        window.isHidden = apps.isEmpty
    }

    private func ensureWindow() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes
                  .compactMap({ $0 as? UIWindowScene }).first else { return }
        let dockWindow = UIWindow(windowScene: scene)
        dockWindow.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 3)
        dockWindow.backgroundColor = .clear
        let controller = UIHostingController(rootView: AnyView(SLMultitaskDockView().environmentObject(self)))
        controller.view.backgroundColor = .clear
        let containerVC = SLDockContainerViewController()
        containerVC.view.backgroundColor = .clear
        containerVC.addChild(controller)
        containerVC.view.addSubview(controller.view)
        controller.didMove(toParent: containerVC)
        dockWindow.rootViewController = containerVC
        dockWindow.frame = scene.coordinateSpace.bounds
        dockWindow.isHidden = true
        window = dockWindow
        hosting = controller
        container = containerVC
        // 刻意不 makeKey：快捷栏只要浮在 guest 窗口之上就能响应点击，
        // 抢了 keyWindow 会把 guest 的键盘焦点夺走。
    }

    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pruneDead() }
        }
    }

    private func pruneDead() {
        // 启动中的占位（launcher == nil / pending）不清理，交给启动链路的回调收尾。
        let dead = apps.filter { entry in
            guard let launcher = entry.launcher, !entry.pending else { return false }
            return launcher.pid <= 0 || kill(launcher.pid, 0) != 0
        }
        guard !dead.isEmpty else { return }
        for entry in dead { remove(id: entry.id) }
    }
}

/// 快捷栏本体：收起按钮、全部收起按钮，以及每个运行中窗口的应用图标。
struct SLMultitaskDockView: View {
    @EnvironmentObject private var dock: SLMultitaskDock

    var body: some View {
        VStack(spacing: 6) {
            if !dock.isCollapsed {
                Button {
                    dock.minimizeAll()
                } label: {
                    Image(systemName: "rectangle.stack.badge.minus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 30)
                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }

            ForEach(dock.apps) { app in
                Button {
                    dock.activate(id: app.id)
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        SLAppIcon(data: app.icon, size: 44)
                            .opacity(app.pending ? 0.5 : 1)
                        if app.pending {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .scaleEffect(0.7)
                                .tint(.white)
                        } else if app.minimized {
                            Image(systemName: "minus.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.white)
                                .background(Circle().fill(Color.black.opacity(0.6)))
                                .offset(x: 4, y: 4)
                        }
                    }
                    .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Text(app.name)
                        .font(.system(size: 11))
                    if !app.pending {
                        Button {
                            dock.activate(id: app.id)
                        } label: {
                            Label("切到前台", systemImage: "arrow.up.forward.app")
                        }
                        Button(role: .destructive) {
                            dock.close(id: app.id)
                        } label: {
                            Label("关闭窗口", systemImage: "xmark.circle")
                        }
                    }
                }
            }

            Button {
                dock.isCollapsed.toggle()
                dock.layout()
            } label: {
                Image(systemName: dock.isCollapsed ? "chevron.up" : "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 30)
                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 8)
        .frame(width: 74)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .gesture(
            DragGesture(minimumDistance: 8)
                .onEnded { value in dock.move(by: value.translation) }
        )
        .onChange(of: dock.isCollapsed) { _, _ in dock.layout() }
    }
}
