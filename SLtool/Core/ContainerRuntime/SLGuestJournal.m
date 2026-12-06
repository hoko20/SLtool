#import "SLGuestJournal.h"

#include <fcntl.h>
#include <notify.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <execinfo.h>
#include <sys/stat.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>

/// arm64e 上 backtrace() 取到的返回地址带 PAC 签名，高位被认证码污染
/// （日志里 0x2aa7be1b8 / 0x238990678 这种异常高地址就是它）。
/// 不 strip 掉就做 dladdr / 模块匹配，得到的必然是假符号和天文数字偏移。
static inline uintptr_t slStripPAC(uintptr_t ptr) {
#if defined(__arm64e__)
    __asm__ volatile ("xpaci %0" : "+r" (ptr));
#endif
    return ptr;
}

// 三条加载策略各给一次机会（0 -> 1 -> 2），都失败才拦住，避免无限闪退
static const int SLMaxConsecutiveFailures = 4;

static int gJournalFD = -1;
static char gStage[64] = "init";
/// 信号处理器兜底路径：journal 没初始化时也把崩溃写下来。
/// 只用 C 字符串，信号处理器里不碰 ObjC。
static char gCrashFallbackPath[1024] = {0};

void slGuestJournalSetCrashFallbackPath(const char *path) {
    if (!path) {
        gCrashFallbackPath[0] = '\0';
        return;
    }
    strncpy(gCrashFallbackPath, path, sizeof(gCrashFallbackPath) - 1);
    gCrashFallbackPath[sizeof(gCrashFallbackPath) - 1] = '\0';
}

BOOL slGuestJournalIsActive(void) {
    return gJournalFD >= 0;
}
static BOOL gBlocked = NO;
static NSString *gPrevReport = nil;
static NSString *gCachesDir = nil;

#pragma mark - 异步信号安全的小工具（信号处理器里只能用这些）

static size_t slAppendStr(char *buf, size_t offset, size_t cap, const char *s) {
    if (!s) return offset;
    while (*s && offset + 1 < cap) buf[offset++] = *s++;
    buf[offset] = '\0';
    return offset;
}

static size_t slAppendInt(char *buf, size_t offset, size_t cap, long long value) {
    char tmp[24];
    int n = 0;
    BOOL negative = value < 0;
    unsigned long long v = negative ? (unsigned long long)(-value) : (unsigned long long)value;
    if (v == 0) tmp[n++] = '0';
    while (v > 0 && n < 20) { tmp[n++] = (char)('0' + (v % 10)); v /= 10; }
    if (negative && offset + 1 < cap) buf[offset++] = '-';
    while (n > 0 && offset + 1 < cap) buf[offset++] = tmp[--n];
    buf[offset] = '\0';
    return offset;
}

static size_t slAppendHex(char *buf, size_t offset, size_t cap, unsigned long long value) {
    static const char digits[] = "0123456789abcdef";
    char tmp[18];
    int n = 0;
    if (value == 0) tmp[n++] = '0';
    while (value > 0 && n < 16) { tmp[n++] = digits[value & 0xF]; value >>= 4; }
    buf[offset++] = '0';
    if (offset + 1 < cap) buf[offset++] = 'x';
    while (n > 0 && offset + 1 < cap) buf[offset++] = tmp[--n];
    buf[offset] = '\0';
    return offset;
}

static void slJournalAppend(const char *text) {
    if (gJournalFD < 0 || !text) return;
    size_t len = strlen(text);
    if (len > 0) write(gJournalFD, text, len);
}

#pragma mark - 信号处理器

