#import "SLContainerRuntime.h"
#import "SLCodeSignature.h"
#import "SLGuestJournal.h"
#import "LCSharedUtils.h"
#import "LCMachOUtils.h"
#import "utils.h"
#include <crt_externs.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <signal.h>
#include <unistd.h>
#include <math.h>
#include <stdlib.h>
#import <objc/message.h>

/// LCBootstrap.m 里实现，用于把 NSBundle.mainBundle / CFBundleGetMainBundle 换回宿主
extern void overwriteMainNSBundle(NSBundle *newBundle);
extern void overwriteMainCFBundle(void);
/// Tweaks/NSUserDefaults.m：把 preferences 域从 guest 换回宿主
extern void NUDGuestHooksRestore(NSString *hostAppId);

static NSString *const SLContainerGroupID = @"group.com.hoko20.SLtool";
static NSString *const SLContainerErrorDomain = @"SLContainer";
static NSString *const SLCertificatePasswordKey = @"LCCertificatePassword";
static NSString *const SLGuestLaunchFailedKey = @"slGuestLaunchFailed";
/// 重启进入 guest 失败（系统拒绝打开宿主）时发给界面的通知
NSString *const SLGuestRestartDidFailNotification = @"SLGuestRestartDidFail";

// LCBootstrap.m 里的进程级全局：宿主自行拉起 guest 前要先把它们初始化，
// 否则 launchToGuestAppWithClassicMode 读 lcMainBundle 会拿到 nil。
extern NSUserDefaults *lcUserDefaults;
extern NSBundle *lcMainBundle;
extern NSString *lcAppUrlScheme;
extern NSString *lcGuestAppId;
extern int LiveContainerMain(int argc, char *argv[]);
/// LCBootstrap.m 里把 dyld 缓存的 executable path 改回指定值
extern void overwriteExecPath(const char *newExecPath);

#pragma mark - 宿主身份

/// 进程刚起来时的宿主身份。一旦进过 guest，NSBundle.mainBundle / HOME / defaults 域
/// 全都会被换成 guest 的，所以必须在 constructor 的第一行把它们记下来。
/// 之前"第二次点运行打开了桌面里同 bundle id 的 App"就是因为重启时读的是
/// 已经被污染成 guest 的 mainBundle。
static NSBundle *slHostBundle = nil;
static NSString *slHostBundleID = nil;
static NSString *slHostExecPath = nil;
static NSString *slHostHome = nil;

static NSString *SLPathInHostHome(NSString *relative) {
    NSString *home = slHostHome.length > 0 ? slHostHome : NSHomeDirectory();
    return [home stringByAppendingPathComponent:relative];
}

static NSString *SLHostIdentityPath(void) {
    return SLPathInHostHome(@"Documents/SLHostIdentity.plist");
}

static NSString *SLGuestIntentPath(void) {
    return SLPathInHostHome(@"Documents/SLGuestIntent.plist");
}

static void SLCaptureHostIdentity(void) {
    slHostBundle = [NSBundle mainBundle];
    slHostBundleID = slHostBundle.bundleIdentifier;
    slHostExecPath = slHostBundle.executablePath;
    slHostHome = NSHomeDirectory();

    if (slHostBundleID.length > 0 && slHostExecPath.length > 0) {
        NSDictionary *info = @{ @"bundleID": slHostBundleID,
                                @"execPath": slHostExecPath,
                                @"home": slHostHome ?: @"" };
        [info writeToFile:SLHostIdentityPath() atomically:YES];
    }
}

/// 取宿主 bundle id。内存里的那份丢了（例如进程已被 guest 污染过）就回落到上次落盘的身份，
/// 绝不使用 NSBundle.mainBundle —— 那可能是 guest。
static NSString *SLHostBundleIDResolved(void) {
    if (slHostBundleID.length > 0) return slHostBundleID;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:SLHostIdentityPath()];
    NSString *stored = info[@"bundleID"];
    if (stored.length > 0) return stored;
    return [NSBundle mainBundle].bundleIdentifier;
}

