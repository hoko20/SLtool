#import "SLAppSceneViewController.h"
#import "SLFrontBoardPrivate.h"
#import "SLUISceneSupport.h"
#import "LCSharedUtils.h"

#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#import <signal.h>
#import <unistd.h>

/// 逐行对照 LiveContainer 3.7.2 LiveContainerSwiftUI/MultitaskSupport/AppSceneViewController.m。
/// 本文件只做一件事：把 LiveProcess 进程的 FBScene 托管成 UIView。
/// 不添加上游没有的 watchdog / 定时强拉 / 判活重试 / trace 日志 / 终止兜底。

@interface SLAppSceneViewController ()
@property (nonatomic, readwrite) NSString *dataUUID;
@property (nonatomic, readwrite) NSString *bundleId;
@property (nonatomic, strong, readwrite, nullable) UIView *contentView;
@property (nonatomic, strong, readwrite, nullable) id presenter;
@property (nonatomic, strong, readwrite, nullable) NSString *sceneID;
@property (nonatomic, strong, nullable) id hostingController;
@property (nonatomic) NSInteger resizeDebounceToken;
@property (nonatomic) BOOL isAppTerminationCleanUpCalled;
/// 注册 settings diff action 的那个宿主 scene。只在它上面注销，
/// 不能用 viewDidMoveToWindow 里的 self.view.window（那时已经是 nil）。
@property (nonatomic, weak, nullable) UIScene *registeredHostScene;
/// 上一次强制拉回前台的时刻，避免「写 settings → diff → 再写」的风暴。
@property (nonatomic) CFTimeInterval lastForegroundReassertTime;
/// 上一次写给 guest 的尺寸和方向。前后台切换时系统会连续触发布局，
/// 尺寸相同也重写一遍会产生多余的 settings diff，guest 跟着重排 ——
/// 视觉上就是窗口底部边缘抖一下。没变化就直接跳过。
@property (nonatomic) CGSize lastGuestSize;
@property (nonatomic) UIInterfaceOrientation lastGuestOrientation;
@property (nonatomic) BOOL hasLastGuestSize;
- (UIScene *)hostSceneForSettingsDiff;
- (void)hostDidBecomeActive;
- (void)updateFrameWithSettingsBlock:(nullable void (^)(id settings))block force:(BOOL)force;
@end

@implementation SLAppSceneViewController

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                   bundleId:(NSString *)bundleId
                   delegate:(id<SLAppSceneViewControllerDelegate>)delegate {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        // 上游 init:44-47：UIKitFixesInit 早于任何 scene 创建。
        SLUIKitFixesInit();
        _pid = pid;
        _dataUUID = [dataUUID copy] ?: @"";
        _bundleId = [bundleId copy] ?: @"";
        _delegate = delegate;
        _scaleRatio = 1.0;
        _isAppTerminationCleanUpCalled = NO;
        // 上游 103-111：拿到 PID 后先 delegate didInitialize(nil)，再 async setUpAppPresenter。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.delegate slAppSceneVC:self didInitializeWithError:nil];
            [self setUpAppPresenter];
        });
    }
    return self;
}

/// 上游 337-339 的判据是 `getpgid(pid) > 0`，但那只在「宿主对 appex 有进程可见性」
/// 时成立（上游包里有 get-task-allow，而且 appex 由同一个 NSExtension 对象拉起）。
/// SLtool 的包会被各种自签工具重签，企业证书 / 重写 entitlements 的包装完之后
/// getpgid 常常返回 -1 EPERM —— 上游那一行就会把活着的 guest 判成死，
/// 于是第一次 settings diff 就 destroyScene：窗口还在，内容变白。
///
/// 这里用「存在性探测 + 上游判据」的组合，且 EPERM 明确算活着：
///   kill(pid, 0) == 0    → 进程存在
///   errno == EPERM       → 进程存在，只是没权限发信号
///   getpgid(pid) > 0     → 上游判据，兜底
- (BOOL)isAppRunning {
    if (_pid <= 0) return NO;
    errno = 0;
    if (kill(_pid, 0) == 0) return YES;
    if (errno == EPERM) return YES;
    return getpgid(_pid) > 0;
}

#pragma mark - 场景托管（逐行对照上游 AppSceneViewController.m setUpAppPresenter 121-239）

