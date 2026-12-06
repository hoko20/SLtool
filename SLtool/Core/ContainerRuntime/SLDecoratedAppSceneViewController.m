#import "SLDecoratedAppSceneViewController.h"
#import "SLAppSceneViewController.h"
#import "SLFrontBoardPrivate.h"
#import "SLUISceneSupport.h"

#import <objc/message.h>
#import <objc/runtime.h>

@interface SLDecoratedAppSceneViewController () <SLAppSceneViewControllerDelegate>
@property (nonatomic, strong, readwrite) SLAppSceneViewController *appSceneVC;
@property (nonatomic, copy, nullable) NSString *dataUUID;
@property (nonatomic, strong, nullable) UIView *hostView;
@property (nonatomic, strong) UINavigationBar *navigationBar;
@property (nonatomic, strong) UINavigationItem *navigationItem;
@property (nonatomic, strong) UIBarButtonItem *maximizeButton;
@property (nonatomic, strong) UIView *fixedPositionContentView;
@property (nonatomic, strong) SLResizeHandleView *resizeHandle;
@property (nonatomic, strong, nullable) NSArray<NSLayoutConstraint *> *activatedVerticalConstraints;
@property (nonatomic) CGRect originalFrame;
@property (nonatomic) CGRect pinchStartFrame;
@property (nonatomic) BOOL didExit;
@property (nonatomic) BOOL readyReported;
/// 只做收尾的判活定时器：guest 进程真的没了就把窗口关掉。
/// 不做「定时强拉前台」那种保活（那才是偏离上游的补丁）。
@property (nonatomic, strong, nullable) NSTimer *exitWatchdog;
@property (nonatomic) NSInteger missedLivenessChecks;
- (void)setupDecoratedView;
- (CGRect)usableMaxFrame;
- (void)updateMaximizedSafeAreaWithSettings:(SLSLApplicationSceneSettings *)settings;
- (void)updateMaximizedFrameWithSettings:(SLSLApplicationSceneSettings *)settings;
- (void)updateWindowedFrameWithSettings:(SLSLApplicationSceneSettings *)settings;
- (void)moveWindow:(UIPanGestureRecognizer *)sender;
- (void)resizeWindow:(UIPanGestureRecognizer *)sender;
- (void)resizeByPinch:(UIPinchGestureRecognizer *)sender;
- (void)applyWindowSize:(CGSize)size;
- (void)updateOriginalFrame;
- (void)startExitWatchdog;
- (void)stopExitWatchdog;
- (void)checkGuestLiveness;
@end

@implementation SLDecoratedAppSceneViewController

- (instancetype)initWithWindowName:(NSString *)windowName
                          bundleId:(NSString *)bundleId
                          dataUUID:(NSString *)dataUUID
                            rootVC:(UIViewController *)rootVC
                          hostView:(UIView *)hostView
                               pid:(pid_t)pid {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _pid = pid;
        _dataUUID = [dataUUID copy] ?: @"";
        _hostView = hostView;
        _scaleRatio = 1.0;
        _isMaximized = NO;
        self.title = windowName ?: bundleId;

        // 上游 DecoratedAppSceneViewController init 第 23-25 行：
        //   self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
        //   [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
        //   [rootVC addChildViewController:self];
        // 这三句的顺序和时机必须一致，否则 trait collection / safeArea 不会传递。
        self.view = [[UIStackView alloc] initWithFrame:CGRectZero];
        [hostView addSubview:self.view];
        [rootVC addChildViewController:self];
        [self didMoveToParentViewController:rootVC];

        _appSceneVC = [[SLAppSceneViewController alloc] initWithPID:pid
                                                          dataUUID:dataUUID
                                                         bundleId:bundleId
                                                         delegate:self];
        __weak typeof(self) weakSelf = self;
        _appSceneVC.onSceneSetUp = ^(NSError * _Nullable error) {
            SLDecoratedAppSceneViewController *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.readyReported) return;
            strongSelf.readyReported = YES;
            if (!error) [strongSelf startExitWatchdog];
            if (strongSelf.onReady) strongSelf.onReady(error);
        };
        [self setupDecoratedView];
    }
    return self;
}

#pragma mark - 装饰窗口（逐行对照上游 setupDecoratedView）

