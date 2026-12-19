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

/// 承载 dock 的原生容器：在 UIKit 层 override hitTest，保证快捷栏矩形内的触摸
/// 绝不被下层视图抢走。
///
/// 根因：`UIHostingController.view` 的 hitTest 依赖 SwiftUI 内容，SwiftUI 的
/// `.background` 圆角矩形和图标之间的间隙**不参与命中**，返回 nil。window 于是
/// 把触摸交给下层的 App 卡片 —— 表现就是「点 dock 却弹出下层 App 的长按菜单」，
/// 同时下层列表的滚动 pan 抢走手势，dock 自己反而拖不动。
/// 这里在 UIKit 层兜底：矩形内先让 SwiftUI 按钮命中，命中不到就返回容器自己
/// 把触摸吞掉，绝不返回 nil 穿透；矩形外照常返回 nil，不影响列表点击。
private final class SLDockContainerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, alpha > 0.01,
              bounds.contains(point) else { return nil }
        // 先让 SwiftUI 子视图（图标按钮 / peek 耳朵 / contextMenu）命中。
        if let hit = super.hitTest(point, with: event), hit !== self {
            return hit
        }
        // SwiftUI 在背景、间隙处没有内容 → 吞掉触摸，防止穿透到下层列表。
        return self
    }
}

