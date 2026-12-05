#import "LiveProcessLauncher.h"

#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <signal.h>
#import <stdarg.h>
#include <errno.h>
#import <sys/stat.h>
#import <sys/types.h>
#import <unistd.h>
#include <notify.h>

#import "SLDecoratedAppSceneViewController.h"
#import "SLAppSceneViewController.h"
#import "SLVirtualWindowsHostView.h"
#import "LivePlugInSupport/LivePlugInServer.h"
#import "LCSharedUtils.h"

/// 多窗口的完整链路（与 LiveContainer 的 AppSceneViewController 一致）：
///
///   NSExtension extensionWithIdentifier:
///   → beginExtensionRequestWithInputItems（userInfo 带 selected / selectedContainer /
///     lcHomePath / bookmarks）
///   → pidForRequestIdentifier 拿 PID
///   → SLMultitaskSceneHost 用 FrontBoard 注册进程、创建并托管子场景
///   → 宿主的独立 UIWindow 里显示 guest 界面
///
/// 只拉起 appex 是不够的：扩展进程能跑 guest，但它的 UI 需要一个 UIScene 才能
/// 画出来。之前只调 PKHost readyPlugIns，得到一个 PID 就报"已在新窗口启动"，
/// 实际扩展没有场景，屏幕上什么都没有。
///
/// 配置也不走 XPC：NSExtensionContext 的 inputItems.userInfo 本身就够，
/// 而且不依赖 App Group。appex 侧 LiveProcessMain 读的正是这份 userInfo。

static NSString *const SLLiveProcessExtensionName = @"LiveProcess.appex";

/// 从 NSExtension 请求 → 重试 → PKHost/XPC 回退 → 场景建立的总等待时间。
static const NSTimeInterval SLMultitaskTimeout = 32.0;

static NSError *SLLiveProcessError(NSString *message) {
    return [NSError errorWithDomain:@"SLLiveProcess"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"unknown"}];
}

/// 多任务启动追踪：和容器启动的 sl-boot-trace.log 分开。
static void SLMultiTaskTrace(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length == 0) return;
    NSLog(@"[SLtool][multitask] %@", body);

    static const NSUInteger kMaxLines = 120;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/sl-multitask-trace.log"];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (existing.length > 0) {
        for (NSString *line in [existing componentsSeparatedByString:@"\n"]) {
            if (line.length > 0) [lines addObject:line];
        }
    }
    [lines addObject:[NSString stringWithFormat:@"%.2f %@",
                      [[NSDate date] timeIntervalSince1970], body]];
    if (lines.count > kMaxLines) {
        [lines removeObjectsInRange:NSMakeRange(0, lines.count - kMaxLines)];
    }
    NSString *text = [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

/// appex 退出时把 guest journal 的尾部带进 trace。
/// journal 的首选落盘位置是 guest 数据容器（appex 可经 security-scoped bookmark 写、
/// 宿主本来就能读）；App Group 作为备选（自签重签后宿主可能没有同一份 entitlement）。
static void SLDumpGuestJournalTail(NSString *dataUUID) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *hostBundleID = NSBundle.mainBundle.bundleIdentifier;
    SLMultiTaskTrace(@"guest-journal| 查找 hostBundleID=%@ dataUUID=%@",
                     hostBundleID ?: @"?", dataUUID ?: @"-");
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];

    if (dataUUID.length > 0) {
        NSString *p = [[[[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Data/Application"]
                         stringByAppendingPathComponent:dataUUID]
                        stringByAppendingPathComponent:@"Library/Caches"]
                       stringByAppendingPathComponent:@"sl-guest.log"];
        BOOL exists = [fm fileExistsAtPath:p];
        SLMultiTaskTrace(@"guest-journal| guest 容器日志%@：%@", exists ? @"存在" : @"不存在", p);
        [candidates addObject:p];
    }

    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    NSString *sharedGroup = LCSharedUtils.appGroupID;
    if (sharedGroup.length > 0) [groups addObject:sharedGroup];
    if (![groups containsObject:@"group.com.hoko20.SLtool"]) {
        [groups addObject:@"group.com.hoko20.SLtool"];
    }
    if (hostBundleID.length > 0) {
        NSString *derived = [@"group" stringByAppendingPathExtension:hostBundleID];
        if (![groups containsObject:derived]) [groups addObject:derived];
    }
    for (NSString *g in groups) {
        NSURL *u = [fm containerURLForSecurityApplicationGroupIdentifier:g];
        if (!u) {
            SLMultiTaskTrace(@"guest-journal| group %@ 不可访问", g);
            continue;
        }
        NSString *p = [u.path stringByAppendingPathComponent:@"Library/Caches/sl-guest.log"];
        BOOL exists = [fm fileExistsAtPath:p];
        SLMultiTaskTrace(@"guest-journal| group %@ 可访问，日志%@", g, exists ? @"存在" : @"不存在");
        [candidates addObject:p];
    }
    [candidates addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/sl-guest.log"]];

    NSString *content = nil;
    for (NSString *p in candidates) {
        NSString *c = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (c.length > 0) { content = c; break; }
    }
    if (content.length == 0) {
        SLMultiTaskTrace(@"guest-journal| (所有候选都为空)");
        return;
    }
    NSArray<NSString *> *lines = [content componentsSeparatedByString:@"\n"];
    // 崩溃时后面是两段 backtrace，尾部要留够行数才能看到真正的调用栈
    NSInteger startIdx = (NSInteger)lines.count - 60;
    if (startIdx < 0) startIdx = 0;
    for (NSInteger i = startIdx; i < (NSInteger)lines.count; i++) {
        if (lines[i].length > 0) SLMultiTaskTrace(@"guest-journal| %@", lines[i]);
    }
}

/// appex 是否真的执行到 entry。Darwin notify 不需要 App Group / XPC，
/// 只要进程能跑第一行代码，宿主就能收到；收不到就是签名/launchd 层被拦。
static void SLInstallLiveProcessNotifyObservers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *names = @[
            @"com.hoko20.sltool.lp.entry",
            @"com.hoko20.sltool.lp.main",
            @"com.hoko20.sltool.lp.configfail",
            @"com.hoko20.sltool.lp.configok",
            // JITLess 诊断：appex 侧用 notify_set_state 传开关，不依赖 App Group / 文件权限。
            @"com.hoko20.sltool.lp.diag.hooks",
            @"com.hoko20.sltool.lp.diag.dyld",
            @"com.hoko20.sltool.lp.diag.mmap",
            @"com.hoko20.sltool.lp.diag.pass",
            @"com.hoko20.sltool.lp.diag.dead10cc",
            @"com.hoko20.sltool.lp.diag.main",
            @"com.hoko20.sltool.lp.diag.stage",
        ];
        for (NSString *name in names) {
            int token = 0;
            notify_register_dispatch(name.UTF8String, &token,
                                     dispatch_get_main_queue(), ^(int t) {
                uint64_t state = 0;
                notify_get_state(t, &state);
                if ([name isEqualToString:@"com.hoko20.sltool.lp.diag.stage"]) {
                    NSString *stageName = @"?";
                    switch (state) {
                        case 1: stageName = @"invoke"; break;
                        case 2: stageName = @"bundle"; break;
                        case 3: stageName = @"hooks"; break;
                        case 4: stageName = @"dlopen"; break;
                        case 5: stageName = @"dlopen-returned"; break;
                        case 6: stageName = @"entry"; break;
                        case 7: stageName = @"entered-main"; break;
                        case 8: stageName = @"alive"; break;
                        case 9: stageName = @"window-scene"; break;
                        default: break;
                    }
                    SLMultiTaskTrace(@"appex stage: %@ (%llu)", stageName, state);
                } else {
                    SLMultiTaskTrace(@"appex notify: %@ state=%llu", name, state);
                }
            });
        }
    });
}

