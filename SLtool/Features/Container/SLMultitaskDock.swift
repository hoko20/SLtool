import Foundation
import SwiftUI
import UIKit
import Darwin

/// 写入与 OC 侧相同的 trace 文件，记录 dock 判死，消除图标消失的日志盲区。
private func slDockTrace(_ body: String) {
    let path = NSHomeDirectory() + "/Library/Caches/sl-multitask-trace.log"
    let line = String(format: "%.2f %@", Date().timeIntervalSince1970, body)
    var out = ""
    if let existing = try? String(contentsOfFile: path, encoding: .utf8), !existing.isEmpty {
        let lines = existing.components(separatedBy: "\n")
        let start = lines.count > 140 ? lines.count - 140 : 0
        for i in start..<lines.count where !lines[i].isEmpty {
            out += lines[i] + "\n"
        }
    }
    out += line + "\n"
    try? out.write(toFile: path, atomically: true, encoding: .utf8)
}

/// 多任务快捷栏（对应 LiveContainer 的 MultitaskDockManager / MultitaskDockView）。
///
/// 这里严格按上游实现：不另建 UIWindow，而是把 hostingController.view 直接加到
/// 当前前台 UIWindow 上。之前用「新建透明窗口 + 不 makeKeyAndVisible」的方式，
/// iOS 不会稳定地把根视图渲染出来，表现就是图标完全不显示；而且 hitFrame 用的是
/// 屏幕坐标，UIKit 传入的是视图自身坐标，点整个栏都收不到事件。
/// 直接挂到 keyWindow 后，视图本身就是 74pt 宽的条，命中区域天然正确。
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

    /// 这里只是「当前主窗口」的弱引用，不再创建独立窗口。
    private weak var window: UIWindow?
    private var hosting: UIHostingController<AnyView>?
    private var watchdog: Timer?
    /// pid 连续判死次数，避免权限弹窗 / 进程组切换瞬态导致 dock 图标被误删
    private var deadStreak: [String: Int] = [:]

    /// 点击启动即占位显示。同一个 id 重复调用会被忽略。
    func addPending(id: String, name: String, icon: Data?) {
        guard !apps.contains(where: { $0.id == id }) else { return }
        apps.append(Entry(id: id, name: name, icon: icon, launcher: nil, pending: true))
        ensureDockView()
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
        ensureDockView()
        layout()
    }

    private func installCallbacks(id: String, launcher: LiveProcessLauncher) {
        launcher.onTerminated = { [weak self] in
            slDockTrace("dock onTerminated 移除图标 id=\(id) pid=\(launcher.pid)")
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
        deadStreak[id] = nil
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
        if let front = UIApplication.shared.windows.first(where: { $0.isKeyWindow }) {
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

    /// 把快捷栏视图挂到主窗口。与上游 MultitaskDockManager.showDock 一致。
    private func ensureDockView() {
        if hosting == nil {
            let controller = UIHostingController(
                rootView: AnyView(SLMultitaskDockView().environmentObject(self))
            )
            controller.view.backgroundColor = .clear
            hosting = controller
        }
        guard let view = hosting?.view else { return }

        // 关键：不要每次都重新找 keyWindow。定位权限弹窗 / 系统 alert 会成为临时
        // keyWindow，若此时 layout 被触发，dock 会被移过去；弹窗消失后 dock 一起消失
        // （「打开后几秒图标就没了」正是这个）。已挂好且原 window 仍在就固定不动。
        if let current = window, view.superview === current,
           UIApplication.shared.windows.contains(current) {
            return
        }

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first
        // 优先取有 rootViewController 的 window：那才是承载 guest 虚拟窗口的宿主主 window，
        // 而不是系统权限弹窗那种临时 window。
        let key = scene?.windows.first(where: { $0.rootViewController != nil })
            ?? scene?.windows.first
            ?? UIApplication.shared.windows.first(where: { $0.isKeyWindow })
        guard let key else { return }
        if view.superview !== key {
            key.addSubview(view)
        }
        window = key
    }

    /// 重新计算窗口尺寸/位置。没有窗口时（全部关闭）直接隐藏。
    func layout() {
        ensureDockView()
        guard let hosting, let window else { return }
        let icon: CGFloat = 46
        let button: CGFloat = 34
        let spacing: CGFloat = 8
        let iconCount = isCollapsed ? 0 : apps.count
        let buttons = isCollapsed ? 1 : 2
        let height = 18 + CGFloat(buttons) * button
            + CGFloat(max(0, buttons + iconCount - 1)) * spacing
            + CGFloat(iconCount) * icon
        let width: CGFloat = 76
        let screen = window.bounds
        var frame = hosting.view.frame
        let x: CGFloat = frame.isEmpty || frame.midX >= screen.width / 2
            ? screen.width - width - 4 : 4
        let y = min(max(56, screen.height - height - 24),
                   max(56, frame.isEmpty ? (screen.height - height) / 2 : frame.midY - height / 2))
        hosting.view.frame = CGRect(x: x, y: y, width: width, height: height)
        hosting.view.isHidden = apps.isEmpty
        // 必须压在 guest 虚拟窗口之上；keyWindow.addSubview 默认已在 rootVC 之上，
        // 这里再抬一次，避免某些 SwiftUI 重建把 dock 盖回去。
        hosting.view.superview?.bringSubviewToFront(hosting.view)
    }

    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pruneDead() }
        }
    }

    private func pruneDead() {
        // 启动中的占位（launcher == nil / pending）不清理，交给启动链路的回调收尾。
        // 判据与 AppScene 的 isAppRunning 统一：kill(pid,0) 与 getpgid 都判死才算死，
        // 任一成功即视为存活。裸 getpgid 在进程组瞬态切换时会误判，叠加连续 3 次（6 秒）
        // 才移除，双重保险，避免删掉正常运行中的图标。
        for entry in apps {
            guard let launcher = entry.launcher, !entry.pending else { continue }
            let pid = launcher.pid
            let alive = pid > 0 && (kill(pid, 0) == 0 || getpgid(pid) > 0)
            if alive {
                deadStreak[entry.id] = 0
                continue
            }
            let streak = (deadStreak[entry.id] ?? 0) + 1
            deadStreak[entry.id] = streak
            slDockTrace("dock pruneDead 判死 id=\(entry.id) pid=\(pid) streak=\(streak)")
            if streak >= 3 { remove(id: entry.id) }
        }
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
                        SLAppIcon(data: app.icon, size: 46)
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
                    .frame(width: 46, height: 46)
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
        .padding(.vertical, 9)
        .frame(width: 76)
        // 深色实底：ultraThinMaterial 在白底页面上几乎透明，
        // 白色图标/按钮会“消失”，看起来就像快捷栏没显示。
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.black.opacity(0.72))
                .shadow(color: .black.opacity(0.35), radius: 12, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.22), lineWidth: 0.8)
        )
        .gesture(
            DragGesture(minimumDistance: 8)
                .onEnded { value in dock.move(by: value.translation) }
        )
        .onChange(of: dock.isCollapsed) { _, _ in dock.layout() }
    }
}