- (void)setUpAppPresenter {
    if (self.isAppTerminationCleanUpCalled || self.hostingController) return;

    id predicate = ((id (*)(id, SEL, id))objc_msgSend)(
        SLPrivateClass(@"RBSProcessPredicate"),
        NSSelectorFromString(@"predicateMatchingIdentifier:"), @(self.pid));
    NSError *handleError = nil;
    id handle = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
        SLPrivateClass(@"RBSProcessHandle"),
        NSSelectorFromString(@"handleForPredicate:error:"), predicate, &handleError);
    if (!handle) {
        // 上游没有重试。PID 由 launchGuestAtBundlePath 等到 configok 后才传入，
        // 到这里 RunningBoard 已经登记完成，失败就是真失败。
        [self failWithError:[NSString stringWithFormat:
            @"找不到 LiveProcess 进程（PID %d）：%@", self.pid,
            handleError.localizedDescription ?: @"进程已退出"]];
        return;
    }

    id manager = ((id (*)(id, SEL))objc_msgSend)(
        SLPrivateClass(@"FBProcessManager"), NSSelectorFromString(@"sharedInstance"));
    audit_token_t token = ((SLRBSProcessHandle *)handle).auditToken;
    ((void (*)(id, SEL, audit_token_t))objc_msgSend)(
        manager, NSSelectorFromString(@"registerProcessForAuditToken:"), token);

    id identity = ((SLRBSProcessHandle *)handle).identity;
    id specification = ((id (*)(id, SEL))objc_msgSend)(
        SLPrivateClass(@"UIApplicationSceneSpecification"), NSSelectorFromString(@"specification"));
    if (!identity || !specification) {
        [self failWithError:@"LiveProcess 缺少 process identity 或 scene specification"];
        return;
    }

    // 上游 149-170：iOS 18+ 走 _UISceneHostingControllerAdvancedConfiguration。
    id config = ((id (*)(id, SEL, id))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)(
            SLPrivateClass(@"_UISceneHostingControllerAdvancedConfiguration"),
            NSSelectorFromString(@"alloc")),
        NSSelectorFromString(@"initWithProcessIdentity:"), identity);
    ((SLSLSceneHostingControllerAdvancedConfiguration *)config).sceneSpecification = specification;
    if (@available(iOS 27.0, *)) {
        // 上游 153-158：iOS 27 系统自动加 event deferring。
    } else {
        Class deferring = SLPrivateClass(@"_UISceneHostingEventDeferringExtension");
        if (deferring) {
            ((SLSLSceneHostingControllerAdvancedConfiguration *)config).additionalExtensions =
                [NSOrderedSet orderedSetWithObject:deferring];
        }
    }
    id hosting = ((id (*)(id, SEL, id))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)(
            SLPrivateClass(@"_UISceneHostingController"), NSSelectorFromString(@"alloc")),
        NSSelectorFromString(@"initWithAdvancedConfiguration:"), config);
    self.hostingController = hosting;
    UIViewController *sceneVC = ((id (*)(id, SEL))objc_msgSend)(
        hosting, NSSelectorFromString(@"sceneViewController"));
    // 上游 160-162：不要用 sceneView，用 sceneViewController.view。
    UIView *sceneView = sceneVC.view;
    sceneView.clipsToBounds = NO;
    self.contentView = sceneView;

    // 上游 164-166：presenter 取 _scenePresenter，sceneID 取 presenter.identifier。
    id presenter = [sceneView valueForKey:@"_scenePresenter"];
    self.presenter = presenter;
    NSString *presenterID = SLSceneObject(presenter, @"identifier");
    if (presenterID.length > 0) self.sceneID = presenterID;

    // 上游 129-143 的初始 settings 只有 foreground=YES / level=1，没有 deactivationReasons：
    // 上游有 PiPManager，进出画中画时会用 setBackgroundNotificationEnabled: 把它清零。
    // SLtool 没有 PiP 这条路径，初始值如果留着系统给的「后台原因位」，子场景一创建
    // 就是 deactivated 状态 —— guest 的 UIWindow 画完启动页就停住，表现为「开几秒白屏」。
    // 所以初始 block 里直接写 0；值和上游 setBackgroundNotificationEnabled: 的
    // hosting 分支完全一致（foreground=YES; deactivationReasons=0），不是新语义。
    void (^updateSceneSettings)(id) = ^(SLSLApplicationSceneSettings *settings) {
        settings.canShowAlerts = YES;
        Class cornerClass = SLPrivateClass(@"BSCornerRadiusConfiguration");
        SEL cornerSel = NSSelectorFromString(@"initWithTopLeft:bottomLeft:bottomRight:topRight:");
        if (cornerClass && [cornerClass instancesRespondToSelector:cornerSel]) {
            CGFloat radius = self.view.layer.cornerRadius;
            SLBSCornerRadiusConfiguration *corner =
                (SLBSCornerRadiusConfiguration *)((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
                    ((id (*)(id, SEL))objc_msgSend)(cornerClass, NSSelectorFromString(@"alloc")),
                    cornerSel, radius, radius, radius, radius);
            if (corner) settings.cornerRadiusConfiguration = corner;
        }
        id display = SLSceneObject(UIScreen.mainScreen, @"displayConfiguration");
        if (display) settings.displayConfiguration = display;
        settings.foreground = YES;
        settings.deactivationReasons = 0;
        settings.level = 1;
        settings.persistenceIdentifier = self.dataUUID;
        settings.statusBarDisabled = YES;
    };
    void (^updateClientSettings)(id) = ^(SLSLApplicationSceneClientSettings *clientSettings) {
        clientSettings.interfaceOrientation = UIInterfaceOrientationPortrait;
        clientSettings.statusBarStyle = 0;
    };
    id scene = SLSceneObject(presenter, @"scene");
    [scene configureParameters:^(id parameters) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            parameters, NSSelectorFromString(@"updateSettingsWithBlock:"), updateSceneSettings);
        ((void (*)(id, SEL, id))objc_msgSend)(
            parameters, NSSelectorFromString(@"updateClientSettingsWithBlock:"), updateClientSettings);
    }];

    // 上游 172-188：iOS 27 的 event deferring host component 设置。
    id deferringComponent = SLSceneObject(hosting, @"_eventDeferringComponent");
    if (@available(iOS 27.0, *)) {
        if (deferringComponent) {
            SEL pathSel = NSSelectorFromString(@"setFirstResponderTrackingSelectionPath:");
            if ([deferringComponent respondsToSelector:pathSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(deferringComponent, pathSel, self);
            }
            SLSceneSetInteger(deferringComponent, @"setGrantBehavior:", 2);
            SLSceneSetInteger(deferringComponent, @"setSelectionRequestBehavior:", 2);
        }
    }

    // 上游 192-201：先算初始 frame，再 addChild，hosting 路径移除 extension 的
    // 四个 UIApplication 通知观察（由 LiveProcessLauncher 持有 extension 并处理）。
    [self.delegate slAppSceneVCWillActivateScene:self];
    [self addChildViewController:sceneVC];
    [self.view addSubview:sceneView];
    sceneView.layer.anchorPoint = CGPointZero;
    sceneView.layer.position = CGPointZero;

    // 上游 238：注册 settings diff action。
    UIScene *hostScene = [self hostSceneForSettingsDiff];
    SEL registerSel = NSSelectorFromString(@"_registerSettingsDiffActionArray:forKey:");
    if ([hostScene respondsToSelector:registerSel] && self.sceneID.length > 0) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(hostScene, registerSel, @[self], self.sceneID);
        self.registeredHostScene = hostScene;
    }

    // 切后台期间几何更新会被冻结（避免快照动画里底部边缘闪动），
    // 回到前台后必须主动补一次，否则窗口尺寸会停在切走前那一刻。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(hostDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    if (self.onSceneSetUp) self.onSceneSetUp(nil);
}

