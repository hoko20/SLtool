#import "SLMultitaskSceneHost.h"
#import "SLFrontBoardPrivate.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <signal.h>
#import <sys/types.h>

/// 私有类只在运行期解析，避免主包链接 FrontBoard / RunningBoardServices。
static Class SLPrivateClass(NSString *name) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *paths = @[
            @"/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard",
            @"/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",
            @"/System/Library/PrivateFrameworks/BoardServices.framework/BoardServices",
            @"/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore",
        ];
        for (NSString *path in paths) {
            dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
        }
    });
    return NSClassFromString(name);
}

/// 与 LiveProcessLauncher 的 SLMultiTaskTrace 写同一个文件，方便一条日志看完整链路。
static void SLHostTrace(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length == 0) return;
    NSLog(@"[SLtool][scene] %@", body);
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/sl-multitask-trace.log"];
    NSString *line = [NSString stringWithFormat:@"%.2f %@", [[NSDate date] timeIntervalSince1970], body];
    NSMutableString *out = [NSMutableString string];
    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (existing.length > 0) {
        NSArray<NSString *> *lines = [existing componentsSeparatedByString:@"\n"];
        NSUInteger start = lines.count > 120 ? lines.count - 120 : 0;
        for (NSUInteger i = start; i < lines.count; i++) {
            if (lines[i].length > 0) [out appendFormat:@"%@\n", lines[i]];
        }
    }
    [out appendFormat:@"%@\n", line];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void SLSetInteger(id object, NSString *selectorName, NSInteger value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(object, sel, value);
}

static id SLObject(id object, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, sel);
}

static void SLSetEdgeInsets(id object, NSString *selectorName, UIEdgeInsets value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(object, sel, value);
}

static UIEdgeInsets SLRotateInsets(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return UIEdgeInsetsMake(insets.left, 0, insets.right, insets.bottom);
        case UIInterfaceOrientationLandscapeRight:
            return UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, 0);
        default:
            return insets;
    }
}

/// 上游 UIKitHooks.m 的等价实现：swizzle FBScene 的 _performUpdateWithoutActivation:，
/// 用 superview 的 safeAreaInsets 除以缩放比例写回 guest。iOS 18+ hosting 路径必须带。
static BOOL SLHasRemoteSheetProviderSelector = NO;

static void SLHookFBScenePerformUpdateWithoutActivation(id self, SEL _cmd,
                                                       void (^updateBlock)(id, id)) {
    if (SLHasRemoteSheetProviderSelector &&
        [self respondsToSelector:NSSelectorFromString(@"ui_viewServiceComponent")]) {
        id component = SLObject(self, @"ui_viewServiceComponent");
        if (component) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), updateBlock);
            return;
        }
    }
    id controller = SLObject(self, @"delegate");
    UIView *view = nil;
    if ([controller respondsToSelector:NSSelectorFromString(@"sceneView")]) {
        view = ((id (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"sceneView"));
    }
    if (!view) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), updateBlock);
        return;
    }
    void (^wrapped)(id, id) = ^(id settings, id context) {
        updateBlock(settings, context);
        CGAffineTransform transform = view.transform;
        UIEdgeInsets orig = view.superview.safeAreaInsets;
        NSInteger orientation = 0;
        SEL oiSel = NSSelectorFromString(@"interfaceOrientation");
        if ([settings respondsToSelector:oiSel]) {
            orientation = ((NSInteger (*)(id, SEL))objc_msgSend)(settings, oiSel);
        }
        if (SLHasRemoteSheetProviderSelector &&
            UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)orientation)) {
            orig.top = 0;
        }
        CGFloat sx = fabs(transform.a) > 0.01 ? fabs(transform.a) : 1.0;
        CGFloat sy = fabs(transform.d) > 0.01 ? fabs(transform.d) : 1.0;
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / sy, orig.left / sx,
                                              orig.bottom / sy, orig.right / sx);
        // 对齐上游 UIKitHooks.m:57-63：iOS 19+ 才写 safeAreaEdgeInsets 并旋转，
        // iOS 18 及以下直接写不旋转的 insets。无条件旋转会让 iOS 18 guest 顶部偏移。
        if (@available(iOS 19.0, *)) {
            SEL edgeSel = NSSelectorFromString(@"setSafeAreaEdgeInsets:");
            if ([settings respondsToSelector:edgeSel]) {
                ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(settings, edgeSel, insets);
            }
            SLSetEdgeInsets(settings, @"setSafeAreaInsetsPortrait:",
                            SLRotateInsets(insets, (UIInterfaceOrientation)orientation));
        } else {
            SLSetEdgeInsets(settings, @"setSafeAreaInsetsPortrait:", insets);
        }
    };
    ((void (*)(id, SEL, id))objc_msgSend)(
        self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), wrapped);
}