static void SLRestoreHostEnvironment(void) {
    // 顺序不能反：先换 NSBundle.mainBundle，再让 CFBundleGetMainBundle 跟着它走
    if (slHostBundle) {
        overwriteMainNSBundle(slHostBundle);
        overwriteMainCFBundle();
    }
    if (slHostExecPath.length > 0) {
        char *path = strdup(slHostExecPath.fileSystemRepresentation);
        if (path) {
            // dyld 会直接引用这个指针，不能 free
            *_CFGetProcessPath() = path;
            overwriteExecPath(path);
        }
    }
    NSString *execName = slHostBundle.infoDictionary[@"CFBundleExecutable"];
    if (execName.length > 0) {
        NSProcessInfo.processInfo.processName = execName;
        *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    }
    lcMainBundle = slHostBundle;
    lcGuestAppId = nil;
    NUDGuestHooksRestore(SLHostBundleIDResolved());
}

#pragma mark - 启动意图（跨 SIGKILL 持久化）

/// defaults 在 SIGKILL 前不一定落盘（这也是证书密码要额外写文件的原因），
/// 所以"这次是用户主动点的运行"除了 defaults 之外再落一份文件。
static void SLWriteGuestIntent(NSString *bundleID, NSString *uuid) {
    NSDictionary *intent = @{ @"bundleID": bundleID ?: @"",
                              @"uuid": uuid ?: @"",
                              @"at": @([[NSDate date] timeIntervalSince1970]) };
    [intent writeToFile:SLGuestIntentPath() atomically:YES];
}

static NSDictionary *_Nullable SLReadGuestIntent(void) {
    NSDictionary *intent = [NSDictionary dictionaryWithContentsOfFile:SLGuestIntentPath()];
    if (!intent) return nil;
    NSTimeInterval at = [intent[@"at"] doubleValue];
    // 超过 90 秒的意图视为残留：系统兜底重拉进程时不该被它带进 guest
    if (fabs([[NSDate date] timeIntervalSince1970] - at) > 90) return nil;
    return intent;
}

static void SLClearGuestIntent(void) {
    [[NSFileManager defaultManager] removeItemAtPath:SLGuestIntentPath() error:nil];
}

#pragma mark - 重启进入 guest

typedef void (^SLOpenAppCompletion)(BOOL success, NSError *error);

/// 调 SpringBoard 打开指定 bundle id。
/// 返回 NO 表示私有接口不可用（此时调用方要回退），YES 只代表请求已发出。
static BOOL SLOpenApplication(NSString *bundleID, SLOpenAppCompletion completion) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass || bundleID.length == 0) return NO;

    SEL workspaceSelector = NSSelectorFromString(@"defaultWorkspace");
    IMP workspaceIMP = [workspaceClass methodForSelector:workspaceSelector];
    if (!workspaceIMP) return NO;
    id workspace = ((id (*)(id, SEL))workspaceIMP)((id)workspaceClass, workspaceSelector);
    if (!workspace) return NO;

    SEL selector = NSSelectorFromString(@"openApplicationWithBundleIdentifier:configuration:completionHandler:");
    if ([workspace respondsToSelector:selector]) {
        IMP imp = [workspace methodForSelector:selector];
        if (imp) {
            ((void (*)(id, SEL, NSString *, id, SLOpenAppCompletion))imp)(workspace, selector,
                                                                        bundleID, nil, completion);
            return YES;
        }
    }

    // 老系统只有同步版本：返回 YES 就等价于 success
    SEL legacy = NSSelectorFromString(@"openApplicationWithBundleID:");
    if ([workspace respondsToSelector:legacy]) {
        IMP imp = [workspace methodForSelector:legacy];
        if (imp) {
            BOOL ok = ((BOOL (*)(id, SEL, NSString *))imp)(workspace, legacy, bundleID);
            if (completion) completion(ok, nil);
            return YES;
        }
    }
    return NO;
}

static void SLReportRestartFailure(NSError *error) {
    NSString *reason = error.localizedDescription.length > 0 ? error.localizedDescription : @"系统未接受打开请求";
    NSString *message = [NSString stringWithFormat:
                         @"无法重启进入容器：系统拒绝打开 SLtool 本体（%@）。"
                         @"\n请回到桌面手动重新打开 SLtool，再点一次「运行」。", reason];
    NSLog(@"[SL] 重启进入 guest 失败：%@", reason);

    // mainBundle / defaults 域都只能在主线程上改，回调线程不确定，统一丢回主线程
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [defaults setObject:message forKey:@"error"];
        [defaults setBool:YES forKey:SLGuestLaunchFailedKey];
        [defaults removeObjectForKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults synchronize];
        if (lcUserDefaults) {
            [lcUserDefaults setObject:message forKey:@"error"];
            [lcUserDefaults synchronize];
        }
        SLClearGuestIntent();
        SLRestoreHostEnvironment();
        [[NSNotificationCenter defaultCenter] postNotificationName:SLGuestRestartDidFailNotification
                                                            object:nil];
    });
}

