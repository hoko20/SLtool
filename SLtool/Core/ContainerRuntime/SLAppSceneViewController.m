#import "SLAppSceneViewController.h"
#import "SLFrontBoardPrivate.h"
#import "SLUISceneSupport.h"
#import "LCSharedUtils.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <unistd.h>

static void SLSceneTrace(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length == 0) return;
    NSLog(@"[SLtool][scene] %@", body);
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

static NSError *SLSceneError(NSString *message) {
    return [NSError errorWithDomain:@"SLAppScene"
                               code:2
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"场景初始化失败"}];
}

/// 把 guest 侧留下的证据拼到错误里：XPC 回报的失败原因 + guest journal 的最后阶段。
/// 这样「Process is no longer running」后面能直接看到 guest 到底死在证书、配置还是 dlopen。
static NSString *SLGuestFailureDetail(NSString *dataUUID) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];

    // LCLivePlugIn.failWithError 会把 guest 通过 XPC 报回来的原文写进 defaults。
    NSUserDefaults *shared = nil;
    NSString *group = [LCSharedUtils appGroupID];
    if (group.length > 0) {
        shared = [[NSUserDefaults alloc] initWithSuiteName:group];
    }
    NSString *xpcError = [shared stringForKey:@"error"]
        ?: [NSUserDefaults.standardUserDefaults stringForKey:@"error"];
    if (xpcError.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"guest 回报：%@", xpcError]];
    }

    // appex 在拿到配置前就退出时，guest journal 还不存在；看它自己的早期日志。
    if (group.length > 0) {
        NSURL *groupURL = [NSFileManager.defaultManager
            containerURLForSecurityApplicationGroupIdentifier:group];
        if (groupURL) {
            NSString *earlyPath = [groupURL.path stringByAppendingPathComponent:@"LiveProcess-early.log"];
            NSString *early = [NSString stringWithContentsOfFile:earlyPath
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
            if (early.length > 0) {
                NSArray<NSString *> *lines = [early componentsSeparatedByString:@"\n"];
                NSUInteger start = lines.count > 6 ? lines.count - 6 : 0;
                NSMutableArray<NSString *> *tail = [NSMutableArray array];
                for (NSUInteger i = start; i < lines.count; i++) {
                    if (lines[i].length > 0) [tail addObject:lines[i]];
                }
                if (tail.count > 0) {
                    [parts addObject:[NSString stringWithFormat:@"LiveProcess：%@",
                                      [tail componentsJoinedByString:@" / "]]];
                }
            }
        }
    }

    if (dataUUID.length > 0) {
        NSString *journalPath = [[[[NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/Data/Application"]
            stringByAppendingPathComponent:dataUUID]
            stringByAppendingPathComponent:@"Library/Caches"]
            stringByAppendingPathComponent:@"sl-guest.log"];
        NSString *journal = [NSString stringWithContentsOfFile:journalPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:nil];
        if (journal.length > 0) {
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            for (NSString *line in [journal componentsSeparatedByString:@"\n"]) {
                if (([line hasPrefix:@"S "] || [line hasPrefix:@"X "] || [line hasPrefix:@"E "])
                    && lines.count < 10) {
                    [lines addObject:line];
                }
            }
            if (lines.count > 0) {
                [parts addObject:[NSString stringWithFormat:@"guest 阶段：%@",
                                  [lines componentsJoinedByString:@" → "]]];
            }
        }
    }

    return parts.count > 0 ? [parts componentsJoinedByString:@"\n"] : nil;
}

@interface SLAppSceneViewController ()
@property (nonatomic, readwrite) NSString *dataUUID;
@property (nonatomic, readwrite) NSString *bundleId;
@property (nonatomic, strong, readwrite, nullable) UIView *contentView;
@property (nonatomic, strong, readwrite, nullable) id presenter;
@property (nonatomic, strong, readwrite, nullable) NSString *sceneID;
@property (nonatomic, strong, nullable) id hostingController;
@property (nonatomic, strong, nullable) id scene;
@property (nonatomic) NSInteger resizeDebounceToken;
@property (nonatomic) BOOL cleanupCalled;
@property (nonatomic) BOOL didSetUpPresenter;
@property (nonatomic) NSInteger forceForegroundTraceLogged;
@property (nonatomic) NSInteger processLookupAttempts;
@property (nonatomic, strong, nullable) NSTimer *foregroundGuard;
- (void)setUpAppPresenter;
- (void)startForegroundGuard;
@end

@implementation SLAppSceneViewController

- (instancetype)initWithPID:(pid_t)pid
                   dataUUID:(NSString *)dataUUID
                   bundleId:(NSString *)bundleId
                   delegate:(id<SLAppSceneViewControllerDelegate>)delegate {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        // 上游 AppSceneViewController init 第 44-47 行：UIKitFixesInit 必须在
        // 任何 scene 创建之前装好。放到 viewDidLoad 已经太晚。
        SLUIKitFixesInit();
        _pid = pid;
        _dataUUID = [dataUUID copy] ?: @"";
        _bundleId = [bundleId copy] ?: @"";
        _delegate = delegate;
        _scaleRatio = 1.0;
        _cleanupCalled = NO;

        // 上游在 extension 回调里先 delegate didInitialize(nil)，再 async setUpAppPresenter。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.delegate slAppSceneVC:self didInitializeWithError:nil];
            [self setUpAppPresenter];
        });
    }
    return self;
}

