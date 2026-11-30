#import "SLContainerRuntime.h"
#import "SLCodeSignature.h"
#import "SLGuestJournal.h"
#import "LCSharedUtils.h"
#import "LCMachOUtils.h"
#import "utils.h"
#include <crt_externs.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <stdlib.h>

static NSString *const SLContainerGroupID = @"group.com.hoko20.SLtool";
static NSString *const SLContainerErrorDomain = @"SLContainer";
static NSString *const SLCertificatePasswordKey = @"LCCertificatePassword";
static NSString *const SLGuestLaunchFailedKey = @"slGuestLaunchFailed";

// LCBootstrap.m 里的进程级全局：宿主自行拉起 guest 前要先把它们初始化，
// 否则 launchToGuestAppWithClassicMode 读 lcMainBundle 会拿到 nil。
extern NSUserDefaults *lcUserDefaults;
extern NSBundle *lcMainBundle;
extern NSString *lcAppUrlScheme;
extern NSString *lcGuestAppId;
extern int LiveContainerMain(int argc, char *argv[]);
/// LCBootstrap.m 里把 dyld 缓存的 executable path 改回指定值
extern void overwriteExecPath(const char *newExecPath);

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
    return [NSString stringWithFormat:
            @"\n\n[签名诊断] id=%@ team=%@ pages=%@ blob=%@ declared=%@ cms=%@ datasizeOK=%@ inFile=%@",
            s[@"identifier"] ?: @"-", s[@"teamID"] ?: @"-", s[@"pages"] ?: @"-",
            s[@"signatureBlobLength"] ?: @"-", s[@"signatureSize"] ?: @"-",
            s[@"cmsBytes"] ?: @"-", s[@"datasizeOK"] ?: @"-", s[@"inFile"] ?: @"-"];
}