static NSError *SLError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:SLContainerErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// guest 主程序的签名实况。失败时贴进错误里，一眼能看出是页哈希不符、签名被截断，
/// 还是根本没有 CMS 证书链（没有 CMS 内核必判无效）。
static NSString *SLLastGuestSignatureDiagnostics(void) {
    NSString *execPath = [NSUserDefaults.standardUserDefaults stringForKey:@"slLastGuestExec"];
    if (execPath.length == 0 && lcUserDefaults) {
        execPath = [lcUserDefaults stringForKey:@"slLastGuestExec"];
    }
    if (execPath.length == 0) return @"";
    NSDictionary *s = [SLCodeSignature summaryOfExecutable:execPath];
    if (s.count == 0) return @"";

    // 身份是否一致 + 用的是哪条加载路径：这两个值决定了 dlopen 阶段会不会被杀，
    // 报告里必须带出来，否则只能猜。
    NSString *flagPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SLContainerIdentityMatched"];
    NSString *flag = [NSString stringWithContentsOfFile:flagPath encoding:NSUTF8StringEncoding error:nil];
    NSString *identity = [flag boolValue] ? @"1" : @"0";
    // journal 里最后一条 dlopen/* 阶段就是这次实际走的策略，失败报告已经带了，这里不重复
    return [NSString stringWithFormat:
            @"\n\n[签名诊断] id=%@ team=%@ identity=%@ pages=%@ blob=%@ declared=%@ cms=%@ datasizeOK=%@ inFile=%@",
            s[@"identifier"] ?: @"-", s[@"teamID"] ?: @"-", identity, s[@"pages"] ?: @"-",
            s[@"signatureBlobLength"] ?: @"-", s[@"signatureSize"] ?: @"-",
            s[@"cmsBytes"] ?: @"-", s[@"datasizeOK"] ?: @"-", s[@"inFile"] ?: @"-"];
}