typedef void (^SLLiveProcessRequestBlock)(NSUUID *identifier);
typedef void (^SLLiveProcessCancelBlock)(NSUUID *identifier, NSError *error);

@interface LiveProcessLauncher ()
@property (nonatomic, strong) id extension;
@property (nonatomic, strong) NSUUID *requestIdentifier;
@property (nonatomic, strong) SLDecoratedAppSceneViewController *windowController;
@property (nonatomic, strong) LCLivePlugIn *xpcProcess;
@property (nonatomic, copy) NSString *dataUUID;
- (void)handleWindowExit;
@end

@implementation LiveProcessLauncher {
    pid_t _pid;
}

@synthesize pid = _pid;

/// 多任务启动的 guest 密码来源。普通启动路径（launchGuestAtPath）会强制要求
/// 「已导入证书密码」，但多任务入口绕过了那道检查：一旦宿主没有密码，
/// 传给 appex 的就是空串，guest 侧 hookDlopen 变 0，JITLess 不安装，
/// 原生 NSExtension 沙盒下裸 dlopen 必然撞 file system sandbox blocked mmap。
/// 这里把宿主的三个来源都读一遍（含文件兜底），并把长度写进 trace 便于定性。
- (NSString *)sl_guestCertificatePassword {
    NSString *pwd = [LCSharedUtils certificatePassword];
    SLMultiTaskTrace(@"证书密码读取：LCSharedUtils=%lu",
                     (unsigned long)(pwd.length));
    if (pwd.length == 0) {
        NSString *file = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/LCCertificatePassword"];
        NSString *fallback = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
        SLMultiTaskTrace(@"证书密码读取：文件兜底=%lu",
                         (unsigned long)(fallback.length));
        if (fallback.length) pwd = fallback;
    }
    return pwd.length ? pwd : @"";
}

+ (BOOL)isAvailable {
    BOOL hasAppex = [self appexBundle] != nil;
    // 版本号写进 trace：用 SLtool 自身刷新安装时，GitHub releases/latest 有 CDN 缓存，
    // 装到的可能仍是上一版。日志自带版本，才能一眼确认跑的是不是最新构建。
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    SLMultiTaskTrace(@"isAvailable: appex=%d version=%@ build=%@",
                     hasAppex,
                     info[@"CFBundleShortVersionString"] ?: @"?",
                     info[@"CFBundleVersion"] ?: @"?");
    return hasAppex;
}