static void slSignalHandler(int sig, siginfo_t *info, void *context) {
    char line[256];
    size_t n = 0;
    line[0] = '\0';
    n = slAppendStr(line, 0, sizeof(line), "X sig=");
    n = slAppendInt(line, n, sizeof(line), sig);
    n = slAppendStr(line, n, sizeof(line), " addr=");
    n = slAppendHex(line, n, sizeof(line), (unsigned long long)(uintptr_t)(info ? info->si_addr : 0));
    n = slAppendStr(line, n, sizeof(line), " stage=");
    n = slAppendStr(line, n, sizeof(line), gStage);
    n = slAppendStr(line, n, sizeof(line), "\n");

    // journal 没初始化时（原生 NSExtension 路径必然如此）开一个兜底 fd，
    // 否则下面所有 write 都被跳过，_exit(70) 之后既无日志也无 crash report。
    int fd = gJournalFD;
    BOOL closeWhenDone = NO;
    if (fd < 0 && gCrashFallbackPath[0] != '\0') {
        fd = open(gCrashFallbackPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            closeWhenDone = YES;
            // 兜底文件没有 journal 的每次截断，反复崩溃会越写越大；超过 256KB 就重来。
            struct stat info;
            if (fstat(fd, &info) == 0 && info.st_size > 256 * 1024) {
                ftruncate(fd, 0);
                lseek(fd, 0, SEEK_END);
            }
            const char *banner = "=== SLtool guest crash (journal unavailable) ===\n";
            write(fd, banner, strlen(banner));
        }
    }
    if (fd >= 0) write(fd, line, strlen(line));

    // 先抓裸地址（backtrace 本身不 malloc，信号处理器里相对安全）。
    // 逐帧直接 write，不在栈上攒大缓冲 —— 没装 sigaltstack，信号处理器
    // 用的是当前线程栈，一次塞 10KB 局部数组有再次踩栈的风险。
    void *frames[24];
    int count = backtrace(frames, 24);
    for (int i = 0; i < count; i++) {
        uintptr_t addr = slStripPAC((uintptr_t)frames[i]);
        char f[40];
        size_t m = slAppendStr(f, 0, sizeof(f), "B ");
        m = slAppendHex(f, m, sizeof(f), (unsigned long long)addr);
        slAppendStr(f, m, sizeof(f), "\n");
        if (fd >= 0) write(fd, f, strlen(f));
    }

    // dladdr 在信号处理器里理论上不保证 async-signal-safe，但它是唯一能在
    // 崩溃当场拿到「函数符号 + 所在镜像」的入口：guest 的地址下次启动时
    // 基址就变了，事后解析必然错位。这里只做只读查询，逐帧写盘后立即 _exit；
    // 失败就退回裸地址，不会让崩溃处理更糟。
    for (int i = 0; i < count; i++) {
        uintptr_t addr = slStripPAC((uintptr_t)frames[i]);
        Dl_info info;
        memset(&info, 0, sizeof(info));
        if (dladdr((void *)addr, &info) == 0) continue;
        const char *fname = info.dli_fname ? strrchr(info.dli_fname, '/') : NULL;
        fname = fname ? fname + 1 : (info.dli_fname ? info.dli_fname : "?");
        uintptr_t base = (uintptr_t)info.dli_fbase;
        unsigned long long off = addr > base ? (unsigned long long)(addr - base) : 0;
        char f[320];
        size_t m = slAppendStr(f, 0, sizeof(f), "F ");
        m = slAppendHex(f, m, sizeof(f), (unsigned long long)addr);
        m = slAppendStr(f, m, sizeof(f), " ");
        m = slAppendStr(f, m, sizeof(f), fname);
        m = slAppendStr(f, m, sizeof(f), "+0x");
        m = slAppendHex(f, m, sizeof(f), off);
        if (info.dli_sname) {
            m = slAppendStr(f, m, sizeof(f), " ");
            m = slAppendStr(f, m, sizeof(f), info.dli_sname);
        }
        slAppendStr(f, m, sizeof(f), "\n");
        if (fd >= 0) write(fd, f, strlen(f));
    }
    if (fd >= 0) fsync(fd);
    if (closeWhenDone && fd >= 0) close(fd);

    // 恢复默认处理并把信号重新抛给自己。
    // 上游 LiveContainer 根本没有信号处理器，guest 崩了就是真崩，iOS 照常写
    // crash report。SLtool 需要 journal 给应用内提示，但原来的 _exit(70) 会把
    // 进程伪装成正常退出，系统因此不生成 309 报告 —— 崩溃现场反而彻底丢了。
    // 落盘后 re-raise，日志和 crash report 两者兼得。
    struct sigaction dfl;
    memset(&dfl, 0, sizeof(dfl));
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(sig, &dfl, NULL);
    raise(sig);

    // 万一重新抛信号没生效（信号被屏蔽等），退回原行为，避免死循环。
    _exit(70);
}

static void slInstallSignalHandlers(void) {
    static const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP };
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_sigaction = slSignalHandler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        sigaction(signals[i], &action, NULL);
    }
}

/// guest 抛 ObjC 异常时（很多 App 启动失败是 NSException），把原因和符号化栈落盘。
/// 注意：LCBootstrap.m:633 会把 NSSetUncaughtExceptionHandler rebind 成 no-op，
/// 所以 SLtool 自己装的这个 handler 实际上收不到 guest 的异常；真正生效的是
/// LC 的 exceptionHandler，它必须主动调用 slGuestJournalWriteException 才能把
/// 原因写进来。这个 handler 保留给「LC 尚未接管、还没 rebind」的早期异常。
static void slExceptionHandler(NSException *exception) {
    slGuestJournalWriteException(exception);
}