- (void)hostDidBecomeActive {
    if (self.isAppTerminationCleanUpCalled) return;
    // 只有场景真的被系统降级过才写 foreground。无条件写会额外产生一次
    // settings diff，让 guest 在回到前台时整屏重绘一帧（看起来就是闪一下白）。
    id scene = SLSceneObject(self.presenter, @"scene");
    id settings = SLSceneObject(scene, @"settings");
    BOOL needsReassert = NO;
    if ([settings respondsToSelector:NSSelectorFromString(@"isForeground")]) {
        BOOL foreground = ((BOOL (*)(id, SEL))objc_msgSend)(
            settings, NSSelectorFromString(@"isForeground"));
        needsReassert = !foreground;
    }
    if ([settings respondsToSelector:NSSelectorFromString(@"deactivationReasons")]) {
        NSUInteger reasons = ((NSUInteger (*)(id, SEL))objc_msgSend)(
            settings, NSSelectorFromString(@"deactivationReasons"));
        if (reasons != 0) needsReassert = YES;
    }
    if (needsReassert) [self assertSceneForeground];
    // 前台恢复通知到达时，系统过渡动画可能还没结束，此刻 view 的尺寸未必是最终值。
    // 等本轮 runloop 结束再补几何；同时清掉缓存，保证这次一定写一遍。
    self.hasLastGuestSize = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isAppTerminationCleanUpCalled) return;
        [UIView performWithoutAnimation:^{
            [self updateFrameImmediately];
        }];
    });
}

