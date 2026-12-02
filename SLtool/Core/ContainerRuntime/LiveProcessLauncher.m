#import "LiveProcessLauncher.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <signal.h>
#import <stdarg.h>
#import <sys/stat.h>
#import <sys/types.h>

#import "LivePlugInSupport/LivePlugInServer.h"
#import "LCSharedUtils.h"

/// 拉起 LiveProcess.appex 有两条路，主路是 PlugInKit 的 PKHost 完整链路：
///   discoverPlugInsForAttributes → createInstanceWithUUID → readyPlugIns
/// 上游 LiveContainer 的 `NSExtension+GuestHooks.m` 里 hook 的正是这条链：
/// discover 之后必须先 createInstanceWithUUID 创建实例，再把**实例**传给
/// readyPlugIns。SLtool 早期版本漏了这一步，直接把 discover 返回的 plugin
/// 塞进 readyPlugIns，launchd 于是以
/// OSLaunchdErrorDomain Code=137 "Service does not support the specified action"
/// 拒绝启动——这才是 137 的真正原因，而不是 XPCService ServiceType 的问题。
///
/// 回退路是 NSExtension 的 beginExtensionRequestWithInputItems。它在部分系统上
/// completion 只拿到 nil identifier（系统静默拒绝），此时把 cancellationBlock
/// 里的 launchd 错误透传出来，避免只显示"未拿到 request identifier"这种没有
/// 任何定位价值的话。
///
/// 0.6.108：两条路都可能**根本不回调**（系统把请求吞掉、appex 起来后连不回
/// bootstrap 服务）。之前没有任何超时，用户点了「在新窗口打开」之后既没有
/// 进程、也没有报错，表现为"完全没反应"。现在每个阶段都有独立 deadline，
/// 并把每一阶段的进展写进 Caches 里的追踪文件，失败时错误文案直接带上阶段。
///
/// 全部用 NSClassFromString + objc_msgSend 运行时调用，不直接声明系统私有类，
/// 避免不同 iOS SDK 下的重定义编译错误。

static NSString *const SLLiveProcessExtensionName = @"LiveProcess.appex";

/// PKHost discover 的回调解构很快（本地插件枚举），5 秒还没回来就是系统没受理。
static const NSTimeInterval SLPKDiscoverTimeout = 5.0;
/// readyPlugIns 要等 launchd 真正 fork 出 appex，给 10 秒。
static const NSTimeInterval SLPKReadyTimeout = 10.0;
/// NSExtension 回退同样要等 launchd，给 10 秒。
static const NSTimeInterval SLNSExtensionTimeout = 10.0;

static NSError *SLLiveProcessError(NSString *message) {
    return [NSError errorWithDomain:@"SLLiveProcess"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"unknown"}];
}

/// 多任务启动追踪：和容器启动的 sl-boot-trace.log 分开，避免互相覆盖。
/// 写在宿主 Caches，不随 App Group 走，多任务失败后能直接从「设置 → 运行日志」
/// 或文件 App 取出来看每个阶段到底走到哪一步。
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

typedef void (^SLLiveProcessDiscoverBlock)(NSSet *plugins, NSError *error);
typedef void (^SLLiveProcessReadyBlock)(NSError *error, NSArray *pids, NSArray *uuids);
typedef void (^SLLiveProcessRequestBlock)(NSUUID *identifier);
typedef void (^SLLiveProcessCancelBlock)(NSUUID *identifier, NSError *error);

@implementation LiveProcessLauncher {
    pid_t _pid;
}

@synthesize pid = _pid;

+ (BOOL)isAvailable {
    // 只看包里有没有 appex。两个拉起路径用的都是系统类，不需要 dlopen 私有框架。
    BOOL hasAppex = [self appexBundle] != nil;
    SLMultiTaskTrace(@"isAvailable: appex=%d group=%@", hasAppex,
                     [LCSharedUtils appGroupID] ?: @"-");
    return hasAppex;
}