/// 进程加载期接管：只有在 defaults 里留下 selected 标记（说明是「运行容器应用」触发的重启）
/// 时才把整个进程交给 LiveContainer。没有标记就什么都不做，SwiftUI 正常启动。
/// 优先级 101 保证它早于任何 +load / constructor hook 执行。
__attribute__((constructor(101)))
static void SLGuestStartupHook(void) {
    // 第一件事：记住"我是谁"。之后的 guest 化会把 mainBundle / HOME / defaults 域全换掉，
    // 而且 guest 失败返回宿主时这些东西不会自己变回来 —— 重启时如果还读 mainBundle，
    // 拿到的就是 guest 的 bundle id，SpringBoard 会把桌面上同 ID 的那个 App 打开。
    SLCaptureHostIdentity();

    NSUserDefaults *bootDefaults = NSUserDefaults.standardUserDefaults;

    // 解析上一次的启动日记（必须在改 HOME 之前，日记写在宿主自己的 Caches 里）。
    // 它会顺手装上信号/异常处理器，让"闪退"变成下次能看到的死因报告。
    slGuestJournalBegin(slHostHome.length > 0 ? slHostHome : NSHomeDirectory());

    NSString *selected = [bootDefaults stringForKey:@"selected"];
    if (selected.length == 0) {
        SLClearGuestIntent();
        return;
    }

    // userIntent 标记只有「用户在 APP 页点了运行」那一刻才写。
    // 系统被 SIGKILL 后自动重拉进程时这个标记已经不存在了 —— 这时如果还往 guest 里进，
    // guest 一崩就再崩、再拉，用户看到的就是"点一次运行、闪退一整片"。
    // defaults 在 SIGKILL 前不一定落盘，所以再读一份文件兜底。
    BOOL userIntent = [bootDefaults boolForKey:@"slGuestIntent"];
    NSDictionary *intent = SLReadGuestIntent();
    if (!userIntent && intent && [intent[@"bundleID"] isEqualToString:selected]) {
        userIntent = YES;
    }
    [bootDefaults removeObjectForKey:@"slGuestIntent"];
    [bootDefaults synchronize];

    if (!userIntent || slGuestJournalShouldBlockLaunch()) {
        [bootDefaults removeObjectForKey:@"selected"];
        [bootDefaults removeObjectForKey:@"selectedContainer"];
        [bootDefaults synchronize];
        SLClearGuestIntent();
        // 记成"正常结束"：这次是我们主动放弃的，不应该在下次启动时再算一次失败
        slGuestJournalAbort();
        return;
    }

    // 意图只用一次：进 guest 之后无论成败都不该再用它自动重进
    SLClearGuestIntent();

    // invokeAppMain 会把 HOME / TMPDIR / CFFIXED_USER_HOME 全部改成 guest 的数据容器，
    // 并把 NSBundle.mainBundle 换成 guest 的。guest 正常跑起来这些改动不用管（进程就是它），
    // 但 guest **启动失败**时 LiveContainerMain 会返回，宿主 SwiftUI 接着在同一个进程里跑。
    // 这里先把环境快照下来，失败后原样恢复。
    const char *savedHome = getenv("HOME") ? strdup(getenv("HOME")) : NULL;
    const char *savedTmp = getenv("TMPDIR") ? strdup(getenv("TMPDIR")) : NULL;
    const char *savedCFFixed = getenv("CFFIXED_USER_HOME") ? strdup(getenv("CFFIXED_USER_HOME")) : NULL;
    const char *savedLCHome = getenv("LC_HOME_PATH") ? strdup(getenv("LC_HOME_PATH")) : NULL;
    const char *savedLPTmp = getenv("LP_HOME_PATH") ? strdup(getenv("LP_HOME_PATH")) : NULL;

    slGuestJournalMarkStage("boot");
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    int result = LiveContainerMain(argc, argv);
    // 能走到这里说明 LiveContainerMain 返回了（guest 没接管进程）：软失败，不算崩溃循环
    slGuestJournalFinish(result);

    if (savedHome)      setenv("HOME", savedHome, 1);
    if (savedTmp)       setenv("TMPDIR", savedTmp, 1);
    if (savedCFFixed)   setenv("CFFIXED_USER_HOME", savedCFFixed, 1);
    if (savedLCHome)    setenv("LC_HOME_PATH", savedLCHome, 1);
    if (savedLPTmp)     setenv("LP_HOME_PATH", savedLPTmp, 1);

    // LiveContainerMain 只有在 guest 没能接管进程时才会返回。
    // 返回非 0 或留下 error 都算失败，必须打上标记，让宿主 UI 起来后能跳回 APP 页并展示原因。
    //
    // 注意读 lcUserDefaults 而不是 NSUserDefaults.standardUserDefaults：
    // invokeAppMain 里的 NUDGuestHooksInit() 会把标准 defaults 换成 guest 的域，
    // 之后再读 standard 就拿不到 LC 刚写进去的错误了（之前一直只显示"退出码 1"就是这个原因）。
    NSString *guestError = [lcUserDefaults stringForKey:@"error"];
    if (guestError.length == 0) {
        guestError = [NSUserDefaults.standardUserDefaults stringForKey:@"error"];
    }

    // 关键：先把 mainBundle / defaults 域恢复到宿主，再往 defaults 里写错误。
    // 不恢复的话，新写入的错误会落到 guest 的域里，宿主界面永远读不到。
    SLRestoreHostEnvironment();

    if (result != 0 || guestError.length > 0) {
        if (guestError.length == 0) {
            guestError = [NSString stringWithFormat:@"容器应用启动失败（退出码 %d，无详细错误）", result];
        }
        // 把签名实况拼在错误后面：下次再失败时，一张截图就够定位
        guestError = [guestError stringByAppendingString:SLLastGuestSignatureDiagnostics()];
        NSUserDefaults *hostDefaults = NSUserDefaults.standardUserDefaults;
        [hostDefaults setObject:guestError forKey:@"error"];
        [hostDefaults setBool:YES forKey:SLGuestLaunchFailedKey];
        [hostDefaults synchronize];
        [lcUserDefaults setObject:guestError forKey:@"error"];
        [lcUserDefaults setBool:YES forKey:SLGuestLaunchFailedKey];
    }

    // guest 态全局变量复位，否则后加载的 hook constructor 会误以为仍在 guest 里而激活，
    // 污染宿主 SwiftUI。
    lcGuestAppId = nil;
    [lcUserDefaults removeObjectForKey:@"selected"];
    [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    [lcUserDefaults synchronize];

    free((void *)savedHome); free((void *)savedTmp); free((void *)savedCFFixed);
    free((void *)savedLCHome); free((void *)savedLPTmp);
}

@implementation SLContainerRuntime

+ (nullable NSString *)hostExecutablePath {
    return slHostExecPath.length > 0 ? slHostExecPath : [NSBundle mainBundle].executablePath;
}

+ (nullable NSString *)hostBundlePath {
    return slHostBundle.bundlePath ?: [NSBundle mainBundle].bundlePath;
}

+ (BOOL)isAppGroupAvailable {
    // 兼容旧调用：App Group 不再是运行的硬前提，只要沙盒可写即可。
    return [self appGroupPath] != nil || NSHomeDirectory().length > 0;
}

+ (NSString *)appGroupPath {
    NSURL *url = [[NSFileManager defaultManager]
                  containerURLForSecurityApplicationGroupIdentifier:SLContainerGroupID];
    return url.path;
}

/// 真正的运行前提：证书密码已写入（iOS 26 JITLess 强制要求）。
+ (BOOL)isRuntimeReady {
    return [NSUserDefaults.standardUserDefaults objectForKey:SLCertificatePasswordKey] != nil
        || [[self sl_sharedDefaults] objectForKey:SLCertificatePasswordKey] != nil;
}

+ (BOOL)validateGuestAtPath:(NSString *)bundlePath error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:bundlePath isDirectory:&isDir] || !isDir) {
        if (error) *error = SLError(1, @"找不到容器内的应用目录");
        return NO;
    }

    NSString *plist = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
    if (!info[@"CFBundleIdentifier"] || !info[@"CFBundleExecutable"]) {
        if (error) *error = SLError(2, @"应用信息不完整（缺少 Bundle ID 或主程序）");
        return NO;
    }
    return YES;
}