+ (NSBundle *)appexBundle {
    NSString *plugIns = NSBundle.mainBundle.builtInPlugInsPath;
    if (plugIns.length == 0) return nil;
    NSString *path = [plugIns stringByAppendingPathComponent:SLLiveProcessExtensionName];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
    return [NSBundle bundleWithPath:path];
}

/// LiveProcess 的启动配置。NSExtension 与 PKHost/XPC 两条路共用同一份。
/// 关键：appex 的 NSExtensionMain 会先 bootstrap_look_up XPC service，
/// 只要宿主 startServer 过（全局 dispatch_once），appex 就走 LivePlugInMain
/// 从 XPC 取配置；没 startServer 才走原生 NSExtensionMain 从 userInfo 取。
/// 所以两条路都必须提供配置，缺一条 guest 就拿不到参数而秒退。
- (NSDictionary *)livePlugInConfigurationWithGuest:(NSBundle *)guest
                                        bundlePath:(NSString *)bundlePath
                                     containerPath:(NSString *)containerPath
                                       selectedKey:(NSString *)selectedKey
                                          dataUUID:(NSString *)dataUUID {
    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    for (NSURL *url in @[guest.bundleURL,
                         [NSURL fileURLWithPath:containerPath isDirectory:YES],
                         [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Tweaks"]
                                     isDirectory:YES]]) {
        NSData *bookmark = [url bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)(1 << 11)
                         includingResourceValuesForKeys:nil
                                          relativeToURL:nil
                                                  error:nil];
        if (bookmark) [bookmarks addObject:bookmark];
    }
    NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfURL:
                             [guest.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};
    NSString *appGroupPath = @"";
    NSString *group = [LCSharedUtils appGroupID];
    if (group.length > 0) {
        NSURL *url = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
        if (url) appGroupPath = url.path;
    }
    return @{
        @"bundlePath": bundlePath,
        @"containerPath": containerPath,
        @"bookmarks": bookmarks,
        @"guestAppInfo": appInfo,
        @"guestContainerInfo": @{},
        @"appGroupPath": appGroupPath,
        @"parentContainerPath": NSHomeDirectory(),
        @"lcHomePath": NSHomeDirectory(),
        @"selected": selectedKey ?: @"",
        @"selectedContainer": dataUUID ?: @"",
        @"hostUrlScheme": @"",
        // 证书密码必须随配置送进 guest：appex 没有宿主 App Group entitlement 时
        // 读不到 shared defaults；LiveProcess 在换 HOME 之前读密码，文件兜底也找不到。
        @"certificatePassword": [self sl_guestCertificatePassword],
    };
}

