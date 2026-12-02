#import "LiveProcessLauncher.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <signal.h>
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
/// 全部用 NSClassFromString + objc_msgSend 运行时调用，不直接声明系统私有类，
/// 避免不同 iOS SDK 下的重定义编译错误。

static NSString *const SLLiveProcessExtensionName = @"LiveProcess.appex";

static NSError *SLLiveProcessError(NSString *message) {
    return [NSError errorWithDomain:@"SLLiveProcess"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"unknown"}];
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
    NSLog(@"[SLtool] LiveProcess isAvailable: appex=%d", hasAppex);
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
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(reportedPID, reportedError);
            });
        });
    };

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

    // 先起 XPC 服务，再拉进程：appex 一启动就会连回来要配置
    [LCLivePlugIn startServer];
    LCLivePlugIn *process = [[LCLivePlugIn alloc] initWithUUID:[NSUUID UUID] configuration:configuration];

    __weak typeof(self) weakSelf = self;
    // 主路：PKHost 完整链路（与上游 hook 一致，含 createInstanceWithUUID）。
    [self launchViaPKHostWithAppex:appex
                           process:process
                          finished:^(pid_t pkPID, NSError *pkError) {
        if (pkPID > 0) {
            LiveProcessLauncher *strongSelf = weakSelf;
            if (strongSelf) strongSelf->_pid = pkPID;
            finish(pkPID, nil);
            return;
        }
        // PKHost 走不通才回退 NSExtension；两者都失败时把两边的错误一起报出来。
        NSLog(@"[SLtool] PKHost 路径失败，回退 NSExtension：%@", pkError.localizedDescription);
        [self launchViaNSExtensionWithAppex:appex
                              configuration:configuration
                                    process:process
                                   finished:^(pid_t nsPID, NSError *nsError) {
            if (nsPID > 0) {
                LiveProcessLauncher *strongSelf = weakSelf;
                if (strongSelf) strongSelf->_pid = nsPID;
                finish(nsPID, nil);
                return;
            }
            NSString *pkMsg = pkError.localizedDescription ?: @"未知错误";
            NSString *nsMsg = nsError.localizedDescription ?: @"未知错误";
            NSString *combined = [NSString stringWithFormat:
                @"LiveProcess 启动失败。PKHost：%@；NSExtension：%@", pkMsg, nsMsg];
            NSLog(@"[SLtool] %@", combined);
            finish(0, SLLiveProcessError(combined));
        }];
    }];
}

#pragma mark - 主路：PKHost 完整链路

- (void)launchViaPKHostWithAppex:(NSBundle *)appex
                         process:(LCLivePlugIn *)process
                        finished:(void (^)(pid_t, NSError *))finished {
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

    SLLiveProcessDiscoverBlock discovered = ^(NSSet *plugins, NSError *error) {
        if (error || plugins.count == 0) {
            finished(0, error ?: SLLiveProcessError(@"系统没有发现 LiveProcess.appex"));
            return;
        }
        id plugin = plugins.anyObject;
        // 关键：必须先 createInstanceWithUUID 创建实例，再把实例传给 readyPlugIns。
        // 上游 hook 正是拦截这一步给插件关联 guestBundle；漏掉它则 launchd 以 137 拒绝。
        id instance = ((id (*)(id, SEL, id))objc_msgSend)(
            plugin, NSSelectorFromString(@"createInstanceWithUUID:"), [NSUUID UUID]);
        if (!instance) {
            finished(0, SLLiveProcessError(@"创建 LiveProcess 扩展实例失败"));
            return;
        }
        SLLiveProcessReadyBlock ready = ^(NSError *readyError, NSArray *pids, NSArray *uuids) {
            NSNumber *first = pids.firstObject;
            if (readyError || first == nil) {
                finished(0, readyError ?: SLLiveProcessError(@"LiveProcess 进程没有起来"));
                return;
            }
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
    };
    ((void (*)(id, SEL, id, NSUInteger, id))objc_msgSend)(
        host, NSSelectorFromString(@"discoverPlugInsForAttributes:flags:found:"),
        @{@"NSExtensionIdentifier": extensionID}, (NSUInteger)0, discovered);
}

#pragma mark - 回退：NSExtension

- (void)launchViaNSExtensionWithAppex:(NSBundle *)appex
                        configuration:(NSDictionary *)configuration
                              process:(LCLivePlugIn *)process
                             finished:(void (^)(pid_t, NSError *))finished {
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
    SLLiveProcessCancelBlock cancel = ^(NSUUID *identifier, NSError *error) {
        requestError = error;
        NSLog(@"[SLtool] LiveProcess 请求取消: %@", error.localizedDescription);
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestCancellationBlock:"), cancel);
    SLLiveProcessRequestBlock interrupt = ^(NSUUID *identifier) {
        NSLog(@"[SLtool] LiveProcess 请求中断");
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestInterruptionBlock:"), interrupt);

    id strongExtension = extension;
    SLLiveProcessRequestBlock completion = ^(NSUUID *identifier) {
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
    ((void (*)(id, SEL, id, id))objc_msgSend)(extension,
        NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:"),
        @[item], completion);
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
        @"selected": guest.bundleIdentifier ?: @"",
        @"selectedContainer": dataUUID ?: @"",
        @"hostUrlScheme": @"",
    };
}

@end
