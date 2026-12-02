#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 把一个已经通过 NSExtension 拉起的 LiveProcess 进程的 UI 托管到宿主窗口里。
///
/// 只拉起 appex 是不够的：扩展进程可以正常跑 guest，但它的界面需要一个
/// `UIScene` 才能显示。LiveContainer 的做法是用 FrontBoard 的
/// `FBProcessManager` 注册子进程，再用 `_UISceneHostingController`（或
/// `FBSceneManager`）创建并托管子场景。这里移植了同一套链路（只保留
/// iOS 18+ 的 `_UISceneHostingController` 路径，SLtool 最低 iOS 26）。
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

/// 结束子进程并关闭窗口。
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