- (void)launchGuestAtBundlePath:(NSString *)bundlePath
                  containerPath:(NSString *)containerPath
                     completion:(void (^)(pid_t, NSError * _Nullable))completion {
    __block dispatch_once_t finishOnce = 0;
    __block BOOL sceneReported = NO;
    void (^finish)(pid_t, NSError *) = ^(pid_t pid, NSError *error) {
        dispatch_once(&finishOnce, ^{
            pid_t reportedPID = pid;
            NSError *reportedError = error;
            SLMultiTaskTrace(@"finish pid=%d error=%@", pid,
                             error.localizedDescription ?: @"-");
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(reportedPID, reportedError);
            });
        });
    };

    SLMultiTaskTrace(@"launch guest=%@", bundlePath.lastPathComponent ?: @"-");
    SLInstallLiveProcessNotifyObservers();
    NSBundle *appex = [LiveProcessLauncher appexBundle];
    if (!appex) {
        finish(0, SLLiveProcessError(@"当前安装包没有包含 LiveProcess.appex（需要 0.6.89 及以后的版本）"));
        return;
    }
    NSBundle *guest = [NSBundle bundleWithPath:bundlePath];
    if (guest.bundleIdentifier.length == 0) {
        finish(0, SLLiveProcessError([NSString stringWithFormat:@"不是有效的 app 包：%@", bundlePath]));
        return;
    }
    NSString *extensionID = appex.bundleIdentifier;
    if (extensionID.length == 0) {
        finish(0, SLLiveProcessError(@"LiveProcess.appex 缺少 Bundle Identifier"));
        return;
    }

    Class extensionClass = NSClassFromString(@"NSExtension");
    if (!extensionClass) {
        finish(0, SLLiveProcessError(@"系统里找不到 NSExtension 类"));
        return;
    }
    NSError *extensionError = nil;
    id extension = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
        extensionClass, NSSelectorFromString(@"extensionWithIdentifier:error:"),
        extensionID, &extensionError);
    if (!extension) {
        finish(0, extensionError ?: SLLiveProcessError(@"系统找不到 LiveProcess 扩展"));
        return;
    }
    self.extension = extension;
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setPreferredLanguages:"), @[]);

    // 副本键与普通启动保持一致（文件夹名）。LiveProcessMain 会用 selected 去
    // ~/Documents/Applications/<selected> 找包，这样同 bundle id 的两份副本也不会串。
    NSString *selectedKey = bundlePath.stringByDeletingLastPathComponent.lastPathComponent;
    if (selectedKey.length == 0) selectedKey = guest.bundleIdentifier ?: @"";
    NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfURL:
                             [guest.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};
    NSString *dataUUID = appInfo[@"LCDataUUID"] ?: containerPath.lastPathComponent;
    self.dataUUID = dataUUID ?: @"";

    // LiveProcessMain -> LiveContainerMain 会按 selected 去
    // ~/Documents/Applications/<selected> 找包。普通启动由 prepareGuest 建这条链接，
    // 但老版本导入的应用链接名还是 bundle id；用户直接点多窗口时必须补一条
    // 以副本目录名为准的链接，否则会报 “App bundle not found”。
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *applications = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Applications"];
    [fm createDirectoryAtPath:applications withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *linkPath = [applications stringByAppendingPathComponent:selectedKey];
    struct stat linkStat;
    if (lstat(linkPath.fileSystemRepresentation, &linkStat) == 0) {
        [fm removeItemAtPath:linkPath error:nil];
    }
    [fm createSymbolicLinkAtPath:linkPath withDestinationPath:bundlePath error:nil];

    // 数据容器里的钥匙串组信息也补一份（老版本导入的应用没有）。
    [fm createDirectoryAtPath:containerPath withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *containerInfoPath = [containerPath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    if (![fm fileExistsAtPath:containerInfoPath]) {
        NSInteger sum = 0;
        for (NSUInteger i = 0; i < dataUUID.length; i++) {
            sum = (sum + (NSInteger)[dataUUID characterAtIndex:i]) % 127;
        }
        NSDictionary *containerInfo = @{
            @"keychainGroupId": @(sum + 1),
            @"name": guest.infoDictionary[@"CFBundleDisplayName"] ?: guest.bundleIdentifier ?: @"",
            @"appIdentifier": guest.bundleIdentifier ?: @"",
            @"isolateAppGroup": @NO,
            @"spoofIdentifierForVendor": @NO,
        };
        [containerInfo writeToFile:containerInfoPath atomically:YES];
    }

    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    NSArray<NSURL *> *urls = @[
        guest.bundleURL,
        [NSURL fileURLWithPath:containerPath isDirectory:YES],
        [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Tweaks"]
                    isDirectory:YES],
    ];
    for (NSURL *url in urls) {
        NSData *bookmark = [url bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)(1 << 11)
                         includingResourceValuesForKeys:nil
                                          relativeToURL:nil
                                                  error:nil];
        if (bookmark) [bookmarks addObject:bookmark];
    }

    NSString *hostScheme = @"";
    NSArray *urlTypes = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"];
    if (urlTypes.count > 0) {
        NSArray *schemes = urlTypes[0][@"CFBundleURLSchemes"];
        if (schemes.count > 0) hostScheme = schemes[0];
    }

    id item = [[NSClassFromString(@"NSExtensionItem") alloc] init];
    NSDictionary *userInfo = @{
        @"selected": selectedKey,
        @"selectedContainer": dataUUID ?: @"",
        @"lcHomePath": NSHomeDirectory(),
        @"parentContainerPath": NSHomeDirectory(),
        @"hostUrlScheme": hostScheme ?: @"",
        @"bookmarks": bookmarks,
        @"certificatePassword": [self sl_guestCertificatePassword],
    };
    ((void (*)(id, SEL, id))objc_msgSend)(item, NSSelectorFromString(@"setUserInfo:"), userInfo);

    __weak typeof(self) weakSelf = self;
    __block NSError *requestError = nil;
    SLLiveProcessCancelBlock cancel = ^(NSUUID *identifier, NSError *error) {
        requestError = error;
        SLMultiTaskTrace(@"NSExtension 请求取消：%@", error.localizedDescription ?: @"-");
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestCancellationBlock:"), cancel);
    SLLiveProcessRequestBlock interrupt = ^(NSUUID *identifier) {
        SLMultiTaskTrace(@"NSExtension 请求中断");
        // 此刻 appex 已经退出，guest journal 落盘完毕，把尾部带进 trace。
        SLDumpGuestJournalTail(dataUUID);
        // 上游 AppSceneViewController.m:99-101：中断 = 进程没了，立刻走场景清理。
        // 少了这一句，进程死掉后窗口会一直停在白底（没有任何 settings diff 会来）。
        LiveProcessLauncher *strongSelf = weakSelf;
        SLDecoratedAppSceneViewController *window = strongSelf.windowController;
        if (window) {
            [window.appSceneVC appTerminationCleanUp];
        } else {
            strongSelf->_pid = 0;
        }
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestInterruptionBlock:"), interrupt);

    // 这里绝对不能先 startServer。上游 AppSceneViewController 走的是原生
    // NSExtension：appex 的 NSExtensionMain 只有在 bootstrap_look_up 找不到
    // 宿主 XPC service 时，才会退回 NSExtensionContext + userInfo 路径。
    // 一旦提前注册 service，appex 会直接进 LivePlugInMain 阻塞等 XPC 配置，
    // ExtensionKit 收不到 beginRequest，beginExtensionRequest 永远返回 nil；
    // 然后我们回退 PKHost/XPC，guest 又因为 appex 没有 App Group entitlement
    // 读不到配置而秒退 —— 这就是 PID 刚拿到就 "Process is no longer running"。
    // 只有 NSExtension 真的失败时，回退函数里才启动 XPC。
    NSError *serverError = nil;

    __block NSInteger attempts = 0;
    __block void (^beginRequest)(void);

    void (^presentAndFinish)(pid_t) = ^(pid_t pid) {
        LiveProcessLauncher *strongSelf = weakSelf;
        if (!strongSelf) return;
        SLMultiTaskTrace(@"LiveProcess PID=%d，开始托管场景", pid);
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf presentSceneForPID:pid
                                  dataUUID:dataUUID ?: @""
                               displayName:guest.infoDictionary[@"CFBundleDisplayName"]
                                           ?: guest.infoDictionary[@"CFBundleName"]
                                           ?: guest.bundleIdentifier
                                completion:^(NSError *sceneError) {
                if (sceneReported) return;
                sceneReported = YES;
                if (sceneError) {
                    // guest 侧若已通过 cancelRequestWithError 报告了真实死因
                    // （如 JITLess/证书/容器访问失败），透传出来，别只显示
                    // RunningBoard 那句笼统的 "Process is no longer running"。
                    NSString *detail = sceneError.localizedDescription;
                    NSString *realCause = requestError.localizedDescription;
                    if (realCause.length > 0 && ![realCause isEqualToString:detail]) {
                        detail = [NSString stringWithFormat:@"%@ · guest：%@", detail, realCause];
                    }
                    [strongSelf terminate];
                    finish(0, SLLiveProcessError(detail));
                } else {
                    strongSelf->_pid = pid;
                    finish(pid, nil);
                }
            }];
        });
    };

    beginRequest = ^{
        attempts += 1;
        SLMultiTaskTrace(@"beginExtensionRequest 第 %ld 次 selected=%@ uuid=%@",
                         (long)attempts, selectedKey, dataUUID ?: @"-");
        SLLiveProcessRequestBlock handler = ^(NSUUID *identifier) {
            if (!identifier) {
                NSString *reason = requestError.localizedDescription;
                // 系统刚装上/刚重签完时，第一次请求偶尔会被 PlugInKit 吞掉；
                // 隔一秒再试一次，很多情况下第二次就能拿到 identifier。
                if (attempts < 2) {
                    SLMultiTaskTrace(@"NSExtension 未返回 identifier（%@），1 秒后重试",
                                     reason ?: @"无错误信息");
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), beginRequest);
                    return;
                }
                // 第二次仍然 nil：改走 PKHost + XPC 配置。只要宿主有 App Group，
                // LiveProcess 就能通过 XPC 拿到启动参数并自己跑 guest；场景照样
                // 由 SLMultitaskSceneHost 托管。
                SLMultiTaskTrace(@"NSExtension 失败，回退 PKHost+XPC：%@", reason ?: @"-");
                LiveProcessLauncher *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf launchViaXPCWithAppex:appex
                                            guest:guest
                                       bundlePath:bundlePath
                                    containerPath:containerPath
                                      selectedKey:selectedKey
                                         dataUUID:dataUUID ?: @""
                                       completion:^(pid_t pid, NSError *xpcError) {
                    if (pid > 0) {
                        presentAndFinish(pid);
                        return;
                    }
                    NSString *nsMsg = reason.length > 0 ? reason : @"未拿到 request identifier";
                    NSString *xpcMsg = xpcError.localizedDescription ?: @"XPC 拉起失败";
                    NSString *message = [NSString stringWithFormat:
                        @"LiveProcess 启动失败。\nNSExtension：%@\nPKHost/XPC：%@\n"
                        @"如果两条都失败，通常是安装包里的 PlugIns/LiveProcess.appex "
                        @"被侧载工具裁掉或签名无效。", nsMsg, xpcMsg];
                    finish(0, SLLiveProcessError(message));
                }];
                return;
            }
            LiveProcessLauncher *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.requestIdentifier = identifier;

            SEL pidSel = NSSelectorFromString(@"pidForRequestIdentifier:");
            pid_t pid = 0;
            if ([strongSelf.extension respondsToSelector:pidSel]) {
                pid = (pid_t)((int (*)(id, SEL, id))objc_msgSend)(strongSelf.extension, pidSel, identifier);
            }
            if (pid <= 0) {
                finish(0, SLLiveProcessError(@"LiveProcess 进程没有起来（PID 无效）"));
                return;
            }

            // 原生 NSExtension 路径：配置已经通过 NSExtensionItem.userInfo 直接
            // 交给 LiveProcessHandler，不需要 XPC service，也不能在这里注册
            // LCLivePlugIn（那会把后续 appex 又拉回 XPC 分支）。
            SLMultiTaskTrace(@"NSExtension 成功 pid=%d uuid=%@（userInfo 路径）",
                             pid, identifier);
            // NSExtensionContext 会把宿主的 UIApplication 生命周期通知转发给
            // guest。guest 收到一次 WillResignActive/DidEnterBackground 就会
            // 把自己的 window 拆掉，表现就是窗口开几秒后变白。拿到 identifier
            // 就立刻移除这四个观察，不等场景回调。
            id ext = strongSelf.extension;
            if (ext) {
                NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
                UIApplication *app = UIApplication.sharedApplication;
                [center removeObserver:ext name:UIApplicationDidBecomeActiveNotification object:app];
                [center removeObserver:ext name:UIApplicationWillResignActiveNotification object:app];
                [center removeObserver:ext name:UIApplicationDidEnterBackgroundNotification object:app];
                [center removeObserver:ext name:UIApplicationWillEnterForegroundNotification object:app];
                SLMultiTaskTrace(@"已移除 NSExtension 生命周期通知观察（identifier 阶段）");
            }
            presentAndFinish(pid);
        };
        ((void (*)(id, SEL, id, id))objc_msgSend)(extension,
            NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:"),
            @[item], handler);
    };
    beginRequest();

    // 系统偶尔既不回调完成、也不触发 cancellation；不设上限的话 UI 会一直转。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SLMultitaskTimeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (sceneReported) return;
        sceneReported = YES;
        [weakSelf terminate];
        NSString *reason = requestError.localizedDescription;
        finish(0, SLLiveProcessError(reason.length > 0
            ? [NSString stringWithFormat:@"LiveProcess 启动超时：%@", reason]
            : @"LiveProcess 启动超时（系统没有返回进程，也没有给出错误）"));
    });
}