- (BOOL)isAppRunning {
    if (self.pid <= 0) return NO;
    // 这是全工程唯一的进程退出感知点（没有 terminationHandler/SIGCHLD）。
    // 裸的 getpgid(pid)>0 单次判死会误判：缩放/最小化改 frame 会触发 scene 事件，
    // 事件回调第一句就调本方法；权限弹窗/进程组瞬态切换时 getpgid 会返回 -1，
    // 于是正常运行的 guest 被当成已退出 → appTerminationCleanUp 销毁窗口（白屏）
    // 并回调 dock 删图标。
    // 双重确认：kill(pid,0) 与 getpgid 任一成功即视为存活。
    // setUpAppPresenter 的重试判活也是 kill(pid,0)，三处判据保持一致。
    // 只有两个系统调用都判死（进程真的不存在）才返回 NO。
    if (kill(self.pid, 0) == 0) return YES;
    return getpgid(self.pid) > 0;
}

#pragma mark - 场景托管（逐行对照上游 AppSceneViewController setUpAppPresenter）

- (void)setUpAppPresenter {
    if (self.didSetUpPresenter || self.cleanupCalled) return;

    @try {
        if (self.pid <= 0) {
            [self failWithError:SLSceneError(@"LiveProcess 没有返回有效 PID")];
            return;
        }

        Class predicateClass = SLPrivateClass(@"RBSProcessPredicate");
        Class handleClass = SLPrivateClass(@"RBSProcessHandle");
        Class managerClass = SLPrivateClass(@"FBProcessManager");
        Class specClass = SLPrivateClass(@"UIApplicationSceneSpecification");
        if (!predicateClass || !handleClass || !managerClass || !specClass) {
            [self failWithError:SLSceneError(@"系统缺少 FrontBoard/UIKit 场景托管类")];
            return;
        }

        id predicate = ((id (*)(id, SEL, id))objc_msgSend)(
            predicateClass, NSSelectorFromString(@"predicateMatchingIdentifier:"), @(self.pid));
        NSError *handleError = nil;
        SLRBSProcessHandle *handle = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
            handleClass, NSSelectorFromString(@"handleForPredicate:error:"), predicate, &handleError);
        if (!handle) {
            // PID 是 launchd 刚返回的，RunningBoard/FrontBoard 可能还没登记完。
            // 旧实现因为在建场景前多绕了一段 UIKit 视图加载，刚好躲过这个窗口；
            // 新结构直接调用，就会把「还没登记」误判成「进程已死」。
            // 用 kill(pid, 0) 判活：真死了立刻失败，活着就重试到登记完成。
            int alive = kill(self.pid, 0);
            int pgid = getpgid(self.pid);
            SLSceneTrace(@"handleForPredicate 失败 pid=%d alive=%d pgid=%d error=%@ attempt=%ld",
                         self.pid, alive, pgid,
                         handleError.localizedDescription ?: @"-",
                         (long)self.processLookupAttempts);
            if (alive == 0 && self.processLookupAttempts < 12 && !self.cleanupCalled) {
                self.processLookupAttempts += 1;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [self setUpAppPresenter];
                });
                return;
            }
            self.didSetUpPresenter = YES;
            [self failWithError:SLSceneError([NSString stringWithFormat:
                @"找不到 LiveProcess 进程（PID %d）：%@", self.pid,
                handleError.localizedDescription ?: @"进程已退出"])];
            return;
        }

        self.didSetUpPresenter = YES;
        SLFBProcessManager *manager = (SLFBProcessManager *)((id (*)(id, SEL))objc_msgSend)(
            managerClass, NSSelectorFromString(@"sharedInstance"));
        audit_token_t token = handle.auditToken;
        [manager registerProcessForAuditToken:token];

        id identity = handle.identity;
        if (!identity) {
            [self failWithError:SLSceneError(@"LiveProcess 没有可用的 process identity")];
            return;
        }

        id specification = ((id (*)(id, SEL))objc_msgSend)(
            specClass, NSSelectorFromString(@"specification"));
        if (!specification) {
            [self failWithError:SLSceneError(@"UIApplicationSceneSpecification 为空")];
            return;
        }

        Class configClass = SLPrivateClass(@"_UISceneHostingControllerAdvancedConfiguration");
        Class hostingClass = SLPrivateClass(@"_UISceneHostingController");
        if (!configClass || !hostingClass) {
            [self failWithError:SLSceneError(@"系统缺少 _UISceneHostingController")];
            return;
        }

        id config = ((id (*)(id, SEL, id))objc_msgSend)(
            ((id (*)(id, SEL))objc_msgSend)(configClass, NSSelectorFromString(@"alloc")),
            NSSelectorFromString(@"initWithProcessIdentity:"), identity);
        if (!config) {
            [self failWithError:SLSceneError(@"场景配置初始化失败")];
            return;
        }
        ((SLSLSceneHostingControllerAdvancedConfiguration *)config).sceneSpecification = specification;

        if (@available(iOS 27.0, *)) {
            // iOS 27 系统自动加 event deferring，官方实现不再传 additionalExtensions。
        } else {
            Class deferring = SLPrivateClass(@"_UISceneHostingEventDeferringExtension");
            if (deferring) {
                ((SLSLSceneHostingControllerAdvancedConfiguration *)config).additionalExtensions =
                    [NSOrderedSet orderedSetWithObject:deferring];
            }
        }

        id hosting = ((id (*)(id, SEL, id))objc_msgSend)(
            ((id (*)(id, SEL))objc_msgSend)(hostingClass, NSSelectorFromString(@"alloc")),
            NSSelectorFromString(@"initWithAdvancedConfiguration:"), config);
        if (!hosting) {
            [self failWithError:SLSceneError(@"_UISceneHostingController 创建失败")];
            return;
        }
        self.hostingController = hosting;

        // 上游明确注释：不要用 hostingController.sceneView，会破坏 iOS 26 键盘焦点。
        UIViewController *sceneVC = ((id (*)(id, SEL))objc_msgSend)(
            hosting, NSSelectorFromString(@"sceneViewController"));
        UIView *sceneView = sceneVC.view;
        if (!sceneVC || !sceneView) {
            [self failWithError:SLSceneError(@"场景视图控制器为空")];
            return;
        }
        sceneView.clipsToBounds = NO;
        self.contentView = sceneView;

        // _scenePresenter 在 iOS 26 是属性，iOS 27 变成 ivar，统一走 KVC。
        id presenter = [sceneView valueForKey:@"_scenePresenter"];
        if (!presenter) {
            [self failWithError:SLSceneError(@"取不到 _scenePresenter")];
            return;
        }
        self.presenter = presenter;
        NSString *presenterID = SLSceneObject(presenter, @"identifier");
        if (presenterID.length > 0) self.sceneID = presenterID;

        SLFBScene *scene = (SLFBScene *)SLSceneObject(presenter, @"scene");
        if (!scene) {
            [self failWithError:SLSceneError(@"取不到子场景（_scenePresenter.scene 为空）")];
            return;
        }
        self.scene = scene;

        void (^updateSceneSettings)(SLSLApplicationSceneSettings *) = ^(SLSLApplicationSceneSettings *settings) {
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
            // 对齐上游 configureParameters：foreground=YES 与 deactivationReasons=0
            // 一起写入初始 parameters。点语法直接发 setDeactivationReasons:，
            // 不用 SLSceneSetInteger（其 respondsToSelector 对私有 setter 会返回 NO
            // 而静默跳过，这正是 0.6.154 清零失效的原因）。
            settings.deactivationReasons = 0;
            settings.level = 1;
            settings.persistenceIdentifier = self.dataUUID;
            settings.statusBarDisabled = YES;
        };
        void (^updateClientSettings)(SLSLApplicationSceneClientSettings *) =
            ^(SLSLApplicationSceneClientSettings *clientSettings) {
                clientSettings.interfaceOrientation = UIInterfaceOrientationPortrait;
                clientSettings.statusBarStyle = 0;
            };
        [scene configureParameters:^(id parameters) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                parameters, NSSelectorFromString(@"updateSettingsWithBlock:"), updateSceneSettings);
            ((void (*)(id, SEL, id))objc_msgSend)(
                parameters, NSSelectorFromString(@"updateClientSettingsWithBlock:"), updateClientSettings);
        }];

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

        // 上游 193：先让 delegate 按当前 settings 算一次初始 frame。
        [self.delegate slAppSceneVCWillActivateScene:self];

        // 上游 194 + 222：addChild 后再把 contentView 加到自己的 view 上。
        [self addChildViewController:sceneVC];
        [self.view addSubview:sceneView];
        sceneView.layer.anchorPoint = CGPointZero;
        sceneView.layer.position = CGPointZero;
        [sceneVC didMoveToParentViewController:self];

        UIScene *hostScene = self.view.window.windowScene
            ?: UIApplication.sharedApplication.keyWindow.windowScene;
        SEL registerSel = NSSelectorFromString(@"_registerSettingsDiffActionArray:forKey:");
        if ([hostScene respondsToSelector:registerSel] && self.sceneID.length > 0) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(hostScene, registerSel, @[self], self.sceneID);
        }

        // 对齐上游 setBackgroundNotificationEnabled：hosting 路径下 FBSSceneObserver
        // 优先于 UIApplication 生命周期通知，必须显式把 guest 拉回 foreground。
        [self forceForeground];
        [self startForegroundGuard];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!self.cleanupCalled) [self forceForeground];
        });

        SLSceneTrace(@"场景已建立 pid=%d sceneID=%@ contentView=%@ self=%@ hostScene=%@",
                     self.pid, self.sceneID,
                     NSStringFromCGRect(self.contentView.frame),
                     NSStringFromCGRect(self.view.frame),
                     NSStringFromClass(hostScene.class));
        if (self.onSceneSetUp) self.onSceneSetUp(nil);
    } @catch (NSException *exception) {
        [self failWithError:SLSceneError([NSString stringWithFormat:
            @"场景创建抛异常：%@", exception.reason ?: @"未知"])];
    }
}

