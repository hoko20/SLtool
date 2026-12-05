#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// LiveProcess.appex 的启动器（多任务用）。
///
/// 默认不启用：只有 `PlugIns/LiveProcess.appex` 真的打进包时 `isAvailable` 才为 YES。
/// NSExtension 相关调用全部走 NSClassFromString + objc_msgSend，不声明类，
/// 所以包里没有 appex 时这段代码完全不参与运行，对现有单进程链路零影响。
///
/// 启动链路（与 LiveContainer 的 AppSceneViewController 一致）：
///   NSExtension extensionWithIdentifier:
///   → beginExtensionRequestWithInputItems（userInfo 带 selected / selectedContainer /
///     lcHomePath / bookmarks）
///   → pidForRequestIdentifier 拿 PID
///   → SLMultitaskSceneHost 用 FrontBoard 注册子进程并托管它的 UIScene
///   → 在宿主的独立 UIWindow 里显示 guest 界面
///
/// 只拉进程不托管场景是不够的：PID 有了，屏幕上什么都不会出现。
/// 配置走 NSExtensionContext 而不是 XPC，因此不依赖 App Group。
@interface LiveProcessLauncher : NSObject

/// 包里有没有可用的 appex
+ (BOOL)isAvailable;

/// 为一个已解包的 guest 启动独立进程。
/// @param bundlePath    guest `.app` 的绝对路径
/// @param containerPath guest 的 HOME（数据容器），不存在会创建
/// @param completion    主线程回调；成功时 pid > 0
- (void)launchGuestAtBundlePath:(NSString *)bundlePath
                  containerPath:(NSString *)containerPath
                     completion:(void (^)(pid_t pid, NSError * _Nullable error))completion;

/// 结束这个 guest 进程
- (void)terminate;

/// 把这个 guest 窗口提到最前面（多任务快捷栏点击图标时调用）
- (void)bringToFront;

/// 临时收起这个 guest 窗口，进程继续运行；再点快捷栏图标即可恢复
- (void)setMinimized:(BOOL)minimized;

@property (nonatomic, readonly) pid_t pid;
/// 窗口创建后直接最大化（主按钮启动时用；从菜单手动多开则保持小窗）
@property (nonatomic) BOOL launchMaximized;
@property (nonatomic, readonly, nullable) UIWindow *guestWindow;
@property (nonatomic, readonly, copy) NSString *dataUUID;
/// 窗口被关闭（用户点关闭按钮 / 宿主主动 terminate）后回调，主线程
@property (nonatomic, copy, nullable) void (^onTerminated)(void);
/// 窗口被最小化 / 恢复（点窗口的「-」按钮）后回调，主线程，用于同步快捷栏图标状态
@property (nonatomic, copy, nullable) void (^onMinimized)(BOOL minimized);

@end

NS_ASSUME_NONNULL_END