/// 宿主主窗口里的虚拟窗口承载层（对齐上游 MultitaskDockManager.windowHostingView / VirtualWindowsHostView）。
/// 加到主窗口 rootViewController.view 的第一个子视图上，本身透传触摸；所有 guest 装饰窗口
/// 作为它的子 view 叠加显示，可拖动/缩放/前置。单例，多个 guest 共用。
+ (SLVirtualWindowsHostView *)sharedHostingView {
    static SLVirtualWindowsHostView *hostingView = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIWindow *keyWindow = UIApplication.sharedApplication.keyWindow
            ?: UIApplication.sharedApplication.windows.firstObject;
        UIView *root = keyWindow.rootViewController.view;
        UIView *base = root.subviews.firstObject ?: root;
        hostingView = [[SLVirtualWindowsHostView alloc] initWithFrame:base.bounds];
        hostingView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                       UIViewAutoresizingFlexibleHeight;
        hostingView.backgroundColor = UIColor.clearColor;
        [base addSubview:hostingView];
    });
    return hostingView;
}

/// 把扩展进程的 UIScene 以虚拟窗口方式托管进宿主主窗口（virtualWindow 模式，
/// 对齐上游 DecoratedAppSceneViewController：不是独立全屏 UIWindow）。
- (void)presentSceneForPID:(pid_t)pid
                  dataUUID:(NSString *)dataUUID
               displayName:(NSString *)displayName
                completion:(void (^)(NSError * _Nullable))completion {
    SLVirtualWindowsHostView *hostingView = [LiveProcessLauncher sharedHostingView];
    // 承载层可能挂在 rootVC.view.subviews.first 上，bounds 为空时兜底用屏幕。
    if (CGRectIsEmpty(hostingView.frame)) {
        hostingView.frame = UIScreen.mainScreen.bounds;
    }

    UIWindow *hostWindow = hostingView.window
        ?: UIApplication.sharedApplication.keyWindow
        ?: UIApplication.sharedApplication.windows.firstObject;
    UIViewController *rootVC = hostWindow.rootViewController;
    if (!rootVC) {
        completion(SLLiveProcessError(@"宿主编排窗口没有 rootViewController，无法挂载虚拟窗口"));
        return;
    }

    // 完全按上游 DecoratedAppSceneViewController init 的顺序：
    //   self.view = UIStackView → 加到 windowHostingView → rootVC addChild → 建 AppSceneVC。
    SLDecoratedAppSceneViewController *window =
        [[SLDecoratedAppSceneViewController alloc] initWithWindowName:displayName
                                                             bundleId:@""
                                                             dataUUID:dataUUID
                                                               rootVC:rootVC
                                                             hostView:hostingView
                                                                  pid:pid];
    __weak typeof(self) weakSelf = self;
    // 窗口「关闭」按钮最终会走到 appSceneVC.terminate。上游用的是
    // `[self.extension _kill:SIGTERM]`：由扩展宿主发信号，权限一定够；
    // 沙盒里直接 kill(pid, …) 对 appex 经常 EPERM，表现就是点了关闭没反应、
    // 窗口停在白底上。这里把上游那条路注入进去，拿不到就退回 kill()。
    window.appSceneVC.guestTerminationHandler = ^{
        LiveProcessLauncher *launcher = weakSelf;
        if (!launcher) return;
        id ext = launcher.extension;
        SEL killSel = NSSelectorFromString(@"_kill:");
        BOOL viaExtension = (ext != nil) && [ext respondsToSelector:killSel];
        void (^send)(int) = ^(int sig) {
            if (viaExtension) {
                ((void (*)(id, SEL, int))objc_msgSend)(ext, killSel, sig);
            } else {
                kill(pid, sig);
            }
        };
        send(SIGTERM);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LiveProcessLauncher *target = weakSelf;
            if (!target) return;
            if (target->_pid > 0 && (kill(target->_pid, 0) == 0 || errno == EPERM)) {
                send(SIGKILL);
            }
        });
    };

    window.onReady = ^(NSError * _Nullable error) {
        LiveProcessLauncher *strongSelf = weakSelf;
        if (!error && strongSelf) {
            // 对齐上游 AppSceneViewController.m:196-201：hostingController 路径下，
            // 场景激活事件由 FBSSceneObserver 驱动，必须移除 NSExtension 对宿主
            // UIApplication 生命周期通知的转发，否则 guest 会误判进后台 → 白屏。
            id ext = strongSelf.extension;
            if (ext) {
                NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
                UIApplication *app = UIApplication.sharedApplication;
                [center removeObserver:ext name:UIApplicationDidBecomeActiveNotification object:app];
                [center removeObserver:ext name:UIApplicationWillResignActiveNotification object:app];
                [center removeObserver:ext name:UIApplicationDidEnterBackgroundNotification object:app];
                [center removeObserver:ext name:UIApplicationWillEnterForegroundNotification object:app];
                SLMultiTaskTrace(@"已移除 NSExtension 生命周期通知观察（hosting 路径）");
            }
        }
        completion(error);
    };
    // 用户点关闭 / guest 进程退出：窗口自己已移除，这里只做 launcher 侧收尾。
    window.onExit = ^{
        [weakSelf handleWindowExit];
    };
    window.onMinimized = ^(BOOL minimized) {
        void (^cb)(BOOL) = weakSelf.onMinimized;
        if (cb) cb(minimized);
    };

    self.windowController = window;
    self->_pid = pid;
    // 主按钮启动：直接落到最大化，避免先出现小窗再放大。
    if (self.launchMaximized) [window maximizeWindow];
    SLMultiTaskTrace(@"装饰窗口已创建 pid=%d frame=%@ parent=%@ window=%@",
                     pid, NSStringFromCGRect(window.view.frame),
                     NSStringFromClass(rootVC.class), NSStringFromClass(hostWindow.class));
}

