#import "SLDecoratedAppSceneViewController.h"
#import "SLAppSceneViewController.h"
#import "SLFrontBoardPrivate.h"
#import "SLUISceneSupport.h"

#import <objc/message.h>
#import <objc/runtime.h>

/// 写入与 SLAppSceneViewController 相同的 trace 文件，记录窗口按钮操作，
/// 消除白屏时刻的日志盲区（此前 minimize/maximize/close 全都不打日志）。
static void SLSemanticTrace(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length == 0) return;
    NSLog(@"[SLtool][window] %@", body);
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/sl-multitask-trace.log"];
    NSString *line = [NSString stringWithFormat:@"%.2f %@", [[NSDate date] timeIntervalSince1970], body];
    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSMutableString *out = [NSMutableString string];
    if (existing.length > 0) {
        NSArray<NSString *> *lines = [existing componentsSeparatedByString:@"\n"];
        NSUInteger start = lines.count > 140 ? lines.count - 140 : 0;
        for (NSUInteger i = start; i < lines.count; i++) {
            if (lines[i].length > 0) [out appendFormat:@"%@\n", lines[i]];
        }
    }
    [out appendFormat:@"%@\n", line];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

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
- (void)setupDecoratedView;
- (CGRect)usableMaxFrame;
- (void)updateMaximizedSafeAreaWithSettings:(SLSLApplicationSceneSettings *)settings;
- (void)updateMaximizedFrameWithSettings:(SLSLApplicationSceneSettings *)settings;
- (void)updateWindowedFrameWithSettings:(SLSLApplicationSceneSettings *)settings;
- (void)moveWindow:(UIPanGestureRecognizer *)sender;
- (void)resizeWindow:(UIPanGestureRecognizer *)sender;
- (void)resizeByPinch:(UIPinchGestureRecognizer *)sender;
- (void)applyWindowSize:(CGSize)size;
- (void)hostDidBecomeActive;
- (void)updateOriginalFrame;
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

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(hostDidBecomeActive)
                                               name:UIApplicationDidBecomeActiveNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(hostDidBecomeActive)
                                               name:UIApplicationWillEnterForegroundNotification
                                             object:nil];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *delay in @[@0.8, @2.0, @4.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf.appSceneVC forceForeground];
        });
    }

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
    [vc updateSettingsWithBlock:^(SLSLApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = (NSInteger)self.view.traitCollection.userInterfaceStyle;
        settings.interfaceOrientation = (NSInteger)UIApplication.sharedApplication.statusBarOrientation;
        settings.deviceOrientation = (NSInteger)UIDevice.currentDevice.orientation;
        settings.foreground = YES;

        if (self.isMaximized) {
            [self updateMaximizedFrameWithSettings:settings];
        } else {
            [self updateWindowedFrameWithSettings:settings];
        }

        CGFloat navBarHeight = self.navigationBar.frame.size.height / MAX(self.scaleRatio, 0.01);
        if (navBarHeight <= 0) navBarHeight = 44;
        CGRect newFrame = CGRectMake(0, 0,
            self.view.bounds.size.width,
            self.view.bounds.size.height - navBarHeight);
        if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)settings.interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = newFrame;
        }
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

- (void)slAppSceneVCAppDidExit:(SLAppSceneViewController *)vc {
    SLSemanticTrace(@"slAppSceneVCAppDidExit 回调 pid=%d didExit=%d", self.pid, self.didExit);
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
    SLSemanticTrace(@"closeWindow 点击 pid=%d running=%d", self.pid, [self.appSceneVC isAppRunning]);
    if ([self.appSceneVC isAppRunning]) {
        [self.appSceneVC terminate];
    } else {
        [self.appSceneVC appTerminationCleanUpReason:@"closeWindow"];
    }
}

- (void)minimizeWindow {
    SLSemanticTrace(@"minimizeWindow 点击 pid=%d hidden=%d", self.pid, self.view.hidden);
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
        SLSemanticTrace(@"minimizeWindow 完成 hidden=YES pid=%d running=%d",
                        self.pid, [self.appSceneVC isAppRunning]);
        if (self.onMinimized) self.onMinimized(YES);
    }];
}

- (void)maximizeWindow {
    SLSemanticTrace(@"maximizeWindow 点击 pid=%d isMaximized=%d", self.pid, self.isMaximized);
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
        } completion:^(BOOL finished) {
            self.maximizeButton.image =
                [UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left.circle"];
        }];
    }
}

- (void)bringToFront {
    SLSemanticTrace(@"bringToFront pid=%d hidden=%d", self.pid, self.view.hidden);
    self.view.hidden = NO;
    self.view.alpha = 1;
    self.view.transform = CGAffineTransformIdentity;
    [self.view.superview bringSubviewToFront:self.view];
    if (self.onMinimized) self.onMinimized(NO);
}

- (void)setMinimized:(BOOL)minimized {
    SLSemanticTrace(@"setMinimized=%d pid=%d", minimized, self.pid);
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
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];
    self.view.center = CGPointMake(self.view.center.x + point.x,
                                   self.view.center.y + point.y);
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer *)sender {
    if (self.isMaximized) return;
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];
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
    [self.appSceneVC updateFrameWithSettingsBlock:nil];
}

- (void)hostDidBecomeActive {
    [self.appSceneVC forceForeground];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf.appSceneVC forceForeground];
    });
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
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
    UIEdgeInsets insets = self.view.window.safeAreaInsets;
    settings.peripheryInsets = UIEdgeInsetsMake(0, insets.left, insets.bottom, insets.right);
    settings.safeAreaInsetsPortrait = UIEdgeInsetsMake(insets.top, 0, 0, 0);
}

- (void)updateMaximizedFrameWithSettings:(SLSLApplicationSceneSettings *)settings {
    CGRect maxFrame = [self usableMaxFrame];
    self.view.frame = maxFrame;
    [self updateMaximizedSafeAreaWithSettings:settings];
}

- (void)updateWindowedFrameWithSettings:(SLSLApplicationSceneSettings *)settings {
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;

    CGRect maxFrame = [self usableMaxFrame];
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width,
                                 self.originalFrame.origin.y * maxFrame.size.height,
                                 self.originalFrame.size.width,
                                 self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGRect frame = CGRectZero;
    frame.size.width = MIN(newFrame.size.width, maxFrame.size.width);
    frame.size.height = MIN(newFrame.size.height, maxFrame.size.height);
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset,
                         MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset,
                             center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y,
                         MIN(center.y - frame.size.height / 2,
                             CGRectGetMaxY(maxFrame) - frame.size.height));
    self.view.frame = frame;
}

@end