static void SLUIKitFixesInit(void) {
    Class fbSceneClass = SLPrivateClass(@"FBScene");
    if (!fbSceneClass) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SLHasRemoteSheetProviderSelector =
            [fbSceneClass instancesRespondToSelector:NSSelectorFromString(@"ui_viewServiceComponent")];
        SEL originalSel = NSSelectorFromString(@"_performUpdateWithoutActivation:");
        SEL hookSel = NSSelectorFromString(@"hook__performUpdateWithoutActivation:");
        Method original = class_getInstanceMethod(fbSceneClass, originalSel);
        if (!original) return;
        class_addMethod(fbSceneClass, hookSel,
                        (IMP)SLHookFBScenePerformUpdateWithoutActivation, "v@:@");
        Method hook = class_getInstanceMethod(fbSceneClass, hookSel);
        if (hook) method_exchangeImplementations(original, hook);
    });
}

#pragma mark - SLVirtualWindowsHostView

/// 对应上游 VirtualWindowsHostView：点空白区域把触摸透传给下面的 SwiftUI 界面。
@implementation SLVirtualWindowsHostView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}
@end

#pragma mark - 缩放手柄（对应上游 ResizeHandleView）

@interface SLResizeHandleView : UIView
@end
@implementation SLResizeHandleView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.layer.masksToBounds = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                UIViewAutoresizingFlexibleTopMargin;
        UIView *bg = [[UIView alloc] initWithFrame:
            CGRectMake(0, 0, frame.size.width * 1.414, frame.size.height * 1.414)];
        bg.backgroundColor = [UIColor colorWithWhite:1 alpha:0.2];
        bg.center = CGPointMake(frame.size.width, frame.size.height);
        bg.transform = CGAffineTransformMakeRotation(M_PI_4);
        [self addSubview:bg];
    }
    return self;
}
@end

#pragma mark - SLMultitaskSceneHost

@interface SLMultitaskSceneHost ()
@property (nonatomic) pid_t guestPID;
@property (nonatomic, copy) NSString *dataUUID;
@property (nonatomic, copy) NSString *sceneID;
@property (nonatomic, copy) NSString *displayName;

@property (nonatomic, strong) id presenter;
@property (nonatomic, strong) id scene;
@property (nonatomic, strong) id hostingController;
@property (nonatomic, strong) UIViewController *sceneViewController;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic) BOOL readyReported;
@property (nonatomic) BOOL shutdownCalled;
@property (nonatomic) BOOL hostingStarted;
@property (nonatomic) NSInteger resizeToken;

// 装饰层（对应 DecoratedAppSceneViewController）
@property (nonatomic, strong) UIStackView *stackView;
@property (nonatomic, strong) UINavigationBar *navigationBar;
@property (nonatomic, strong) UINavigationItem *navigationItem;
@property (nonatomic, strong) UIView *fixedPositionContentView;
@property (nonatomic, strong) UIView *sceneHostView;
@property (nonatomic, strong) SLResizeHandleView *resizeHandle;
@property (nonatomic, strong) UIBarButtonItem *maximizeButton;
@property (nonatomic) BOOL isMaximized;
@property (nonatomic) CGRect originalFrame;
@property (nonatomic) CGFloat scaleRatio;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *activatedVerticalConstraints;
@end

@implementation SLMultitaskSceneHost

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                displayName:(NSString *)displayName {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        // 对齐上游 AppSceneViewController init（36-40 行）：UIKitFixesInit 必须在
        // beginExtensionRequest 之前装好。之前放在 viewDidLoad 里太晚 —— guest scene
        // 连进来触发 _performUpdateWithoutActivation 时 hook 还没装，safeArea / 视图更新
        // 丢失。SLUIKitFixesInit 内部是 dispatch_once，viewDidLoad 里那次调用可保留兜底。
        SLUIKitFixesInit();
        _guestPID = pid;
        _dataUUID = [dataUUID copy] ?: @"";
        _displayName = [displayName copy] ?: @"";
        _sceneID = [NSString stringWithFormat:@"sceneID:LiveProcess-%@", _dataUUID];
        _scaleRatio = 1.0;
        _isMaximized = NO;
    }
    return self;
}