/// 包里真实的 appex bundle；没有就是 nil（默认构建就是这种）
+ (NSBundle *)appexBundle {
    NSString *plugIns = NSBundle.mainBundle.builtInPlugInsPath;
    if (plugIns.length == 0) return nil;
    NSString *path = [plugIns stringByAppendingPathComponent:SLLiveProcessExtensionName];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
    return [NSBundle bundleWithPath:path];
}

/// PlugInKit 私有的 PKHost。类和方法都在运行时解析，主包不链接 PlugInKit.framework。
+ (Class)pkHostClass {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation",
               RTLD_LAZY | RTLD_GLOBAL);
        dlopen("/System/Library/PrivateFrameworks/PlugInKit.framework/PlugInKit",
               RTLD_LAZY | RTLD_GLOBAL);
        cls = NSClassFromString(@"PKHost");
    });
    return cls;
}

- (void)launchGuestAtBundlePath:(NSString *)bundlePath
                  containerPath:(NSString *)containerPath
                     completion:(void (^)(pid_t, NSError * _Nullable))completion {
    // 两条路径都可能异步回调，用 once 保证只对外回报一次；先固化本次的值，
    // 避免后续回调改写 __block 变量污染这次结果。
    __block dispatch_once_t finishOnce = 0;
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
    NSDictionary *configuration = [self configurationForGuest:guest containerPath:containerPath];
    if (!configuration) {
        finish(0, SLLiveProcessError(@"无法为 guest 建立安全作用域书签"));
        return;
    }

    // 每次启动前清掉上一次的“guest 界面已出现”标记。launchd 返回 PID 不代表 guest
    // 真的跑起来了：扩展连不回 XPC 时会空转，宿主不能只看 PID 就报成功。
    NSString *marker = [self readyMarkerPathForContainer:containerPath];
    [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];

    // 先起 XPC 服务，再拉进程：appex 一启动就会连回来要配置
    [LCLivePlugIn startServer];
    NSError *serverError = [LCLivePlugIn startupError];
    if (serverError) {
        // 没有 App Group 时 XPC 服务注册不上，PKHost 即使返回 PID 也一定连不回来。
        SLMultiTaskTrace(@"XPC 服务注册失败：%@", serverError.localizedDescription);
    }
    LCLivePlugIn *process = [[LCLivePlugIn alloc] initWithUUID:[NSUUID UUID] configuration:configuration];

    __weak typeof(self) weakSelf = self;
    __block NSError *pkFailure = nil;

    void (^tryNSExtension)(NSError *) = ^(NSError *pkError) {
        pkFailure = pkError;
        SLMultiTaskTrace(@"回退 NSExtension：%@", pkError.localizedDescription ?: @"-");
        [self launchViaNSExtensionWithAppex:appex
                              configuration:configuration
                                containerPath:containerPath
                                    process:process
                                   finished:^(pid_t nsPID, NSError *nsError) {
            if (nsPID > 0) {
                [self waitForGuestReadyAtContainer:containerPath pid:nsPID completion:^(BOOL ready) {
                    if (ready) {
                        LiveProcessLauncher *strongSelf = weakSelf;
                        if (strongSelf) strongSelf->_pid = nsPID;
                        finish(nsPID, nil);
                    } else {
                        kill(nsPID, SIGKILL);
                        NSString *pkMsg = pkFailure.localizedDescription ?: @"未尝试";
                        NSString *nsMsg = nsError.localizedDescription ?: @"无";
                        NSString *combined = [NSString stringWithFormat:
                            @"LiveProcess 进程起来了（PID %d），但没有 guest 接管，已结束该进程。"
                            @"\n这通常说明扩展没有连回宿主：当前签名缺少 App Group，"
                            @"或扩展被系统以其他方式拦住。"
                            @"\nPKHost：%@\nNSExtension：%@", nsPID, pkMsg, nsMsg];
                        SLMultiTaskTrace(@"%@", combined);
                        finish(0, SLLiveProcessError(combined));
                    }
                }];
                return;
            }
            NSString *pkMsg = pkFailure.localizedDescription ?: @"未知错误";
            NSString *nsMsg = nsError.localizedDescription ?: @"未知错误";
            NSString *combined = [NSString stringWithFormat:
                @"LiveProcess 启动失败（已等待两条启动链路）。"
                @"\nPKHost：%@"
                @"\nNSExtension：%@", pkMsg, nsMsg];
            SLMultiTaskTrace(@"两条路都失败：%@", combined);
            finish(0, SLLiveProcessError(combined));
        }];
    };

    if (serverError) {
        // 明确知道 XPC 起不来，别浪费 15 秒等 PKHost 的超时
        tryNSExtension(serverError);
        return;
    }

    // 主路：PKHost 完整链路（与上游 hook 一致，含 createInstanceWithUUID）。
    [self launchViaPKHostWithAppex:appex
                           process:process
                     containerPath:containerPath
                          finished:^(pid_t pkPID, NSError *pkError) {
        if (pkPID > 0) {
            [self waitForGuestReadyAtContainer:containerPath pid:pkPID completion:^(BOOL ready) {
                if (ready) {
                    LiveProcessLauncher *strongSelf = weakSelf;
                    if (strongSelf) strongSelf->_pid = pkPID;
                    finish(pkPID, nil);
                } else {
                    // PKHost 只把进程拉起来、guest 没接管：杀掉后让 NSExtension
                    // 用 inputItems 再试一次（那条路会把配置随上下文送进去）。
                    kill(pkPID, SIGKILL);
                    tryNSExtension(SLLiveProcessError(
                        @"PKHost 已拉起进程，但 guest 没有接管（扩展未连回宿主）"));
                }
            }];
            return;
        }
        tryNSExtension(pkError);
    }];
}