- (void)setupDecoratedView {
    CGFloat navBarHeight = 44;
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(UIApplication.sharedApplication.statusBarOrientation);
    CGRect frame = CGRectMake(0, 0, isLandscape ? 480 : 320,
                              (isLandscape ? 320 : 480) + navBarHeight);
    CGPoint center = self.hostView.center;
    if (center.x == 0 && center.y == 0) {
        center = CGPointMake(UIScreen.mainScreen.bounds.size.width / 2,
                             UIScreen.mainScreen.bounds.size.height / 2);
    }
    frame.origin = CGPointMake(center.x - frame.size.width / 2,
                               center.y - frame.size.height / 2);
    self.view.frame = frame;

    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = 10;
    self.view.layer.masksToBounds = YES;
    self.view.layer.borderWidth = 1;
    self.view.layer.borderColor = UIColor.secondarySystemBackgroundColor.CGColor;

    // 导航栏
    UINavigationBar *nav = [[UINavigationBar alloc]
        initWithFrame:CGRectMake(0, 0, frame.size.width, navBarHeight)];
    nav.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UINavigationItem *item = [[UINavigationItem alloc] initWithTitle:self.title];
    nav.items = @[item];
    self.navigationBar = nav;
    self.navigationItem = item;

    UIImageConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];

    UIBarButtonItem *minimize = [[UIBarButtonItem alloc]
        initWithImage:[[UIImage systemImageNamed:@"minus.circle"] imageWithConfiguration:config]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(minimizeWindow)];
    minimize.tintColor = UIColor.systemYellowColor;

    self.maximizeButton = [[UIBarButtonItem alloc]
        initWithImage:[[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle"]
            imageWithConfiguration:config]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(maximizeWindow)];
    self.maximizeButton.tintColor = UIColor.systemGreenColor;

    UIBarButtonItem *close = [[UIBarButtonItem alloc]
        initWithImage:[[UIImage systemImageNamed:@"xmark.circle"] imageWithConfiguration:config]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(closeWindow)];
    close.tintColor = UIColor.systemRedColor;

    item.rightBarButtonItems = @[close, self.maximizeButton, minimize];

    UIPanGestureRecognizer *move = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(moveWindow:)];
    move.minimumNumberOfTouches = 1;
    move.maximumNumberOfTouches = 1;
    [nav addGestureRecognizer:move];

    // 上游 131-139：fixedPositionContentView 只负责占内容区高度。
    CGRect contentFrame = CGRectMake(0, 0, frame.size.width, frame.size.height - navBarHeight);
    UIView *fixed = [[UIView alloc] initWithFrame:contentFrame];
    self.fixedPositionContentView = fixed;

    // 上游 120-139：UIStackView 只装 nav + fixed；appSceneVC.view 用约束叠加。
    // self.view 静态类型是 UIView*，需要显式转成 UIStackView 才能用 arranged API。
    UIStackView *stackView = (UIStackView *)self.view;
    stackView.axis = UILayoutConstraintAxisVertical;
    [stackView addArrangedSubview:nav];
    [stackView addArrangedSubview:fixed];
    [self.view sendSubviewToBack:fixed];

    // 上游 151-158：右下角缩放手柄。做成可见的深色圆角块，
    // 否则在白色窗口上几乎看不见，用户会以为不能缩放。
    CGFloat handleSize = 34;
    self.resizeHandle = [[SLResizeHandleView alloc]
        initWithFrame:CGRectMake(frame.size.width - handleSize - 6,
                                 frame.size.height - handleSize - 6,
                                 handleSize, handleSize)];
    UIPanGestureRecognizer *resize = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(resizeWindow:)];
    resize.minimumNumberOfTouches = 1;
    resize.maximumNumberOfTouches = 1;
    [self.resizeHandle addGestureRecognizer:resize];
    [self.view addSubview:self.resizeHandle];

    // 导航栏双指缩放：不抢 guest 内容区手势，拖动标题栏即可整体缩放。
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(resizeByPinch:)];
    [nav addGestureRecognizer:pinch];

    // 上游 163-171：addChild 后再 insert，并加 leading/trailing 约束。
    [self addChildViewController:self.appSceneVC];
    [self.view insertSubview:self.appSceneVC.view atIndex:0];
    self.appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.appSceneVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.appSceneVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    [self updateVerticalConstraints];
    [self updateOriginalFrame];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // 窗口尺寸、导航栏高度都要等布局结束才是最终值。初始 scene settings
    // 可能写的是布局过渡值；这里按真实内容区再补一次，白边不会残留。
    // 走 50ms 防抖版本：尺寸没变化时它会自己跳过，不会制造多余的 settings diff。
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (self.didExit || !self.appSceneVC.contentView) return;
    [self.appSceneVC updateFrameWithSettingsBlock:nil];
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    CGFloat navBarHeight = 44;
    self.navigationBar.alpha = 1;
    self.navigationBar.hidden = NO;
    [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
    self.activatedVerticalConstraints = @[
        [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor
                                                       constant:navBarHeight],
        [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        // 上游同样显式锁死导航栏高度。不锁的话 iOS 26 会按 intrinsic 高度排版，
        // 和这里写死的 44 对不上，内容区高度就被算短，guest 底部露出一条白边。
        [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight],
    ];
    [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];
    [self.view layoutIfNeeded];
}

#pragma mark - 场景尺寸（逐行对照上游 Decorated 380-400）

- (void)slAppSceneVCWillActivateScene:(SLAppSceneViewController *)vc {
    // 上游 375-378：拿 presenter.scene.settings 的副本，走一次 didUpdate 计算初始 frame。
    id settings = SLSceneObject(SLSceneObject(vc.presenter, @"scene"), @"settings");
    id mutable = nil;
    if ([settings respondsToSelector:NSSelectorFromString(@"mutableCopy")]) {
        mutable = [settings mutableCopy];
    }
    [self slAppSceneVC:vc
  didUpdateFromSettings:mutable ?: settings
     transitionContext:nil
   lifecycleActionType:0];
}

- (void)slAppSceneVC:(SLAppSceneViewController *)vc
 didUpdateFromSettings:(id)baseSettings
   transitionContext:(id)context
 lifecycleActionType:(uint32_t)actionType {
    // 上滑进多任务 / 切到后台时，宿主窗口尺寸和 safeAreaInsets 会经过一段过渡值。
    // 这时如果照常按最新几何写 settings.frame，guest 内容会在系统快照动画里反复重排，
    // 视觉上就是窗口底部边缘闪动。冻结几何，只同步外观和 foreground 标记，
    // 回到前台后由 SLAppSceneViewController 的 DidBecomeActive 观察者补一次 frame。
    BOOL hostActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    [vc updateSettingsWithBlock:^(SLSLApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = (NSInteger)self.view.traitCollection.userInterfaceStyle;
        settings.interfaceOrientation = (NSInteger)UIApplication.sharedApplication.statusBarOrientation;
        settings.deviceOrientation = (NSInteger)UIDevice.currentDevice.orientation;
        settings.foreground = YES;
        if (!hostActive) return;

        // 窗口几何只在宿主真正活跃时写入，而且不参与系统过渡的隐式动画：
        // 前台恢复动画期间写的 frame 会被 UIView 动画块带着一起渐变，
        // 窗口下边就会先拉长再回弹，看起来是抖一下。
        [UIView performWithoutAnimation:^{
            if (self.isMaximized) {
                [self updateMaximizedFrameWithSettings:settings];
            } else {
                [self updateWindowedFrameWithSettings:settings];
            }

            // 内容区就是 appSceneVC.view：顶部钉在导航栏下方、底部贴窗口底，
            // 直接用它自己的 bounds，不要再算「窗口高度 - 导航栏高度」——
            // iOS 26 布局早期 navigationBar.frame 可能还不是 44，一旦算短，
            // guest 会在窗口底部永久留一条白边（切前后台还会先抖一下）。
            CGRect contentBounds = self.appSceneVC.view.bounds;
            CGRect newFrame = CGRectMake(0, 0,
                contentBounds.size.width,
                contentBounds.size.height);
            if (contentBounds.size.width <= 0 || contentBounds.size.height <= 0) {
                newFrame = CGRectMake(0, 0, self.view.bounds.size.width,
                                      self.view.bounds.size.height - 44);
            }
            if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)settings.interfaceOrientation)) {
                settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
            } else {
                settings.frame = newFrame;
            }
        }];
    }];
}

