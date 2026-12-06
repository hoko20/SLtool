#import "SLContainerRuntime.h"
#import "SLCodeSignature.h"
#import "SLGuestJournal.h"
#import "LCSharedUtils.h"
#import "LCMachOUtils.h"
#import "utils.h"
#include <crt_externs.h>
#include <fcntl.h>
#include <stdarg.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <signal.h>
#include <unistd.h>
#include <math.h>
#include <stdlib.h>
#if __has_include(<os/proc.h>)
#include <os/proc.h>
#endif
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

/// 意图文件里的阶段。只有宿主「已经请求系统重启自己」时才写 restart-requested；
/// 下一个进程如果看到它，就说明这次打开等价于那次重启 —— 不管是被 SpringBoard
/// 拉起来的，还是用户自己点了桌面图标。
static NSString *const SLIntentPhaseRequested = @"restart-requested";
/// 进程已经开始接管 guest（constructor 里把意图改成这个阶段）。
/// 如果下一个进程仍然看到它，说明上一个进程在「接管中」被系统直接掐死了。
static NSString *const SLIntentPhaseEntering  = @"entering";

/// 意图有效期。宿主请求重启后如果系统没把进程拉起来，用户手动点图标重开，
/// 这次打开就顶替那次重启。给足 5 分钟，超时才算残留。
static const NSTimeInterval SLIntentLifetime = 300;

/// 写文件并硬落盘。`writeToFile:atomically:YES` 只是 rename，页缓存仍然可能
/// 在 SIGKILL 之前丢掉；意图一旦丢了，下一个进程就不知道该进 guest，
/// 用户看到的就是「点运行 → App 直接退出 → 再打开什么都不发生」。
static void SLWriteDataDurable(NSString *path, NSData *data) {
    if (data.length == 0) return;
    if (![data writeToFile:path atomically:YES]) return;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) {
        fsync(fd);
        close(fd);
    }
}

#pragma mark - 启动追踪 / 失败落盘

/// 启动链路要跨两个进程：宿主「请求重启自己」→ 新进程 constructor 接管 guest。
/// 这条链上任何一环静默失败，用户看到的都只是「点一下、什么都没发生」，日志里查不到
/// 任何东西（错误卡片只在 defaults 里留下 error 时才会出现，而 defaults 会被各种
/// 「顺手清理」抹掉）。所以这里把整条链的决策逐条落成文件，失败时随诊断一起带走。
static NSString *SLBootTracePath(void) {
    return SLPathInHostHome(@"Library/Caches/sl-boot-trace.log");
}

/// 上一次启动失败的可读结论。**独立于 NSUserDefaults**：
/// 冷启动时 `syncContainerCertificateIfAvailable` 会「顺手清一下上次的错误」，
/// 之前清的就是 defaults 里的这个键 —— 于是 failure 标记没了、错误卡片也就没了，
/// 用户看到的是「点启动、没报错、回到 APP 页」。
static NSString *SLLastLaunchErrorPath(void) {
    return SLPathInHostHome(@"Library/Caches/sl-last-launch-error.txt");
}

static void SLTrace(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length == 0) return;

    static const NSUInteger kMaxLines = 200;
    NSString *path = SLBootTracePath();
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
    SLWriteDataDurable(path, [text dataUsingEncoding:NSUTF8StringEncoding]);
}

/// 记一次「这次启动真的失败了」，同时写进独立文件和 defaults。
/// 文件是给冷启动后的宿主界面读的（不会被任何清理逻辑顺手抹掉），
/// defaults 是兼容旧路径与 liveprocess。
static void SLRecordLaunchFailure(NSString *message) {
    if (message.length == 0) return;
    SLWriteDataDurable(SLLastLaunchErrorPath(), [message dataUsingEncoding:NSUTF8StringEncoding]);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:message forKey:@"error"];
    [defaults setBool:YES forKey:SLGuestLaunchFailedKey];
    [defaults synchronize];
}

/// defaults 在 SIGKILL 前不一定落盘（这也是证书密码要额外写文件的原因），
/// 所以"这次是用户主动点的运行"除了 defaults 之外再落一份文件。
static void SLWriteGuestIntent(NSString *bundleID, NSString *uuid, NSString *phase) {
    NSDictionary *intent = @{ @"bundleID": bundleID ?: @"",
                              @"uuid": uuid ?: @"",
                              @"phase": phase ?: SLIntentPhaseRequested,
                              @"at": @([[NSDate date] timeIntervalSince1970]) };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:intent
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:nil];
    SLWriteDataDurable(SLGuestIntentPath(), data);
}