#pragma mark - guest 接管确认

- (NSString *)readyMarkerPathForContainer:(NSString *)containerPath {
    return [containerPath stringByAppendingPathComponent:@"Library/Caches/sl-liveprocess-ui"];
}

/// 轮询 guest 写下的接管标记。进程还活着但迟迟不写标记，说明它只是挂在那里，
/// 不能再向用户报“已在新窗口启动”。最多等 10 秒（66 × 150ms）。
- (void)waitForGuestReadyAtContainer:(NSString *)containerPath
                                 pid:(pid_t)pid
                          completion:(void (^)(BOOL))completion {
    NSString *marker = [self readyMarkerPathForContainer:containerPath];
    __block NSInteger attempts = 0;
    __block void (^poll)(void);
    poll = ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:marker]) {
            SLMultiTaskTrace(@"guest 接管标记出现 pid=%d", pid);
            completion(YES);
            return;
        }
        if (kill(pid, 0) != 0) {
            SLMultiTaskTrace(@"guest 进程已退出 pid=%d", pid);
            completion(NO);
            return;
        }
        attempts += 1;
        if (attempts >= 66) {
            SLMultiTaskTrace(@"等待 guest 接管超时 pid=%d", pid);
            completion(NO);
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), poll);
    };
    poll();
}

#pragma mark - 主路：PKHost 完整链路