#pragma mark - 回退：PKHost + XPC

/// 当 NSExtension 拒绝请求时，用 PlugInKit 直接拉起 appex，再通过 App Group 的
/// XPC 服务把启动参数送进去。只有宿主签名里带 App Group 时这条路才成立；
/// 它能救回"扩展请求被系统吞掉、但进程本身还能跑"的机器。
- (void)launchViaXPCWithAppex:(NSBundle *)appex
                        guest:(NSBundle *)guest
                   bundlePath:(NSString *)bundlePath
                containerPath:(NSString *)containerPath
                  selectedKey:(NSString *)selectedKey
                     dataUUID:(NSString *)dataUUID
                   completion:(void (^)(pid_t, NSError *))completion {
    [LCLivePlugIn startServer];
    NSError *serverError = [LCLivePlugIn startupError];
    if (serverError) {
        completion(0, serverError);
        return;
    }

    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    for (NSURL *url in @[guest.bundleURL,
                         [NSURL fileURLWithPath:containerPath isDirectory:YES],
                         [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Tweaks"]
                                     isDirectory:YES]]) {
        NSData *bookmark = [url bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)(1 << 11)
                         includingResourceValuesForKeys:nil
                                          relativeToURL:nil
                                                  error:nil];
        if (bookmark) [bookmarks addObject:bookmark];
    }
    NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfURL:
                             [guest.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};
    NSString *appGroupPath = @"";
    NSString *group = [LCSharedUtils appGroupID];
    if (group.length > 0) {
        NSURL *url = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
        if (url) appGroupPath = url.path;
    }
    NSDictionary *configuration = @{
        @"bundlePath": bundlePath,
        @"containerPath": containerPath,
        @"bookmarks": bookmarks,
        @"guestAppInfo": appInfo,
        @"guestContainerInfo": @{},
        @"appGroupPath": appGroupPath,
        @"parentContainerPath": NSHomeDirectory(),
        @"lcHomePath": NSHomeDirectory(),
        @"selected": selectedKey ?: @"",
        @"selectedContainer": dataUUID ?: @"",
        @"hostUrlScheme": @"",
        @"certificatePassword": [self sl_guestCertificatePassword],
    };
    LCLivePlugIn *process = [[LCLivePlugIn alloc] initWithUUID:[NSUUID UUID]
                                                 configuration:configuration];
    self.xpcProcess = process;

    // 注意：不要给 readyPlugIns 的 environment 传值。
    // iOS 会直接拒绝：「Transmission of environment variables requires the
    // com.apple.developer.pluginkit.provide-environment host entitlement」。
    // SLtool 的签名没有这个 entitlement，传了反而导致 PKHost 连进程都不拉起。

    Class hostClass = NSClassFromString(@"PKHost");
    if (!hostClass) {
        dlopen("/System/Library/PrivateFrameworks/PlugInKit.framework/PlugInKit",
               RTLD_LAZY | RTLD_GLOBAL);
        hostClass = NSClassFromString(@"PKHost");
    }
    if (!hostClass) {
        completion(0, SLLiveProcessError(@"系统里找不到 PKHost"));
        return;
    }
    id host = ((id (*)(id, SEL))objc_msgSend)(hostClass, NSSelectorFromString(@"defaultHost"));
    if (!host) {
        completion(0, SLLiveProcessError(@"PluginKit 不可用"));
        return;
    }
    NSString *extensionID = appex.bundleIdentifier;
    if (extensionID.length == 0) {
        completion(0, SLLiveProcessError(@"LiveProcess.appex 缺少 Bundle Identifier"));
        return;
    }

    __block BOOL finished = NO;
    void (^complete)(pid_t, NSError *) = ^(pid_t pid, NSError *error) {
        if (finished) return;
        finished = YES;
        completion(pid, error);
    };

    typedef void (^SLDiscoverBlock)(NSSet *, NSError *);
    typedef void (^SLReadyBlock)(NSError *, NSArray *, NSArray *);
    __block BOOL discoverResponded = NO;
    SLDiscoverBlock discovered = ^(NSSet *plugins, NSError *error) {
        if (discoverResponded || finished) return;
        discoverResponded = YES;
        if (error || plugins.count == 0) {
            complete(0, error ?: SLLiveProcessError(@"系统没有发现 LiveProcess.appex"));
            return;
        }
        id plugin = plugins.anyObject;
        id instance = ((id (*)(id, SEL, id))objc_msgSend)(
            plugin, NSSelectorFromString(@"createInstanceWithUUID:"), [NSUUID UUID]);
        if (!instance) {
            complete(0, SLLiveProcessError(@"创建 LiveProcess 扩展实例失败"));
            return;
        }
        SLReadyBlock ready = ^(NSError *readyError, NSArray *pids, NSArray *uuids) {
            if (finished) return;
            NSNumber *first = pids.firstObject;
            if (readyError || first == nil) {
                complete(0, readyError ?: SLLiveProcessError(@"LiveProcess 进程没有起来"));
                return;
            }
            pid_t pid = (pid_t)first.intValue;
            process.pid = pid;
            [LCLivePlugIn resolvePendingRequests];
            complete(pid, nil);
        };
        ((void (*)(id, SEL, id, BOOL, id, id, id, id, id))objc_msgSend)(
            host, NSSelectorFromString(@"readyPlugIns:synchronously:environment:languages:persona:sandbox:ready:"),
            @[instance], NO, nil, @[@"en"], nil, nil, ready);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (finished) return;
            complete(0, SLLiveProcessError(@"PKHost readyPlugIns 超时"));
        });
    };
    ((void (*)(id, SEL, id, NSUInteger, id))objc_msgSend)(
        host, NSSelectorFromString(@"discoverPlugInsForAttributes:flags:found:"),
        @{@"NSExtensionIdentifier": extensionID}, (NSUInteger)0, discovered);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (discoverResponded || finished) return;
        complete(0, SLLiveProcessError(@"PKHost discoverPlugIns 超时"));
    });
}