- (void)slAppSceneVC:(SLAppSceneViewController *)vc didInitializeWithError:(NSError *)error {
    // 这里只同步 pid；「窗口可用」必须等 onSceneSetUp（contentView 已拿到）。
    dispatch_async(dispatch_get_main_queue(), ^{
        if (error) {
            if (!self.readyReported) {
                self.readyReported = YES;
                if (self.onReady) self.onReady(error);
            }
        } else {
            self.pid = vc.pid;
            [self updateOriginalFrame];
        }
    });
}

#pragma mark - 收尾判活（只关窗口，不保活）

/// guest 进程被系统杀掉（jetsam / 自身崩溃 / 用户从设置页结束）时，FBScene 不会
/// 主动发一个「客户端没了」的 diff，`_performActionsForUIScene` 也就不会被调用，
/// 窗口会一直停在白底上 —— 这正是「开几秒白屏」的第二半：进程死了但窗口不知道。
/// 上游靠 NSExtension 的 requestInterruptionBlock 兜这一下；SLtool 的扩展对象
/// 在启动器里，已经补上了回调（见 LiveProcessLauncher）。这里的定时器是最后一道：
/// 只判活、只关窗口，连续两次判死才动手，判据用 isAppRunning（含 EPERM=活着）。
- (void)startExitWatchdog {
    if (self.exitWatchdog || self.didExit) return;
    __weak typeof(self) weakSelf = self;
    self.exitWatchdog =
        [NSTimer scheduledTimerWithTimeInterval:1.5
                                       repeats:YES
                                         block:^(NSTimer * _Nonnull timer) {
        [weakSelf checkGuestLiveness];
    }];
}