void slGuestJournalMarkBackground(void) {
    // 只记一条标记行；不与信号处理器共用 B 前缀（那是 backtrace 帧地址）。
    const char *line = "G 1\n";
    if (gJournalFD >= 0) {
        write(gJournalFD, line, strlen(line));
        fsync(gJournalFD);   // 划掉进程前必须落盘，否则下次读不到
    }
    // 单开模式下 SwiftUI 已经不在进程里，RootView 的 scenePhase 不会触发，
    // 必须由 guest 自己补写宿主后台标记；否则用户划掉 App 后下次启动
    // 仍会把 boot 阶段的终止误判成 amfid 强杀。
    slHostSessionMarkBackgrounded();
}

void slGuestJournalWriteException(NSException *exception) {
    if (!exception) return;
    @try {
        // 符号化栈可能很长，取前 12 帧足够定位；reason 里可能有换行，压成一行
        NSArray *symbols = exception.callStackSymbols;
        NSUInteger count = symbols.count < 12 ? symbols.count : 12;
        NSMutableArray *frames = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            [frames addObject:symbols[i]];
        }
        NSString *stack = [frames componentsJoinedByString:@" | "];
        NSString *reason = [[exception.reason ?: @"-" componentsSeparatedByCharactersInSet:
                             [NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
        NSString *text = [NSString stringWithFormat:@"X exception stage=%s name=%@ reason=%@\nX stack %@\n",
                          gStage, exception.name ?: @"-", reason, stack];
        slJournalAppend(text.UTF8String);
        if (gJournalFD >= 0) fsync(gJournalFD);
    } @catch (__unused NSException *ignored) {
    }
}

#pragma mark - 读写日记

static NSString *slCachesDirectory(NSString *hostHome) {
    NSString *caches = [hostHome stringByAppendingPathComponent:@"Library/Caches"];
    [[NSFileManager defaultManager] createDirectoryAtPath:caches
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    return caches;
}

static NSString *slJournalPath(void) {
    return [gCachesDir stringByAppendingPathComponent:@"sl-guest.log"];
}

static NSString *slFailurePath(void) {
    return [gCachesDir stringByAppendingPathComponent:@"sl-guest-failures"];
}

static NSInteger slReadFailures(void) {
    NSString *text = [NSString stringWithContentsOfFile:slFailurePath()
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    return text.integerValue;
}

static void slWriteFailures(NSInteger value) {
    [[NSString stringWithFormat:@"%ld", (long)value] writeToFile:slFailurePath()
                                                      atomically:YES
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
}

/// 加载策略编号（0/1/2），只增不减：某条路一直崩，下次就换下一条。
/// 一旦某条路真的把 guest 跑起来了（日记里有 alive），就停在那条，不再往前换。
static NSString *const slLoadModeKey = @"slGuestLoadMode";

static int slReadLoadMode(void) {
    NSInteger value = [NSUserDefaults.standardUserDefaults integerForKey:slLoadModeKey];
    if (value < 0) value = 0;
    if (value > 2) value = 2;
    return (int)value;
}

static void slBumpLoadMode(void) {
    int value = slReadLoadMode();
    if (value >= 2) return;
    value += 1;
    [NSUserDefaults.standardUserDefaults setInteger:value forKey:slLoadModeKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

static NSString *slDescribeSignal(NSInteger sig) {
    switch (sig) {
        case SIGSEGV: return @"SIGSEGV（内存访问违规）";
        case SIGBUS:  return @"SIGBUS（内存映射/代码页失效）";
        case SIGILL:  return @"SIGILL（非法指令，通常是架构不匹配或代码签名被拒后跳到无效页）";
        case SIGABRT: return @"SIGABRT（主动中止，常见为断言/异常未捕获）";
        case SIGFPE:  return @"SIGFPE（算术异常）";
        case SIGTRAP: return @"SIGTRAP（断点/调试陷阱）";
        default:      return [NSString stringWithFormat:@"信号 %ld", (long)sig];
    }
}

/// 从上次的日记里解析出：最后阶段、是否崩溃、崩溃信号、是否正常结束
static NSString *slBuildFailureReport(NSString *journal,
                                      NSString *lastStage,
                                      BOOL crashed,
                                      NSInteger sig,
                                      BOOL ended,
                                      BOOL reachedMain) {
    NSMutableString *report = [NSMutableString string];

    if (crashed) {
        [report appendFormat:@"容器应用在「%@」阶段崩溃：%@。", lastStage, slDescribeSignal(sig)];
        if ([lastStage isEqualToString:@"entered-main"]) {
            [report appendString:@"\n说明 dyld 已经把主程序交出去了（签名与加载这一关全部通过），"
                                  "是应用进入自己的 main 之后崩的。这不是 SLtool 的签名问题。"];
            [report appendString:@"\n如果下面有「异常详情」，那就是应用抛出的真实原因"
                                  "（常见于该 App 依赖越狱环境、私有接口或做了容器检测）。"];
            [report appendString:@"\n「调用栈」是崩溃当场记录的真实函数符号：首帧就是触发终止的函数，"
                                  "据此可以直接定位是应用自身的哪段逻辑，不必再猜。"];
        }
    } else if (!ended) {
        if (reachedMain) {
            [report appendString:@"容器应用已经完成签名校验并进入自身的 main，但随后立刻被系统终止（没有信号、没有退出码）。"];
            [report appendString:@"\n注意：能进到 main 说明 dyld 与代码页签名这一关已经通过，"
                                  "如果下方启动快照里 matched=1、host.cms=1、inFile=1，"
                                  "那么证书身份是一致的，换证书解决不了这个问题。"];
            [report appendString:@"\n最常见的原因是应用自身在启动阶段就主动退出："
                                  "容器检测 / 越狱检测 / 签名与设备绑定校验 / 依赖的私有框架缺失。"
                                  "本身就带容器功能的 App（例如另一个容器类工具）在容器里再套一层时尤其容易这样。"];
            [report appendString:@"\n只有确认快照里 matched=0 时才需要「设置 → 容器签名证书 → 用自建证书重签并重装 SLtool」。"];
            [report appendString:@"\n如果应用带独立的签名/设备绑定校验，需要它自己的校验通过才能运行，"
                                  "这一层容器无法绕过。"];
        } else {
            [report appendFormat:@"容器应用在「%@」阶段被系统强制终止（没有任何返回信息）。", lastStage];
            BOOL inDlopen = [lastStage hasPrefix:@"dlopen"];
            if (inDlopen) {
                [report appendString:@"\n「dlopen 阶段直接消失、收不到信号」只有一个机制：内核的 cs_invalid_page()。"
                                      "它发现正在映射的代码页没有通过签名验证，直接 kill(SIGKILL)，"
                                      "用户态连信号都拿不到。"];
                [report appendString:@"\n最常见的触发方式是「跳过了签名登记、却没有接管 mmap」——"
                                      "即把 fcntl(F_ADDFILESIGS_RETURN) 改成直接成功，"
                                      "内核于是从没验证过这些页，第一次映射就杀进程。"];
                [report appendString:@"\n本版已把这条组合从加载策略里删除；若仍停在这里，"
                                      "说明这份签名本身不被内核接受（页哈希 / 证书链 / 描述文件其中之一）。"];
            } else {
                [report appendString:@"\n这种没有信号的终止一般来自内核：代码页的签名校验（amfid）拒绝执行，"
                                      "或者进程占用内存超限。"];
            }
        }
    }

    // 附上崩溃时的调用栈：用启动时记下的镜像基址把裸地址归到模块并算出偏移
    NSMutableArray<NSArray *> *modules = [NSMutableArray array];   // @[base, name]
    NSMutableArray<NSString *> *frames = [NSMutableArray array];
    for (NSString *line in [journal componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"M "]) {
            NSArray *parts = [[line substringFromIndex:2] componentsSeparatedByString:@" "];
            if (parts.count >= 2) {
                // strtoull 认 0x 前缀；NSScanner 的 scanHexLongLong: 不认，
                // 之前所有 base 都被解成 0，才导致全部帧误落到 SLtoolM。
                unsigned long long base = strtoull([parts[0] UTF8String], NULL, 0);
                if (base > 0) [modules addObject:@[@(base), parts[1]]];
            }
        } else if ([line hasPrefix:@"F "]) {
            // 崩溃当场 dladdr 得到的真实符号，优先级最高
            if (frames.count < 32) [frames addObject:[line substringFromIndex:2]];
        }
    }
    if (frames.count > 0) {
        [report appendFormat:@"\n调用栈：%@", [frames componentsJoinedByString:@"\n  "]];
        // TCC 的隐私违规终止有唯一标识，直接钉死根因，不必再逐帧分析
        for (NSString *frame in frames) {
            if ([frame containsString:@"CRASHING_DUE_TO_PRIVACY_VIOLATION"] ||
                [frame containsString:@"tccd_send"]) {
                [report appendString:@"\n已识别：TCC 隐私违规终止。guest 调用了相机/麦克风/相册等受保护 API，"
                                      "但宿主 Info.plist 缺少对应的 NS*UsageDescription。"
                                      "本版已补齐全部 33 个权限描述键；"
                                      "若仍出现，说明缺的是新版键，把调用栈发来即可。"];
                break;
            }
        }
    } else {
        // 没有 F 行（老 journal / dladdr 失败）才退回地址 + 镜像表匹配
        NSMutableArray<NSString *> *rawFrames = [NSMutableArray array];
        for (NSString *line in [journal componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"B "] && rawFrames.count < 32) {
                [rawFrames addObject:[line substringFromIndex:2]];
            }
        }
        if (rawFrames.count > 0) {
            NSMutableArray<NSString *> *pretty = [NSMutableArray array];
            for (NSString *frame in rawFrames) {
                unsigned long long addr = strtoull(frame.UTF8String, NULL, 0);
                NSString *where = @"";
                unsigned long long bestBase = 0;
                NSString *bestName = nil;
                for (NSArray *m in modules) {
                    unsigned long long base = [m[0] unsignedLongLongValue];
                    if (base <= addr && base >= bestBase) {
                        bestBase = base;
                        bestName = m[1];
                    }
                }
                if (bestName) {
                    where = [NSString stringWithFormat:@" (%@+0x%llx)", bestName.lastPathComponent,
                             addr - bestBase];
                }
                [pretty addObject:[frame stringByAppendingString:where]];
            }
            [report appendFormat:@"\n调用栈（地址）：%@", [pretty componentsJoinedByString:@" "]];
        }
    }
    for (NSString *line in [journal componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"X exception "]) {
            [report appendFormat:@"\n异常详情：%@", [line substringFromIndex:12]];
        } else if ([line hasPrefix:@"X stack "]) {
            NSString *stack = [line substringFromIndex:8];
            NSArray *frames = [stack componentsSeparatedByString:@" | "];
            NSMutableString *pretty = [NSMutableString string];
            for (NSString *frame in frames) {
                [pretty appendFormat:@"\n  %@", frame];
            }
            [report appendFormat:@"\n异常调用栈（符号化）：%@", pretty];
        }
    }
    return report;
}

#pragma mark - 对外接口

void slGuestJournalBegin(NSString *hostHomeDirectory) {
    @autoreleasepool {
        if (gJournalFD >= 0) { close(gJournalFD); gJournalFD = -1; }
        gCachesDir = hostHomeDirectory.length > 0 ? slCachesDirectory(hostHomeDirectory) : nil;
        if (!gCachesDir) return;

        NSString *journalPath = slJournalPath();
        NSString *previous = [NSString stringWithContentsOfFile:journalPath
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];

        BOOL ended = NO, crashed = NO, hasStage = NO, wentBackground = NO;
        NSInteger sig = 0;
        long long beginTime = 0;
        NSString *lastStage = nil;

        if (previous.length > 0) {
            for (NSString *line in [previous componentsSeparatedByString:@"\n"]) {
                if ([line hasPrefix:@"BEGIN "]) {
                    beginTime = [[line substringFromIndex:6] longLongValue];
                } else if ([line hasPrefix:@"S "]) {
                    hasStage = YES;
                    lastStage = [line substringFromIndex:2];
                } else if ([line hasPrefix:@"X sig="]) {
                    crashed = YES;
                    // X sig=<n> addr=... stage=...
                    NSScanner *scanner = [NSScanner scannerWithString:line];
                    [scanner scanUpToString:@"sig=" intoString:NULL];
                    [scanner scanString:@"sig=" intoString:NULL];
                    NSInteger value = 0;
                    if ([scanner scanInteger:&value]) sig = value;
                    NSString *stage = nil;
                    NSRange range = [line rangeOfString:@"stage="];
                    if (range.location != NSNotFound) {
                        stage = [line substringFromIndex:NSMaxRange(range)];
                        stage = [stage componentsSeparatedByString:@"\n"].firstObject;
                    }
                    if (stage.length > 0) lastStage = stage;
                } else if ([line hasPrefix:@"X exception"]) {
                    crashed = YES;
                    NSString *stage = nil;
                    NSRange range = [line rangeOfString:@"stage="];
                    if (range.location != NSNotFound) {
                        stage = [line substringFromIndex:NSMaxRange(range)];
                        stage = [stage componentsSeparatedByString:@" "].firstObject;
                    }
                    if (stage.length > 0) lastStage = stage;
                } else if ([line hasPrefix:@"E "]) {
                    ended = YES;
                } else if ([line hasPrefix:@"G "]) {
                    // 上次 guest 收到过切后台通知 → 它真的活着跑起来了。
                    // 用户点启动后立刻划掉 APP 就走这条，不能算"进去即死"。
                    wentBackground = YES;
                }
            }
        }
        if (lastStage.length == 0) lastStage = @"init";
        // 只有 BEGIN 一条：上次是"主动放弃进入 guest"（没有用户意图/被崩溃保护拦下），
        // 不是一次真实运行，不能算作失败
        if (!hasStage && !crashed && !ended) previous = @"";

        // 心跳标记（alive）是在 guest 的 main 里跑起来 2 秒后写的：
        //   entered-main + alive  → 真的跑起来了，之后被杀属于正常退出/系统回收
        //   entered-main 但没 alive → 进去即死（内核拒绝执行代码页），必须当作启动失败
        BOOL stayedAlive = [lastStage hasPrefix:@"alive"];
        // 切后台是比心跳更强的"真的跑起来过"证据：内核 cs_invalid_page 在 guest
        // 第一条指令就 SIGKILL，不可能收到 UIKit 的 didEnterBackground。
        BOOL ranSuccessfully = stayedAlive || wentBackground;
        BOOL reachedMain = [lastStage isEqualToString:@"entered-main"] || ranSuccessfully;
        // 宿主在上次 guest 启动之后切过后台（随后被用户从多任务里划掉）：
        // guest 是被系统连带终止的，停在 boot 阶段并不代表签名/内存失败。
        // 不识别这一种，会把「用户主动退出」误报成 amfid 强杀，还会把加载策略
        // 一级级往上推，最后变成点启动黑屏。
        BOOL hostLeftAfterBegin = NO;
        if (beginTime > 0) {
            NSString *markerPath = [gCachesDir stringByAppendingPathComponent:@"sl-host-backgrounded"];
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:markerPath error:nil];
            NSDate *modified = attrs[NSFileModificationDate];
            if (modified && modified.timeIntervalSince1970 >= (double)beginTime - 1) {
                hostLeftAfterBegin = YES;
            }
            if (attrs) {
                [[NSFileManager defaultManager] removeItemAtPath:markerPath error:nil];
            }
        }

        // 同一次失败的 journal 只报一次。用户划掉 App、重开宿主但没重试启动时，
        // journal 还是同一条，重复报错会让人以为「每次打开都失败」。
        BOOL alreadyReported = NO;
        NSString *reportedPath = [gCachesDir stringByAppendingPathComponent:@"sl-journal-reported"];
        if (beginTime > 0) {
            NSString *reported = [NSString stringWithContentsOfFile:reportedPath
                                                           encoding:NSUTF8StringEncoding
                                                              error:nil];
            alreadyReported = (reported.longLongValue == beginTime);
        }
        BOOL previousFailed = previous.length > 0
            && !ended && !ranSuccessfully && !hostLeftAfterBegin;
        BOOL staleRepeat = previousFailed && alreadyReported;

        NSInteger failures = slReadFailures();
        if (previous.length > 0) {
            if (ended || ranSuccessfully || hostLeftAfterBegin || staleRepeat) {
                // staleRepeat：这次只是重开宿主，并没有重新启动 guest，失败不该再累计
                failures = 0;
            } else {
                failures += 1;
                // 上次没跑起来（含"进了 main 立刻死"）：换下一条加载策略再试。
                // 真的跑起来过（alive / 切后台）就不动，保持当前这条路。
                slBumpLoadMode();
            }
            slWriteFailures(failures);
            if (hostLeftAfterBegin) {
                // 因误判升上去的加载策略也一并拨回默认，避免黑屏持续
                [NSUserDefaults.standardUserDefaults setInteger:0 forKey:slLoadModeKey];
                [NSUserDefaults.standardUserDefaults synchronize];
            }
        }

        gBlocked = failures >= SLMaxConsecutiveFailures;
        gPrevReport = nil;
        if (previousFailed && !staleRepeat) {
            gPrevReport = slBuildFailureReport(previous, lastStage, crashed, sig, ended, reachedMain);
            if (gBlocked) {
                gPrevReport = [[NSString stringWithFormat:
                                @"连续 %ld 次启动失败，已暂停自动重试（避免一直闪退）。\n\n%@",
                                (long)failures, gPrevReport] mutableCopy];
            }
            if (beginTime > 0) {
                [[NSString stringWithFormat:@"%lld", beginTime] writeToFile:reportedPath
                                                                 atomically:YES
                                                                   encoding:NSUTF8StringEncoding
                                                                      error:nil];
            }
        }

    }
}

void slHostSessionMarkBackgrounded(void) {
    @autoreleasepool {
        if (!gCachesDir) {
            gCachesDir = slCachesDirectory(NSHomeDirectory());
        }
        // 单开模式下这段代码跑在 guest 里，gCachesDir 已由 Activate 指向宿主缓存目录
        if (!gCachesDir) return;
        NSString *markerPath = [gCachesDir stringByAppendingPathComponent:@"sl-host-backgrounded"];
        NSString *text = [NSString stringWithFormat:@"%lld", (long long)time(NULL)];
        [text writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

void slGuestJournalActivate(NSString *hostHomeDirectory) {
    @autoreleasepool {
        // 宿主冷启动时 Begin 已经设过 gCachesDir；这里再兜一次底。
        if (!gCachesDir) {
            gCachesDir = hostHomeDirectory.length > 0 ? slCachesDirectory(hostHomeDirectory) : nil;
        }
        if (!gCachesDir) return;
        if (gJournalFD >= 0) { close(gJournalFD); gJournalFD = -1; }

        // 开一份新的日记（覆盖上次）
        NSString *journalPath = slJournalPath();
        gJournalFD = open(journalPath.fileSystemRepresentation,
                          O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
        char head[96];
        size_t n = slAppendStr(head, 0, sizeof(head), "BEGIN ");
        n = slAppendInt(head, n, sizeof(head), (long long)time(NULL));
        n = slAppendStr(head, n, sizeof(head), "\n");
        if (gJournalFD >= 0) write(gJournalFD, head, strlen(head));

        // 记下当前所有镜像的加载基址。崩溃时只写得出裸地址，靠这张表就能
        // 把 0x102a3bf48 这类地址归到宿主 / guest / 系统框架，并算出模块内偏移。
        uint32_t imageCount = _dyld_image_count();
        for (uint32_t i = 0; i < imageCount; i++) {
            const struct mach_header *header = _dyld_get_image_header(i);
            const char *name = _dyld_get_image_name(i);
            if (!header || !name) continue;
            char mline[640];
            size_t p = slAppendStr(mline, 0, sizeof(mline), "M ");
            p = slAppendHex(mline, p, sizeof(mline), (unsigned long long)(uintptr_t)header);
            p = slAppendStr(mline, p, sizeof(mline), " ");
            p = slAppendStr(mline, p, sizeof(mline), name);
            slAppendStr(mline, p, sizeof(mline), "\n");  // 缺了它，所有镜像会粘成一行
            if (gJournalFD >= 0) write(gJournalFD, mline, strlen(mline));
        }

        // 信号/异常都要抓：guest 崩在 dyld 里是信号，崩在 App 里多半是异常
        NSSetUncaughtExceptionHandler(&slExceptionHandler);
        slInstallSignalHandlers();
    }
}

BOOL slGuestJournalPreviousRunFailed(void) {
    return gPrevReport.length > 0;
}

NSString *_Nullable slGuestJournalPreviousFailureReport(void) {
    return gPrevReport;
}

int slGuestJournalLoadMode(void) {
    return slReadLoadMode();
}

void slGuestJournalResetLoadMode(void) {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:slLoadModeKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

BOOL slGuestJournalShouldBlockLaunch(void) {
    return gBlocked;
}

/// 阶段回传：appex 对容器可能完全没有写权限（实测 journal fd 打不开），
/// 这时文件通道全废，但 notify 仍可用。把阶段名映射成编号直接送到宿主 trace。
static void slPublishStageNotification(const char *stage) {
    static const struct { const char *name; int code; } table[] = {
        {"invoke", 1}, {"bundle", 2}, {"hooks", 3}, {"dlopen", 4},
        {"dlopen-returned", 5}, {"entry", 6}, {"entered-main", 7},
        {"alive", 8}, {"window-scene", 9},
    };
    int code = 0;
    for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
        if (strcmp(stage, table[i].name) == 0) { code = table[i].code; break; }
    }
    if (code == 0) return;
    int token = 0;
    if (notify_register_check("com.hoko20.sltool.lp.diag.stage", &token) == NOTIFY_STATUS_OK) {
        notify_set_state(token, (uint64_t)code);
        notify_post("com.hoko20.sltool.lp.diag.stage");
    }
}

void slGuestJournalMarkStage(const char *stage) {
    if (!stage) return;
    strncpy(gStage, stage, sizeof(gStage) - 1);
    gStage[sizeof(gStage) - 1] = '\0';
    char line[96];
    size_t n = slAppendStr(line, 0, sizeof(line), "S ");
    n = slAppendStr(line, n, sizeof(line), gStage);
    n = slAppendStr(line, n, sizeof(line), "\n");
    if (gJournalFD >= 0) {
        write(gJournalFD, line, strlen(line));
        fsync(gJournalFD);   // 被强杀时页面缓存可能丢，这里落盘
    }
    slPublishStageNotification(stage);
}

void slGuestJournalWriteInfo(const char *text) {
    if (!text) return;
    char line[512];
    size_t n = slAppendStr(line, 0, sizeof(line), "I ");
    n = slAppendStr(line, n, sizeof(line), text);
    slAppendStr(line, n, sizeof(line), "\n");
    if (gJournalFD >= 0) {
        write(gJournalFD, line, strlen(line));
        fsync(gJournalFD);   // 进程可能在 dlopen 阶段被 SIGKILL，必须立即落盘
    }
}

void slGuestJournalFinish(int resultCode) {
    char line[64];
    size_t n = slAppendStr(line, 0, sizeof(line), "E ");
    n = slAppendInt(line, n, sizeof(line), resultCode);
    n = slAppendStr(line, n, sizeof(line), "\n");
    if (gJournalFD >= 0) {
        write(gJournalFD, line, strlen(line));
        fsync(gJournalFD);
        close(gJournalFD);
        gJournalFD = -1;
    }
    // LiveContainerMain 返回说明 guest 没能接管进程，这次不算崩溃循环，清零
    slWriteFailures(0);
    gPrevReport = nil;
    gBlocked = NO;
}

void slGuestJournalAbort(void) {
    if (gJournalFD >= 0) {
        const char *end = "E 0\n";
        write(gJournalFD, end, strlen(end));
        fsync(gJournalFD);
        close(gJournalFD);
        gJournalFD = -1;
    } else if (gCachesDir) {
        // 宿主冷启动只调用 Begin（不装信号处理器、不打开日记）。
        // "这次是主动放弃进 guest"仍要写进日记，否则下次会把同一次失败重复计数。
        int fd = open(slJournalPath().fileSystemRepresentation,
                      O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            write(fd, "E 0\n", 4);
            fsync(fd);
            close(fd);
        }
    }
    // 不清失败计数：abort 是"这次没进 guest"，本身不加也不减。
    // 清零会让"连续失败保护"每次都失效，用户又能无限点出闪退。
    // 注意：这里也不清 gPrevReport —— 本次宿主界面还要把它显示出来
}

void slGuestJournalAcknowledge(void) {
    // 界面已经把错误展示给用户：内存里的报告可以放下，但文件必须留着。
    // 诊断文件要读它（阶段/调用栈），下次 Begin 也靠 reported 标记去重，
    // 不会因为文件还在就重复报同一次失败。
    if (gJournalFD >= 0) { close(gJournalFD); gJournalFD = -1; }
    gPrevReport = nil;
    gBlocked = NO;
}

void slGuestJournalClear(void) {
    if (gJournalFD >= 0) { close(gJournalFD); gJournalFD = -1; }
    gPrevReport = nil;
    gBlocked = NO;
    if (gCachesDir) {
        [[NSFileManager defaultManager] removeItemAtPath:slJournalPath() error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:slFailurePath() error:nil];
    }
}

#pragma mark - 意图标记兜底（LiveProcess.appex）

/// LCBootstrap 的 alive 心跳（进 main 后 2 秒）与后台观察者都会调用它。
/// 真正的实现在 SLContainerRuntime.m，但 LiveProcess.appex 只编译本文件，
/// 不包含那个文件；appex 又用 `-undefined dynamic_lookup` 链接，构建期不报错，
/// 于是心跳触发的那一刻动态绑定失败、进程直接退出 —— 表现就是
/// 「窗口打开约 2 秒后自动消失」。这里提供弱定义兜底，宿主链接时强符号优先。
__attribute__((weak)) void slClearGuestIntentMarker(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SLGuestIntent.plist"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}