- (UIWindow *)guestWindow {
    return self.windowController.view.window;
}

- (void)bringToFront {
    [self.windowController bringToFront];
}

- (void)setMinimized:(BOOL)minimized {
    [self.windowController setMinimized:minimized];
}

/// 窗口已经自己从层级里移除（AppSceneVC 清理完成）后，launcher 只做引用与回调收尾。
- (void)handleWindowExit {
    self.windowController = nil;
    if (self->_pid > 0) {
        pid_t pidToKill = self->_pid;
        self->_pid = 0;
        // 兜底：AppScene 已发 SIGTERM，这里只确保僵尸进程不会挂太久。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (kill(pidToKill, 0) == 0) kill(pidToKill, SIGKILL);
        });
    }
    if (self.onTerminated) {
        void (^callback)(void) = self.onTerminated;
        self.onTerminated = nil;
        callback();
    }
}

- (void)terminate {
    SLDecoratedAppSceneViewController *window = self.windowController;
    if (window) {
        // 上游 closeWindow：有进程走 terminate，没进程直接走清理；窗口移除后
        // onExit → handleWindowExit 统一收尾。这里不能立刻回调 onTerminated，
        // 否则快捷栏图标没了、窗口还留在屏幕上。
        [window closeWindow];
        return;
    }

    // 没有窗口（启动中途失败）或 AppScene 没有触发退出时，兜底杀进程。
    if (self->_pid > 0) {
        pid_t pidToKill = self->_pid;
        self->_pid = 0;
        kill(pidToKill, SIGTERM);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (kill(pidToKill, 0) == 0) kill(pidToKill, SIGKILL);
        });
    }
    if (self.onTerminated) {
        void (^callback)(void) = self.onTerminated;
        self.onTerminated = nil;
        callback();
    }
}

@end
