#import "SLAppSceneViewController.h"
#import "SLFrontBoardPrivate.h"
#import "SLUISceneSupport.h"
#import "LCSharedUtils.h"

#import <objc/message.h>
#import <objc/runtime.h>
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

/// 上游 337-339，原样：只用 getpgid 判活，没有 kill(pid,0) 双判活、没有重试。
- (BOOL)isAppRunning {
    return _pid > 0 && getpgid(_pid) > 0;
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

    // 上游 129-143：初始 settings 只写 foreground=YES / level=1 等，
    // 不写 deactivationReasons（上游只在 PiP 的 setBackgroundNotificationEnabled 里写）。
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
    UIScene *hostScene = self.view.window.windowScene
        ?: UIApplication.sharedApplication.keyWindow.windowScene;
    SEL registerSel = NSSelectorFromString(@"_registerSettingsDiffActionArray:forKey:");
    if ([hostScene respondsToSelector:registerSel] && self.sceneID.length > 0) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(hostScene, registerSel, @[self], self.sceneID);
    }

    if (self.onSceneSetUp) self.onSceneSetUp(nil);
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
    __block NSInteger currentToken = ++self.resizeDebounceToken;
    dispatch_block_t queueBlock = ^{
        if (currentToken != self.resizeDebounceToken) return;
        [self updateSettingsWithBlock:^(SLSLApplicationSceneSettings *settings) {
            settings.deviceOrientation = UIDevice.currentDevice.orientation;
            UIWindowScene *hostScene = self.view.window.windowScene
                ?: UIApplication.sharedApplication.keyWindow.windowScene;
            settings.interfaceOrientation = (NSInteger)hostScene.interfaceOrientation;
            CGRect frame = self.view.frame;
            if (!self.hostingController) {
                frame.size.width /= MAX(self.scaleRatio, 0.01);
                frame.size.height /= MAX(self.scaleRatio, 0.01);
            }
            if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)settings.interfaceOrientation)) {
                CGSize size = frame.size;
                frame.size.width = size.height;
                frame.size.height = size.width;
            }
            settings.frame = frame;
            if (block) block(settings);
        }];
    };
    if (self.shouldSkipDebounceOnce) {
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
    if (self.contentView.autoresizingMask !=
        (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight)) {
        [self updateFrameWithSettingsBlock:nil];
    }
}

#pragma mark - scene 事件（逐行对照上游 250-260）

- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(id)diff
                      fromSettings:(id)settings
                 transitionContext:(id)context
               lifecycleActionType:(uint32_t)actionType {
    if (![self isAppRunning]) {
        [self appTerminationCleanUp];
    }
    if (!diff) return;
    SEL applySel = NSSelectorFromString(@"settingsByApplyingToMutableCopyOfSettings:");
    id baseSettings = ((id (*)(id, SEL, id))objc_msgSend)(diff, applySel, settings);
    if (!baseSettings) baseSettings = settings;
    id newContext = [context copy];
    ((void (*)(id, SEL, id))objc_msgSend)(newContext, NSSelectorFromString(@"setActions:"), nil);
    [self.delegate slAppSceneVC:self
           didUpdateFromSettings:baseSettings
              transitionContext:newContext
            lifecycleActionType:actionType];
}

#pragma mark - 终止（逐行对照上游 241-248、341-365）

- (void)terminate {
    if (self.isAppRunning) {
        kill(_pid, SIGTERM);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            kill(_pid, SIGKILL);
        });
    }
}

- (void)appTerminationCleanUp {
    if (self.isAppTerminationCleanUpCalled) return;
    self.isAppTerminationCleanUpCalled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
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

@end