/// 对齐上游 setupDecoratedView：窗口是 UIStackView（导航栏 + 内容区），初始居中
/// 320x480（竖）/ 480x320（横）+ 44 导航栏。
- (void)loadView {
    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.axis = UILayoutConstraintAxisVertical;
    self.view = stack;
    self.stackView = stack;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SLUIKitFixesInit(); });

    CGFloat navBarHeight = 44;
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(UIApplication.sharedApplication.statusBarOrientation);
    CGRect frame = CGRectMake(0, 0, isLandscape ? 480 : 320, (isLandscape ? 320 : 480) + navBarHeight);
    CGPoint center = self.view.superview.center;
    if (center.x == 0 && center.y == 0) {
        center = CGPointMake(UIScreen.mainScreen.bounds.size.width / 2,
                             UIScreen.mainScreen.bounds.size.height / 2);
    }
    frame.origin = CGPointMake(center.x - frame.size.width / 2, center.y - frame.size.height / 2);

    self.view.frame = frame;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = 10;
    self.view.layer.masksToBounds = YES;
    self.view.layer.borderWidth = 1;
    self.view.layer.borderColor = UIColor.secondarySystemBackgroundColor.CGColor;

    // 导航栏：标题 + 关闭(红)/最大化(绿)/最小化(黄)
    UINavigationBar *nav = [[UINavigationBar alloc]
        initWithFrame:CGRectMake(0, 0, frame.size.width, navBarHeight)];
    nav.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UINavigationItem *item = [[UINavigationItem alloc] initWithTitle:self.displayName];
    nav.items = @[item];
    self.navigationBar = nav;
    self.navigationItem = item;

    UIBarButtonItem *minimize = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"minus.circle"]
                style:UIBarButtonItemStylePlain target:self action:@selector(minimizeWindow)];
    minimize.tintColor = UIColor.systemYellowColor;
    UIImage *maxImage = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle"];
    self.maximizeButton = [[UIBarButtonItem alloc]
        initWithImage:maxImage style:UIBarButtonItemStylePlain
               target:self action:@selector(maximizeWindow)];
    self.maximizeButton.tintColor = UIColor.systemGreenColor;
    UIBarButtonItem *close = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                              target:self action:@selector(shutdown)];
    close.tintColor = UIColor.systemRedColor;
    item.rightBarButtonItems = @[close, self.maximizeButton, minimize];

    UIPanGestureRecognizer *move = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(moveWindow:)];
    move.minimumNumberOfTouches = 1;
    move.maximumNumberOfTouches = 1;
    [nav addGestureRecognizer:move];

    // 对齐上游 132-138：fixedPositionContentView 是占位的 arranged subview，
    // 只负责把 stackView 撑出内容区高度，guest 视图不是它的子视图。
    CGRect contentFrame = CGRectMake(0, 0, frame.size.width, frame.size.height - navBarHeight);
    UIView *fixed = [[UIView alloc] initWithFrame:contentFrame];
    self.fixedPositionContentView = fixed;

    // 对齐上游 163-171：sceneHostView 等价 appSceneVC.view，直接 insert 到
    // stackView 的 index 0（不是 arranged subview），用 Auto Layout 约束到
    // stackView 的 top+navBar / bottom / leading / trailing。
    UIView *sceneHost = [[UIView alloc] initWithFrame:contentFrame];
    sceneHost.translatesAutoresizingMaskIntoConstraints = NO;
    self.sceneHostView = sceneHost;

    self.stackView.axis = UILayoutConstraintAxisVertical;
    [self.stackView addArrangedSubview:nav];
    [self.stackView addArrangedSubview:fixed];
    [self.stackView sendSubviewToBack:fixed];
    [self.view insertSubview:sceneHost atIndex:0];

    // 缩放手柄
    UIPanGestureRecognizer *resize = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(resizeWindow:)];
    resize.minimumNumberOfTouches = 1;
    resize.maximumNumberOfTouches = 1;
    self.resizeHandle = [[SLResizeHandleView alloc]
        initWithFrame:CGRectMake(frame.size.width - navBarHeight,
                                 frame.size.height - navBarHeight, navBarHeight, navBarHeight)];
    [self.resizeHandle addGestureRecognizer:resize];
    [self.view addSubview:self.resizeHandle];

    [self updateVerticalConstraints];
    self.originalFrame = frame;
}

- (void)startHosting {
    if (self.hostingStarted || self.shutdownCalled) return;
    self.hostingStarted = YES;
    // 上游 DecoratedAppSceneViewController 在 setupDecoratedView 末尾就 layoutIfNeeded，
    // scene 初始化前必须让 Auto Layout 把 sceneHostView 撑出真实尺寸；
    // 否则首帧 frame 是 0×0，guest 只闪一下就什么都没有。
    [self.view layoutIfNeeded];
    SLHostTrace(@"startHosting pid=%d view=%@ sceneHost=%@ nav=%@",
                self.guestPID,
                NSStringFromCGRect(self.view.frame),
                NSStringFromCGRect(self.sceneHostView.frame),
                NSStringFromCGRect(self.navigationBar.frame));
    [self setUpScene];
}

- (void)reportReady:(NSError *)error {
    if (self.readyReported) return;
    self.readyReported = YES;
    if (self.onReady) self.onReady(error);
}

- (NSError *)errorWithMessage:(NSString *)message {
    return [NSError errorWithDomain:@"SLMultitask"
                               code:2
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"多窗口场景创建失败"}];
}