+ (NSUserDefaults *)sl_sharedDefaults {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:SLContainerGroupID];
    return defaults ?: NSUserDefaults.standardUserDefaults;
}

+ (BOOL)setCertificatePassword:(NSString *)password error:(NSError **)error {
    if (password.length == 0) {
        if (error) *error = SLError(5, @"证书密码为空，无法启用 JITLess 模式");
        return NO;
    }
    NSUserDefaults *defaults = [self sl_sharedDefaults];
    [defaults setObject:password forKey:SLCertificatePasswordKey];
    [defaults synchronize];
    // guest 进程里 appGroupID 为 nil → lcSharedDefaults 回退 standard。
    // 必须显式 synchronize：紧接着 launch 会 SIGKILL 重启，异步落盘会丢。
    NSUserDefaults *standard = NSUserDefaults.standardUserDefaults;
    [standard setObject:password forKey:SLCertificatePasswordKey];
    [standard synchronize];

    // 终极兜底：直接写文件。guest 启动后从 ~/Documents/LCCertificatePassword 读，
    // 完全绕开 NSUserDefaults 的落盘时序问题。
    NSString *passwordFile = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/LCCertificatePassword"];
    [password writeToFile:passwordFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return [standard objectForKey:SLCertificatePasswordKey] != nil;
}

+ (nullable NSString *)prepareGuestAtPath:(NSString *)bundlePath
                                 bundleID:(NSString *)bundleID
                                    error:(NSError **)error {
    if (![self validateGuestAtPath:bundlePath error:error]) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *appInfoPath = [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
    NSMutableDictionary *appInfo = [[NSDictionary dictionaryWithContentsOfFile:appInfoPath] mutableCopy];
    if (!appInfo) appInfo = [NSMutableDictionary dictionary];

    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *executable = info[@"CFBundleExecutable"];
    NSString *execPath = [bundlePath stringByAppendingPathComponent:executable];

    // LiveContainer 不是 exec 新进程，而是把 guest 主程序当 dylib dlopen 进来，再跳到 main()。
    // dyld 拒绝 dlopen MH_EXECUTE，所以必须做 LC 标准的 dylibify（filetype→MH_DYLIB、
    // 修正 __PAGEZERO、插入 LC_ID_DYLIB）。这一步只能做一次：
    // 每次重做都会改动 Mach-O 头部字节，让已经签好的代码签名失效。
    __block int patchFlags = (int)[appInfo[@"patchFlags"] integerValue];
    BOOL alreadyPatched = [appInfo[@"LCPatchRevision"] intValue] >= 7;
    if (!alreadyPatched) {
        // LC 的做法：copy-delete-move。直接原地改一个已签名的二进制，
        // 内核可能因为我们动了正在映射的页而以 CODESIGNING 原因 SIGKILL。
        NSString *backup = [execPath stringByAppendingString:@".slpatchbak"];
        [fm removeItemAtPath:backup error:nil];
        NSError *copyError = nil;
        if ([fm copyItemAtPath:execPath toPath:backup error:&copyError]) {
            [fm removeItemAtPath:execPath error:nil];
            [fm moveItemAtPath:backup toPath:execPath error:nil];
        }

        NSString *patchError = LCParseMachO(execPath.fileSystemRepresentation, false,
            ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr) {
                if (header->cputype != CPU_TYPE_ARM64) return;
                if (header->magic == MH_MAGIC_64 && header->filetype == MH_DYLIB) return;
                // doInject=NO：只做 dylibify，不写 LC_LOAD_DYLIB/TweakLoader。
                // SLtool 容器布局与 LC 原生 ~/Documents/Applications 不同，
                // @loader_path/../../Tweaks 会落到不存在的目录，注入反而让 dlopen 失败。
                patchFlags = LCPatchExecSlice(path, header, false);
            });
        if (patchError) {
            if (error) *error = SLError(8, [@"容器应用 Mach-O 转换失败: " stringByAppendingString:patchError]);
            return nil;
        }
        // A12+ 设备上 arm64e slice 缺 CPU_SUBTYPE_LIB64 会让 dyld 拒绝加载
        LCPatchAppBundleFixupARM64eSlice([NSURL fileURLWithPath:bundlePath isDirectory:YES]);
        appInfo[@"LCPatchRevision"] = @7;
        appInfo[@"patchFlags"] = @(patchFlags);
    }

    NSString *home = NSHomeDirectory();
    NSString *documents = [home stringByAppendingPathComponent:@"Documents"];
    NSString *applications = [documents stringByAppendingPathComponent:@"Applications"];
    NSString *dataRoot = [documents stringByAppendingPathComponent:@"Data/Application"];

    if (![fm createDirectoryAtPath:applications withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    if (![fm createDirectoryAtPath:dataRoot withIntermediateDirectories:YES attributes:nil error:error]) return nil;

    // LC 的 invokeAppMain 读 ~/Documents/Applications/<bundleID>/LCAppInfo.plist
    NSString *guestDir = [applications stringByAppendingPathComponent:bundleID];
    // fileExistsAtPath: 会跟随符号链接：链接悬空（目标目录被重新导入／清理）时返回 NO，
    // 旧链接就不会被删除，createSymbolicLink 随即报「已存在同名文件」。
    // 用 lstat 判断链接本身，无论是否悬空都能清掉；removeItemAtPath 只删链接不删目标。
    struct stat linkStat;
    if (lstat([guestDir fileSystemRepresentation], &linkStat) == 0) {
        if (![fm removeItemAtPath:guestDir error:error]) return nil;
    }
    if (![fm createSymbolicLinkAtPath:guestDir withDestinationPath:bundlePath error:error]) return nil;

    // 复用已有的数据容器 UUID：每次启动都换 UUID 会让 guest 的 Documents/Preferences 全部丢失
    NSString *uuid = appInfo[@"LCDataUUID"];
    if (uuid.length == 0) {
        uuid = [NSUUID UUID].UUIDString;
        appInfo[@"LCDataUUID"] = uuid;
    }
    appInfo[@"LCOrignalBundleIdentifier"] = bundleID;
    appInfo[@"doUseLCBundleId"] = @NO;
    appInfo[@"is32bit"] = @NO;
    appInfo[@"helperProcessesSupport"] = @NO;
    // 不注入 TweakLoader：容器不是 LC 原生目录结构，硬注入会让 guest 加载失败
    appInfo[@"dontInjectTweakLoader"] = @YES;
    appInfo[@"dontLoadTweakLoader"] = @YES;
    // iOS 27+ 的 linkedit 校验需要这个标志位，由 LCPatchExecSlice 探测得出
    appInfo[@"segCountMismatch"] = @((patchFlags & PATCH_EXEC_RESULT_SEG_COUNT_MISMATCH) != 0);
    if (![appInfo writeToFile:appInfoPath atomically:YES]) {
        if (error) *error = SLError(6, @"无法写入容器元数据 LCAppInfo.plist");
        return nil;
    }

    NSString *dataDir = [dataRoot stringByAppendingPathComponent:uuid];
    if (![fm createDirectoryAtPath:dataDir withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    return uuid;
}

+ (BOOL)isGuestSignatureValid:(NSString *)bundlePath {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *executable = info[@"CFBundleExecutable"];
    if (executable.length == 0) return NO;
    NSString *execPath = [bundlePath stringByAppendingPathComponent:executable];
    // 不要用 checkCodeSignature（F_ADDFILESIGS_RETURN + F_CHECK_LV）：
    // 它会把签名块挂到这个 vnode 上，并带上"不被当前进程信任"的结论，
    // guest 进程随后再挂同一条 vnode 就是 EPERM —— dlerror 里的
    // "code signature invalid ... (errno=1)" 就是这么来的。
    // 这里只做结构自洽校验（页哈希 / 标识 / 团队）。
    return [SLCodeSignature problemOfExecutable:execPath expectedID:nil teamID:nil] == nil;
}

+ (BOOL)launchGuestAtPath:(NSString *)bundlePath
                 bundleID:(NSString *)bundleID
                    error:(NSError **)error {
    // App Group 对免费账号不可用，但 guest 已放在本地沙盒，LC 优先读本地路径，
    // 不再把它作为硬前提。真正的硬前提是 JITLess 证书密码（iOS 26 强制）。
    if (![self validateGuestAtPath:bundlePath error:error]) return NO;

    NSUserDefaults *shared = [self sl_sharedDefaults];
    if (![shared objectForKey:SLCertificatePasswordKey] &&
        ![NSUserDefaults.standardUserDefaults objectForKey:SLCertificatePasswordKey]) {
        if (error) *error = SLError(7, @"尚未导入证书密码，无法以 JITLess 模式启动容器应用");
        return NO;
    }

    NSString *uuid = [self prepareGuestAtPath:bundlePath bundleID:bundleID error:error];
    if (!uuid) return NO;

    // 清掉上一次的错误，避免 guest 退出回到宿主后仍显示旧错误
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"error"];

    // 记下这次要跑的 guest 主程序：失败时宿主会把它的签名实况拼进错误里
    NSDictionary *guestInfo = [NSDictionary dictionaryWithContentsOfFile:
                               [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *guestExec = guestInfo[@"CFBundleExecutable"];
    if (guestExec.length > 0) {
        // 此刻 standard 还是宿主自己的域（重启后由 LiveContainerMain 接管），
        // 失败时 hook 从 lcUserDefaults（同一个域）里读回来
        NSUserDefaults *hostDefaults = lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
        [hostDefaults setObject:[bundlePath stringByAppendingPathComponent:guestExec]
                         forKey:@"slLastGuestExec"];
        [hostDefaults synchronize];
    }

    // LiveContainerMain 会在新进程里读这两个键决定接管哪个 guest。
    // slGuestIntent 是"这次是用户主动点的运行"的凭证：新进程起来后只有看到它才会进 guest，
    // 否则（= 被系统自动重拉）直接放弃，从根上掐掉崩溃重试循环。
    NSString *hostBundleID = SLHostBundleIDResolved();
    if (hostBundleID.length == 0) {
        if (error) *error = SLError(9, @"读不到宿主 bundle id，无法重启进入容器");
        return NO;
    }

    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"slGuestIntent"];
    [NSUserDefaults.standardUserDefaults setObject:bundleID forKey:@"selected"];
    [NSUserDefaults.standardUserDefaults setObject:uuid forKey:@"selectedContainer"];
    // 紧接着就会 SIGKILL 重启，异步落盘可能丢；显式 synchronize + 落一份文件
    [NSUserDefaults.standardUserDefaults synchronize];
    SLWriteGuestIntent(bundleID, uuid);

    // 让 LiveContainerMain 里的 lcMainBundle 拿到宿主 bundle。
    // 注意用抓好的宿主身份，不要用 NSBundle.mainBundle —— 那个可能已经被上一次失败的
    // guest 启动改成了 guest 的 bundle。
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    if (slHostBundle) lcMainBundle = slHostBundle;
    NSArray *urlTypes = slHostBundle.infoDictionary[@"CFBundleURLTypes"];
    if (urlTypes.count > 0) {
        lcAppUrlScheme = urlTypes[0][@"CFBundleURLSchemes"][0];
    }

    // 重启进入 guest。
    //
    // 这里刻意不用 LCSharedUtils 的 launchToGuestAppWithClassicMode：
    // 它在 completionHandler 里无条件 raise(SIGKILL)，哪怕 SpringBoard 返回失败也照杀，
    // 用户看到的就是"点运行直接闪退"；而且它读的是 NSUserDefaults.lcMainBundle，
    // 一旦 mainBundle 被污染成 guest，就会去打开桌面上同 bundle id 的那个 App。
    //
    // 改成：只有系统真的接受了打开请求才自杀；失败就把原因写回界面，进程留在宿主态。
    __block BOOL settled = NO;
    SLOpenAppCompletion handler = ^(BOOL success, NSError *err) {
        if (settled) return;
        settled = YES;
        if (success) {
            // 给 SpringBoard 一点时间把 open 请求入队，再自杀。
            // 请求已在队列里，进程消失后系统会按它把 app 重新拉起来 —— 那时 constructor
            // 看到 selected 就会接管进 guest。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                kill(getpid(), SIGKILL);
            });
        } else {
            SLReportRestartFailure(err);
        }
    };

    BOOL requestSent = SLOpenApplication(hostBundleID, handler);
    if (!requestSent) {
        SLReportRestartFailure(nil);
        if (error) *error = SLError(10, @"系统不允许重启进程进入容器，请手动重开 SLtool 后重试");
        return NO;
    }

    // 有些系统版本上 completionHandler 会一直不回来：不能就这么把进程晾在宿主态，
    // 3 秒还没有结果就当作失败，把原因告诉用户。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!settled) {
            settled = YES;
            SLReportRestartFailure(nil);
        }
    });
    return YES;
}

