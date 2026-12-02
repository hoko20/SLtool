#import "SLMultitaskSceneHost.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/message.h>
#import <signal.h>
#import <sys/types.h>

/// 私有类只在运行期解析，避免主包链接 FrontBoard / RunningBoardServices。
/// 这些框架在 iOS 上一直存在，dlopen 一次即可。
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

@interface SLMultitaskSceneHost ()
@property (nonatomic) pid_t guestPID;
@property (nonatomic, copy) NSString *dataUUID;
@property (nonatomic, copy) NSString *displayName;

@property (nonatomic, strong) id hostingController;
@property (nonatomic, strong) id scenePresenter;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic) BOOL readyReported;
@property (nonatomic) BOOL shutdownCalled;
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
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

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

    // 场景必须在 view 已经进 window 之后再建，否则 presentationView 没有宿主。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self setUpScene];
    });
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

- (void)setUpScene {
    if (self.shutdownCalled) return;
    if (self.guestPID <= 0) {
        [self reportReady:[self errorWithMessage:@"LiveProcess 没有返回有效 PID"]];
        return;
    }

    Class predicateClass = SLPrivateClass(@"RBSProcessPredicate");
    Class handleClass = SLPrivateClass(@"RBSProcessHandle");
    Class managerClass = SLPrivateClass(@"FBProcessManager");
    Class specClass = SLPrivateClass(@"UIApplicationSceneSpecification");
    Class configClass = SLPrivateClass(@"_UISceneHostingControllerAdvancedConfiguration");
    Class hostingClass = SLPrivateClass(@"_UISceneHostingController");

    if (!predicateClass || !handleClass || !managerClass || !specClass || !configClass || !hostingClass) {
        [self reportReady:[self errorWithMessage:
            @"系统缺少 FrontBoard/UIKit 场景托管类，无法为多窗口建立 UI"]];
        return;
    }

    id predicate = ((id (*)(id, SEL, id))objc_msgSend)(
        predicateClass, NSSelectorFromString(@"predicateMatchingIdentifier:"), @(self.guestPID));
    NSError *handleError = nil;
    id processHandle = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
        handleClass, NSSelectorFromString(@"handleForPredicate:error:"), predicate, &handleError);
    if (!processHandle) {
        [self reportReady:[self errorWithMessage:
            [NSString stringWithFormat:@"找不到 LiveProcess 进程（PID %d）：%@",
             self.guestPID, handleError.localizedDescription ?: @"进程已退出"]]];
        return;
    }

    id manager = ((id (*)(id, SEL))objc_msgSend)(managerClass, NSSelectorFromString(@"sharedInstance"));
    audit_token_t token = ((audit_token_t (*)(id, SEL))objc_msgSend)(
        processHandle, NSSelectorFromString(@"auditToken"));
    ((void (*)(id, SEL, audit_token_t))objc_msgSend)(
        manager, NSSelectorFromString(@"registerProcessForAuditToken:"), token);

    id identity = ((id (*)(id, SEL))objc_msgSend)(processHandle, NSSelectorFromString(@"identity"));
    id specification = ((id (*)(id, SEL))objc_msgSend)(specClass, NSSelectorFromString(@"specification"));

    id config = ((id (*)(id, SEL, id))objc_msgSend)(
        [configClass alloc], NSSelectorFromString(@"initWithProcessIdentity:"), identity);
    SLSetObject(config, @"setSceneSpecification:", specification);

    // iOS 18–26 需要这个扩展来修复事件延迟；27 起系统会自动加。
    Class deferring = SLPrivateClass(@"_UISceneHostingEventDeferringExtension");
    if (deferring) {
        SLSetObject(config, @"setAdditionalExtensions:",
                    [NSOrderedSet orderedSetWithObject:deferring]);
    }

    id hosting = ((id (*)(id, SEL, id))objc_msgSend)(
        [hostingClass alloc], NSSelectorFromString(@"initWithAdvancedConfiguration:"), config);
    if (!hosting) {
        [self reportReady:[self errorWithMessage:@"_UISceneHostingController 创建失败"]];
        return;
    }
    self.hostingController = hosting;

    id sceneViewController = ((id (*)(id, SEL))objc_msgSend)(
        hosting, NSSelectorFromString(@"sceneViewController"));
    if (!sceneViewController) {
        [self reportReady:[self errorWithMessage:@"场景控制器为空"]];
        return;
    }

    UIView *content = ((UIView * (*)(id, SEL))objc_msgSend)(sceneViewController, NSSelectorFromString(@"view"));
    if (!content) {
        [self reportReady:[self errorWithMessage:@"场景视图为空"]];
        return;
    }
    self.contentView = content;
    content.backgroundColor = UIColor.blackColor;
    content.frame = self.view.bounds;
    content.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addChildViewController:sceneViewController];
    [self.view insertSubview:content atIndex:0];
    [sceneViewController didMoveToParentViewController:self];

    id presenter = [content valueForKey:@"_scenePresenter"];
    id scene = presenter ? ((id (*)(id, SEL))objc_msgSend)(presenter, NSSelectorFromString(@"scene")) : nil;
    if (!scene) {
        [self reportReady:[self errorWithMessage:@"取不到子场景（_scenePresenter.scene 为空）"]];
        return;
    }
    self.scenePresenter = presenter;

    __weak typeof(self) weakSelf = self;
    void (^configure)(id) = ^(id parameters) {
        void (^update)(id) = ^(id settings) {
            SLSetBool(settings, @"setForeground:", YES);
            SLSetInteger(settings, @"setLevel:", 1);
            SLSetBool(settings, @"setStatusBarDisabled:", YES);
            SLSetObject(settings, @"setPersistenceIdentifier:", weakSelf.dataUUID);
            SLSetRect(settings, @"setFrame:", weakSelf.view.bounds);
            SEL displaySel = NSSelectorFromString(@"displayConfiguration");
            if ([UIScreen.mainScreen respondsToSelector:displaySel]) {
                id display = ((id (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, displaySel);
                if (display) SLSetObject(settings, @"setDisplayConfiguration:", display);
            }
        };
        SEL updateSel = NSSelectorFromString(@"updateSettingsWithBlock:");
        if ([parameters respondsToSelector:updateSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(parameters, updateSel, update);
        }
    };
    SEL configureSel = NSSelectorFromString(@"configureParameters:");
    if ([scene respondsToSelector:configureSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(scene, configureSel, configure);
    }

    NSLog(@"[SLtool] 多窗口场景已建立 pid=%d uuid=%@", self.guestPID, self.dataUUID);
    [self reportReady:nil];
}

- (void)shutdown {
    if (self.shutdownCalled) return;
    self.shutdownCalled = YES;

    pid_t pid = self.guestPID;
    if (pid > 0) {
        kill(pid, SIGTERM);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (kill(pid, 0) == 0) kill(pid, SIGKILL);
        });
    }

    SEL invalidateSel = NSSelectorFromString(@"invalidate");
    if (self.hostingController && [self.hostingController respondsToSelector:invalidateSel]) {
        ((void (*)(id, SEL))objc_msgSend)(self.hostingController, invalidateSel);
    }
    self.hostingController = nil;
    self.scenePresenter = nil;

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