#pragma mark - Scene 托管（对齐上游 AppSceneViewController hosting 路径）

- (void)setUpScene {
    if (self.shutdownCalled) return;
    @try {
        if (self.guestPID <= 0) {
            [self reportReady:[self errorWithMessage:@"LiveProcess 没有返回有效 PID"]];
            return;
        }

        Class predicateClass = SLPrivateClass(@"RBSProcessPredicate");
        Class handleClass = SLPrivateClass(@"RBSProcessHandle");
        Class managerClass = SLPrivateClass(@"FBProcessManager");
        Class specClass = SLPrivateClass(@"UIApplicationSceneSpecification");
        if (!predicateClass || !handleClass || !managerClass || !specClass) {
            [self reportReady:[self errorWithMessage:
                @"系统缺少 FrontBoard/UIKit 场景托管类，无法为多窗口建立 UI"]];
            return;
        }

        id predicate = ((id (*)(id, SEL, id))objc_msgSend)(
            predicateClass, NSSelectorFromString(@"predicateMatchingIdentifier:"), @(self.guestPID));
        NSError *handleError = nil;
        SLRBSProcessHandle *processHandle = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
            handleClass, NSSelectorFromString(@"handleForPredicate:error:"), predicate, &handleError);
        if (!processHandle) {
            [self reportReady:[self errorWithMessage:
                [NSString stringWithFormat:@"找不到 LiveProcess 进程（PID %d）：%@",
                 self.guestPID, handleError.localizedDescription ?: @"进程已退出"]]];
            return;
        }

        SLFBProcessManager *manager = (SLFBProcessManager *)((id (*)(id, SEL))objc_msgSend)(
            managerClass, NSSelectorFromString(@"sharedInstance"));
        audit_token_t token = processHandle.auditToken;
        [manager registerProcessForAuditToken:token];

        id processIdentity = processHandle.identity;
        if (!processIdentity) {
            [self reportReady:[self errorWithMessage:@"LiveProcess 没有可用的 process identity"]];
            return;
        }
        id specification = ((id (*)(id, SEL))objc_msgSend)(
            specClass, NSSelectorFromString(@"specification"));
        if (!specification) {
            [self reportReady:[self errorWithMessage:@"UIApplicationSceneSpecification 为空"]];
            return;
        }

        [self setUpHostingControllerWithProcessIdentity:processIdentity
                                         specification:specification];
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口场景创建抛异常：%@", exception.reason ?: @"-");
        [self reportReady:[self errorWithMessage:
            [NSString stringWithFormat:@"多窗口场景创建失败：%@", exception.reason ?: @"未知异常"]]];
    }
}