- (void)stopExitWatchdog {
    [self.exitWatchdog invalidate];
    self.exitWatchdog = nil;
    self.missedLivenessChecks = 0;
}

- (void)dealloc {
    // 定时器由 runloop 持有，VC 先走掉的话没人 invalidate，会一直空转。
    [_exitWatchdog invalidate];
}

- (void)checkGuestLiveness {
    if (self.didExit) {
        [self stopExitWatchdog];
        return;
    }
    if ([self.appSceneVC isAppRunning]) {
        self.missedLivenessChecks = 0;
        return;
    }
    self.missedLivenessChecks += 1;
    if (self.missedLivenessChecks < 2) return;
    [self stopExitWatchdog];
    NSLog(@"[SLtool][window] guest 已退出（连续 %ld 次判死），关闭窗口而不是留白底",
          (long)self.missedLivenessChecks);
    [self.appSceneVC appTerminationCleanUp];
}

- (void)slAppSceneVCAppDidExit:(SLAppSceneViewController *)vc {
    [self stopExitWatchdog];
    if (self.didExit) return;
    self.didExit = YES;

    void (^exit)(void) = self.onExit;
    self.onExit = nil;
    if (exit) exit();

    // 上游 Decorated 326-352：先移出 dock，再用 curl up 动画隐藏并移除窗口。
    self.view.layer.masksToBounds = NO;
    [UIView transitionWithView:self.view
                      duration:0.35
                       options:UIViewAnimationOptionTransitionCurlUp
                    animations:^{ self.view.hidden = YES; }
                    completion:^(BOOL finished) {
        [self.view removeFromSuperview];
        [self removeFromParentViewController];
    }];
}

#pragma mark - 窗口操作（逐行对照上游 Decorated 242-324 / 461-590）

- (void)closeWindow {
    if ([self.appSceneVC isAppRunning]) {
        [self.appSceneVC terminate];
    } else {
        // 上游 242-248：进程已退出时直接做本地窗口移除。
        [self slAppSceneVCAppDidExit:self.appSceneVC];
    }
}

- (void)minimizeWindow {
    if (self.view.hidden) return;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformMakeScale(0.1, 0.1);
    } completion:^(BOOL finished) {
        self.view.hidden = YES;
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformIdentity;
        [self.view.superview sendSubviewToBack:self.view];
        if (self.onMinimized) self.onMinimized(YES);
    }];
}