- (void)failWithError:(NSError *)error {
    NSString *detail = SLGuestFailureDetail(self.dataUUID);
    NSError *reported = error;
    if (detail.length > 0) {
        NSString *message = [NSString stringWithFormat:@"%@\n\n%@",
                             error.localizedDescription ?: @"场景初始化失败", detail];
        reported = [NSError errorWithDomain:error.domain
                                       code:error.code
                                   userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    SLSceneTrace(@"场景失败 pid=%d：%@", self.pid, reported.localizedDescription);
    if (self.onSceneSetUp) self.onSceneSetUp(reported);
    if (self.delegate) {
        [self.delegate slAppSceneVC:self didInitializeWithError:reported];
    }
    [self appTerminationCleanUpReason:@"sceneFailure"];
}

- (void)forceForeground {
    // 上游 setBackgroundNotificationEnabled:NO:367-375 原样：
    //   [self.presenter.scene updateSettingsWithBlock:^(settings) {
    //       settings.foreground = YES;
    //       settings.deactivationReasons = 0;
    //   }];
    // 两个关键点，缺一个强拉就全空转：
    //  1) 实时取 self.presenter.scene，不能用 setUpAppPresenter 里缓存的 self.scene。
    //     hosting 路径下 presenter.scene 在 reconnect 时会换成新对象，写旧 scene
    //     完全无效 —— 这正是"日志显示已下发、画面仍白屏"的第一嫌疑。
    //  2) 不加 respondsToSelector / class_getInstanceMethod 守卫：私有 FBScene
    //     对这些 selector 会返回 NO，守卫会把每一次强拉都静默跳过。
    if (self.cleanupCalled) return;
    id presenter = self.presenter;
    id scene = SLSceneObject(presenter, @"scene");
    if (!scene) scene = self.scene; // presenter 尚未就绪时的兜底
    if (!scene) return;

    SEL sel = NSSelectorFromString(@"updateSettingsWithBlock:");
    ((void (*)(id, SEL, id))objc_msgSend)(scene, sel, ^(SLSLApplicationSceneSettings *settings) {
        settings.foreground = YES;
        settings.deactivationReasons = 0;
    });

    // 节流读回：前 6 次每次记，之后每 10 次记一次。一条日志区分三种失败：
    //   scene 地址每次都不同 → reconnect 换了对象；
    //   fg 读回 0 → foreground 没写进去；
    //   deact 读回非 0 → deactivationReasons 没清零。
    self.forceForegroundTraceLogged += 1;
    NSInteger n = self.forceForegroundTraceLogged;
    if (n <= 6 || n % 10 == 0) {
        NSInteger fg = -1;
        NSUInteger deact = NSNotFound;
        id rawSettings = SLSceneObject(scene, @"settings");
        SEL fgSel = NSSelectorFromString(@"isForeground");
        SEL deactSel = NSSelectorFromString(@"deactivationReasons");
        if ([rawSettings respondsToSelector:fgSel]) {
            fg = ((BOOL (*)(id, SEL))objc_msgSend)(rawSettings, fgSel) ? 1 : 0;
        }
        if ([rawSettings respondsToSelector:deactSel]) {
            deact = ((NSUInteger (*)(id, SEL))objc_msgSend)(rawSettings, deactSel);
        }
        SLSceneTrace(@"forceForeground 已下发 pid=%d scene=%p 读回 fg=%ld deact=%lu sceneID=%@ n=%ld",
                     self.pid, scene, (long)fg, (unsigned long)deact,
                     self.sceneID ?: @"-", (long)n);
    }
}

/// 每 1s 把 guest 场景拉回前台。上游只打一次 setBackgroundNotificationEnabled:NO，
/// 但 SLtool 走手工组装的 NSExtension，定位权限弹窗 / 系统 alert 仍可能推一次
/// deactivation；这里做持续兜底，宿主退后台时自动跳过，不影响正常生命周期。
- (void)startForegroundGuard {
    if (self.foregroundGuard) return;
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                     repeats:YES
                                                       block:^(NSTimer * _Nonnull t) {
        SLAppSceneViewController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.cleanupCalled) {
            [t invalidate];
            return;
        }
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        [strongSelf forceForeground];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.foregroundGuard = timer;
}

#pragma mark - settings / frame（逐行对照上游 AppSceneViewController 268-335）

- (void)updateFrameWithSettingsBlock:(void (^)(id))block {
    __block NSInteger currentToken = ++self.resizeDebounceToken;
    dispatch_block_t queueBlock = ^{
        if (currentToken != self.resizeDebounceToken || self.cleanupCalled) return;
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
    if (self.cleanupCalled) return;

    // 上游 307-311：legacy 路径。本 App 最低 iOS 26，正常不会走到。
    if (!self.hostingController && self.contentView) {
        [self.scene updateSettingsWithBlock:block];
        return;
    }

    id rawSettings = SLSceneObject(self.scene, @"settings");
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
        // 上游 329：丢弃 origin，只保留尺寸。
        frame.origin = CGPointZero;
        self.contentView.frame = frame;
    } else {
        self.view.frame = frame;
    }
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (self.cleanupCalled || !self.contentView) return;
    if (self.contentView.autoresizingMask !=
        (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight)) {
        [self updateFrameWithSettingsBlock:nil];
    }
}

#pragma mark - scene 事件

- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                     settingsDiff:(id)diff
                      fromSettings:(id)settings
                 transitionContext:(id)context
               lifecycleActionType:(uint32_t)actionType {
    if (self.cleanupCalled) return;
    if (![self isAppRunning]) {
        // kill 与 getpgid 都判死才走到这里，记录两个返回值便于区分真退出与误判。
        SLSceneTrace(@"scene 事件确认进程已退出 pid=%d kill=%d getpgid=%d，执行清理",
                     self.pid, kill(self.pid, 0), getpgid(self.pid));
        [self appTerminationCleanUpReason:@"sceneExit"];
        return;
    }
    if (!diff) return;
    id baseSettings = nil;
    SEL applySel = NSSelectorFromString(@"settingsByApplyingToMutableCopyOfSettings:");
    if ([diff respondsToSelector:applySel]) {
        baseSettings = ((id (*)(id, SEL, id))objc_msgSend)(diff, applySel, settings);
    }
    if (!baseSettings) baseSettings = settings;
    // guest 请求权限/系统弹窗会推一次 deactivation；事件一到立刻拉回，不等 1s watchdog。
    SEL fgSel = NSSelectorFromString(@"isForeground");
    if ([baseSettings respondsToSelector:fgSel]) {
        BOOL fg = ((BOOL (*)(id, SEL))objc_msgSend)(baseSettings, fgSel);
        if (!fg) {
            SLSceneTrace(@"scene 事件检测到 deactivation，立即拉回前台");
            [self forceForeground];
        }
    }
    [self.delegate slAppSceneVC:self
           didUpdateFromSettings:baseSettings
              transitionContext:context
            lifecycleActionType:actionType];
}

#pragma mark - 终止

- (void)terminate {
    if (![self isAppRunning]) {
        [self appTerminationCleanUpReason:@"terminateNotRunning"];
        return;
    }
    pid_t pid = self.pid;
    SLSceneTrace(@"terminate 发出 SIGTERM pid=%d", pid);
    kill(pid, SIGTERM);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (kill(pid, 0) == 0) kill(pid, SIGKILL);
    });
    // 进程被 SIGKILL 后不一定会再推一次 scene 事件；这里兜底走清理，
    // 保证窗口一定会从层级里移除（否则快捷栏/窗口会残留）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self appTerminationCleanUpReason:@"terminateFallback"];
    });
}