- (void)setUpHostingControllerWithProcessIdentity:(id)processIdentity
                                   specification:(id)specification {
    Class configClass = SLPrivateClass(@"_UISceneHostingControllerAdvancedConfiguration");
    Class hostingClass = SLPrivateClass(@"_UISceneHostingController");
    if (!configClass || !hostingClass) {
        [self reportReady:[self errorWithMessage:@"系统缺少 _UISceneHostingController"]];
        return;
    }

    id configInstance = ((id (*)(id, SEL))objc_msgSend)(
        configClass, NSSelectorFromString(@"alloc"));
    SLSLSceneHostingControllerAdvancedConfiguration *config =
        (SLSLSceneHostingControllerAdvancedConfiguration *)((id (*)(id, SEL, id))objc_msgSend)(
            configInstance, NSSelectorFromString(@"initWithProcessIdentity:"), processIdentity);
    if (!config) {
        [self reportReady:[self errorWithMessage:@"场景配置初始化失败"]];
        return;
    }
    config.sceneSpecification = specification;

    if (@available(iOS 27.0, *)) {
        // 27 起系统自动加 event deferring，不需要 additionalExtensions
    } else {
        Class deferring = SLPrivateClass(@"_UISceneHostingEventDeferringExtension");
        if (deferring) config.additionalExtensions = [NSOrderedSet orderedSetWithObject:deferring];
    }

    id hostingInstance = ((id (*)(id, SEL))objc_msgSend)(
        hostingClass, NSSelectorFromString(@"alloc"));
    id hosting = ((id (*)(id, SEL, id))objc_msgSend)(
        hostingInstance, NSSelectorFromString(@"initWithAdvancedConfiguration:"), config);
    if (!hosting) {
        [self reportReady:[self errorWithMessage:@"_UISceneHostingController 创建失败"]];
        return;
    }
    self.hostingController = hosting;

    // 上游明确警告：不要用 hostingController.sceneView（破坏 iOS 26 键盘焦点）。
    UIViewController *sceneVC = ((id (*)(id, SEL))objc_msgSend)(
        hosting, NSSelectorFromString(@"sceneViewController"));
    UIView *sceneView = sceneVC.view;
    if (!sceneVC || !sceneView) {
        [self reportReady:[self errorWithMessage:@"场景视图控制器为空"]];
        return;
    }
    self.sceneViewController = sceneVC;
    self.contentView = sceneView;
    sceneView.clipsToBounds = NO;

    id presenter = [sceneView valueForKey:@"_scenePresenter"];
    if (!presenter) {
        [self reportReady:[self errorWithMessage:@"取不到 _scenePresenter"]];
        return;
    }
    self.presenter = presenter;
    NSString *presenterID = SLObject(presenter, @"identifier");
    if (presenterID.length > 0) self.sceneID = presenterID;

    SLFBScene *scene = (SLFBScene *)SLObject(presenter, @"scene");
    if (!scene) {
        [self reportReady:[self errorWithMessage:@"取不到子场景（_scenePresenter.scene 为空）"]];
        return;
    }
    self.scene = scene;

    // 场景 settings：与上游 updateSceneSettings / updateClientSettings 完全一致。
    void (^updateSceneSettings)(SLSLApplicationSceneSettings *) = ^(SLSLApplicationSceneSettings *settings) {
        settings.canShowAlerts = YES;
        Class cornerClass = SLPrivateClass(@"BSCornerRadiusConfiguration");
        SEL cornerInitSel = NSSelectorFromString(@"initWithTopLeft:bottomLeft:bottomRight:topRight:");
        if (cornerClass && [cornerClass instancesRespondToSelector:cornerInitSel]) {
            CGFloat radius = self.view.layer.cornerRadius;
            SLBSCornerRadiusConfiguration *corner =
                (SLBSCornerRadiusConfiguration *)((id (*)(id, SEL))objc_msgSend)(
                    cornerClass, NSSelectorFromString(@"alloc"));
            corner = [corner initWithTopLeft:radius bottomLeft:radius bottomRight:radius topRight:radius];
            if (corner) settings.cornerRadiusConfiguration = corner;
        }
        id display = nil;
        SEL displaySel = NSSelectorFromString(@"displayConfiguration");
        if ([UIScreen.mainScreen respondsToSelector:displaySel]) {
            display = ((id (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, displaySel);
        }
        if (display) settings.displayConfiguration = display;
        settings.foreground = YES;
        settings.level = 1;
        settings.persistenceIdentifier = self.dataUUID;
        // 虚拟窗口模式 = 上游 !isNativeWindow → statusBarDisabled = YES
        settings.statusBarDisabled = YES;
    };
    void (^updateClientSettings)(SLSLApplicationSceneClientSettings *) = ^(SLSLApplicationSceneClientSettings *clientSettings) {
        clientSettings.interfaceOrientation = UIInterfaceOrientationPortrait;
        clientSettings.statusBarStyle = 0;
    };
    [scene configureParameters:^(id parameters) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            parameters, NSSelectorFromString(@"updateSettingsWithBlock:"), updateSceneSettings);
        ((void (*)(id, SEL, id))objc_msgSend)(
            parameters, NSSelectorFromString(@"updateClientSettingsWithBlock:"), updateClientSettings);
    }];

    id component = SLObject(hosting, @"_eventDeferringComponent");
    if (@available(iOS 27.0, *)) {
        if (component) {
            // 上游 AppSceneViewController.m:181：iOS 27 必须设第一响应者追踪路径，
            // 否则 guest 键盘焦点失效（点击输入框不弹键盘）。SLFrontBoardPrivate.h
            // 已声明 setFirstResponderTrackingSelectionPath:，这里补上调用。
            SEL pathSel = NSSelectorFromString(@"setFirstResponderTrackingSelectionPath:");
            if ([component respondsToSelector:pathSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(component, pathSel, self);
            }
            SLSetInteger(component, @"setGrantBehavior:", 2);
            SLSetInteger(component, @"setSelectionRequestBehavior:", 2);
        }
    }

    // 上游 193：先按初始 settings 设 frame（delegate appSceneVCWillActivateScene），
    // 此时 contentView 还没挂载到层级，但 frame 已经算好。
    [self activateSceneWithBlock:nil];

    // 上游 194 + 222：addChild + 把 contentView 加到 appSceneVC.view（=sceneHostView）。
    [self addChildViewController:sceneVC];
    [self.sceneHostView insertSubview:sceneView atIndex:0];
    // 上游 235-236：hosting 视图的 anchorPoint / position 归零，frame 才是真实位置。
    sceneView.layer.anchorPoint = CGPointZero;
    sceneView.layer.position = CGPointZero;
    [sceneVC didMoveToParentViewController:self];

    [self registerSettingsDiffAction];

    // 与上游一致：hosting 路径必须把 guest scene 显式拉回 foreground，
    // 否则 FBSSceneObserver 优先级问题会让 guest 停在非活跃态 → 白屏。
    [self forceForeground];

    // 上游靠 FBSSceneObserver 连续推送 settings 来维持前台；宿主侧初次建场景时
    // 这些事件可能还没到，guest 先显示一下就退回非活跃态（用户看到"闪一下消失"）。
    // 在关键时间窗补几次 foreground + frame，token 保证窗口关闭/缩放后不会写脏数据。
    NSInteger token = self.resizeToken;
    for (NSNumber *delay in @[@0.1, @0.5, @1.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.shutdownCalled || token != self.resizeToken) return;
            [self forceForeground];
            [self activateSceneWithBlock:nil];
        });
    }

    NSLog(@"[SLtool] 多窗口场景已建立（virtualWindow）pid=%d uuid=%@ sceneID=%@",
          self.guestPID, self.dataUUID, self.sceneID);
    // 宿主侧 scene 已建好；若仍白屏，说明 guest 进程没把 window 绑到这个 scene。
    // 这行写进 trace，用户下次能直接确认卡在宿主侧还是 guest 侧。
    SLHostTrace(@"宿主场景已建立 pid=%d sceneID=%@ contentView=%@ hostFrame=%@",
                self.guestPID, self.sceneID,
                NSStringFromCGRect(self.contentView.frame),
                NSStringFromCGRect(self.sceneHostView.frame));
    [self reportReady:nil];
}