static NSDictionary *_Nullable SLReadGuestIntent(void) {
    NSDictionary *intent = [NSDictionary dictionaryWithContentsOfFile:SLGuestIntentPath()];
    if (!intent) return nil;
    NSTimeInterval at = [intent[@"at"] doubleValue];
    if (fabs([[NSDate date] timeIntervalSince1970] - at) > SLIntentLifetime) return nil;
    return intent;
}

static void SLClearGuestIntent(void) {
    [[NSFileManager defaultManager] removeItemAtPath:SLGuestIntentPath() error:nil];
}

/// LCBootstrap.m 在 guest 真的活过 2 秒（alive 心跳）时调用，抹掉意图。
/// 意图留在盘上就等于「这次接管没有成功」，下次启动会被当成一次失败来报。
void slClearGuestIntentMarker(void) {
    SLClearGuestIntent();
}

#pragma mark - 重启进入 guest

typedef void (^SLOpenAppCompletion)(BOOL success, NSError *error);

/// 自杀只做一次。多个路径（completion / 超时兜底）都会走到这里。
static void SLKillSelfOnce(void) {
    static volatile int killed = 0;
    if (__sync_lock_test_and_set(&killed, 1)) return;
    // 意图和 defaults 必须已经落盘，否则新进程不知道要进 guest
    [NSUserDefaults.standardUserDefaults synchronize];
    kill(getpid(), SIGKILL);
}

