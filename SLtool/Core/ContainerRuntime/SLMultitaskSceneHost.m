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

static void SLSetBool(id object, NSString *selectorName, BOOL value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(object, sel, value);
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

static void SLSetObject(id object, NSString *selectorName, id value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(object, sel, value);
}

static void SLSetRect(id object, NSString *selectorName, CGRect value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, CGRect))objc_msgSend)(object, sel, value);
}

static void SLSetEdgeInsets(id object, NSString *selectorName, UIEdgeInsets value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(object, sel, value);
}

/// 上游 UIKitHooks.m 的等价实现：swizzle FBScene 的 _performUpdateWithoutActivation:，
/// 用 superview 的 safeAreaInsets 除以缩放比例写回 guest。缺了它，iOS 18+ 的
/// hostingController 路径会在 FrontBoard 更新 settings 时崩溃/安全区错乱。
static BOOL SLHasRemoteSheetProviderSelector = NO;

static void SLHookFBScenePerformUpdateWithoutActivation(id self, SEL _cmd,
                                                       void (^updateBlock)(id, id)) {
    // 系统扩展不动（上游用 ui_viewServiceComponent 判断，iOS 26+）。
    if (SLHasRemoteSheetProviderSelector && [self respondsToSelector:NSSelectorFromString(@"ui_viewServiceComponent")]) {
        id component = SLObject(self, @"ui_viewServiceComponent");
        if (component) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), updateBlock);
            return;
        }
    }
    id controller = SLObject(self, @"delegate");
    // 上游 UIKitHooks.m 用 controller.sceneView 取缩放后的 hosting view。
    UIView *view = nil;
    if ([controller respondsToSelector:NSSelectorFromString(@"sceneView")]) {
        view = ((id (*)(id, SEL))objc_msgSend)(
            controller, NSSelectorFromString(@"sceneView"));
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
        CGFloat sx = fabs(transform.a) > 0.01 ? fabs(transform.a) : 1.0;
        CGFloat sy = fabs(transform.d) > 0.01 ? fabs(transform.d) : 1.0;
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / sy, orig.left / sx,
                                              orig.bottom / sy, orig.right / sx);
        SLSetEdgeInsets(settings, @"setSafeAreaInsetsPortrait:", insets);
        if ([settings respondsToSelector:NSSelectorFromString(@"setSafeAreaEdgeInsets:")]) {
            SLSetEdgeInsets(settings, @"setSafeAreaEdgeInsets:", insets);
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
@end

@implementation SLMultitaskSceneHost

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                displayName:(NSString *)displayName {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _guestPID = pid;
        _dataUUID = [dataUUID copy] ?: @"";
        _displayName = [displayName copy] ?: @"";
        // 上游 legacy 路径：sceneID = sceneID:LiveProcess-<dataUUID>。
        // iOS 18+ hostingController 路径会用 presenter.identifier 覆盖它。
        _sceneID = [NSString stringWithFormat:@"sceneID:LiveProcess-%@", _dataUUID];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    UIView *content = [[UIView alloc] initWithFrame:self.view.bounds];
    content.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    content.backgroundColor = UIColor.blackColor;
    [self.view insertSubview:content atIndex:0];
    self.contentView = content;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    close.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    close.layer.cornerRadius = 15;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(shutdown) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];

    UILabel *title = [[UILabel alloc] init];
    title.text = self.displayName;
    title.textColor = [UIColor colorWithWhite:1 alpha:0.86];
    title.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.userInteractionEnabled = NO;
    [self.view addSubview:title];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [close.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [close.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [close.widthAnchor constraintEqualToConstant:58],
        [close.heightAnchor constraintEqualToConstant:30],
        [title.leadingAnchor constraintEqualToAnchor:close.trailingAnchor constant:8],
        [title.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
    ]];
}

- (void)startHosting {
    if (self.hostingStarted || self.shutdownCalled) return;
    self.hostingStarted = YES;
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

/// 完整对照上游 AppSceneViewController 的 setUpAppPresenter：
/// iOS 18+ 用 _UISceneHostingController（这是 iOS 26 上唯一能成功的路径）；
/// iOS 17 及以下才用 FBSceneManager createSceneWithDefinition 的 legacy 路径。
- (void)setUpScene {
    if (self.shutdownCalled) return;
    @try {
        SLUIKitFixesInit();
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

        // 强类型注册 audit token：避免 objc_msgSend 变参在 arm64 上错位。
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

        if (@available(iOS 18.0, *)) {
            [self setUpHostingControllerWithProcessIdentity:processIdentity
                                             specification:specification];
        } else {
            [self createLegacySceneWithProcessIdentity:processIdentity
                                        specification:specification];
        }
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口场景创建抛异常：%@", exception.reason ?: @"-");
        [self reportReady:[self errorWithMessage:
            [NSString stringWithFormat:@"多窗口场景创建失败：%@", exception.reason ?: @"未知异常"]]];
    }
}

#pragma mark - iOS 18+：_UISceneHostingController（上游主线）

/// 逐行对照上游 setUpAppPresenter 的 iOS 18+ 分支。
- (void)setUpHostingControllerWithProcessIdentity:(id)processIdentity
                                   specification:(id)specification {
    Class configClass = SLPrivateClass(@"_UISceneHostingControllerAdvancedConfiguration");
    Class hostingClass = SLPrivateClass(@"_UISceneHostingController");
    if (!configClass || !hostingClass) {
        [self reportReady:[self errorWithMessage:@"系统缺少 _UISceneHostingController"]];
        return;
    }

    SLSLSceneHostingControllerAdvancedConfiguration *config =
        (SLSLSceneHostingControllerAdvancedConfiguration *)((id (*)(id, SEL, id))objc_msgSend)(
            [configClass alloc], NSSelectorFromString(@"initWithProcessIdentity:"), processIdentity);
    config.sceneSpecification = specification;

    // 上游：iOS 18–26 需要这个扩展修复事件延迟；27 起系统自动加。
    if (@available(iOS 27.0, *)) {
        // no additionalExtensions
    } else {
        Class deferring = SLPrivateClass(@"_UISceneHostingEventDeferringExtension");
        if (deferring) config.additionalExtensions = [NSOrderedSet orderedSetWithObject:deferring];
    }

    id hosting = ((id (*)(id, SEL, id))objc_msgSend)(
        hostingClass, NSSelectorFromString(@"initWithAdvancedConfiguration:"), config);
    if (!hosting) {
        [self reportReady:[self errorWithMessage:@"_UISceneHostingController 创建失败"]];
        return;
    }
    self.hostingController = hosting;

    // 上游明确警告：不要用 hostingController.sceneView，会破坏 iOS 26 的键盘焦点。
    UIViewController *sceneVC = ((id (*)(id, SEL))objc_msgSend)(
        hosting, NSSelectorFromString(@"sceneViewController"));
    UIView *sceneView = sceneVC.view;
    if (!sceneVC || !sceneView) {
        [self reportReady:[self errorWithMessage:@"场景视图控制器为空"]];
        return;
    }
    self.sceneViewController = sceneVC;
    sceneView.clipsToBounds = NO;

    id presenter = [sceneView valueForKey:@"_scenePresenter"];
    if (!presenter) {
        [self reportReady:[self errorWithMessage:@"取不到 _scenePresenter"]];
        return;
    }
    self.presenter = presenter;
    NSString *presenterID = SLObject(presenter, @"identifier");
    if (presenterID.length > 0) self.sceneID = presenterID;

    SLSLFBScene *scene = (SLSLFBScene *)SLObject(presenter, @"scene");
    if (!scene) {
        [self reportReady:[self errorWithMessage:@"取不到子场景（_scenePresenter.scene 为空）"]];
        return;
    }
    self.scene = scene;

    // 场景 settings：与上游 updateSceneSettings 完全一致。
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

    // iOS 27 键盘焦点（上游同样处理；iOS 26 不需要）。
    if (@available(iOS 27.0, *)) {
        id component = SLObject(hosting, @"_eventDeferringComponent");
        if (component) {
            SLSetInteger(component, @"setGrantBehavior:", 2);
            SLSetInteger(component, @"setSelectionRequestBehavior:", 2);
        }
    }

    // 初始 frame：上游由 delegate 的 appSceneVCWillActivateScene 设置。
    [self applyInitialFrameToScene];

    [self addChildViewController:sceneVC];
    [self.contentView insertSubview:sceneView atIndex:0];
    [sceneVC didMoveToParentViewController:self];
    sceneView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    sceneView.layer.anchorPoint = CGPointZero;
    sceneView.layer.position = CGPointZero;

    [self registerSettingsDiffAction];

    NSLog(@"[SLtool] 多窗口场景已建立（hosting）pid=%d uuid=%@ sceneID=%@",
          self.guestPID, self.dataUUID, self.sceneID);
    [self reportReady:nil];
}

- (void)applyInitialFrameToScene {
    id scene = self.scene;
    if (!scene) return;
    NSInteger interfaceOrientation =
        (NSInteger)UIApplication.sharedApplication.statusBarOrientation;
    CGRect frame = self.view.bounds;
    if (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)interfaceOrientation)) {
        frame = CGRectMake(0, 0, frame.size.height, frame.size.width);
    } else {
        frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
    }
    void (^update)(SLSLApplicationSceneSettings *) = ^(SLSLApplicationSceneSettings *settings) {
        settings.frame = frame;
        settings.deviceOrientation = (NSInteger)UIDevice.currentDevice.orientation;
        settings.interfaceOrientation = interfaceOrientation;
        settings.foreground = YES;
    };
    ((void (*)(id, SEL, id))objc_msgSend)(
        scene, NSSelectorFromString(@"updateSettingsWithBlock:"), update);
}