- (void)launchViaPKHostWithAppex:(NSBundle *)appex
                         process:(LCLivePlugIn *)process
                   containerPath:(NSString *)containerPath
                        finished:(void (^)(pid_t, NSError *))finished {
    (void)containerPath;
    Class hostClass = [LiveProcessLauncher pkHostClass];
    if (!hostClass) {
        finished(0, SLLiveProcessError(@"系统里找不到 PKHost（PlugInKit 加载失败）"));
        return;
    }
    id host = ((id (*)(Class, SEL))objc_msgSend)(hostClass, NSSelectorFromString(@"defaultHost"));
    if (!host) {
        finished(0, SLLiveProcessError(@"PluginKit 不可用"));
        return;
    }
    NSString *extensionID = appex.bundleIdentifier;
    if (extensionID.length == 0) {
        finished(0, SLLiveProcessError(@"LiveProcess.appex 缺少 Bundle Identifier"));
        return;
    }

    // 每个阶段用一个 __block 门闩，超时先到就代表这一阶段失败；
    // 晚到的系统回调会被门闩挡住，不会污染回退链路的结果。
    __block BOOL pkDone = NO;
    __block BOOL discoverResponded = NO;
    void (^failPK)(NSString *) = ^(NSString *message) {
        if (pkDone) return;
        pkDone = YES;
        finished(0, SLLiveProcessError(message));
    };

    SLLiveProcessDiscoverBlock discovered = ^(NSSet *plugins, NSError *error) {
        if (pkDone || discoverResponded) return;
        discoverResponded = YES;
        if (error || plugins.count == 0) {
            failPK(error.localizedDescription ?: @"系统没有发现 LiveProcess.appex");
            return;
        }
        id plugin = plugins.anyObject;
        // 关键：必须先 createInstanceWithUUID 创建实例，再把实例传给 readyPlugIns。
        // 上游 hook 正是拦截这一步给插件关联 guestBundle；漏掉它则 launchd 以 137 拒绝。
        id instance = ((id (*)(id, SEL, id))objc_msgSend)(
            plugin, NSSelectorFromString(@"createInstanceWithUUID:"), [NSUUID UUID]);
        if (!instance) {
            failPK(@"创建 LiveProcess 扩展实例失败");
            return;
        }
        SLMultiTaskTrace(@"PKHost discover 完成，createInstance 成功，等待 readyPlugIns");
        SLLiveProcessReadyBlock ready = ^(NSError *readyError, NSArray *pids, NSArray *uuids) {
            if (pkDone) return;
            NSNumber *first = pids.firstObject;
            if (readyError || first == nil) {
                failPK(readyError.localizedDescription ?: @"LiveProcess 进程没有起来");
                return;
            }
            pkDone = YES;
            pid_t pid = (pid_t)first.intValue;
            process.pid = pid;
            [LCLivePlugIn resolvePendingRequests];
            finished(pid, nil);
        };
        // environment 必须传 nil：只要传非 nil（哪怕空字典），系统就要求宿主具备
        // com.apple.developer.pluginkit.provide-environment，这个 entitlement 我们拿不到。
        ((void (*)(id, SEL, id, BOOL, id, id, id, id, id))objc_msgSend)(
            host, NSSelectorFromString(@"readyPlugIns:synchronously:environment:languages:persona:sandbox:ready:"),
            @[instance], NO, nil, @[@"en"], nil, nil, ready);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SLPKReadyTimeout * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (pkDone) return;
            failPK([NSString stringWithFormat:@"PKHost readyPlugIns 超时（%.0f 秒未返回 PID）",
                    SLPKReadyTimeout]);
        });
    };

    ((void (*)(id, SEL, id, NSUInteger, id))objc_msgSend)(
        host, NSSelectorFromString(@"discoverPlugInsForAttributes:flags:found:"),
        @{@"NSExtensionIdentifier": extensionID}, (NSUInteger)0, discovered);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SLPKDiscoverTimeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (discoverResponded) return;
        failPK([NSString stringWithFormat:@"PKHost discoverPlugIns 超时（%.0f 秒未回调）",
                SLPKDiscoverTimeout]);
    });
}

#pragma mark - 回退：NSExtension