/// 对齐上游 AppSceneViewController updateSettingsWithBlock（301-335）+ 装饰层
/// didUpdateFromSettings（380-400）：在 settings 副本上跑 block，取 frame 写回
/// contentView.frame（hosting 路径不直接改 FBScene）。
- (void)activateSceneWithBlock:(void (^ _Nullable)(SLSLApplicationSceneSettings *))extraBlock {
    id scene = self.scene;
    UIView *contentView = self.contentView;
    if (!scene || !contentView) return;

    NSInteger interfaceOrientation =
        (NSInteger)UIApplication.sharedApplication.statusBarOrientation;
    UIEdgeInsets windowInsets = self.view.window.safeAreaInsets;
    CGFloat navBarHeight = self.navigationBar.frame.size.height / MAX(self.scaleRatio, 0.01);
    if (navBarHeight <= 0) navBarHeight = 44;

    // 上游 392：frame 来自装饰窗口的 view.bounds（已显式设 frame，不依赖 Auto Layout），
    // 减去导航栏高度。用 sceneHostView.bounds 会在 startHosting 时为 0 → guest 白屏。
    CGRect newFrame = CGRectMake(0, 0,
        self.view.bounds.size.width,
        self.view.bounds.size.height - navBarHeight);

    void (^update)(SLSLApplicationSceneSettings *) = ^(SLSLApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = (NSInteger)self.view.traitCollection.userInterfaceStyle;
        settings.interfaceOrientation = interfaceOrientation;
        settings.deviceOrientation = (NSInteger)UIDevice.currentDevice.orientation;
        settings.foreground = YES;

        if (self.isMaximized) {
            settings.peripheryInsets = UIEdgeInsetsMake(0, windowInsets.left,
                                                        windowInsets.bottom, windowInsets.right);
            settings.safeAreaInsetsPortrait = SLRotateInsets(windowInsets,
                                                             (UIInterfaceOrientation)interfaceOrientation);
        } else {
            // 上游 569-570：窗口模式清掉 insets，避免挡住 app 顶部
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }

        if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = newFrame;
        }
        if (extraBlock) extraBlock(settings);
    };

    // 上游：[self.presenter.scene.settings mutableCopy]，在副本上跑 block，不动原 settings。
    id rawSettings = SLObject(scene, @"settings");
    SLSLApplicationSceneSettings *temp = nil;
    if ([rawSettings respondsToSelector:NSSelectorFromString(@"mutableCopy")]) {
        temp = (SLSLApplicationSceneSettings *)[rawSettings mutableCopy];
    }
    if (!temp) {
        temp = (SLSLApplicationSceneSettings *)[[SLPrivateClass(@"UIMutableApplicationSceneSettings") alloc] init];
    }
    update(temp);
    CGRect frame = temp.frame;
    if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)interfaceOrientation)) {
        frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.height, frame.size.width);
    }
    frame.origin = CGPointZero;
    contentView.frame = frame;
}