/// 多任务快捷栏（对应 LiveContainer 的 MultitaskDockManager / MultitaskDockView）。
///
/// 不另建 UIWindow：hostingController.view 装进 SLDockContainerView（override
/// hitTest 防触摸穿透），再把容器加到前台 UIWindow。之前用「新建透明窗口」的方式
/// iOS 不稳定渲染；后来直接把 hosting.view 挂 window，SwiftUI 背景不参与命中导致
/// 点间隙穿透到下层 App 卡片。现在容器在 UIKit 层兜底，手势全部走 SwiftUI
/// DragGesture（对齐 LC），与图标点击共存于同一套手势系统。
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

    /// 尺寸与隐藏交互阈值。思路对齐 LiveContainer 的 Constants：
    /// 显示时贴屏幕侧边、可上下拖动；向外甩到边缘即隐藏，只留一条 peek「耳朵」，
    /// 点耳朵或从耳朵向内滑即可唤出（对应 LC 的 isDockHidden + handleSwipeToHideOrShowGesture）。
    private enum Metrics {
        static let expandedWidth: CGFloat = 76
        static let peekWidth: CGFloat = 26
        static let peekHeight: CGFloat = 52
        static let icon: CGFloat = 46
        static let button: CGFloat = 34
        static let spacing: CGFloat = 8
        static let verticalPadding: CGFloat = 18
        static let edgeInset: CGFloat = 4
        /// 隐藏态从 peek 向内滑唤出的位移阈值。
        static let revealThreshold: CGFloat = 18
    }

    @Published private(set) var apps: [Entry] = []
    @Published var isCollapsed = false
    /// 是否隐藏到屏幕边缘（LC 的 isDockHidden）。隐藏时只留 peek 小条。
    @Published var isDockHidden = false
    /// 停靠侧：true=右侧（与初始位置一致）。隐藏的 peek 也贴这一侧。
    private(set) var isOnRight = true
    /// 记住用户拖到的纵向中心，折叠/隐藏后保持同一高度。
    private var dockOriginY: CGFloat?

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    /// 带弹簧动画的重新布局（对齐 LC applyNewFrame）。拖动跟手阶段不用它，
    /// 只在隐藏/唤出/换边这类「落位」场景调用。
    private func animateLayout() {
        UIView.animate(
            withDuration: 0.3,
            delay: 0,
            usingSpringWithDamping: 0.8,
            initialSpringVelocity: 0.3,
            options: .curveEaseOut,
            animations: { [weak self] in self?.layout() }
        )
    }

    /// 收起到屏幕边缘（对齐 LC hideDockToSide），只留 peek 小条。
    func hideDock() {
        guard !isDockHidden else { return }
        dockOriginY = container?.frame.midY
        isDockHidden = true
        haptic(.medium)
        animateLayout()
    }

    /// 从边缘唤出（对齐 LC showDockFromHidden）。
    func revealDock() {
        guard isDockHidden else { return }
        isDockHidden = false
        haptic(.light)
        animateLayout()
    }

    /// 折叠/展开（保留触点反馈，统一走 layout）。
    func toggleCollapse() {
        isCollapsed.toggle()
        haptic()
        layout()
    }

    /// 这里只是「当前主窗口」的弱引用，不再创建独立窗口。
    private weak var window: UIWindow?
    /// 原生容器：承载 hosting.view，override hitTest 防止触摸穿透到下层列表。
    /// 所有 frame / transform / 手势都作用在它上面，hosting.view 只填满容器。
    private var container: SLDockContainerView?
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
        if let view = container {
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

    // 拖动起点 frame：由 SwiftUI DragGesture onChanged 首帧记录，仅用于
    // 落位决策与计算 offset 动画目标；跟手阶段不改 frame（见 SLMultitaskDockView）。
    private var dragStartFrame: CGRect?
    /// isDragging + dragSeq：区分每次拖动的「首帧」。onEnded 到 commitDrag 之间
    /// 有 0.34s 动画窗口，若用户快速再次拖动，必须让新拖动重置起点、并让旧的
    /// 延迟 commit 因代次不符被丢弃，否则新拖动会用旧起点、旧落点覆盖新位置。
    private var isDragging = false
    private var dragSeq: UInt = 0

    /// 拖动落位决策。SwiftUI 只把 .offset 动画到 animatedOffset，动画结束再
    /// commitDrag 写真实 frame —— 视觉连续、手势坐标系不漂，消除抖动。
    struct DragDecision {
        var targetFrame: CGRect
        var animatedOffset: CGSize
        /// 隐藏/唤出时尺寸突变（76 ↔ 26），offset 动画反而跳变，直接落位交给
        /// SwiftUI 的 `.animation(value: isDockHidden)` 过渡。
        var commitImmediately: Bool
    }

    /// onChanged 首帧记录起始 frame；跟手位移由 SwiftUI .offset 承担，
    /// 绝不在 onChanged 里改 container.frame —— 手势挂在这个 frame 里的
    /// SwiftUI 视图上，改 frame 会让手势参考系漂移，形成「改 frame → translation
    /// 跳变 → 再改 frame」的反馈回路，表现就是拖动时持续抖动闪。
    func beginDrag() {
        guard !isDragging, let view = container else { return }
        isDragging = true
        dragSeq &+= 1
        dragStartFrame = view.frame
        view.superview?.bringSubviewToFront(view)
    }

    /// 当前拖动代次：onEnded 时捕获，延迟 commit 时校验，防止旧落点覆盖新拖动。
    func currentDragSeq() -> UInt { dragSeq }

    /// 隐藏态只允许横向朝内跟手，避免反向拖时 peek 跑出屏幕。
    func dragTranslation(_ t: CGSize) -> CGSize {
        guard isDockHidden else { return t }
        let inward = isOnRight ? min(0, t.width) : max(0, t.width)
        return CGSize(width: inward, height: 0)
    }

    /// 计算 dock 目标 frame（隐藏 peek 或显示态），midY 为纵向中心。
    /// layout 与拖动落位共用同一套尺寸计算，避免两处算法漂移。
    private func frame(isHidden: Bool, midY: CGFloat,
                       in screen: CGRect, safe: UIEdgeInsets) -> CGRect {
        if isHidden {
            let size = CGSize(width: Metrics.peekWidth, height: Metrics.peekHeight)
            let x = isOnRight ? screen.width - size.width - safe.right : safe.left
            let minY = safe.top + 8
            let maxY = max(minY, screen.height - size.height - safe.bottom - 8)
            return CGRect(x: x, y: min(maxY, max(minY, midY - size.height / 2)),
                          width: size.width, height: size.height)
        }
        let iconCount = isCollapsed ? 0 : apps.count
        let buttons = isCollapsed ? 2 : 3
        let height = Metrics.verticalPadding + CGFloat(buttons) * Metrics.button
            + CGFloat(max(0, buttons + iconCount - 1)) * Metrics.spacing
            + CGFloat(iconCount) * Metrics.icon
        let width = Metrics.expandedWidth
        let x = isOnRight
            ? screen.width - width - Metrics.edgeInset - safe.right
            : Metrics.edgeInset + safe.left
        let minY = safe.top + 8
        let maxY = max(minY, screen.height - height - safe.bottom - 8)
        return CGRect(x: x, y: min(maxY, max(minY, midY - height / 2)),
                      width: width, height: height)
    }

    /// 拖动结束：对齐 LC 的边缘交互判定（甩出边缘隐藏 / 向内唤出 / 过中线换边 / 纵向归位）。
    /// 只改状态并返回目标 frame，不写 container.frame、不触发 layout。
    func resolveDrag(translation: CGSize, predicted: CGSize) -> DragDecision {
        // 拖动已结束（手指抬起）：允许下一次 beginDrag 重置起点。
        isDragging = false
        guard let window, let base = dragStartFrame else {
            dragStartFrame = nil
            return DragDecision(targetFrame: container?.frame ?? .zero,
                                animatedOffset: .zero, commitImmediately: true)
        }
        let screen = window.bounds
        let safe = window.safeAreaInsets

        // 隐藏态：往内拖过阈值或带明显惯性即唤出，否则弹回隐藏位。
        if isDockHidden {
            let inward = isOnRight ? max(0, -translation.width) : max(0, translation.width)
            let inwardP = isOnRight ? max(0, -predicted.width) : max(0, predicted.width)
            if inward > Metrics.revealThreshold || inwardP > Metrics.revealThreshold * 2 {
                isDockHidden = false
                haptic(.light)
            }
            let target = frame(isHidden: isDockHidden, midY: base.midY,
                               in: screen, safe: safe)
            return DragDecision(targetFrame: target,
                                animatedOffset: CGSize(width: target.origin.x - base.origin.x,
                                                       height: target.origin.y - base.origin.y),
                                commitImmediately: true)
        }

        // 1) 朝当前所在侧屏幕外甩 → 隐藏（LC handleSwipeToHideOrShowGesture）。
        let onRight = base.midX > screen.width / 2
        let outward = onRight ? translation.width : -translation.width
        let outwardP = onRight ? predicted.width : -predicted.width
        if outward > 55 || outwardP > 90 {
            isOnRight = onRight
            isDockHidden = true
            haptic(.medium)
            let target = frame(isHidden: true, midY: base.midY, in: screen, safe: safe)
            return DragDecision(targetFrame: target, animatedOffset: .zero,
                                commitImmediately: true)
        }

        // 2) 拖过屏幕中线 → 换侧。**对齐 LC isPositionChangeGesture**：
        //    a. 横向位移必须占主导，纯上下拖动不换边（原来没这个门闩，纵向拖
        //       带一点横向抖动就换边，视觉上就是「上下拖乱跳」）；
        //    b. 只比 origin.x，不再加 base.width —— 旧代码要求「整个 dock 右边缘
        //       过中线」，等于比 LC 多拖一整个 dock 宽度（76pt），这就是
        //       「往左拖始终拖不过去、松手弹回右边」的直接原因。
        let horizontal = abs(translation.width)
        let vertical = abs(translation.height)
        var crossed = false
        if horizontal > vertical {
            let draggedX = base.origin.x + translation.width
            crossed = onRight
                ? draggedX < screen.width / 2
                : draggedX + base.width > screen.width / 2
        }
        if crossed { isOnRight = !onRight }

        // 3) 纵向落到当前落点，clamp 到安全区后写回 dockOriginY 保持。
        let proposedMidY = base.origin.y + translation.height + base.height / 2
        let target = frame(isHidden: false, midY: proposedMidY, in: screen, safe: safe)
        dockOriginY = target.midY
        haptic()
        return DragDecision(targetFrame: target,
                            animatedOffset: CGSize(width: target.origin.x - base.origin.x,
                                                   height: target.origin.y - base.origin.y),
                            commitImmediately: false)
    }

    /// SwiftUI offset 动画结束后写入真实 frame，并清掉拖动起点。
    /// - Parameter seq: onEnded 时捕获的代次；若期间已开启新拖动则丢弃本次落位，
    ///   避免旧的延迟 commit 把新拖动的位置覆盖掉。
    func commitDrag(frame: CGRect, seq: UInt? = nil) {
        if let seq, seq != dragSeq { return }
        guard let container else { dragStartFrame = nil; return }
        container.transform = .identity
        container.frame = frame
        container.superview?.bringSubviewToFront(container)
        dragStartFrame = nil
    }

    /// 把快捷栏视图挂到主窗口。与上游 MultitaskDockManager.showDock 一致。
    private func ensureDockView() {
        if container == nil {
            let c = SLDockContainerView()
            c.backgroundColor = .clear
            container = c
        }
        guard let container else { return }

        if hosting == nil {
            let controller = UIHostingController(
                rootView: AnyView(SLMultitaskDockView().environmentObject(self))
            )
            controller.view.backgroundColor = .clear
            // hosting.view 只负责渲染，填满容器；触摸命中交给容器 override hitTest 兜底。
            controller.view.frame = container.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(controller.view)
            hosting = controller
        }

        // 拖动改由 SwiftUI DragGesture 驱动（对齐 LC MultitaskDockSwiftView），
        // 不再挂原生 UIPanGestureRecognizer——原生 pan 与 SwiftUI Button 混用正是
        // 「点图标穿透到下层 App / 拖不动」的根因。

        // 关键：不要每次都重新找 keyWindow。定位权限弹窗 / 系统 alert 会成为临时
        // keyWindow，若此时 layout 被触发，dock 会被移过去；弹窗消失后 dock 一起消失
        // （「打开后几秒图标就没了」正是这个）。已挂好且原 window 仍在就固定不动。
        if let current = window, container.superview === current,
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
        if container.superview !== key {
            key.addSubview(container)
        }
        window = key
    }

    /// 重新计算窗口尺寸/位置。没有窗口时（全部关闭）直接隐藏。
    func layout() {
        ensureDockView()
        guard let container, let window else { return }
        container.transform = .identity
        let screen = window.bounds
        let safe = window.safeAreaInsets
        container.isHidden = apps.isEmpty

        let midY = dockOriginY ?? (screen.height - safe.top - safe.bottom) / 2
        // 与拖动落位共用同一套尺寸计算：隐藏 peek / 显示态分别摆到当前侧边缘，
        // 纵向沿用用户上次落点，clamp 到安全区。
        container.frame = frame(isHidden: isDockHidden, midY: midY,
                                in: screen, safe: safe)
        // 必须压在 guest 虚拟窗口之上；keyWindow.addSubview 默认已在 rootVC 之上，
        // 这里再抬一次，避免某些 SwiftUI 重建把 dock 盖回去。
        container.superview?.bringSubviewToFront(container)
    }

}