/// 请求系统重新打开 SLtool 本体（= 拉起一个干净的进程，再在 constructor 里接管）。
///
/// 这一步是整个容器能不能跑起来的分水岭，之前的实现有两个致命偏差：
///
///   1. **传了 nil configuration**。LiveContainer 传的是 `_LSOpenConfiguration` 实例。
///      传 nil 时 SpringBoard 很容易把这次 open 解释成「激活已在运行的这个实例」，
///      请求当场退休；等我们随后自己 kill 掉进程，已经没有任何排队中的请求会来拉起它。
///      用户看到的就是「点运行 → App 直接退出 → 桌面上什么也没发生」。
///   2. **延迟 120ms 才自杀**。这 120ms 恰好让上面那次「激活」走完、请求退休。
///      LiveContainer 是在 completionHandler 里同步 raise(SIGKILL)，请求还在飞的时候
///      进程就没了，SpringBoard 只能新建一个实例来处理它 —— 这才是「自动重开」的来源。
///
/// 所以这里照抄 LiveContainer：`_LSOpenConfiguration` + 连发两次 + completion 里立刻自杀。
/// 连发两次也是有意的：第一次基本都会被当「激活现有实例」消费掉，第二次才是活下来的那条。
static BOOL SLRequestSelfRelaunch(NSString *bundleID, SLOpenAppCompletion completion) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass || bundleID.length == 0) return NO;

    SEL workspaceSelector = NSSelectorFromString(@"defaultWorkspace");
    IMP workspaceIMP = [workspaceClass methodForSelector:workspaceSelector];
    if (!workspaceIMP) return NO;
    id workspace = ((id (*)(id, SEL))workspaceIMP)((id)workspaceClass, workspaceSelector);
    if (!workspace) return NO;

    id configuration = nil;
    Class configClass = NSClassFromString(@"_LSOpenConfiguration");
    if (configClass) {
        @try {
            configuration = [[configClass alloc] init];
        } @catch (__unused NSException *ignored) {
            configuration = nil;
        }
    }

    SEL selector = NSSelectorFromString(@"openApplicationWithBundleIdentifier:configuration:completionHandler:");
    if ([workspace respondsToSelector:selector]) {
        IMP imp = [workspace methodForSelector:selector];
        if (imp) {
            for (int i = 0; i < 2; i++) {
                ((void (*)(id, SEL, NSString *, id, SLOpenAppCompletion))imp)(workspace, selector,
                                                                            bundleID, configuration,
                                                                            completion);
            }
            return YES;
        }
    }

    // 老系统只有同步版本：返回 YES 就等价于请求已受理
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
                         @"容器应用已就绪，但系统没有接受「重启 SLtool」的请求（%@）。"
                         @"\n\n启动意图已经保存：现在从桌面重新打开 SLtool，会直接进入这个容器应用，"
                         @"不会丢数据；回到这里才算放弃。", reason];
    NSLog(@"[SL] 重启进入 guest 失败：%@", reason);
    SLTrace(@"restart: 系统拒绝打开宿主（%@）", reason);

    // mainBundle / defaults 域都只能在主线程上改，回调线程不确定，统一丢回主线程
    dispatch_async(dispatch_get_main_queue(), ^{
        SLRecordLaunchFailure(message);
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [defaults removeObjectForKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults synchronize];
        if (lcUserDefaults) {
            [lcUserDefaults setObject:message forKey:@"error"];
            [lcUserDefaults synchronize];
        }
        // 注意：这里**故意不清意图文件**。
        // 重启请求失败时，用户手动点桌面图标重开 SLtool 就是那次重启 ——
        // 意图还在，下一个进程的 constructor 会直接接管进 guest。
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
            @"\n\n[签名诊断] id=%@ team=%@ identity=%@ pages=%@ blob=%@ declared=%@ cms=%@ datasizeOK=%@ inFile=%@"
            @" cdVersion=%@ execSegFlags=%@ mainBinary=%@",
            s[@"identifier"] ?: @"-", s[@"teamID"] ?: @"-", identity, s[@"pages"] ?: @"-",
            s[@"signatureBlobLength"] ?: @"-", s[@"signatureSize"] ?: @"-",
            s[@"cmsBytes"] ?: @"-", s[@"datasizeOK"] ?: @"-", s[@"inFile"] ?: @"-",
            s[@"cdVersion"] ?: @"-", s[@"execSegFlags"] ?: @"-", s[@"hasMainBinary"] ?: @"-"];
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
    // 这里只读结果、不装信号处理器；真正进 guest 时再调 slGuestJournalActivate。
    slGuestJournalBegin(slHostHome.length > 0 ? slHostHome : NSHomeDirectory());

    // 日记布局升级：v2 起经典模式固定写宿主 Caches。旧版本在 invokeAppMain 里把
    // journal 切到了 guest 数据目录，宿主这份永远停在 "S boot"；不清掉的话，
    // 升级后第一次冷启动仍会拿这份旧文件误报「boot 阶段被系统强制终止」。
    {
        static NSString *const layoutKey = @"slJournalLayoutVersion";
        NSString *layout = @"2";
        if (![[bootDefaults stringForKey:layoutKey] isEqualToString:layout]) {
            slGuestJournalClear();
            [bootDefaults setObject:layout forKey:layoutKey];
            [bootDefaults synchronize];
            NSLog(@"[SL] journal 布局升级到 %@，已清理旧日记", layout);
        }
    }

    // 上一次「已经在接管 guest、却没活下来」：意图文件还停在 entering。
    // 这是整条链上唯一一个 journal 看不到的死角（进程在 constructor 里、还没写任何阶段
    // 就被内核掐掉），以前它表现为「点了运行，App 退出，再打开什么都没有，也没有错误卡片」。
    {
        NSDictionary *pending = SLReadGuestIntent();
        if ([pending[@"phase"] isEqualToString:SLIntentPhaseEntering] &&
            [bootDefaults stringForKey:@"selected"].length == 0) {
            // journal 有结论就让 journal 说，别用这条盖掉更精确的死因
            if (!slGuestJournalPreviousRunFailed()) {
                NSString *message = @"上次接管容器应用时，进程被系统直接终止，没有留下任何日志。"
                                     "\n\n这种「连一行日志都没有」的终止只有两种来源："
                                     "\n· guest 主程序与宿主不是同一张证书签名（内核 cs_invalid_page 直接 SIGKILL）；"
                                     "\n· 容器目录里的可执行文件不满足沙盒的 mmap 条件。"
                                     "\n\n可以先再点一次「运行」；仍然失败就用错误详情里的诊断文件反馈。";
                [bootDefaults setObject:message forKey:@"error"];
                [bootDefaults setBool:YES forKey:SLGuestLaunchFailedKey];
                [bootDefaults synchronize];
                NSLog(@"[SL] 上次 entering 阶段被终止，已生成失败提示");
            }
            SLClearGuestIntent();
        }
    }

    NSString *selected = [bootDefaults stringForKey:@"selected"];
    NSDictionary *pendingIntent = SLReadGuestIntent();
    SLTrace(@"boot: selected=%@ intent=%@/%@ userIntent=%@ blocked=%@",
            selected.length > 0 ? selected : @"-",
            pendingIntent[@"bundleID"] ?: @"-",
            pendingIntent[@"phase"] ?: @"-",
            [bootDefaults boolForKey:@"slGuestIntent"] ? @"1" : @"0",
            slGuestJournalShouldBlockLaunch() ? @"1" : @"0");

    if (selected.length == 0) {
        // 宿主点过「运行」、已经把启动意图写进文件并请求系统重启自己，
        // 但进程被拉起来时 defaults 里的 selected 没了（这种情况很常见：
        //   · 我们请求的重启没生效，用户自己点了桌面图标；
        //   · SpringBoard 拉起的是「恢复上次状态」的实例，defaults 还没落盘）。
        // 只要意图还在有效期内，这次打开就顶替那次重启 —— 直接进 guest。
        // 没有这一段，用户看到的就是「点运行 App 直接退出，再打开什么都不发生」，
        // 而且日记里只有一行 BEGIN，连错误卡片都不会弹。
        NSDictionary *intent = SLReadGuestIntent();
        NSString *intentBundle = intent[@"bundleID"];
        if ([intent[@"phase"] isEqualToString:SLIntentPhaseRequested] && intentBundle.length > 0) {
            selected = intentBundle;
            [bootDefaults setObject:intentBundle forKey:@"selected"];
            if ([intent[@"uuid"] length] > 0) {
                [bootDefaults setObject:intent[@"uuid"] forKey:@"selectedContainer"];
            }
            [bootDefaults setBool:YES forKey:@"slGuestIntent"];
            [bootDefaults synchronize];
            NSLog(@"[SL] 接手上次未完成的启动意图：%@", intentBundle);
            SLTrace(@"boot: 从意图文件接手 %@", intentBundle);
        } else {
            // 只有「确实有一次启动在等」才算失败：没有任何意图文件说明这是一次普通冷启动。
            if ([intent[@"phase"] isEqualToString:SLIntentPhaseEntering]) {
                SLTrace(@"boot: 意图停在 entering 但 selected 已丢，按死因报告处理");
            } else if (intent) {
                NSString *message = [NSString stringWithFormat:
                                     @"上一次启动没有接管成功：系统已经把 SLtool 拉起来了，"
                                     @"但启动请求里的目标应用信息丢失（selected 为空，意图阶段 %@）。"
                                     @"\n\n这通常意味着进程在「重启 + 接管」之间被系统干掉过一次。"
                                     @"再点一次「运行」；如果每次都停在这里，把这份诊断发出来。",
                                     intent[@"phase"] ?: @"-"];
                SLRecordLaunchFailure(message);
                SLTrace(@"boot: 静默失败（意图存在但不可用）→ 已写入错误");
            } else {
                SLTrace(@"boot: 普通冷启动，不进 guest");
            }
            SLClearGuestIntent();
            return;
        }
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
        BOOL blocked = slGuestJournalShouldBlockLaunch();
        [bootDefaults removeObjectForKey:@"selected"];
        [bootDefaults removeObjectForKey:@"selectedContainer"];
        [bootDefaults synchronize];
        SLClearGuestIntent();

        if (blocked) {
            // 连续失败保护：以前这里是**彻底静默**的 —— 清掉 selected、写一条 E 0，
            // 界面判定「主动放弃」，于是既没有闪退也没有任何提示，用户只看到回到 APP 页。
            // 保护本身要保留（否则一点就是无限闪退），但必须把「为什么没启动」说清楚。
            NSString *message = @"连续多次启动失败，已暂停自动重试以免反复闪退。"
                                 "\n\n这通常说明容器应用当前这份签名不被内核接受。"
                                 "在「启动失败详情」里点「重置启动保护」可以再试一次；"
                                 "反复失败时优先按详情里的签名诊断处理。";
            SLRecordLaunchFailure(message);
            SLTrace(@"boot: 被连续失败保护拦下（userIntent=%d）", userIntent ? 1 : 0);
        } else {
            SLTrace(@"boot: 没有用户启动意图，放弃进 guest（系统自动重拉，正常）");
        }
        // 记成"正常结束"：这次是我们主动放弃的，不应该在下次启动时再算一次失败
        slGuestJournalAbort();
        return;
    }

    SLTrace(@"boot: 进入 guest（%@）", selected);

    // 意图只用一次：进 guest 之后无论成败都不该再用它自动重进。
    // 但不能删 —— 改成 entering 留个"我正在接管"的记号：
    // 万一进程在这里被内核掐死，下次启动才认得出「上次其实尝试过、而且死在接管中」。
    // guest 跑起来 2 秒后（alive 心跳）LCBootstrap 会把它删掉。
    SLWriteGuestIntent(selected, [bootDefaults stringForKey:@"selectedContainer"], SLIntentPhaseEntering);

    // invokeAppMain 会把 HOME / TMPDIR / CFFIXED_USER_HOME 全部改成 guest 的数据容器，
    // 并把 NSBundle.mainBundle 换成 guest 的。guest 正常跑起来这些改动不用管（进程就是它），
    // 但 guest **启动失败**时 LiveContainerMain 会返回，宿主 SwiftUI 接着在同一个进程里跑。
    // 这里先把环境快照下来，失败后原样恢复。
    const char *savedHome = getenv("HOME") ? strdup(getenv("HOME")) : NULL;
    const char *savedTmp = getenv("TMPDIR") ? strdup(getenv("TMPDIR")) : NULL;
    const char *savedCFFixed = getenv("CFFIXED_USER_HOME") ? strdup(getenv("CFFIXED_USER_HOME")) : NULL;
    const char *savedLCHome = getenv("LC_HOME_PATH") ? strdup(getenv("LC_HOME_PATH")) : NULL;
    const char *savedLPTmp = getenv("LP_HOME_PATH") ? strdup(getenv("LP_HOME_PATH")) : NULL;

    // 到这里才真正接管 guest：打开阶段日记并装信号处理器。
    // 宿主前面的冷启动只读上次结果，宿主自己崩了不会再被误报成「容器应用崩溃」。
    slGuestJournalActivate(slHostHome.length > 0 ? slHostHome : NSHomeDirectory());
    slGuestJournalMarkStage("boot");
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    SLTrace(@"boot: 调用 LiveContainerMain（loadMode=%ld）", (long)slGuestJournalLoadMode());
    int result = LiveContainerMain(argc, argv);
    // 能走到这里说明 LiveContainerMain 返回了（guest 没接管进程）：软失败，不算崩溃循环
    SLTrace(@"boot: LiveContainerMain 返回 %d", result);
    slGuestJournalFinish(result);
    // 软失败有确切错误文本，别让 entering 记号在下一次启动时被误读成"死在接管中"
    SLClearGuestIntent();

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

    // 走到这里就一定是失败：LiveContainerMain 只有在 guest **没能接管进程** 时才会返回。
    // 之前只在 result != 0 或带 error 时才报，退出码 0 且无 error 的那条路是静默的 ——
    // 用户看到的就是「点启动、没报错、没闪退、回到 APP 页」，什么线索都没有。
    if (guestError.length == 0) {
        guestError = (result == 0)
            ? @"容器应用没有被接管：内核已经走完加载流程，但没有把界面交给这个应用（退出码 0，无错误信息）。"
              "\n\n出现这种情况通常是容器应用的主程序入口没有被 dylibify 改写成功，"
              "或它启动后立刻自己退出了。重新导入这个 IPA 会重新做一次改写。"
            : [NSString stringWithFormat:@"容器应用启动失败（退出码 %d，无详细错误）", result];
    }
    {
        // 把签名实况拼在错误后面：下次再失败时，一张截图就够定位
        guestError = [guestError stringByAppendingString:SLLastGuestSignatureDiagnostics()];
        SLRecordLaunchFailure(guestError);
        [lcUserDefaults setObject:guestError forKey:@"error"];
        [lcUserDefaults setBool:YES forKey:SLGuestLaunchFailedKey];
        SLTrace(@"guest: 失败（result=%d, error=%@）", result,
                [guestError componentsSeparatedByString:@"\n"].firstObject ?: @"-");
    }

    // guest 态全局变量复位，否则后加载的 hook constructor 会误以为仍在 guest 里而激活，
    // 污染宿主 SwiftUI。
    lcGuestAppId = nil;
    [lcUserDefaults removeObjectForKey:@"selected"];
    [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    [lcUserDefaults synchronize];

    free((void *)savedHome); free((void *)savedTmp); free((void *)savedCFFixed);
    free((void *)savedLCHome); free((void *)savedLPTmp);

    // 失败后不在这个进程里另起重启：此时 mainBundle / HOME / defaults 域都已恢复成宿主，
    // LiveContainer 原版也是「写错误 → return → 宿主界面接着跑」。万一这堆 guest hook
    // 让宿主界面再崩一次，错误也已经落在 defaults 里了 —— 下次打开照样能看到那张卡片。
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
    // appex 侧 LCSharedUtils.appGroupID 在拿不到宿主的字面量 App Group 时，会退化成
    // 从自己的 bundle id 推导 group.<宿主 bundle id>。自签带团队后缀时，推导值是
    // group.com.hoko20.SLtool.PJP25LQZNX，与 SLContainerGroupID 的
    // group.com.hoko20.SLtool 不是同一个 suite —— 宿主写一份、appex 读另一份，
    // 密码永远读不到（实测 diag.hooks 里 appGroupID 长度是 34，不是 23）。
    // 把所有候选 suite 都写一遍，appex 无论走哪条推导分支都能命中。
    NSMutableOrderedSet<NSString *> *suites = [NSMutableOrderedSet orderedSet];
    if (SLContainerGroupID.length > 0) [suites addObject:SLContainerGroupID];
    NSString *hostBundleID = NSBundle.mainBundle.bundleIdentifier;
    if (hostBundleID.length > 0) {
        [suites addObject:[@"group" stringByAppendingPathExtension:hostBundleID]];
    }
    for (NSString *suite in suites) {
        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:suite];
        if (!ud) continue;
        [ud setObject:password forKey:SLCertificatePasswordKey];
        [ud synchronize];
    }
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
    return [self prepareGuestAtPath:bundlePath bundleID:bundleID selectedKey:nil error:error];
}