/// 对齐上游 AppSceneViewController.setBackgroundNotificationEnabled（367-375）：
/// hostingController 路径下 FBSSceneObserver 优先级高于 UIApplication 生命周期通知
/// （Apple #942 回归），必须直接把 guest scene 拉回 foreground、清掉 deactivationReasons，
/// 否则 guest 会停在非活跃态、界面白屏。activateSceneWithBlock 只在 settings 副本上
/// 算 frame，不会写回真实 scene，所以要单独走这条直写通道。
- (void)forceForeground {
    id scene = self.scene;
    if (!scene) {
        SLHostTrace(@"forceForeground 跳过：scene 为空");
        return;
    }
    SEL sel = NSSelectorFromString(@"updateSettingsWithBlock:");
    if (![scene respondsToSelector:sel]) {
        SLHostTrace(@"forceForeground 跳过：scene 不响应 updateSettingsWithBlock:");
        return;
    }
    SLHostTrace(@"forceForeground 直写 pid=%d", self.guestPID);
    void (^update)(id) = ^(id settings) {
        // foreground 用强类型 property 写（BOOL 在 arm64 是 signed char，
        // 不能用 NSInteger 变参转发）；deactivationReasons 头文件未声明，走运行时。
        ((SLSLApplicationSceneSettings *)settings).foreground = YES;
        SLSetInteger(settings, @"setDeactivationReasons:", 0);
    };
    ((void (*)(id, SEL, id))objc_msgSend)(scene, sel, update);
}

- (void)applyInitialFrameToScene {
    [self activateSceneWithBlock:nil];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (self.shutdownCalled || !self.scene) return;
    self.resizeToken += 1;
    NSInteger token = self.resizeToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token == self.resizeToken && !self.shutdownCalled) {
            [self activateSceneWithBlock:nil];
        }
    });
}

- (void)registerSettingsDiffAction {
    SEL registerSel = NSSelectorFromString(@"_registerSettingsDiffActionArray:forKey:");
    UIScene *hostScene = self.view.window.windowScene
        ?: UIApplication.sharedApplication.keyWindow.windowScene;
    if ([hostScene respondsToSelector:registerSel]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            hostScene, registerSel, @[self], self.sceneID);
    }
}

- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(id)diff
                      fromSettings:(id)settings
                 transitionContext:(id)context
               lifecycleActionType:(uint32_t)actionType {
    if (self.shutdownCalled) return;
    // 上游在场景事件里检查 isAppRunning；但 SLtool 的 PID 来自 NSExtension/XPC 两条
    // 不同链路，挂起瞬间 kill(pid,0) 会短暂失败。之前在这里直接 shutdown，正是
    // "窗口显示一下又消失"的来源。进程真正退出由 XPC/NSExtension 回调收尾，
    // 这里只记 trace，不主动拆窗口。
    if (self.guestPID > 0 && kill(self.guestPID, 0) != 0) {
        SLHostTrace(@"场景事件时 guest 进程暂不可达 pid=%d（不主动关闭窗口）", self.guestPID);
    }
    if (!diff) return;
    // 收到宿主 scene 的 settings 变化时，同样把 guest 拉回前台（对齐上游
    // setBackgroundNotificationEnabled 的 #942 修复），再同步 frame。
    [self forceForeground];
    [self activateSceneWithBlock:nil];
}

#pragma mark - 装饰窗口交互（对齐 DecoratedAppSceneViewController）

- (void)moveWindow:(UIPanGestureRecognizer *)sender {
    if (self.isMaximized) return;
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];
    CGPoint center = self.view.center;
    self.view.center = CGPointMake(center.x + point.x, center.y + point.y);
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer *)sender {
    if (self.isMaximized) return;
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];
    CGRect frame = self.view.frame;
    frame.size.width = MAX(50, frame.size.width + point.x);
    frame.size.height = MAX(50, frame.size.height + point.y);
    self.view.frame = frame;
    [self updateOriginalFrame];
    [self activateSceneWithBlock:nil];
}

- (void)updateOriginalFrame {
    if (self.isMaximized) return;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    if (maxFrame.size.width <= 0 || maxFrame.size.height <= 0) return;
    CGRect f = self.view.frame;
    self.originalFrame = CGRectMake(f.origin.x / maxFrame.size.width,
                                    f.origin.y / maxFrame.size.height,
                                    f.size.width, f.size.height);
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    CGFloat navBarHeight = 44;
    self.navigationBar.alpha = 1;
    self.navigationBar.hidden = NO;
    [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
    self.activatedVerticalConstraints = @[
        [self.sceneHostView.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
        [self.sceneHostView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.sceneHostView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.sceneHostView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight],
    ];
    [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];
    [self.view layoutIfNeeded];
}

- (void)minimizeWindow {
    if (self.view.hidden) return;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformMakeScale(0.1, 0.1);
    } completion:^(BOOL finished) {
        // 最小化回调不能在 `if (!finished) return` 之后：快速点击 / 布局打断动画时
        // finished=NO，窗口其实已隐藏，但快捷栏图标 minimized 状态永远收不到通知。
        // 无论动画是否完成都要同步状态。
        self.view.hidden = YES;
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformIdentity;
        if (self.view.superview) [self.view.superview sendSubviewToBack:self.view];
        void (^cb)(BOOL) = self.onMinimized;
        if (cb) cb(YES);
    }];
}