- (void)maximizeWindow {
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        CGRect maxFrame = [self usableMaxFrame];
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width,
                                     self.originalFrame.origin.y * maxFrame.size.height,
                                     self.originalFrame.size.width,
                                     self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            self.view.frame = newFrame;
            self.view.layer.borderWidth = 1;
            self.resizeHandle.alpha = 1;
            [self.view layoutIfNeeded];
            // 动画一开始就按最终尺寸重排 guest，避免 0.3s 动画期间露出旧尺寸的白边
            [self.appSceneVC updateFrameImmediately];
        } completion:^(BOOL finished) {
            self.isMaximized = NO;
            self.maximizeButton.image =
                [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle"];
        }];
    } else {
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            self.isMaximized = YES;
            self.view.layer.borderWidth = 0;
            self.resizeHandle.alpha = 0;
            CGRect maxFrame = [self usableMaxFrame];
            self.view.frame = maxFrame;
            [self.view layoutIfNeeded];
            [self.appSceneVC updateFrameImmediately];
        } completion:^(BOOL finished) {
            self.maximizeButton.image =
                [UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left.circle"];
        }];
    }
}

- (void)bringToFront {
    self.view.hidden = NO;
    self.view.alpha = 1;
    self.view.transform = CGAffineTransformIdentity;
    UIView *superview = self.view.superview;
    [superview bringSubviewToFront:self.view];
    // 兜底再显式抬 layer.zPosition。
    // iOS 18+ 的 _UISceneHostingController 在场景激活/窗口重建时可能重排宿主
    // 视图层级，只改 subview 顺序会出现「点了快捷图标，窗口仍在另一个窗口下面」。
    // 用单调递增的 zPosition 保证最后一次 raise 的一定在最上面。
    static CGFloat SLLastRaisedZPosition = 1000;
    SLLastRaisedZPosition += 1;
    self.view.layer.zPosition = SLLastRaisedZPosition;
    // 收起时场景会被系统降级成后台（窗口不在层级上），恢复后必须把
    // foreground/deactivationReasons 写回去，否则画面停在收起前那一帧/白底。
    [self.appSceneVC assertSceneForeground];
    [self.appSceneVC updateFrameImmediately];
    if (self.onMinimized) self.onMinimized(NO);
}

- (void)setMinimized:(BOOL)minimized {
    if (minimized) {
        self.view.hidden = YES;
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformIdentity;
        if (self.onMinimized) self.onMinimized(YES);
    } else {
        [self bringToFront];
    }
}

- (void)moveWindow:(UIPanGestureRecognizer *)sender {
    if (self.isMaximized) return;
    // 用父视图坐标：窗口自己在移动，用 self.view 会把位移反馈成新的 translation
    UIView *space = self.view.superview ?: self.view;
    CGPoint point = [sender translationInView:space];
    [sender setTranslation:CGPointZero inView:space];

    // 保护区域：和快捷图标一致，窗口不能被拖进状态栏 / 底部 Home 条，
    // 否则会盖住系统手势区，返回、上滑都变得很难点。
    CGRect bounds = [self usableMaxFrame];
    CGRect frame = self.view.frame;
    const CGFloat margin = 4;
    CGFloat minX = CGRectGetMinX(bounds) + margin;
    CGFloat minY = CGRectGetMinY(bounds) + margin;
    CGFloat maxX = CGRectGetMaxX(bounds) - frame.size.width - margin;
    CGFloat maxY = CGRectGetMaxY(bounds) - frame.size.height - margin;

    CGFloat x = frame.origin.x + point.x;
    CGFloat y = frame.origin.y + point.y;
    if (maxX >= minX) x = MIN(MAX(x, minX), maxX);
    else x = minX;
    if (maxY >= minY) y = MIN(MAX(y, minY), maxY);
    else y = minY;
    frame.origin = CGPointMake(x, y);
    self.view.frame = frame;
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer *)sender {
    if (self.isMaximized) return;
    // 缩放时右下角手柄在动，同样要用父视图坐标，否则越拖越迟钝
    UIView *space = self.view.superview ?: self.view;
    CGPoint point = [sender translationInView:space];
    [sender setTranslation:CGPointZero inView:space];
    [self applyWindowSize:CGSizeMake(self.view.frame.size.width + point.x,
                                    self.view.frame.size.height + point.y)];
}

- (void)resizeByPinch:(UIPinchGestureRecognizer *)sender {
    if (self.isMaximized) return;
    if (sender.state == UIGestureRecognizerStateBegan) {
        self.pinchStartFrame = self.view.frame;
    }
    if (sender.state == UIGestureRecognizerStateChanged) {
        CGFloat scale = MAX(0.4, MIN(2.2, sender.scale));
        [self applyWindowSize:CGSizeMake(self.pinchStartFrame.size.width * scale,
                                        self.pinchStartFrame.size.height * scale)];
    }
    if (sender.state == UIGestureRecognizerStateEnded ||
        sender.state == UIGestureRecognizerStateCancelled) {
        [self updateOriginalFrame];
    }
}