/// 快捷栏本体：收起按钮、隐藏按钮、全部收起按钮，以及每个运行中窗口的应用图标。
/// 隐藏态只渲染一条边缘 peek「耳朵」（对齐 LC 的 CollapsedDockView），点它或从边缘往内拖即可唤出。
struct SLMultitaskDockView: View {
    @EnvironmentObject private var dock: SLMultitaskDock

    /// 跟手位移**只作用在 SwiftUI 渲染层**（.offset），不碰 UIKit frame。
    /// 这是「拖动抖动闪」的根治点：手势挂在这个视图上，若在 onChanged 里改
    /// 承载它的 container.frame，视图坐标系跟着漂，下一帧 translation 跳变，
    /// 又改 frame……形成反馈回路。对齐 LC MultitaskDockSwiftView：只 offset，
    /// onEnded 才把 frame 一次性落到目标位。
    @State private var dragOffset = CGSize.zero

    var body: some View {
        ZStack {
            if dock.isDockHidden {
                peekBody
            } else {
                expandedBody
            }
        }
        // 对齐 LC MultitaskDockSwiftView：拖动用 SwiftUI DragGesture，
        // 与内部 Button 点击同属一套手势系统，轻点（<5pt）不会触发拖动。
        .contentShape(Rectangle())
        // 用 simultaneousGesture 而非 gesture：后者会压制子 Button 的点击。
        .simultaneousGesture(
            DragGesture(minimumDistance: 5)
                .onChanged { value in
                    dock.beginDrag()
                    // 只写 offset，绝不在这里改 container.frame（否则抖动）。
                    dragOffset = dock.dragTranslation(value.translation)
                }
                .onEnded { value in
                    let predicted = CGSize(
                        width: value.predictedEndLocation.x - value.startLocation.x,
                        height: value.predictedEndLocation.y - value.startLocation.y
                    )
                    // 先捕获代次：resolveDrag 会把 isDragging 置回 false，
                    // 期间若用户再次拖动，代次变化让旧 commit 自动失效。
                    let seq = dock.currentDragSeq()
                    let decision = dock.resolveDrag(translation: value.translation,
                                                    predicted: predicted)
                    if decision.commitImmediately {
                        // 隐藏/唤出尺寸突变：直接落位，交给 isDockHidden 的
                        // SwiftUI animation 过渡，避免 offset 动画期间尺寸跳变。
                        dragOffset = .zero
                        dock.commitDrag(frame: decision.targetFrame, seq: seq)
                    } else {
                        // 先把 offset 动画到目标落点（视觉跟手到最终位置），
                        // 动画结束后把真实 frame 写到位并把 offset 归零——
                        // 两者的视觉位置一致，切换无缝。
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                            dragOffset = decision.animatedOffset
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                            guard seq == dock.currentDragSeq() else { return }
                            dock.commitDrag(frame: decision.targetFrame, seq: seq)
                            dragOffset = .zero
                        }
                    }
                }
        )
        // 渲染层跟手位移：不参与布局、不改坐标系，跟手丝滑不抖。
        .offset(dragOffset)
        .animation(.easeInOut(duration: 0.22), value: dock.isDockHidden)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: dock.isCollapsed)
    }

    /// 隐藏到边缘后残留的小条。chevron 指向屏内，暗示「往里拖/点一下唤出」。
    private var peekBody: some View {
        Button {
            dock.revealDock()
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.black.opacity(0.42))
                Image(systemName: dock.isOnRight ? "chevron.left" : "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
        .frame(width: 26, height: 52)
        .contentShape(Rectangle())
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.8)
        )
        .accessibilityLabel("显示多任务快捷栏")
    }

    private var expandedBody: some View {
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

            // 隐藏到边缘：对齐 LC 的 hideDockToSide，与折叠（收成一条）是两种不同状态。
            Button {
                dock.hideDock()
            } label: {
                Image(systemName: dock.isOnRight ? "arrow.right.to.line" : "arrow.left.to.line")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 26)
                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("隐藏到边缘")

            Button {
                dock.toggleCollapse()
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
        // 折叠状态变化由 toggleCollapse() 内部统一 layout，避免重复触发。
    }
}