+ (BOOL)guestLaunchDidFail {
    // 日记优先：崩溃/被强杀时进程根本没机会写 defaults，只有日记里留下了阶段与信号
    if (slGuestJournalPreviousRunFailed()) return YES;
    if ([NSUserDefaults.standardUserDefaults boolForKey:SLGuestLaunchFailedKey]) return YES;
    if (lcUserDefaults && [lcUserDefaults boolForKey:SLGuestLaunchFailedKey]) return YES;
    return NO;
}

+ (nullable NSString *)guestLaunchError {
    NSString *journal = slGuestJournalPreviousFailureReport();
    if (journal.length > 0) {
        return [journal stringByAppendingString:SLLastGuestSignatureDiagnostics()];
    }
    // guest 失败后 NSUserDefaults.standardUserDefaults 可能已经被换成 guest 的域，
    // 两个域都查一遍，保证宿主一定拿得到
    NSString *message = [NSUserDefaults.standardUserDefaults stringForKey:@"error"];
    if (message.length == 0 && lcUserDefaults) {
        message = [lcUserDefaults stringForKey:@"error"];
    }
    return message;
}

+ (void)acknowledgeGuestFailure {
    slGuestJournalClear();
    [self clearGuestLaunchState];
}


+ (void)setGuestIdentityMatched:(BOOL)matched {
    NSString *home = slHostHome.length > 0 ? slHostHome : NSHomeDirectory();
    NSString *path = [home stringByAppendingPathComponent:@"Documents/SLContainerIdentityMatched"];
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
    [(matched ? @"1" : @"0") writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

+ (BOOL)guestIdentityMatched {
    NSString *home = slHostHome.length > 0 ? slHostHome : NSHomeDirectory();
    NSString *path = [home stringByAppendingPathComponent:@"Documents/SLContainerIdentityMatched"];
    NSString *value = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    return value.boolValue;
}

+ (NSInteger)guestLoadMode {
    return (NSInteger)slGuestJournalLoadMode();
}

+ (void)clearGuestLaunchState {
    NSArray<NSString *> *keys = @[@"selected", @"selectedContainer", @"error", SLGuestLaunchFailedKey];
    for (NSString *key in keys) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
        [lcUserDefaults removeObjectForKey:key];
    }
    [lcUserDefaults synchronize];
    // 用户主动清掉错误 = 重新开始：加载策略也拨回 0，否则会一直卡在最后一条
    slGuestJournalResetLoadMode();
}

@end