- (void)failWithError:(NSString *)message {
    NSError *error = [NSError errorWithDomain:@"SLAppScene"
                                        code:2
                                    userInfo:@{NSLocalizedDescriptionKey: message}];
    if (self.onSceneSetUp) self.onSceneSetUp(error);
    if (self.delegate) [self.delegate slAppSceneVC:self didInitializeWithError:error];
    [self appTerminationCleanUp];
}

#pragma mark - settings / frame（逐行对照上游 268-335）

- (void)updateFrameWithSettingsBlock:(void (^)(id))block {
    [self updateFrameWithSettingsBlock:block force:NO];
}

- (void)updateFrameImmediately {
    [self updateFrameWithSettingsBlock:nil force:YES];
}

- (void)updateFrameWithSettingsBlock:(void (^)(id))block force:(BOOL)force {
    __block NSInteger currentToken = ++self.resizeDebounceToken;
    dispatch_block_t queueBlock = ^{
        if (currentToken != self.resizeDebounceToken) return;
        // 上滑进多任务/切后台期间窗口几何会经过过渡值，此时不写 frame，
        // 避免 guest 内容在快照动画里反复重排（底部边缘闪动）。
        // 实时缩放/前台恢复走 force，跳过这个冻结。
        if (!force && UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        UIWindowScene *hostScene = self.view.window.windowScene
            ?: UIApplication.sharedApplication.keyWindow.windowScene;
        UIInterfaceOrientation orientation = (UIInterfaceOrientation)hostScene.interfaceOrientation;
        CGRect frame = self.view.frame;
        if (!self.hostingController) {
            frame.size.width /= MAX(self.scaleRatio, 0.01);
            frame.size.height /= MAX(self.scaleRatio, 0.01);
        }
        if (UIInterfaceOrientationIsLandscape(orientation)) {
            CGSize size = frame.size;
            frame.size.width = size.height;
            frame.size.height = size.width;
        }
        // 尺寸和方向都没变就不写：相同的值也会走一次 settings diff，
        // 前后台切换时系统反复布局，重复写入正是底部抖动的来源。
        if (!force && self.hasLastGuestSize &&
            CGSizeEqualToSize(self.lastGuestSize, frame.size) &&
            self.lastGuestOrientation == orientation) {
            return;
        }
        self.hasLastGuestSize = YES;
        self.lastGuestSize = frame.size;
        self.lastGuestOrientation = orientation;
        [self updateSettingsWithBlock:^(SLSLApplicationSceneSettings *settings) {
            settings.deviceOrientation = UIDevice.currentDevice.orientation;
            settings.interfaceOrientation = (NSInteger)orientation;
            settings.frame = frame;
            if (block) block(settings);
        }];
    };
    if (force || self.shouldSkipDebounceOnce) {
        self.shouldSkipDebounceOnce = NO;
        queueBlock();
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), queueBlock);
    }
}

- (void)updateSettingsWithBlock:(void (^)(id))block {
    if (!self.hostingController && self.contentView) {
        // 上游 307-311：legacy 路径。
        id scene = SLSceneObject(self.presenter, @"scene");
        ((void (*)(id, SEL, id))objc_msgSend)(
            scene, NSSelectorFromString(@"updateSettingsWithBlock:"), block);
        return;
    }

    // 上游 313-334：hosting 路径，settings 副本上跑 block，只把 frame 写回 contentView。
    id scene = SLSceneObject(self.presenter, @"scene");
    id rawSettings = SLSceneObject(scene, @"settings");
    SLSLApplicationSceneSettings *temp = nil;
    if ([rawSettings respondsToSelector:NSSelectorFromString(@"mutableCopy")]) {
        temp = (SLSLApplicationSceneSettings *)[rawSettings mutableCopy];
    }
    if (!temp) {
        Class mutableClass = SLPrivateClass(@"UIMutableApplicationSceneSettings");
        if (mutableClass) temp = (SLSLApplicationSceneSettings *)[[mutableClass alloc] init];
    }
    if (!temp) return;

    if (block) block(temp);
    CGRect frame = temp.frame;
    if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)temp.interfaceOrientation)) {
        frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.height, frame.size.width);
    }
    if (self.contentView) {
        frame.origin = CGPointZero;
        self.contentView.frame = frame;
    } else {
        self.view.frame = frame;
    }
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (!self.contentView) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (self.contentView.autoresizingMask !=
        (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight)) {
        [self updateFrameWithSettingsBlock:nil];
    }
}

