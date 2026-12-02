#import "LiveProcessLauncher.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <signal.h>
#import <sys/types.h>

#import "LivePlugInSupport/LivePlugInServer.h"
#import "LCSharedUtils.h"

/// NSExtension 是 iOS 上的私有类（ExtensionFoundation 内部）。上游 LiveContainer
/// 和 TreeNB 都用这条路拉起 LiveProcess.appex——这是系统标准的扩展拉起方式，
/// launchd 会正确设置 XPCExtensionHostPID，appex 才能连回我们的 XPC 服务取配置。
///
/// 之前用 PlugInKit 私有的 `PKHost readyPlugIns:` 走的是 launch-only 路径：
/// 我们的 appex 声明了 XPCService ServiceType=Application，launchd 认为它只支持
/// application action，PKHost 请求 extension action 时直接以
/// OSLaunchdErrorDomain Code=137 "Service does not support the specified action" 拒绝。
/// 换 NSExtension 后与上游一致，137 消失。
///
/// 全部用 NSClassFromString + performSelector 调用，不声明类/方法：
/// iOS SDK 不同版本对 NSExtension 的可见性不一致（有的公开、有的私有），
/// 写 @interface 会与 SDK 声明冲突导致重定义编译错误。运行时调用零冲突风险。

static NSString *const SLLiveProcessExtensionName = @"LiveProcess.appex";

static NSError *SLLiveProcessError(NSString *message) {
    return [NSError errorWithDomain:@"SLLiveProcess"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"unknown"}];
}

@implementation LiveProcessLauncher {
    pid_t _pid;
}

@synthesize pid = _pid;

+ (BOOL)isAvailable {
    // 只看包里有没有 appex。NSExtension 是系统类，不需要 dlopen 私有框架。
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

- (void)launchGuestAtBundlePath:(NSString *)bundlePath
                  containerPath:(NSString *)containerPath
                     completion:(void (^)(pid_t, NSError * _Nullable))completion {
    void (^finish)(pid_t, NSError *) = ^(pid_t pid, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(pid, error);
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
    NSUUID *uuid = [NSUUID UUID];
    LCLivePlugIn *process = [[LCLivePlugIn alloc] initWithUUID:uuid configuration:configuration];

    // 用系统标准 NSExtension 拉起（与上游 LiveContainer / TreeNB 一致）。
    // 关键：XPCExtensionHostPID 由 launchd 在 NSExtension 拉起时写入，appex 的
    // NSExtensionMain 靠它算出 XPC 服务名连回来——这条路 PKHost 走不通（137）。
    NSString *extensionID = appex.bundleIdentifier;
    if (extensionID.length == 0) {
        finish(0, SLLiveProcessError(@"LiveProcess.appex 缺少 Bundle Identifier"));
        return;
    }
    Class extensionClass = NSClassFromString(@"NSExtension");
    if (!extensionClass) {
        finish(0, SLLiveProcessError(@"系统里找不到 NSExtension（ExtensionFoundation 不可用）"));
        return;
    }
    // +extensionWithIdentifier:error:
    NSError *extensionError = nil;
    id extension = ((id (*)(Class, SEL, NSString *, NSError **))objc_msgSend)(
        extensionClass, NSSelectorFromString(@"extensionWithIdentifier:error:"),
        extensionID, &extensionError);
    if (!extension) {
        finish(0, extensionError ?: SLLiveProcessError(@"系统找不到 LiveProcess 扩展"));
        return;
    }
    // preferredLanguages = @[]（上游必须设置，否则可能继承宿主语言导致 guest 本地化错乱）
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setPreferredLanguages:"), @[]);

    // 同时把配置放进 inputItems.userInfo：appex 的 LiveProcessHandler 会从这里读
    // retrievedAppInfo。XPC 通道是主路径（能传 bookmark 等复杂对象），
    // userInfo 兜底保证即使 XPC 握手慢一拍，appex 也能拿到启动参数。
    // NSExtensionItem 在 iOS 上同样不公开，运行时创建。
    // userInfo 只放 plist 原生类型（NSString/NSData/NSArray/NSDictionary），
    // NSExtension 会做 XPC 序列化，自定义对象会直接抛异常。
    id item = [[NSClassFromString(@"NSExtensionItem") alloc] init];
    NSDictionary *requestInfo = @{
        @"selected": configuration[@"selected"] ?: @"",
        @"selectedContainer": configuration[@"selectedContainer"] ?: @"",
        @"lcHomePath": configuration[@"lcHomePath"] ?: @"",
        @"bookmarks": configuration[@"bookmarks"] ?: @[],
    };
    ((void (*)(id, SEL, id))objc_msgSend)(item, NSSelectorFromString(@"setUserInfo:"), requestInfo);

    __weak typeof(self) weakSelf = self;
    void (^cancelBlock)(NSUUID *, NSError *) = ^(NSUUID *identifier, NSError *error) {
        NSLog(@"[SLtool] LiveProcess 请求取消: %@", error.localizedDescription);
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestCancellationBlock:"), cancelBlock);

    void (^interruptBlock)(NSUUID *) = ^(NSUUID *identifier) {
        NSLog(@"[SLtool] LiveProcess 请求中断");
    };
    ((void (*)(id, SEL, id))objc_msgSend)(extension,
        NSSelectorFromString(@"setRequestInterruptionBlock:"), interruptBlock);

    // -beginExtensionRequestWithInputItems:completion:
    // completion 里必须能读 pid。用 __block 持有 extension，避免被释放。
    id strongExtension = extension;
    void (^completionBlock)(NSUUID *) = ^(NSUUID *identifier) {
        if (!identifier) {
            finish(0, SLLiveProcessError(@"LiveProcess 进程启动失败（未拿到 request identifier）"));
            return;
        }
        pid_t pid = (pid_t)((int (*)(id, SEL, id))objc_msgSend)(
            strongExtension, NSSelectorFromString(@"pidForRequestIdentifier:"), identifier);
        if (pid <= 0) {
            finish(0, SLLiveProcessError(@"LiveProcess 进程没有起来"));
            return;
        }
        // 配对：appex 连上来后按 pid 找到这份配置
        process.pid = pid;
        [LCLivePlugIn resolvePendingRequests];
        LiveProcessLauncher *strongSelf = weakSelf;
        if (strongSelf) strongSelf->_pid = pid;
        finish(pid, nil);
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(extension,
        NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:"),
        @[item], completionBlock);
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
