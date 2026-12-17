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

/// dock 的原生 pan 手势代理。
/// 关键：dock 是挂在 window 上的独立层，绝不能让它和下面列表的滚动手势同时识别 ——
/// 一旦并存，拖 dock 边缘时列表会跟着滚，表现就是「只能拖图标中间，拖别处在滑列表」。
/// dock 内部 SwiftUI Button 的手势仍允许并存，保证轻点能落到按钮上。
private final class SLDockPanDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // 列表 / 页面的滚动 pan 一律拒绝并存：拖 dock 时下面的 app 列表必须静止。
        if let otherPan = other as? UIPanGestureRecognizer, otherPan.view is UIScrollView {
            return false
        }
        return true
    }
}

/// 多任务快捷栏（对应 LiveContainer 的 MultitaskDockManager / MultitaskDockView）。
///
/// 这里严格按上游实现：不另建 UIWindow，而是把 hostingController.view 直接加到
/// 当前前台 UIWindow 上。之前用「新建透明窗口 + 不 makeKeyAndVisible」的方式，
/// iOS 不会稳定地把根视图渲染出来，表现就是图标完全不显示；而且 hitFrame 用的是
/// 屏幕坐标，UIKit 传入的是视图自身坐标，点整个栏都收不到事件。
/// 直接挂到 keyWindow 后，视图本身就是 74pt 宽的条，命中区域天然正确。
@MainActor
final class SLMultitaskDock: NSObject, ObservableObject {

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
    // 不做轮询判死：上游 MultitaskDockView 没有 getpgid/kill 轮询，图标生命周期
    // 完全由 launcher.onTerminated（进程真退出的权威回调）驱动。0.6.156 日志证明
    // pruneDead 会把活着的进程误判为死（同一秒 appSceneVC running=1，dock 却 streak
    // 累加到 3 删图标），这是"最小化后图标消失"的直接原因。

    /// 点击启动即占位显示。同一个 id 重复调用会被忽略。
    func addPending(id: String, name: String, icon: Data?) {
        guard !apps.contains(where: { $0.id == id }) else { return }
        apps.append(Entry(id: id, name: name, icon: icon, launcher: nil, pending: true))
        ensureDockView()
        layout()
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
        layout()
    }

