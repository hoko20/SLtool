#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 把一个已经通过 NSExtension 拉起的 LiveProcess 进程的 UI 托管到宿主窗口里。
///
/// 只拉起 appex 是不够的：扩展进程可以正常跑 guest，但它的界面需要一个
/// `UIScene` 才能显示。LiveContainer 的做法是用 FrontBoard 的
/// `FBProcessManager` 注册子进程，再用 `_UISceneHostingController` 创建并托管
/// 子场景。本 App 最低 iOS 26，已移除 iOS 18 以下的 legacy 分支，逐行对齐
/// 上游 AppSceneViewController 的 hosting 路径，并带 UIKitFixesInit swizzle。
@interface SLMultitaskSceneHost : UIViewController

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                  displayName:(NSString *)displayName NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil
                         bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;

/// 场景托管完成（成功 error=nil）或失败时回调。主线程。
@property (nonatomic, copy, nullable) void (^onReady)(NSError * _Nullable error);

/// 用户点了托管窗口上的「关闭」。宿主靠它回收进程与多任务快捷栏条目。
@property (nonatomic, copy, nullable) void (^onTerminate)(void);

/// 场景建立入口。严格对齐 LiveContainer：launch 拿到 PID、窗口进入层级后
/// 立刻调用，中间不再多绕 runloop（多绕一次会让 guest 在 FrontBoard 注册前
/// 就被系统回收，表现为 handleForPredicate 报 "Process is no longer running"）。
/// 幂等，重复调用只会建一次场景。
- (void)startHosting;

/// 结束子进程并关闭窗口。
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
