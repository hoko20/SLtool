#import "LiveProcessLauncher.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import <signal.h>
#import <sys/types.h>

#import "LivePlugInSupport/LivePlugInServer.h"
#import "LCSharedUtils.h"

/// PluginKit 私有接口：只声明，不链接。
/// 类和方法都在运行时由 dlopen 之后的 objc_msgSend 解析，所以主包不链接
/// PlugInKit.framework 也能编译；没有 appex 时这些调用根本不会发生。
typedef void (^SLLiveProcessDiscoverBlock)(NSSet * _Nullable plugins, NSError * _Nullable error);
typedef void (^SLLiveProcessReadyBlock)(NSError * _Nullable error,
                                        NSArray<NSNumber *> * _Nullable pids,
                                        NSArray<NSUUID *> * _Nullable uuids);

@interface SLLiveProcessHostStub : NSObject
+ (instancetype)defaultHost;
- (void)discoverPlugInsForAttributes:(NSDictionary *)attributes
                               flags:(NSUInteger)flags
                               found:(SLLiveProcessDiscoverBlock)found;
- (void)readyPlugIns:(NSArray *)plugins
       synchronously:(BOOL)synchronously
         environment:(NSDictionary * _Nullable)environment
           languages:(NSArray<NSString *> *)languages
             persona:(id _Nullable)persona
             sandbox:(NSString * _Nullable)sandbox
               ready:(SLLiveProcessReadyBlock)ready;
@end

static NSString *const SLLiveProcessExtensionName = @"LiveProcess.appex";
static NSString *const SLLiveProcessBundleID = @"com.hoko20.SLtool.LiveProcess";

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
    // 只看包里有没有 appex。
    // 不把 PKHost 能否拿到作为前置条件：那个类要先 dlopen 私有框架才知道，
    // 在入口处就算一次既慢又容易把菜单项整个藏掉，用户连报错都看不到。
    BOOL hasAppex = [self appexBundle] != nil;
    NSLog(@"[SLtool] LiveProcess isAvailable: appex=%d host=%d",
          hasAppex, [self hostClass] != Nil);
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

+ (Class)hostClass {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // ExtensionFoundation 提供 NSExtension 基础类，PlugInKit 才是 PKHost 所在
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
    Class hostClass = [LiveProcessLauncher hostClass];
    if (!hostClass) {
        finish(0, SLLiveProcessError(@"系统里找不到 PKHost（PlugInKit 私有框架加载失败），这个系统版本不支持该多任务方式"));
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

    id host = [(id)hostClass defaultHost];
    if (!host) {
        finish(0, SLLiveProcessError(@"PluginKit 不可用"));
        return;
    }

    __weak typeof(self) weakSelf = self;
    NSString *extensionID = appex.bundleIdentifier ?: SLLiveProcessBundleID;
    [(SLLiveProcessHostStub *)host discoverPlugInsForAttributes:@{@"NSExtensionIdentifier": extensionID}
                                                          flags:0
                                                          found:^(NSSet *plugins, NSError *error) {
        if (error || plugins.count == 0) {
            finish(0, error ?: SLLiveProcessError(@"系统没有发现 LiveProcess.appex"));
            return;
        }
        // environment 必须传 nil。
        // 只要传了非 nil（哪怕空字典），系统就判定这是"向扩展传递环境变量"，
        // 要求主 App 具备 com.apple.developer.pluginkit.provide-environment，
        // 而我们拿不到这个 entitlement —— 会直接抛
        // "Transmission of environment variables requires ... host entitlement"。
        // 环境变量本就由 appex 自己按 guest 重新设置，不需要在这里传。
        [(SLLiveProcessHostStub *)host readyPlugIns:plugins.allObjects
                                     synchronously:NO
                                       environment:nil
                                         languages:@[@"en"]
                                           persona:nil
                                           sandbox:nil
                                             ready:^(NSError *readyError,
                                                     NSArray<NSNumber *> *pids,
                                                     NSArray<NSUUID *> *uuids) {
            NSNumber *first = pids.firstObject;
            if (readyError || first == nil) {
                finish(0, readyError ?: SLLiveProcessError(@"LiveProcess 进程没有起来"));
                return;
            }
            pid_t pid = (pid_t)first.intValue;
            // 配对：appex 连上来后按 pid 找到这份配置
            process.pid = pid;
            [LCLivePlugIn resolvePendingRequests];
            LiveProcessLauncher *strongSelf = weakSelf;
            if (strongSelf) strongSelf->_pid = pid;
            finish(pid, nil);
        }];
    }];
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

    return @{
        @"bundlePath": bundleURL.path,
        @"containerPath": containerPath,
        @"bookmarks": bookmarks,
        @"guestAppInfo": appInfo,
        @"guestContainerInfo": @{},
        @"appGroupPath": appGroupPath,
        @"parentContainerPath": NSHomeDirectory(),
        @"lcHomePath": NSHomeDirectory(),
    };
}

@end