#pragma mark - scene 事件（上游 250-260 + 白屏修正）

- (UIScene *)hostSceneForSettingsDiff {
    UIScene *scene = self.view.window.windowScene;
    if (scene) return scene;
    if (self.registeredHostScene) return self.registeredHostScene;
    UIWindow *key = UIApplication.sharedApplication.keyWindow;
    if (!key) {
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (window.rootViewController) { key = window; break; }
        }
    }
    return key.windowScene;
}

/// 上游 AppSceneViewController.setBackgroundNotificationEnabled: 的 hosting 分支原文：
/// 直接往真实 FBScene 写 foreground=YES; deactivationReasons=0。
/// 这里只在「窗口可见 + 进程活着」时调用，不做任何后台保活。
- (void)assertSceneForeground {
    if (self.isAppTerminationCleanUpCalled || !self.presenter) return;
    if (!self.isAppRunning) return;
    if (!self.contentView || !self.contentView.window || self.contentView.hidden) return;

    id scene = SLSceneObject(self.presenter, @"scene");
    SEL updateSel = NSSelectorFromString(@"updateSettingsWithBlock:");
    if (![scene respondsToSelector:updateSel]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(scene, updateSel,
        ^(SLSLApplicationSceneSettings *settings) {
            settings.foreground = YES;
            settings.deactivationReasons = 0;
        });
}

/// 系统把子场景当后台处理时（foreground=NO 或 deactivationReasons 非 0），
/// guest 的 UIWindow 会停在最后一帧 / 直接变白，而进程还活着 —— 这就是
/// 「窗口开几秒白屏」在场景层的成因。上游在 iOS 18+ 靠 hostingController
/// 自己维持前台，SLtool 的宿主题材不同（自签、无 PiP、appex 无完整 entitlement），
/// 系统会在场景真正连上之后补一次「后台」diff。
/// 这里只在系统主动给出 diff 的那一次纠正，不挂定时器、不轮询。
- (void)reassertForegroundIfNeededFromSettings:(id)baseSettings {
    if (self.isAppTerminationCleanUpCalled || !baseSettings) return;

    // 只有宿主自己在前台时，子场景被判成后台才是"错的"。
    // 用户切走 App 时子场景本来就该跟着降级，这时不能拉回（否则等于给 guest 做 PiP 保活）。
    UIApplication *app = UIApplication.sharedApplication;
    if (app.applicationState != UIApplicationStateActive) return;
    UIScene *hostScene = [self hostSceneForSettingsDiff];
    if (hostScene && hostScene.activationState != UISceneActivationStateForegroundActive) return;

    BOOL deactivated = NO;
    NSUInteger reasons = 0;
    SEL fgSel = NSSelectorFromString(@"isForeground");
    if ([baseSettings respondsToSelector:fgSel]) {
        deactivated = !((BOOL (*)(id, SEL))objc_msgSend)(baseSettings, fgSel);
    }
    SEL reasonsSel = NSSelectorFromString(@"deactivationReasons");
    if ([baseSettings respondsToSelector:reasonsSel]) {
        reasons = ((NSUInteger (*)(id, SEL))objc_msgSend)(baseSettings, reasonsSel);
    }
    if (!deactivated && reasons == 0) return;

    // 写 settings 本身会产生新的 diff。如果系统坚持把场景按回后台，
    // 没有节流就会变成「写→diff→写」的风暴。1 秒内最多纠正一次。
    CFTimeInterval now = CACurrentMediaTime();
    if (now - self.lastForegroundReassertTime < 1.0) return;

    self.lastForegroundReassertTime = now;
    NSLog(@"[SLtool][scene] 系统 set deactivated（foreground=%d reasons=%lu），按上游写法拉回",
          deactivated ? 0 : 1, (unsigned long)reasons);
    [self assertSceneForeground];
}

- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(id)diff
                      fromSettings:(id)settings
                 transitionContext:(id)context
               lifecycleActionType:(uint32_t)actionType {
    if (![self isAppRunning]) {
        // 上游同款，且必须先返回：进程已经没了，下面任何 settings 写入
        // 都只会作用在一个被销毁的场景上，窗口会停在白底。
        [self appTerminationCleanUp];
        return;
    }
    if (!diff) return;
    SEL applySel = NSSelectorFromString(@"settingsByApplyingToMutableCopyOfSettings:");
    id baseSettings = ((id (*)(id, SEL, id))objc_msgSend)(diff, applySel, settings);
    if (!baseSettings) baseSettings = settings;
    [self reassertForegroundIfNeededFromSettings:baseSettings];
    id newContext = [context copy];
    ((void (*)(id, SEL, id))objc_msgSend)(newContext, NSSelectorFromString(@"setActions:"), nil);
    [self.delegate slAppSceneVC:self
           didUpdateFromSettings:baseSettings
              transitionContext:newContext
            lifecycleActionType:actionType];
}

/// 上游 AppSceneViewController.m 末尾：窗口离开时注销 settings diff action。
/// 不注销的话，窗口关掉后宿主 scene 会一直持有这个 VC 并继续回调，
/// 下一个同名场景（同一个 dataUUID）会被旧回调覆盖。
- (void)viewDidMoveToWindow:(UIWindow *)newWindow shouldAppearOrDisappear:(BOOL)appearOrDisappear {
    // 该方法是 UIViewController 的私有生命周期回调，公开头文件里没有声明，
    // 直接写 [super viewDidMoveToWindow:...] 会被 clang 判为
    // "no visible @interface declares the selector"。这里用 objc_msgSendSuper
    // 保持与上游相同的 super 调用语义。
    struct objc_super superInfo = { self, [UIViewController class] };
    ((void (*)(struct objc_super *, SEL, UIWindow *, BOOL))objc_msgSendSuper)(
        &superInfo, _cmd, newWindow, appearOrDisappear);
    if (newWindow) return;
    SEL unregisterSel = NSSelectorFromString(@"_unregisterSettingsDiffActionArrayForKey:");
    UIScene *hostScene = self.registeredHostScene;
    if (self.sceneID.length > 0 && [hostScene respondsToSelector:unregisterSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(hostScene, unregisterSel, self.sceneID);
    }
    self.registeredHostScene = nil;
    self.delegate = nil;
}

#pragma mark - 终止（逐行对照上游 241-248、341-365）

- (void)terminate {
    if (!self.isAppRunning) return;
    // 沙盒里 kill() 别人家的进程经常 EPERM。启动器注入的是上游同款实现
    // （NSExtension 的 _kill:），走扩展宿主发信号，权限一定够。
    if (self.guestTerminationHandler) {
        self.guestTerminationHandler();
        return;
    }
    kill(_pid, SIGTERM);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (kill(_pid, 0) == 0 || errno == EPERM) kill(_pid, SIGKILL);
    });
}