- (void)maximizeWindow {
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width,
                                     self.originalFrame.origin.y * maxFrame.size.height,
                                     self.originalFrame.size.width, self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.view.frame = newFrame;
            self.view.layer.borderWidth = 1;
            self.resizeHandle.alpha = 1;
            [self.view layoutIfNeeded];
            [self activateSceneWithBlock:nil];
        } completion:^(BOOL finished) {
            self.isMaximized = NO;
            self.maximizeButton.image = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle"];
        }];
    } else {
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = YES;
            self.view.layer.borderWidth = 0;
            self.resizeHandle.alpha = 0;
            CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
            self.view.frame = maxFrame;
            [self.view layoutIfNeeded];
            [self activateSceneWithBlock:nil];
        } completion:^(BOOL finished) {
            self.maximizeButton.image = [UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left.circle"];
        }];
    }
}

- (void)bringToFront {
    self.view.hidden = NO;
    self.view.alpha = 1;
    self.view.transform = CGAffineTransformIdentity;
    if (self.view.superview) [self.view.superview bringSubviewToFront:self.view];
    void (^cb)(BOOL) = self.onMinimized;
    if (cb) cb(NO);
}

- (void)setMinimized:(BOOL)minimized {
    if (minimized) {
        // 与 bringToFront 对称：收起时也重置 alpha/transform 并同步快捷栏状态，
        // 否则 minimizeAll 走这条路后 alpha 残留，下次 restore 状态机错乱。
        self.view.hidden = YES;
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformIdentity;
        void (^cb)(BOOL) = self.onMinimized;
        if (cb) cb(YES);
    } else {
        [self bringToFront];
    }
}

#pragma mark - 清理（对齐上游 appTerminationCleanUp：先清 scene，再拆 view）

- (void)shutdown {
    if (self.shutdownCalled) return;
    self.shutdownCalled = YES;

    // 关键：onTerminate 会让 launcher 把 sceneHost 置 nil，若 self 只被它强持有
    // 就会在方法执行中途 dealloc → use-after-free 闪退（之前点 x 崩溃的根因）。
    // 局部强引用保证整个 shutdown 期间 self 存活。
    __strong typeof(self) strongSelf = self;

    // 上游 closeWindow → terminate：先通知宿主结束 guest 进程。
    void (^onTerminate)(void) = strongSelf.onTerminate;
    strongSelf.onTerminate = nil;
    @try { if (onTerminate) onTerminate(); }
    @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口终止回调异常（已忽略）：%@", exception.reason ?: @"-");
    }

    // 上游 appTerminationCleanUp：destroyScene → invalidate → removeFromParent → 摘 view。
    // 回调返回后再拆，避免 view 还被 guest 使用时被移除。
    [strongSelf cleanupScene];
}

- (void)cleanupScene {
    @try {
        UIScene *hostScene = self.view.window.windowScene;
        SEL unregisterSel = NSSelectorFromString(@"_unregisterSettingsDiffActionArrayForKey:");
        if ([hostScene respondsToSelector:unregisterSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(hostScene, unregisterSel, self.sceneID);
        }
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口反注册异常（已忽略）：%@", exception.reason ?: @"-");
    }

    @try {
        if (self.sceneID.length > 0) {
            Class sceneManagerClass = SLPrivateClass(@"FBSceneManager");
            if (sceneManagerClass) {
                id sceneManager = ((id (*)(id, SEL))objc_msgSend)(
                    sceneManagerClass, NSSelectorFromString(@"sharedInstance"));
                SEL destroySel = NSSelectorFromString(@"destroyScene:withTransitionContext:");
                if ([sceneManager respondsToSelector:destroySel]) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(
                        sceneManager, destroySel, self.sceneID, nil);
                }
            }
        }
        if (self.hostingController &&
            [self.hostingController respondsToSelector:NSSelectorFromString(@"invalidate")]) {
            ((void (*)(id, SEL))objc_msgSend)(self.hostingController,
                                             NSSelectorFromString(@"invalidate"));
        }
        [self.sceneViewController removeFromParentViewController];
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口场景销毁异常（已忽略）：%@", exception.reason ?: @"-");
    }

    self.presenter = nil;
    self.scene = nil;
    self.hostingController = nil;
    self.sceneViewController = nil;
    self.contentView = nil;

    // 对齐上游 appSceneVCAppDidExit：最后才把装饰窗口从层级移除。
    UIView *view = self.view;
    if (view.superview) [view removeFromSuperview];
    if (self.parentViewController) [self removeFromParentViewController];
}

- (void)dealloc {
    if (!self.shutdownCalled && self.guestPID > 0) {
        kill(self.guestPID, SIGKILL);
    }
}

@end