/// 进程加载期接管：只有在 userDefaults 里留下 selected 标记（说明是「运行容器应用」触发的重启）
/// 时才把整个进程交给 LiveContainer。没有标记就什么都不做，SwiftUI 正常启动。
/// 优先级 101 保证它早于任何 +load / constructor hook 执行。
__attribute__((constructor(101)))
static void SLGuestStartupHook(void) {
    NSUserDefaults *bootDefaults = NSUserDefaults.standardUserDefaults;

    // 第一件事：解析上一次的启动日记（必须在改 HOME 之前，日记写在宿主自己的 Caches 里）。
    // 它会顺手装上信号/异常处理器，让"闪退"变成下次能看到的死因报告。
    slGuestJournalBegin(NSHomeDirectory());

    NSString *selected = [bootDefaults stringForKey:@"selected"];
    if (selected.length == 0) return;

    // userIntent 标记只有「用户在 APP 页点了运行」那一刻才写。
    // 系统被 SIGKILL 后自动重拉进程时这个标记已经不存在了 —— 这时如果还往 guest 里进，
    // guest 一崩就再崩、再拉，用户看到的就是"点一次运行、闪退一整片"。
    // 所以：没有意图标记就不是用户要的启动，直接放弃并清掉标记，把上次的死因交给界面显示。
    BOOL userIntent = [bootDefaults boolForKey:@"slGuestIntent"];
    [bootDefaults removeObjectForKey:@"slGuestIntent"];
    [bootDefaults synchronize];

    if (!userIntent || slGuestJournalShouldBlockLaunch()) {
        [bootDefaults removeObjectForKey:@"selected"];
        [bootDefaults removeObjectForKey:@"selectedContainer"];
        [bootDefaults synchronize];
        // 记成"正常结束"：这次是我们主动放弃的，不应该在下次启动时再算一次失败
        slGuestJournalAbort();
        return;
    }

    // invokeAppMain 会把 HOME / TMPDIR / CFFIXED_USER_HOME 全部改成 guest 的数据容器，
    // 并把 NSBundle.mainBundle 换成 guest 的。guest 正常跑起来这些改动不用管（进程就是它），
    // 但 guest **启动失败**时 LiveContainerMain 会返回，宿主 SwiftUI 接着在同一个进程里跑，
    // 于是 AppPaths / Store 全部落到 guest 的沙盒里 —— 界面就变成"已导入 0 个、0 KB"。
    // 这里先把环境快照下来，失败后原样恢复，宿主才看得到自己的数据。
    const char *savedHome = getenv("HOME") ? strdup(getenv("HOME")) : NULL;
    const char *savedTmp = getenv("TMPDIR") ? strdup(getenv("TMPDIR")) : NULL;
    const char *savedCFFixed = getenv("CFFIXED_USER_HOME") ? strdup(getenv("CFFIXED_USER_HOME")) : NULL;
    const char *savedLCHome = getenv("LC_HOME_PATH") ? strdup(getenv("LC_HOME_PATH")) : NULL;
    const char *savedExecPath = strdup(*_CFGetProcessPath());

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
    if (savedExecPath) {
        *_CFGetProcessPath() = savedExecPath;
        overwriteExecPath(savedExecPath);
        // 注意：savedExecPath 会被 dyld 直接引用，不能 free
    }
    free((void *)savedHome); free((void *)savedTmp); free((void *)savedCFFixed);
    free((void *)savedLCHome);

    // LiveContainerMain 只有在 guest 正常退出时才会返回（guest 运行时进程被它接管）。
    // 返回非 0 或留下 error 都算失败，必须打上标记，让宿主 UI 起来后能跳回 APP 页并展示原因。
    // 关键：这里不能像以前那样静默清掉 error，否则用户只会看到"闪一下回到我的应用页"。
    //
    // 注意读 lcUserDefaults 而不是 NSUserDefaults.standardUserDefaults：
    // invokeAppMain 里的 NUDGuestHooksInit() 会把标准 defaults 换成 guest 的域，
    // 之后再读 standard 就拿不到 LC 刚写进去的错误了（之前一直只显示"退出码 1"就是这个原因）。
    NSString *guestError = [lcUserDefaults stringForKey:@"error"];
    if (guestError.length == 0) {
        guestError = [NSUserDefaults.standardUserDefaults stringForKey:@"error"];
    }
    if (result != 0 || guestError.length > 0) {
        if (guestError.length == 0) {
            guestError = [NSString stringWithFormat:@"容器应用启动失败（退出码 %d，无详细错误）", result];
        }
        // 把签名实况拼在错误后面：下次再失败时，一张截图就够定位
        // （是页哈希不符、还是签名被截断、还是没有 CMS 证书链）
        guestError = [guestError stringByAppendingString:SLLastGuestSignatureDiagnostics()];
        [lcUserDefaults setObject:guestError forKey:@"error"];
        [lcUserDefaults setBool:YES forKey:SLGuestLaunchFailedKey];
        [NSUserDefaults.standardUserDefaults setObject:guestError forKey:@"error"];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:SLGuestLaunchFailedKey];
    }
    // guest 态全局变量复位，否则后加载的 hook constructor 会误以为仍在 guest 里而激活，
    // 污染宿主 SwiftUI。
    lcGuestAppId = nil;
    [lcUserDefaults removeObjectForKey:@"selected"];
    [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    [lcUserDefaults synchronize];
}

@implementation SLContainerRuntime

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
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"slGuestIntent"];
    [NSUserDefaults.standardUserDefaults setObject:bundleID forKey:@"selected"];
    [NSUserDefaults.standardUserDefaults setObject:uuid forKey:@"selectedContainer"];
    // 紧接着就会 SIGKILL 重启，异步落盘可能丢；显式 synchronize 保证新进程能读到标记
    [NSUserDefaults.standardUserDefaults synchronize];

    // 让 launchToGuestAppWithClassicMode 能拿到宿主 bundle id
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    lcMainBundle = NSBundle.mainBundle;
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];

    [LCSharedUtils launchToGuestAppWithClassicMode:0];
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
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SLContainerIdentityMatched"];
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
    [(matched ? @"1" : @"0") writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

+ (void)clearGuestLaunchState {
    NSArray<NSString *> *keys = @[@"selected", @"selectedContainer", @"error", SLGuestLaunchFailedKey];
    for (NSString *key in keys) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
        [lcUserDefaults removeObjectForKey:key];
    }
    [lcUserDefaults synchronize];
}

@end