- (void)applyWindowSize:(CGSize)size {
    CGRect screen = [self usableMaxFrame];
    CGFloat width = MAX(220, MIN(size.width, screen.size.width));
    CGFloat height = MAX(260, MIN(size.height, screen.size.height));
    CGRect frame = self.view.frame;
    frame.size = CGSizeMake(width, height);
    // 保持右下角在屏幕内，避免缩放后窗口跑出可见区域。
    if (CGRectGetMaxX(frame) > CGRectGetMaxX(screen)) {
        frame.origin.x = CGRectGetMaxX(screen) - width;
    }
    if (CGRectGetMaxY(frame) > CGRectGetMaxY(screen)) {
        frame.origin.y = CGRectGetMaxY(screen) - height;
    }
    self.view.frame = frame;
    [self updateOriginalFrame];
    // 先让约束把新尺寸同步给 appSceneVC.view，再立即写 scene 的 frame。
    // 用防抖版本会被下一次 pan 事件顶掉 token，整个拖动过程 guest 都停在旧尺寸，
    // 窗口右侧/底部就会一直露白。
    [self.view layoutIfNeeded];
    [self.appSceneVC updateFrameImmediately];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self.view.superview bringSubviewToFront:self.view];
}

- (void)updateOriginalFrame {
    if (self.isMaximized) return;
    CGRect maxFrame = [self usableMaxFrame];
    if (maxFrame.size.width <= 0 || maxFrame.size.height <= 0) return;
    self.originalFrame = CGRectMake(self.view.frame.origin.x / maxFrame.size.width,
                                    self.view.frame.origin.y / maxFrame.size.height,
                                    self.view.frame.size.width,
                                    self.view.frame.size.height);
}

- (CGRect)usableMaxFrame {
    UIWindow *window = self.view.window
        ?: UIApplication.sharedApplication.keyWindow
        ?: UIApplication.sharedApplication.windows.firstObject;
    if (!window) return UIScreen.mainScreen.bounds;
    return UIEdgeInsetsInsetRect(window.frame, window.safeAreaInsets);
}

- (void)updateMaximizedSafeAreaWithSettings:(SLSLApplicationSceneSettings *)settings {
    // 我们的最大化窗口本身已经落在宿主安全区内（usableMaxFrame 已按
    // window.safeAreaInsets 内缩）。如果这里再把 bottom 的 34pt 作为
    // peripheryInsets 传给 guest，guest 会在窗口内二次内缩，底部永久留一条白边；
    // 前后台切换时 insets 变化还会让这条白边跳动。和 windowed 模式一样清零。
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
}

- (void)updateMaximizedFrameWithSettings:(SLSLApplicationSceneSettings *)settings {
    CGRect maxFrame = [self usableMaxFrame];
    if (!CGRectEqualToRect(self.view.frame, maxFrame)) {
        self.view.frame = maxFrame;
    }
    [self updateMaximizedSafeAreaWithSettings:settings];
}

- (void)updateWindowedFrameWithSettings:(SLSLApplicationSceneSettings *)settings {
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;

    // 窗口几何由用户的拖动/缩放决定，settings diff 只做边界夹取。
    // 上游这里会用 center 重新推算 self.view.frame；切前后台时 safeAreaInsets
    // 会变化，窗口底边跟着重算，就会出现「下边闪一下 / 露白边」。
    CGRect maxFrame = [self usableMaxFrame];
    CGRect frame = self.view.frame;
    frame.size.width = MIN(frame.size.width, maxFrame.size.width);
    frame.size.height = MIN(frame.size.height, maxFrame.size.height);
    frame.origin.x = MAX(maxFrame.origin.x,
                         MIN(frame.origin.x, CGRectGetMaxX(maxFrame) - frame.size.width));
    frame.origin.y = MAX(maxFrame.origin.y,
                         MIN(frame.origin.y, CGRectGetMaxY(maxFrame) - frame.size.height));
    if (!CGRectEqualToRect(frame, self.view.frame)) {
        self.view.frame = frame;
    }
}

@end