- (void)appTerminationCleanUp {
    if (self.isAppTerminationCleanUpCalled) return;
    self.isAppTerminationCleanUpCalled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        if (self.sceneID.length > 0) {
            id manager = ((id (*)(id, SEL))objc_msgSend)(
                SLPrivateClass(@"FBSceneManager"), NSSelectorFromString(@"sharedInstance"));
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                manager, NSSelectorFromString(@"destroyScene:withTransitionContext:"),
                self.sceneID, nil);
        }
        if (self.hostingController) {
            if (@available(iOS 17.0, *)) {
                SEL invalidateSel = NSSelectorFromString(@"invalidate");
                if ([self.hostingController respondsToSelector:invalidateSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(self.hostingController, invalidateSel);
                }
                UIViewController *sceneVC = (UIViewController *)SLSceneObject(
                    self.hostingController, @"sceneViewController");
                [sceneVC removeFromParentViewController];
                self.hostingController = nil;
            }
        } else if (self.presenter) {
            ((void (*)(id, SEL))objc_msgSend)(self.presenter, NSSelectorFromString(@"deactivate"));
            ((void (*)(id, SEL))objc_msgSend)(self.presenter, NSSelectorFromString(@"invalidate"));
        }
        self.presenter = nil;
        [self.delegate slAppSceneVCAppDidExit:self];
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