- (void)appTerminationCleanUp {
    [self appTerminationCleanUpReason:@"unknown"];
}

/// 带原因的清理入口。reason 会写进 trace，用于区分白屏到底走了哪条链：
/// sceneExit / sceneFailure / terminateNotRunning / terminateFallback / closeWindow / unknown。
- (void)appTerminationCleanUpReason:(NSString *)reason {
    if (self.cleanupCalled) return;
    SLSceneTrace(@"appTerminationCleanUp 触发 pid=%d reason=%@ isAppRunning=%d",
                 self.pid, reason ?: @"-", [self isAppRunning]);
    self.cleanupCalled = YES;
    [self.foregroundGuard invalidate];
    self.foregroundGuard = nil;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.sceneID.length > 0) {
            Class managerClass = SLPrivateClass(@"FBSceneManager");
            if (managerClass) {
                id manager = ((id (*)(id, SEL))objc_msgSend)(
                    managerClass, NSSelectorFromString(@"sharedInstance"));
                SEL destroySel = NSSelectorFromString(@"destroyScene:withTransitionContext:");
                if ([manager respondsToSelector:destroySel]) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(
                        manager, destroySel, self.sceneID, nil);
                }
            }
        }
        if (self.hostingController &&
            [self.hostingController respondsToSelector:NSSelectorFromString(@"invalidate")]) {
            ((void (*)(id, SEL))objc_msgSend)(self.hostingController,
                                             NSSelectorFromString(@"invalidate"));
            UIViewController *sceneVC = (UIViewController *)SLSceneObject(self.hostingController,
                                                                         @"sceneViewController");
            [sceneVC removeFromParentViewController];
            self.hostingController = nil;
        }
        self.presenter = nil;
        self.scene = nil;
        [self.delegate slAppSceneVCAppDidExit:self];
    });
}

@end
