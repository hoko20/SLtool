#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class SLAppSceneViewController;

/// 逐行对应 LiveContainer 的 DecoratedAppSceneViewController：
/// UIStackView（导航栏 + 内容区）+ 拖动 + 缩放 + 最大/最小化。
/// 场景本身完全交给 SLAppSceneViewController，窗口装饰只管 frame。
@interface SLDecoratedAppSceneViewController : UIViewController

- (instancetype)initWithWindowName:(NSString *)windowName
                          bundleId:(NSString *)bundleId
                          dataUUID:(NSString *)dataUUID
                            rootVC:(UIViewController *)rootVC
                         hostView:(UIView *)hostView
                               pid:(pid_t)pid NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil
                         bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;

@property (nonatomic, readonly) SLAppSceneViewController *appSceneVC;
@property (nonatomic) pid_t pid;
@property (nonatomic) BOOL isMaximized;
@property (nonatomic) CGFloat scaleRatio;

/// 场景初始化成功 / 失败。
@property (nonatomic, copy, nullable) void (^onReady)(NSError * _Nullable error);
/// 用户点关闭，或 guest 进程退出后窗口被移除。
@property (nonatomic, copy, nullable) void (^onExit)(void);
/// 最小化状态变化，快捷栏用。
@property (nonatomic, copy, nullable) void (^onMinimized)(BOOL minimized);

- (void)closeWindow;
- (void)minimizeWindow;
- (void)maximizeWindow;
- (void)bringToFront;
- (void)setMinimized:(BOOL)minimized;
- (void)updateVerticalConstraints;

@end

NS_ASSUME_NONNULL_END