#pragma mark - iOS 17 及以下：legacy FBSceneManager（上游 else 分支）

- (void)createLegacySceneWithProcessIdentity:(id)processIdentity
                               specification:(id)specification {
    Class definitionClass = SLPrivateClass(@"FBSMutableSceneDefinition");
    Class identityClass = SLPrivateClass(@"FBSSceneIdentity");
    Class clientIdentityClass = SLPrivateClass(@"FBSSceneClientIdentity");
    Class parametersClass = SLPrivateClass(@"FBSMutableSceneParameters");
    Class sceneManagerClass = SLPrivateClass(@"FBSceneManager");
    if (!definitionClass || !identityClass || !clientIdentityClass ||
        !parametersClass || !sceneManagerClass) {
        [self reportReady:[self errorWithMessage:@"系统缺少 legacy 场景托管类"]];
        return;
    }

    // 幂等清理：同名 sceneID 残留时先销毁（对应上游 appTerminationCleanUp）。
    @try {
        id cleanupManager = ((id (*)(id, SEL))objc_msgSend)(
            sceneManagerClass, NSSelectorFromString(@"sharedInstance"));
        SEL destroySel = NSSelectorFromString(@"destroyScene:withTransitionContext:");
        if ([cleanupManager respondsToSelector:destroySel]) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                cleanupManager, destroySel, self.sceneID, nil);
        }
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 残留场景清理异常（已忽略）：%@", exception.reason ?: @"-");
    }

    SLFBSMutableSceneDefinition *definition =
        (SLFBSMutableSceneDefinition *)((id (*)(id, SEL))objc_msgSend)(
            definitionClass, NSSelectorFromString(@"definition"));
    definition.identity = ((id (*)(id, SEL, id))objc_msgSend)(
        identityClass, NSSelectorFromString(@"identityForIdentifier:"), self.sceneID);
    definition.clientIdentity = ((id (*)(id, SEL, id))objc_msgSend)(
        clientIdentityClass, NSSelectorFromString(@"identityForProcessIdentity:"), processIdentity);
    definition.specification = specification;

    SLFBSMutableSceneParameters *parameters =
        (SLFBSMutableSceneParameters *)((id (*)(id, SEL, id))objc_msgSend)(
            parametersClass, NSSelectorFromString(@"parametersForSpecification:"), specification);
    void (^updateSceneSettings)(SLSLApplicationSceneSettings *) = ^(SLSLApplicationSceneSettings *settings) {
        settings.canShowAlerts = YES;
        id display = nil;
        SEL displaySel = NSSelectorFromString(@"displayConfiguration");
        if ([UIScreen.mainScreen respondsToSelector:displaySel]) {
            display = ((id (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, displaySel);
        }
        if (display) settings.displayConfiguration = display;
        settings.foreground = YES;
        settings.level = 1;
        settings.persistenceIdentifier = self.dataUUID;
        settings.statusBarDisabled = YES;
        settings.safeAreaInsetsPortrait = self.view.safeAreaInsets;
    };
    void (^updateClientSettings)(SLSLApplicationSceneClientSettings *) = ^(SLSLApplicationSceneClientSettings *clientSettings) {
        clientSettings.interfaceOrientation = UIInterfaceOrientationPortrait;
        clientSettings.statusBarStyle = 0;
    };
    ((void (*)(id, SEL, id))objc_msgSend)(
        parameters, NSSelectorFromString(@"updateSettingsWithBlock:"), updateSceneSettings);
    ((void (*)(id, SEL, id))objc_msgSend)(
        parameters, NSSelectorFromString(@"updateClientSettingsWithBlock:"), updateClientSettings);

    SLFBSceneManager *sceneManager = (SLFBSceneManager *)((id (*)(id, SEL))objc_msgSend)(
        sceneManagerClass, NSSelectorFromString(@"sharedInstance"));
    id scene = [sceneManager createSceneWithDefinition:definition initialParameters:parameters];
    if (!scene) {
        [self reportReady:[self errorWithMessage:
            [NSString stringWithFormat:@"FBSceneManager 创建场景失败（PID %d，scene %@）",
             self.guestPID, self.sceneID]]];
        return;
    }
    self.scene = scene;

    id presentationManager = SLObject(scene, @"uiPresentationManager");
    if (!presentationManager) {
        [self reportReady:[self errorWithMessage:@"场景没有 uiPresentationManager"]];
        return;
    }
    id presenter = ((id (*)(id, SEL, id))objc_msgSend)(
        presentationManager, NSSelectorFromString(@"createPresenterWithIdentifier:"), self.sceneID);
    if (!presenter) {
        [self reportReady:[self errorWithMessage:@"_UIScenePresenter 创建失败"]];
        return;
    }
    self.presenter = presenter;

    SEL modifySel = NSSelectorFromString(@"modifyPresentationContext:");
    if ([presenter respondsToSelector:modifySel]) {
        void (^modify)(id) = ^(id context) {
            SLSetInteger(context, @"setAppearanceStyle:", 2);
        };
        ((void (*)(id, SEL, id))objc_msgSend)(presenter, modifySel, modify);
    }
    ((void (*)(id, SEL))objc_msgSend)(presenter, NSSelectorFromString(@"activate"));

    UIView *presentationView = SLObject(presenter, @"presentationView");
    if (!presentationView) {
        [self reportReady:[self errorWithMessage:@"场景 presentationView 为空"]];
        return;
    }
    presentationView.frame = self.contentView.bounds;
    presentationView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.contentView insertSubview:presentationView atIndex:0];

    [self applyInitialFrameToScene];
    [self registerSettingsDiffAction];

    NSLog(@"[SLtool] 多窗口场景已建立（legacy）pid=%d uuid=%@", self.guestPID, self.dataUUID);
    [self reportReady:nil];
}

