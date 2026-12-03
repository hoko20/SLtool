#import "SLMultitaskSceneHost.h"
#import "SLFrontBoardPrivate.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <signal.h>
#import <sys/types.h>

/// 私有类只在运行期解析，避免主包链接 FrontBoard / RunningBoardServices。
/// 与 LiveContainer 的 AppSceneViewController 完全一致：这些框架在 iOS 上一直存在，
/// dlopen 一次即可。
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

@interface SLMultitaskSceneHost ()
@property (nonatomic) pid_t guestPID;
@property (nonatomic, copy) NSString *dataUUID;
@property (nonatomic, copy) NSString *sceneID;
@property (nonatomic, copy) NSString *displayName;

@property (nonatomic, strong) id presenter;
@property (nonatomic, strong) id scene;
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
        // LiveContainer 的 sceneID 规则：LiveProcess-<容器 UUID>。
        // 两个副本各有自己的 dataUUID，所以场景不会互相顶掉。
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

    // 关闭入口压在 guest 界面之上：这个窗口是独立的 guest 进程，
    // 没有导航栏可退，必须留一个明确出口。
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

    // 场景建立由 launcher 在 makeKeyAndVisible 后显式调用 startHosting。
    // LiveContainer 是在 beginExtensionRequest 的 completion 里直接
    // dispatch_async(main) setUpAppPresenter，中间只有一次跳转；之前这里
    // 自己再 dispatch 一次，等于从拿 PID 到建场景绕了三个 runloop，guest
    // 进程在这个窗口里已经被回收，handleForPredicate 就报进程不存在。
}

/// 幂等场景入口：由 launcher 在窗口就绪后立即调用，只建一次场景。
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

/// LiveContainer 原版 setUpAppPresenter 的等价实现。
/// 0.6.114 用的是 `_UISceneHostingControllerAdvancedConfiguration` +
/// `_UISceneHostingController`，iOS 26 上这条私有 API 会在 FrontBoard 回调里
/// 触发 SIGTRAP，宿主整个闪退，错误还被写成「容器应用在 init 阶段崩溃」。
/// 这里换成上游一直使用的 FBSceneManager + _UIScenePresenter 链路。
- (void)setUpScene {
    if (self.shutdownCalled) return;
    @try {
        [self createScene];
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口场景创建抛异常：%@", exception.reason ?: @"-");
        [self reportReady:[self errorWithMessage:
            [NSString stringWithFormat:@"多窗口场景创建失败：%@", exception.reason ?: @"未知异常"]]];
    }
}

/// 创建场景前先销毁可能残留的同名 scene。
/// 反复启动同一容器时，上一次闪退没走到 appTerminationCleanUp，
/// FrontBoard 里同名 sceneID 还在；此时 createSceneWithDefinition 会返回 nil。
/// 上游在关闭时才 destroy，这里补一次「开前清理」把残留状态收干净。
- (void)destroyStaleScene {
    Class sceneManagerClass = SLPrivateClass(@"FBSceneManager");
    if (!sceneManagerClass || self.sceneID.length == 0) return;
    id sceneManager = ((id (*)(id, SEL))objc_msgSend)(
        sceneManagerClass, NSSelectorFromString(@"sharedInstance"));
    SEL destroySel = NSSelectorFromString(@"destroyScene:withTransitionContext:");
    if (![sceneManager respondsToSelector:destroySel]) return;
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            sceneManager, destroySel, self.sceneID, nil);
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 清理残留场景时忽略异常：%@", exception.reason ?: @"-");
    }
}