    /// 点图标：恢复并提到前面。已经在前面时再点一次会收起，和 LiveContainer 的 dock 一致。
    func activate(id: String) {
        guard let index = apps.firstIndex(where: { $0.id == id }),
              let launcher = apps[index].launcher else { return }  // 启动中占位不可切
        slDockTrace("dock activate id=\(id) minimized=\(apps[index].minimized) pid=\(launcher.pid)")
        if apps[index].minimized {
            apps[index].minimized = false
            launcher.setMinimized(false)
        }
        launcher.bringToFront()
        // 快捷栏固定在 window 层，切窗口后要保持它在最上面，避免被刚抬起的窗口盖住
        if let view = hosting?.view {
            view.superview?.bringSubviewToFront(view)
        }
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

    /// 内存压力 / 窗口达上限时回收最小化的后台窗口。
    /// 只动 `minimized == true` 的窗口：用户当前看不见，回收不会打断正在看的应用；
    /// 前台窗口一律保留（旧版「收到内存警告就杀全部」正是白屏的直接原因）。
    /// - Parameter limit: 最多回收几个，默认不限。
    /// - Returns: 被回收窗口的名字。
    @discardableResult
    func reclaimMinimizedWindows(limit: Int = .max) -> [String] {
        guard limit > 0 else { return [] }
        var reclaimed: [String] = []
        for entry in apps where entry.minimized {
            guard reclaimed.count < limit, let launcher = entry.launcher else { continue }
            // 先让登记表把 pid 摘掉（SIGKILL + 同步移除记录），
            // 再收起窗口，避免窗口还要等 1.5s 判活才消失。
            if let record = MultiTaskRegistry.shared.liveEntries()
                .first(where: { $0.pid == launcher.pid }) {
                MultiTaskRegistry.shared.terminate(record)
            }
            launcher.terminate()
            remove(id: entry.id)
            reclaimed.append(entry.name)
        }
        return reclaimed
    }

    /// 原生 pan 手势：直接改 hosting view 的 frame，不经过 SwiftUI 手势 →
    /// 布局 → 再改 frame 的回环，所以跟手、没有延迟；同时支持 2D 自由移动。
    private var panStartFrame: CGRect?
    private var panGestureInstalled = false
    private let panDelegate = SLDockPanDelegate()

    /// 把 origin 夹在窗口安全区内，保证快捷栏不会被拖出屏幕。
    private func clampedOrigin(_ origin: CGPoint,
                               size: CGSize,
                               in screen: CGRect,
                               safe: UIEdgeInsets) -> CGPoint {
        let minX = 4 + safe.left
        let maxX = max(minX, screen.width - size.width - 4 - safe.right)
        let minY = 8 + safe.top
        let maxY = max(minY, screen.height - size.height - 8 - safe.bottom)
        return CGPoint(x: min(maxX, max(minX, origin.x)),
                       y: min(maxY, max(minY, origin.y)))
    }

    @objc private func handleDockPan(_ gesture: UIPanGestureRecognizer) {
        guard let view = hosting?.view, let window else { return }
        switch gesture.state {
        case .began:
            view.transform = .identity
            panStartFrame = view.frame
            view.superview?.bringSubviewToFront(view)
        case .changed:
            guard let base = panStartFrame else { return }
            // translation(in: window) 是稳定的窗口坐标，视图自己移动不会反馈成新位移
            let delta = gesture.translation(in: window)
            let target = CGPoint(x: base.origin.x + delta.x,
                                 y: base.origin.y + delta.y)
            let origin = clampedOrigin(target,
                                       size: base.size,
                                       in: window.bounds,
                                       safe: window.safeAreaInsets)
            // 拖动过程只改 transform（GPU 合成，不触发布局/重绘），
            // 直接改 frame 会让里面的 SwiftUI 内容每次事件都重新布局，看起来有延迟。
            view.transform = CGAffineTransform(translationX: origin.x - base.origin.x,
                                               y: origin.y - base.origin.y)
        case .ended, .cancelled, .failed:
            guard let base = panStartFrame else { return }
            let delta = gesture.translation(in: window)
            let target = CGPoint(x: base.origin.x + delta.x,
                                 y: base.origin.y + delta.y)
            let origin = clampedOrigin(target,
                                       size: base.size,
                                       in: window.bounds,
                                       safe: window.safeAreaInsets)
            // transform 归零和 frame 落位在同一次提交里完成，视觉上不会跳
            view.transform = .identity
            view.frame = CGRect(origin: origin, size: base.size)
            panStartFrame = nil
        default:
            break
        }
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

        if !panGestureInstalled {
            // cancelsTouchesInView = false：拖动时仍允许里面的按钮收到点击；
            // pan 只有在明显移动后才接管，轻点图标不会误触发拖动。
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDockPan(_:)))
            // 允许与列表滚动手势并存：dock 压在可滚动列表上时，两个 pan 不再互相
            // 等待对方失败，拖动跟手、不卡顿。
            pan.delegate = panDelegate
            // 保留 touch 传给内部 SwiftUI 按钮：轻点箭头按钮时 pan 未达位移阈值不会
            // 识别，按钮照常收到点击（这才是「箭头点不动」的正解，不能用 cancels 吞掉）。
            // 列表滑动由 gestureRecognizer(_:shouldRecognizeSimultaneouslyWith:) 单独拒绝。
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            view.addGestureRecognizer(pan)
            panGestureInstalled = true
        }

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
        hosting.view.transform = .identity
        let screen = window.bounds
        let safe = window.safeAreaInsets
        let frame = hosting.view.frame
        // 首次出现默认贴右；之后保留用户拖到的位置，只做边界夹取。
        // 旧逻辑每次 add/remove/折叠都吸回左右边缘，看起来就像只能上下滑。
        let target = frame.isEmpty
            ? CGPoint(x: screen.width - width - 4 - safe.right,
                      y: (screen.height - height) / 2)
            : frame.origin
        let origin = clampedOrigin(target,
                                   size: CGSize(width: width, height: height),
                                   in: screen,
                                   safe: safe)
        hosting.view.frame = CGRect(origin: origin,
                                    size: CGSize(width: width, height: height))
        hosting.view.isHidden = apps.isEmpty
        // 必须压在 guest 虚拟窗口之上；keyWindow.addSubview 默认已在 rootVC 之上，
        // 这里再抬一次，避免某些 SwiftUI 重建把 dock 盖回去。
        hosting.view.superview?.bringSubviewToFront(hosting.view)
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
                    // 长按图标即可看到进程身份：PID 是排查多窗口/闪退的关键信息。
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .font(.system(size: 12, weight: .semibold))
                        if let pid = app.launcher?.pid, pid > 0 {
                            Text("PID \(pid)")
                                .font(.system(size: 11, design: .monospaced))
                        } else {
                            Text("PID — 启动中")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Text(app.id)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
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
            // 让整个矩形都是拖拽命中区：SwiftUI 默认只有实际内容（图标/文字/按钮）
            // 接收手势，图标之间的空白不响应，表现就是「只有拖图标中间才动」。
            .contentShape(Rectangle())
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
        .onChange(of: dock.isCollapsed) { _, _ in dock.layout() }
    }
}