- (void)launchViaNSExtensionWithAppex:(NSBundle *)appex
                        configuration:(NSDictionary *)configuration
                          containerPath:(NSString *)containerPath
                              process:(LCLivePlugIn *)process
                             finished:(void (^)(pid_t, NSError *))finished {
    (void)containerPath;
    NSString *extensionID = appex.bundleIdentifier;
    if (extensionID.length == 0) {
        finished(0, SLLiveProcessError(@"LiveProcess.appex 缺少 Bundle Identifier"));
        return;
    }
    Class extensionClass = NSClassFromString(@"NSExtension");
    if (!extensionClass) {
        finished(0, SLLiveProcessError(@"系统里找不到 NSExtension（ExtensionFoundation 不可用）"));
        return;
    }
    NSError *extensionError = nil;
    id extension = ((id (*)(Class, SEL, NSString *, NSError **))objc_msgSend)(
        extensionClass, NSSelectorFromString(@"extensionWithIdentifier:error:"),
        extensionID, &extensionError);
    if (!extension) {
        finished(0, extensionError ?: SLLiveProcessError(@"系统找不到 LiveProcess 扩展"));
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setPreferredLanguages:"), @[]);

    // userInfo 只放 plist 原生类型：NSExtension 会做 XPC 序列化，自定义对象会抛异常。
    // 这些键是 appex 的 LiveProcessMain 从 context.inputItems.userInfo 里读的启动参数，
    // 必须和 XPC 主通道那份 configuration 一致。
    id item = [[NSClassFromString(@"NSExtensionItem") alloc] init];
    NSDictionary *requestInfo = @{
        @"selected": configuration[@"selected"] ?: @"",
        @"selectedContainer": configuration[@"selectedContainer"] ?: @"",
        @"lcHomePath": configuration[@"lcHomePath"] ?: @"",
        @"bookmarks": configuration[@"bookmarks"] ?: @[],
    };
    ((void (*)(id, SEL, id))objc_msgSend)(item, NSSelectorFromString(@"setUserInfo:"), requestInfo);

    // completion 拿到 nil identifier 时的真正原因在这个 error 里（launchd 拒绝启动的
    // 具体描述）。之前只 NSLog 到系统日志，UI 上永远只显示"未拿到 request identifier"。
    __block NSError *requestError = nil;
    __block BOOL requestSettled = NO;
    SLLiveProcessCancelBlock cancel = ^(NSUUID *identifier, NSError *error) {
        requestError = error;
        SLMultiTaskTrace(@"NSExtension 请求取消：%@", error.localizedDescription ?: @"-");
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestCancellationBlock:"), cancel);
    SLLiveProcessRequestBlock interrupt = ^(NSUUID *identifier) {
        SLMultiTaskTrace(@"NSExtension 请求中断");
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestInterruptionBlock:"), interrupt);

    id strongExtension = extension;
    SLLiveProcessRequestBlock completion = ^(NSUUID *identifier) {
        if (requestSettled) return;
        requestSettled = YES;
        if (!identifier) {
            NSString *reason = requestError.localizedDescription;
            NSString *message = reason.length > 0
                ? [NSString stringWithFormat:@"LiveProcess 启动被系统拒绝：%@", reason]
                : @"LiveProcess 启动被系统静默拒绝（未拿到 request identifier）";
            finished(0, SLLiveProcessError(message));
            return;
        }
        pid_t pid = (pid_t)((int (*)(id, SEL, id))objc_msgSend)(
            strongExtension, NSSelectorFromString(@"pidForRequestIdentifier:"), identifier);
        if (pid <= 0) {
            finished(0, SLLiveProcessError(@"LiveProcess 进程没有起来"));
            return;
        }
        process.pid = pid;
        [LCLivePlugIn resolvePendingRequests];
        finished(pid, nil);
    };

    SLMultiTaskTrace(@"NSExtension 发出 beginExtensionRequest");
    ((void (*)(id, SEL, id, id))objc_msgSend)(extension,
        NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:"),
        @[item], completion);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SLNSExtensionTimeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (requestSettled) return;
        requestSettled = YES;
        NSString *reason = requestError.localizedDescription;
        NSString *message = reason.length > 0
            ? [NSString stringWithFormat:@"LiveProcess 启动超时（%.0f 秒）：系统最后返回 %@",
               SLNSExtensionTimeout, reason]
            : [NSString stringWithFormat:@"LiveProcess 启动超时（%.0f 秒内系统没有给出请求标识）",
               SLNSExtensionTimeout];
        finished(0, SLLiveProcessError(message));
    });
}

- (void)terminate {
    if (_pid > 0) {
        kill(_pid, SIGKILL);
        _pid = 0;
    }
}

// MARK: - 配置

/// 与 LC 的 prepareGuestPlugInConfig 字段保持一致：
/// LCRunGuestExtension 只认这几个键。
- (NSDictionary *)configurationForGuest:(NSBundle *)guest containerPath:(NSString *)containerPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *bundleURL = guest.bundleURL;
    NSURL *containerURL = [NSURL fileURLWithPath:containerPath isDirectory:YES];
    [fm createDirectoryAtURL:containerURL withIntermediateDirectories:YES attributes:nil error:nil];

    // 跨进程访问沙盒外路径只能靠 security-scoped bookmark
    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    for (NSURL *url in @[bundleURL, containerURL]) {
        // 1 << 11 是 LC 用的那个私有 flag（security-scoped、只读），
        // 公开枚举里没有对应项，这里按原始值传。
        NSData *bookmark = [url bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)(1 << 11)
                         includingResourceValuesForKeys:nil
                                          relativeToURL:nil
                                                  error:nil];
        if (bookmark) [bookmarks addObject:bookmark];
    }
    if (bookmarks.count != 2) return nil;

    NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfURL:
                             [bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};

    // 与普通启动保持同一个「副本键」：容器目录名（folder），不是 bundle id。
    // LiveProcess 的降级路径（NSExtension -> LiveProcessMain -> LiveContainerMain）
    // 会用 selected 去 ~/Documents/Applications/<selected> 找应用包；
    // 同一 bundle id 有两份副本时，用 bundle id 会永远进到同一个包。
    NSString *selectedKey = bundleURL.URLByDeletingLastPathComponent.lastPathComponent;
    if (selectedKey.length == 0) selectedKey = guest.bundleIdentifier ?: @"";

    // 降级路径需要这条符号链接。普通启动由 prepareGuestAtPath 建，
    // 但用户可能一导入就直接点「在新窗口打开」，那时还没走过普通启动。
    NSString *applications = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Applications"];
    [fm createDirectoryAtPath:applications withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *linkPath = [applications stringByAppendingPathComponent:selectedKey];
    struct stat linkStat;
    if (lstat(linkPath.fileSystemRepresentation, &linkStat) == 0) {
        [fm removeItemAtPath:linkPath error:nil];
    }
    [fm createSymbolicLinkAtPath:linkPath withDestinationPath:bundleURL.path error:nil];

    // 从自己的 entitlements 读**签名后真实生效**的 group。
    // 写死 group.com.hoko20.SLtool 在换了团队/账号后会直接失配，
    // 而免费账号的真实值一定是 group.<TeamID>.xxx。
    NSString *appGroupPath = @"";
    NSString *group = [LCSharedUtils appGroupID];
    if (group.length > 0) {
        NSURL *groupURL = [fm containerURLForSecurityApplicationGroupIdentifier:group];
        if (groupURL) appGroupPath = groupURL.path;
    }

    // 两套键都带上：
    //  · bundlePath/containerPath/guestAppInfo/... → XPC 主通道（LCRunGuestExtension 读）
    //  · selected/selectedContainer/hostUrlScheme → extensionContext.inputItems.userInfo 兜底
    //    （LiveProcessHandler.beginRequestWithExtensionContext 读）
    NSString *dataUUID = appInfo[@"LCDataUUID"] ?: containerURL.lastPathComponent;
    return @{
        @"bundlePath": bundleURL.path,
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
    };
}

@end