- (void)registerSettingsDiffAction {
    SEL registerSel = NSSelectorFromString(@"_registerSettingsDiffActionArray:forKey:");
    UIScene *hostScene = self.view.window.windowScene;
    if ([hostScene respondsToSelector:registerSel]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            hostScene, registerSel, @[self], self.sceneID);
    }
}

/// 对应 UIScene 的 _UISceneSettingsDiffAction，宿主窗口变化时把新 frame 交给 guest。
- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(id)diff
                      fromSettings:(id)settings
                 transitionContext:(id)context
               lifecycleActionType:(uint32_t)actionType {
    if (self.shutdownCalled || !self.scene) return;
    if (!diff) return;
    [self applyInitialFrameToScene];
}

- (void)shutdown {
    if (self.shutdownCalled) return;
    self.shutdownCalled = YES;

    void (^onTerminate)(void) = self.onTerminate;
    self.onTerminate = nil;
    @try { if (onTerminate) onTerminate(); }
    @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口终止回调异常（已忽略）：%@", exception.reason ?: @"-");
    }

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
        if (self.hostingController) {
            if ([self.hostingController respondsToSelector:NSSelectorFromString(@"invalidate")]) {
                ((void (*)(id, SEL))objc_msgSend)(self.hostingController,
                                                 NSSelectorFromString(@"invalidate"));
            }
        } else if (self.presenter) {
            if ([self.presenter respondsToSelector:NSSelectorFromString(@"deactivate")]) {
                ((void (*)(id, SEL))objc_msgSend)(self.presenter,
                                                 NSSelectorFromString(@"deactivate"));
            }
            if ([self.presenter respondsToSelector:NSSelectorFromString(@"invalidate")]) {
                ((void (*)(id, SEL))objc_msgSend)(self.presenter,
                                                 NSSelectorFromString(@"invalidate"));
            }
        }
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
        self.presenter = nil;
        self.scene = nil;
        self.hostingController = nil;
        self.sceneViewController = nil;
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口场景销毁异常（已忽略）：%@", exception.reason ?: @"-");
    }

    pid_t pid = self.guestPID;
    if (pid > 0) {
        kill(pid, SIGTERM);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (kill(pid, 0) == 0) kill(pid, SIGKILL);
        });
    }

    UIWindow *window = self.view.window;
    window.hidden = YES;
    window.rootViewController = nil;
}

- (void)dealloc {
    if (!self.shutdownCalled && self.guestPID > 0) {
        kill(self.guestPID, SIGKILL);
    }
}

@end