+ (nullable NSString *)prepareGuestAtPath:(NSString *)bundlePath
                                 bundleID:(NSString *)bundleID
                              selectedKey:(nullable NSString *)selectedKey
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

    // LC 的 invokeAppMain 读 ~/Documents/Applications/<selected>/LCAppInfo.plist。
    // selected 由宿主写进 defaults；同一 bundle id 有多份副本时必须用副本目录名
    // 作为 key，否则两份共用一个符号链接，点哪一份都启动同一个。
    NSString *key = selectedKey.length > 0 ? selectedKey : bundleID;
    key = [key stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *guestDir = [applications stringByAppendingPathComponent:key];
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
    // LC 原版的 doUseLCBundleId 缺省就是 NO（LCAppInfo getter 在键不存在时返回 NO），
    // 不再由 SLtool 显式写死；LCOrignalBundleIdentifier 仍保留，供用户开启该开关时使用。
    appInfo[@"LCOrignalBundleIdentifier"] = bundleID;
    appInfo[@"is32bit"] = @NO;
    appInfo[@"helperProcessesSupport"] = @NO;
    // 不注入 TweakLoader：容器不是 LC 原生目录结构，硬注入会让 guest 加载失败。
    // SLtool 的插件由 SLLoadGuestTweaks 直接加载，不依赖这两个上游注入标记。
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

+ (NSString *)processMemorySummary {
    unsigned long long available = 0;
#if __has_include(<os/proc.h>)
    available = (unsigned long long)os_proc_available_memory();
#endif
    unsigned long long phys = [NSProcessInfo processInfo].physicalMemory;
    return [NSString stringWithFormat:@"avail=%lluMB phys=%lluMB",
            available / (1024 * 1024), phys / (1024 * 1024)];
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
    return [self launchGuestAtPath:bundlePath bundleID:bundleID selectedKey:nil error:error];
}

+ (BOOL)launchGuestAtPath:(NSString *)bundlePath
                 bundleID:(NSString *)bundleID
              selectedKey:(nullable NSString *)selectedKey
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

    NSString *key = selectedKey.length > 0 ? selectedKey : bundleID;
    key = [key stringByReplacingOccurrencesOfString:@"/" withString:@"_"];

    NSString *uuid = [self prepareGuestAtPath:bundlePath bundleID:bundleID selectedKey:key error:error];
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
    // selected = 副本目录名（不是 bundle id）：同一 bundle id 的两份副本各有自己的
    // Applications/<folder> 符号链接和数据容器，重启后才不会点 A 进 B。
    [NSUserDefaults.standardUserDefaults setObject:key forKey:@"selected"];
    [NSUserDefaults.standardUserDefaults setObject:uuid forKey:@"selectedContainer"];
    // 紧接着就会 SIGKILL，异步落盘可能丢；显式 synchronize + 落一份带 phase 的意图文件。
    // 意图文件是「重启没生效」时的唯一救命稻草：用户手动点图标重开，
    // 新进程靠它照样能进 guest。
    [NSUserDefaults.standardUserDefaults synchronize];
    SLWriteGuestIntent(key, uuid, SLIntentPhaseRequested);
    SLTrace(@"launch: 意图已写 %@/%@（bundleID=%@），请求重启宿主 %@（identity=%d）",
            key, uuid, bundleID, hostBundleID, [self guestIdentityMatched] ? 1 : 0);
    // 顺手清掉上一次留下的失败标记：这次是一次全新的尝试，
    // 不清的话新进程一上来就弹上一次的错误卡片。
    [NSUserDefaults.standardUserDefaults removeObjectForKey:SLGuestLaunchFailedKey];
    [NSUserDefaults.standardUserDefaults synchronize];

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
    // 它读的是 NSUserDefaults.lcMainBundle，一旦 mainBundle 被污染成 guest，
    // 就会去打开桌面上同 bundle id 的那个 App。请求方式本身则照抄它 ——
    // 见 SLRequestSelfRelaunch 里的说明（_LSOpenConfiguration + 连发两次 + 立刻自杀）。
    SLOpenAppCompletion handler = ^(BOOL success, NSError *err) {
        SLTrace(@"launch: open 回调 success=%d err=%@", success ? 1 : 0,
                err.localizedDescription ?: @"-");
        if (!success) {
            NSLog(@"[SL] 系统未接受重启请求：%@", err);
        }
        // 与 LiveContainer 一致：请求一发出就自杀，**不能等**。
        // 关键在时序 —— 只要多等一会儿（之前是 120ms），SpringBoard 就把这次 open
        // 当成「激活已在运行的实例」处理完并退休；进程随后再死，就没有任何排队中的
        // 请求会来拉起它，用户看到的就是「点运行 → App 直接退出 → 什么也没发生」。
        SLKillSelfOnce();
    };

    if (!SLRequestSelfRelaunch(hostBundleID, handler)) {
        SLReportRestartFailure(nil);
        if (error) *error = SLError(10, @"系统不允许重启进程进入容器，请手动重开 SLtool 后重试");
        return NO;
    }

    // 极少数系统上 completionHandler 一直不回来。这时也必须自杀：
    // 请求大概率已经在 SpringBoard 队列里，活着等反而一定进不去。
    // 万一重启确实没生效，意图文件还在，用户点一下图标就进来了。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SLKillSelfOnce();
    });
    return YES;
}