- (void)createScene {
    if (self.guestPID <= 0) {
        [self reportReady:[self errorWithMessage:@"LiveProcess 没有返回有效 PID"]];
        return;
    }

    // 对齐上游 appTerminationCleanUp 的效果：创建前无条件销毁同名 scene。
    // 上游在 cancellation / interruption / viewDidMoveToWindow 三处都保证
    // scene 不残留；我们的终止链与之不完全一致，一旦上次失败残留同名
    // sceneID，createSceneWithDefinition 会直接返回 nil（"创建场景失败"）。
    [self destroyStaleScene];

    // 严格对齐 LiveContainer 的 setUpAppPresenter：所有私有类在运行期解析，
    // 但通过 SLFrontBoardPrivate.h 的强类型接口调用。
    // 关键：audit_token_t / CGRect / UIEdgeInsets 这些结构体参数必须由编译器
    // 按正确 ABI 生成调用，不能走 objc_msgSend 变参转发（arm64 上会错位，
    // 导致 registerProcessForAuditToken 注册到错误的 token，createScene 据此返回 nil）。
    Class predicateClass = SLPrivateClass(@"RBSProcessPredicate");
    Class handleClass = SLPrivateClass(@"RBSProcessHandle");
    Class managerClass = SLPrivateClass(@"FBProcessManager");
    Class specClass = SLPrivateClass(@"UIApplicationSceneSpecification");
    Class definitionClass = SLPrivateClass(@"FBSMutableSceneDefinition");
    Class identityClass = SLPrivateClass(@"FBSSceneIdentity");
    Class clientIdentityClass = SLPrivateClass(@"FBSSceneClientIdentity");
    Class parametersClass = SLPrivateClass(@"FBSMutableSceneParameters");
    Class settingsClass = SLPrivateClass(@"UIMutableApplicationSceneSettings");
    Class clientSettingsClass = SLPrivateClass(@"UIMutableApplicationSceneClientSettings");
    Class cornerClass = SLPrivateClass(@"BSCornerRadiusConfiguration");
    Class sceneManagerClass = SLPrivateClass(@"FBSceneManager");

    if (!predicateClass || !handleClass || !managerClass || !specClass ||
        !definitionClass || !identityClass || !clientIdentityClass ||
        !parametersClass || !settingsClass || !clientSettingsClass ||
        !sceneManagerClass) {
        [self reportReady:[self errorWithMessage:
            @"系统缺少 FrontBoard/UIKit 场景托管类，无法为多窗口建立 UI"]];
        return;
    }

    // 类方法返回对象指针（不涉及结构体），用 objc_msgSend 完全安全。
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

    // 关键修复：audit_token_t 是 32 字节结构体。之前用 objc_msgSend 变参转发，
    // arm64 上 token 会错位，FBProcessManager 注册到错误的审计令牌，
    // 于是 clientIdentity 对不上，createSceneWithDefinition 直接返回 nil。
    // 这里改成强类型读取 + 强类型注册，让编译器生成正确的结构体 ABI。
    SLFBProcessManager *manager = (SLFBProcessManager *)((id (*)(id, SEL))objc_msgSend)(
        managerClass, NSSelectorFromString(@"sharedInstance"));
    audit_token_t token = ((SLRBSProcessHandle *)processHandle).auditToken;
    [manager registerProcessForAuditToken:token];

    id processIdentity = ((SLRBSProcessHandle *)processHandle).identity;
    if (!processIdentity) {
        [self reportReady:[self errorWithMessage:@"LiveProcess 没有可用的 process identity"]];
        return;
    }

    // FBSMutableSceneDefinition：identity / clientIdentity / specification 三件事缺一不可。
    SLFBSMutableSceneDefinition *definition = (SLFBSMutableSceneDefinition *)((id (*)(id, SEL))objc_msgSend)(
        definitionClass, NSSelectorFromString(@"definition"));
    definition.identity = ((id (*)(id, SEL, id))objc_msgSend)(
        identityClass, NSSelectorFromString(@"identityForIdentifier:"), self.sceneID);
    definition.clientIdentity = ((id (*)(id, SEL, id))objc_msgSend)(
        clientIdentityClass, NSSelectorFromString(@"identityForProcessIdentity:"), processIdentity);
    id specification = ((id (*)(id, SEL))objc_msgSend)(specClass, NSSelectorFromString(@"specification"));
    definition.specification = specification;

    SLFBSMutableSceneParameters *parameters = (SLFBSMutableSceneParameters *)((id (*)(id, SEL, id))objc_msgSend)(
        parametersClass, NSSelectorFromString(@"parametersForSpecification:"), specification);

    // 与上游逐行一致：settings 用强类型属性赋值。CGRect frame 也是结构体，
    // 必须让编译器按 ABI 生成 setFrame: 调用（objc_msgSend 变参转发会错位）。
    SLSLApplicationSceneSettings *settings = (SLSLApplicationSceneSettings *)((id (*)(id, SEL))objc_msgSend)(
        settingsClass, NSSelectorFromString(@"new"));
    settings.canShowAlerts = YES;

    // 上游无条件创建圆角配置（哪怕 radius=0）。initWithTopLeft:... 是实例方法，
    // 必须先 alloc；保留实例方法检查，系统改签名时只少圆角、不崩。
    SEL cornerInitSel = NSSelectorFromString(@"initWithTopLeft:bottomLeft:bottomRight:topRight:");
    CGFloat radius = self.view.layer.cornerRadius;
    if (cornerClass && [cornerClass instancesRespondToSelector:cornerInitSel]) {
        SLBSCornerRadiusConfiguration *corner =
            (SLBSCornerRadiusConfiguration *)((id (*)(id, SEL))objc_msgSend)(cornerClass, NSSelectorFromString(@"alloc"));
        corner = [corner initWithTopLeft:radius bottomLeft:radius bottomRight:radius topRight:radius];
        if (corner) settings.cornerRadiusConfiguration = corner;
    }

    // displayConfiguration：UIScreen.mainScreen.displayConfiguration（iOS 16+ 公开）。
    // 取不到时退回 FBDisplayManager.mainConfiguration，和上游等价。
    id display = nil;
    SEL displaySel = NSSelectorFromString(@"displayConfiguration");
    if ([UIScreen.mainScreen respondsToSelector:displaySel]) {
        display = ((id (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, displaySel);
    }
    if (!display) {
        Class displayManagerClass = SLPrivateClass(@"FBDisplayManager");
        if (displayManagerClass) {
            id displayManager = ((id (*)(id, SEL))objc_msgSend)(
                displayManagerClass, NSSelectorFromString(@"sharedInstance"));
            display = SLObject(displayManager, @"mainConfiguration");
        }
    }
    if (display) settings.displayConfiguration = display;

    settings.foreground = YES;
    settings.deviceOrientation = (NSInteger)UIDevice.currentDevice.orientation;
    NSInteger interfaceOrientation = (NSInteger)UIApplication.sharedApplication.statusBarOrientation;
    settings.interfaceOrientation = interfaceOrientation;

    // frame 兜底：view -> window -> 场景坐标空间 -> 屏幕，保证非零；
    // 再按上游规则强制 origin=(0,0)，横屏交换宽高。
    CGRect frame = self.view.bounds;
    if (frame.size.width < 1 || frame.size.height < 1) frame = self.view.window.bounds;
    if (frame.size.width < 1 || frame.size.height < 1) {
        frame = self.view.window.windowScene.coordinateSpace.bounds;
    }
    if (frame.size.width < 1 || frame.size.height < 1) frame = UIScreen.mainScreen.bounds;
    if (UIInterfaceOrientationIsLandscape(interfaceOrientation)) {
        frame = CGRectMake(0, 0, frame.size.height, frame.size.width);
    } else {
        frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
    }
    settings.frame = frame;                       // 强类型：CGRect 结构体正确编码
    settings.level = 1;
    settings.persistenceIdentifier = self.dataUUID;
    settings.statusBarDisabled = YES;             // 非 native 窗口，等价于 !isNativeWindow
    // 与上游一致：非 native 窗口不触碰任何 insets。
    parameters.settings = settings;

    SLSLApplicationSceneClientSettings *clientSettings =
        (SLSLApplicationSceneClientSettings *)((id (*)(id, SEL))objc_msgSend)(clientSettingsClass, NSSelectorFromString(@"new"));
    clientSettings.interfaceOrientation = UIInterfaceOrientationPortrait;
    clientSettings.statusBarStyle = 0;
    parameters.clientSettings = clientSettings;

    SLFBSceneManager *sceneManager = (SLFBSceneManager *)((id (*)(id, SEL))objc_msgSend)(
        sceneManagerClass, NSSelectorFromString(@"sharedInstance"));
    id scene = [sceneManager createSceneWithDefinition:definition initialParameters:parameters];
    if (!scene) {
        // 诊断：把 identity / clientIdentity / specification / display 是否齐全带出来，
        // 一次定位到底哪一环缺。createScene 一次成败，不重试（对齐上游）。
        [self reportReady:[self errorWithMessage:
            [NSString stringWithFormat:
             @"FBSceneManager 创建场景失败（PID %d，scene %@，frame %.0fx%.0f，display=%@，id=%@，client=%@，spec=%@）",
             self.guestPID, self.sceneID,
             frame.size.width, frame.size.height, display ? @"有" : @"无",
             definition.identity ? @"有" : @"无",
             definition.clientIdentity ? @"有" : @"无",
             definition.specification ? @"有" : @"无"]]];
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

    // 宿主窗口尺寸变化时同步 guest 场景，旋转后不会留下黑边。
    SEL registerSel = NSSelectorFromString(@"_registerSettingsDiffActionArray:forKey:");
    UIScene *hostScene = self.view.window.windowScene;
    if ([hostScene respondsToSelector:registerSel]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            hostScene, registerSel, @[self], self.sceneID);
    }

    NSLog(@"[SLtool] 多窗口场景已建立 pid=%d uuid=%@", self.guestPID, self.dataUUID);
    [self reportReady:nil];
}

/// 对应 UIScene 的 _UISceneSettingsDiffAction，宿主窗口变化时把新 frame 交给 guest。
- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(id)diff
                      fromSettings:(id)settings
                 transitionContext:(id)context
               lifecycleActionType:(uint32_t)actionType {
    if (self.shutdownCalled || !self.scene) return;
    SEL updateSel = NSSelectorFromString(@"updateSettingsWithBlock:");
    if (![self.scene respondsToSelector:updateSel]) return;
    CGRect frame = self.view.bounds;
    if (UIInterfaceOrientationIsLandscape(UIApplication.sharedApplication.statusBarOrientation)) {
        frame = CGRectMake(0, 0, self.view.bounds.size.height, self.view.bounds.size.width);
    }
    void (^update)(id) = ^(id target) {
        SLSetRect(target, @"setFrame:", frame);
        SLSetInteger(target, @"setDeviceOrientation:", (NSInteger)UIDevice.currentDevice.orientation);
        SLSetInteger(target, @"setInterfaceOrientation:",
                     (NSInteger)UIApplication.sharedApplication.statusBarOrientation);
    };
    ((void (*)(id, SEL, id))objc_msgSend)(self.scene, updateSel, update);
}

- (void)shutdown {
    if (self.shutdownCalled) return;
    self.shutdownCalled = YES;

    // 先通知宿主（launcher → 快捷栏），再拆场景。顺序反过来会让图标残留在快捷栏里。
    if (self.onTerminate) self.onTerminate();

    // 场景创建失败的清理路径上，presenter/scene 可能是 nil，
    // 直接对不存在的 scene 调 destroyScene 会抛异常并让宿主闪退。
    // 这里把所有私有 API 调用集中到 @try 里，任何异常都只记日志、不往外抛。
    @try {
        UIScene *hostScene = self.view.window.windowScene;
        SEL unregisterSel = NSSelectorFromString(@"_unregisterSettingsDiffActionArrayForKey:");
        if ([hostScene respondsToSelector:unregisterSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(hostScene, unregisterSel, self.sceneID);
        }

        id presenter = self.presenter;
        if (presenter) {
            if ([presenter respondsToSelector:NSSelectorFromString(@"deactivate")]) {
                ((void (*)(id, SEL))objc_msgSend)(presenter, NSSelectorFromString(@"deactivate"));
            }
            if ([presenter respondsToSelector:NSSelectorFromString(@"invalidate")]) {
                ((void (*)(id, SEL))objc_msgSend)(presenter, NSSelectorFromString(@"invalidate"));
            }
        }
        self.presenter = nil;

        // 只有真正建过场景才销毁，避免销毁一个从未存在的 sceneID。
        if (self.scene && self.sceneID.length > 0) {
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
        self.scene = nil;
    } @catch (NSException *exception) {
        NSLog(@"[SLtool] 多窗口场景清理异常（已忽略）：%@", exception.reason ?: @"-");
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
    [self dismissViewControllerAnimated:NO completion:nil];
    window.hidden = YES;
    window.rootViewController = nil;
}

- (void)dealloc {
    if (!self.shutdownCalled && self.guestPID > 0) {
        kill(self.guestPID, SIGKILL);
    }
}

@end
