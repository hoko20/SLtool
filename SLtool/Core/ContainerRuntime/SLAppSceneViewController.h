#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class SLAppSceneViewController;

/// 逐行对应 LiveContainer 的 AppSceneViewControllerDelegate。
@protocol SLAppSceneViewControllerDelegate <NSObject>
- (void)slAppSceneVC:(SLAppSceneViewController *)vc didInitializeWithError:(nullable NSError *)error;
- (void)slAppSceneVCWillActivateScene:(SLAppSceneViewController *)vc;
- (void)slAppSceneVC:(SLAppSceneViewController *)vc
 didUpdateFromSettings:(id)settings
   transitionContext:(nullable id)context
 lifecycleActionType:(uint32_t)actionType;
- (void)slAppSceneVCAppDidExit:(SLAppSceneViewController *)vc;
@end

/// 对应 LiveContainer 的 AppSceneViewController。
///
/// 只负责「把 LiveProcess 进程的 FBScene 托管成 UIView」这一件事：
/// 注册进程 → RBS/FBProcessManager → _UISceneHostingController →
/// sceneViewController.view → settings/frame 同步 → 进程退出清理。
/// 窗口装饰、导航栏、拖动缩放全部由 SLDecoratedAppSceneViewController 负责，
/// 与上游的文件边界保持一致。
@interface SLAppSceneViewController : UIViewController

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                   bundleId:(NSString *)bundleId
                   delegate:(id<SLAppSceneViewControllerDelegate>)delegate NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil
                         bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;

@property (nonatomic) pid_t pid;
@property (nonatomic) CGFloat scaleRatio;
@property (nonatomic, weak, nullable) id<SLAppSceneViewControllerDelegate> delegate;
@property (nonatomic, readonly) NSString *dataUUID;
@property (nonatomic, readonly) NSString *bundleId;

/// guest 场景真正绘制出来的那个 view（hostingController.sceneViewController.view）。
@property (nonatomic, readonly, nullable) UIView *contentView;
@property (nonatomic, readonly, nullable) id presenter;
@property (nonatomic, readonly, nullable) NSString *sceneID;

/// 上游同款：settings 副本上跑 block，再把结果 frame 写回 contentView。
- (void)updateSettingsWithBlock:(void (^)(id settings))block;

/// 上游同款：带 50ms 防抖的 frame 更新（viewWillLayoutSubviews / 缩放用）。
- (void)updateFrameWithSettingsBlock:(nullable void (^)(id settings))block;
@property (nonatomic) BOOL shouldSkipDebounceOnce;

/// 跳过防抖，立刻把当前几何写进 scene 并同步 contentView。
/// 连续拖动缩放时每次都会顶掉防抖 token，防抖版本要等停手 50ms 才生效，
/// 结果 guest 全程停在旧尺寸，窗口右侧/底部露出白边。
/// 实时缩放、回到前台等场景用它。
- (void)updateFrameImmediately;

/// 场景真正建好（contentView 已拿到、settings 已 configure）或失败时回调。
/// 上层必须用这个回调判断「窗口可用」，不能只看 PID。
@property (nonatomic, copy, nullable) void (^onSceneSetUp)(NSError * _Nullable error);

- (BOOL)isAppRunning;
- (void)terminate;

/// 上游 AppSceneViewController.setBackgroundNotificationEnabled: 的 hosting 分支
/// 只做一件事：直接往真实 FBScene 写 foreground=YES + deactivationReasons=0。
/// 这里把它独立出来，用于
///   1. 场景 settings diff 报告了 deactivation（系统把我们的子场景当后台）之后的拉回；
///   2. 窗口从最小化恢复时。
/// 只在「进程还活着 + 窗口可见」时执行，不会凭空造前台状态。
- (void)assertSceneForeground;

/// 结束 guest 的方式。默认是 kill(pid, SIGTERM/SIGKILL)，但沙盒里对别人家的
/// 进程发信号经常 EPERM。启动器会注入上游同款实现（NSExtension 的 _kill:），
/// 走扩展宿主发信号，权限一定够。
@property (nonatomic, copy, nullable) void (^guestTerminationHandler)(void);

/// 上游 appTerminationCleanUp：销毁场景、invalidate hosting、通知 delegate。
/// 只应由「进程真的退出」或「用户点关闭」触发。
- (void)appTerminationCleanUp;

@end

NS_ASSUME_NONNULL_END