+ (BOOL)guestLaunchDidFail {
    // 日记优先：崩溃/被强杀时进程根本没机会写 defaults，只有日记里留下了阶段与信号
    if (slGuestJournalPreviousRunFailed()) return YES;
    // 独立失败文件：defaults 太容易被「顺手清一下上次错误」抹掉，
    // 之前就是这个原因让「启动失败」变成了「什么提示都没有」。
    if ([self sl_lastLaunchErrorText].length > 0) return YES;
    if ([NSUserDefaults.standardUserDefaults boolForKey:SLGuestLaunchFailedKey]) return YES;
    if (lcUserDefaults && [lcUserDefaults boolForKey:SLGuestLaunchFailedKey]) return YES;
    return NO;
}

+ (NSString *)sl_lastLaunchErrorText {
    NSString *text = [NSString stringWithContentsOfFile:SLLastLaunchErrorPath()
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    return text.length > 0 ? text : @"";
}

+ (nullable NSString *)guestLaunchError {
    // 两路都取：日记给的是「死在哪一步」，独立错误文件给的是「dyld/LC 的原话」。
    // 以前是二选一，走了日记就把 LC 的具体错误吞掉了。
    NSString *journal = slGuestJournalPreviousFailureReport();
    NSString *durable = [self sl_lastLaunchErrorText];
    NSString *message = [NSUserDefaults.standardUserDefaults stringForKey:@"error"];
    if (message.length == 0 && lcUserDefaults) {
        message = [lcUserDefaults stringForKey:@"error"];
    }

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (durable.length > 0) [parts addObject:durable];
    if (journal.length > 0 && ![durable containsString:[journal componentsSeparatedByString:@"\n"].firstObject ?: @""]) {
        [parts addObject:journal];
    }
    if (parts.count == 0 && message.length > 0) [parts addObject:message];
    if (parts.count == 0) return nil;
    return [parts componentsJoinedByString:@"\n\n"];
}

+ (void)acknowledgeGuestFailure {
    // 只标记已读：保留 journal 文件，错误详情里的「guest 阶段日记」才有内容可看。
    // 删文件会让用户分享出来的诊断只剩一句「boot 阶段被强制终止」，没法再定位。
    slGuestJournalAcknowledge();
    [[NSFileManager defaultManager] removeItemAtPath:SLLastLaunchErrorPath() error:nil];
    [self clearGuestLaunchState];
}

/// 只清「上一次加载残留的脏错误」，不动失败标记、不动意图、不动加载策略。
/// 供冷启动时证书同步之后调用 —— 那里以前调的是 clearGuestLaunchState，
/// 结果每次启动都把刚写下的失败报告清干净，用户永远看不到错误卡片。
+ (void)clearStaleContainerError {
    NSUserDefaults *standard = NSUserDefaults.standardUserDefaults;
    NSString *error = [standard stringForKey:@"error"];
    BOOL stale = [error containsString:@"JITLess mode is required"];
    if ([self sl_lastLaunchErrorText].length > 0) return;   // 有真失败报告时什么都不清
    if (!stale) return;
    [standard removeObjectForKey:@"error"];
    [standard synchronize];
    if (lcUserDefaults) {
        [lcUserDefaults removeObjectForKey:@"error"];
        [lcUserDefaults synchronize];
    }
}

/// APP 页「重置启动保护」：清掉连续失败计数与加载策略，让下一次可以重新从 m0 试。
+ (void)resetLaunchGuard {
    slGuestJournalClear();
    [[NSFileManager defaultManager] removeItemAtPath:SLLastLaunchErrorPath() error:nil];
    NSUserDefaults *standard = NSUserDefaults.standardUserDefaults;
    [standard removeObjectForKey:@"error"];
    [standard removeObjectForKey:SLGuestLaunchFailedKey];
    [standard removeObjectForKey:@"selected"];
    [standard removeObjectForKey:@"selectedContainer"];
    [standard synchronize];
    if (lcUserDefaults) {
        [lcUserDefaults removeObjectForKey:@"error"];
        [lcUserDefaults removeObjectForKey:SLGuestLaunchFailedKey];
        [lcUserDefaults synchronize];
    }
    SLClearGuestIntent();
}

/// 是否还有一次「已经请求重启、但还没有结论」的启动。
/// 冷启动时用它拦住自动对齐 / 自动续签 —— 那两条都会覆盖安装自身并重启进程，
/// 一旦插进启动握手里，用户的启动请求会连同错误一起消失。
+ (BOOL)hasPendingGuestLaunch {
    NSDictionary *intent = SLReadGuestIntent();
    if (!intent) return NO;
    NSString *phase = intent[@"phase"];
    return [phase isEqualToString:SLIntentPhaseRequested] || [phase isEqualToString:SLIntentPhaseEntering];
}

/// 最近几次启动的决策链（供诊断文件使用）
+ (NSString *)bootTrace {
    NSString *text = [NSString stringWithContentsOfFile:SLBootTracePath()
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    return text.length > 0 ? text : @"";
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

+ (void)resetGuestLoadMode {
    slGuestJournalResetLoadMode();
}

+ (void)clearGuestLaunchState {
    NSArray<NSString *> *keys = @[@"selected", @"selectedContainer", @"error", SLGuestLaunchFailedKey];
    for (NSString *key in keys) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
        [lcUserDefaults removeObjectForKey:key];
    }
    [NSUserDefaults.standardUserDefaults synchronize];
    [lcUserDefaults synchronize];
    [[NSFileManager defaultManager] removeItemAtPath:SLLastLaunchErrorPath() error:nil];
    // 这里**不再**重置加载策略：失败一次界面就会消费一次错误，
    // 消费即重置的话 0→1→2 的换路逻辑永远走不到第二步，每次都在同一条路上死。
    // 需要从头再试请用 resetLaunchGuard。
}

@end
