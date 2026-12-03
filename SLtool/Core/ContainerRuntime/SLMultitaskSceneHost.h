#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 承载所有虚拟窗口的透明容器（对应上游 VirtualWindowsHostView）：加到宿主主窗口
/// 的 rootViewController.view 上，本身不接收触摸，只有子窗口区域响应，其余点击透传
/// 给下面的 SwiftUI 界面。
@interface SLVirtualWindowsHostView : UIView
@end

/// 把一个已经通过 NSExtension 拉起的 LiveProcess 进程的 UI 托管到宿主窗口里。
///
/// 完整对齐 LiveContainer 的 virtualWindow 模式：
///   SLVirtualWindowsHostView（透明承载）
///     → SLMultitaskSceneHost.view（UIStackView 装饰窗口：导航栏 + 拖拽 + 缩放手柄，
///       等价上游 DecoratedAppSceneViewController）
///       → hostingController.sceneViewController.view（guest 场景，Auto Layout 约束）
///
/// 场景托管用 FrontBoard 的 FBProcessManager 注册子进程，再用
/// _UISceneHostingController 创建并托管子场景（本 App 最低 iOS 26，无 legacy 分支），
/// 并带 UIKitFixesInit swizzle。
@interface SLMultitaskSceneHost : UIViewController

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                  displayName:(NSString *)displayName NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil
                         bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;

/// 场景托管完成（成功 error=nil）或失败时回调。主线程。
@property (nonatomic, copy, nullable) void (^onReady)(NSError * _Nullable error);

/// 用户点了装饰窗口的「关闭」。宿主靠它回收进程与多任务快捷栏条目。
@property (nonatomic, copy, nullable) void (^onTerminate)(void);

/// 装饰窗口最小化 / 恢复（点窗口的「-」或从快捷栏点回来）。宿主靠它同步快捷栏图标状态。
@property (nonatomic, copy, nullable) void (^onMinimized)(BOOL minimized);

/// 场景建立入口。严格对齐 LiveContainer：launch 拿到 PID、窗口进入层级后
/// 立刻调用，中间不再多绕 runloop。幂等，重复调用只会建一次场景。
- (void)startHosting;

/// 结束子进程并移除装饰窗口。
- (void)shutdown;

/// 装饰窗口交互（对应 DecoratedAppSceneViewController）。
- (void)bringToFront;
- (void)setMinimized:(BOOL)minimized;
- (void)minimizeWindow;
- (void)maximizeWindow;

@end

NS_ASSUME_NONNULL_END
