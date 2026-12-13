// LoadControl runtime for the SignInject tool.
//
// Injected as LC_LOAD_DYLIB into the host app's main executable. On launch it
// reads SILoaderConfig.json embedded next to it in .app/, dlopen()s enabled
// plugins in order, and installs signal handlers. If a plugin causes repeated
// crashes inside a short window it writes a disable marker into the app's
// sandbox so the next launch skips that plugin (crash self-heal / safe mode).
//
// Kept dependency-free (Foundation + libSystem only) so it can be compiled by
// CI as a standalone dynamic library and signed together with the host IPA.

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <signal.h>
#import <unistd.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <sys/ucontext.h>
#import <string.h>
#import <time.h>

#pragma mark - Globals

static NSString *const kConfigName = @"SILoaderConfig.json";
static NSString *const kSandboxDir = @"Library/Application Support/SILoader";
static NSString *const kCrashLog = @"crash.log";
static NSString *const kDisabledPrefix = @"disabled.";
static NSString *const kLoaderMarker = @"SILoader.dylib";

/** Absolute paths of plugins we dlopen, indexed for crash attribution. */
static NSMutableArray<NSString *> *gLoadedPluginPaths = nil;
static NSArray<NSDictionary *> *gPluginConfig = nil;
static BOOL gSelfHeal = YES;
static NSTimeInterval gWindow = 120;
static NSInteger gThreshold = 3;

#pragma mark - Paths

/** Directory containing this dylib (the host .app/Frameworks). */
static NSString *SILoaderDir(void) {
    Dl_info info;
    if (dladdr((void *)SILoaderDir, &info) && info.dli_fname) {
        return [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    }
    return @"";
}

/** Host .app directory (parent of Frameworks). */
static NSString *SIAppDir(void) {
    NSString *dir = SILoaderDir();
    if ([dir.lastPathComponent isEqualToString:@"Frameworks"]) {
        return [dir stringByDeletingLastPathComponent];
    }
    return dir;
}

static NSString *SISandboxDir(void) {
    NSString *home = NSHomeDirectory() ?: @"";
    return [home stringByAppendingPathComponent:kSandboxDir];
}

static NSString *SIDisableMarkerPath(NSString *pluginName) {
    return [SISandboxDir() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@%@", kDisabledPrefix, pluginName]];
}

#pragma mark - Config

static NSArray<NSDictionary *> *SIReadConfig(BOOL *selfHeal, NSTimeInterval *window, NSInteger *threshold) {
    NSString *path = [SIAppDir() stringByAppendingPathComponent:kConfigName];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @[];
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]]) return @[];

    NSNumber *heal = root[@"crashSelfHeal"];
    NSNumber *win = root[@"crashWindow"];
    NSNumber *thr = root[@"crashThreshold"];
    if (selfHeal) *selfHeal = heal ? heal.boolValue : YES;
    if (window) *window = win ? win.doubleValue : 120;
    if (threshold) *threshold = thr ? thr.integerValue : 3;

    NSArray *plugins = root[@"plugins"];
    if (![plugins isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *sorted = [plugins mutableCopy];
    [sorted sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger oa = [a[@"order"] integerValue];
        NSInteger ob = [b[@"order"] integerValue];
        return oa < ob ? NSOrderedAscending : (oa > ob ? NSOrderedDescending : NSOrderedSame);
    }];
    return sorted;
}

#pragma mark - Crash guard

static void SIEnsureSandboxDir(void) {
    NSString *dir = SISandboxDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                           attributes:nil
                                                error:nil];
}

/** Returns the loaded-plugin name whose image contains the given address, or nil. */
static NSString *SIPluginForAddress(void *addr) {
    Dl_info info;
    if (!dladdr(addr, &info) || !info.dli_fname) return nil;
    NSString *path = [NSString stringWithUTF8String:info.dli_fname];
    NSString *name = path.lastPathComponent;
    for (NSString *loaded in gLoadedPluginPaths) {
        if ([loaded.lastPathComponent isEqualToString:name]) return name;
    }
    return nil;
}

/**
 * Called from the signal handler. Appends a crash line and, when a plugin
 * crosses the threshold inside the window, writes a disable marker so the
 * next launch skips it. Uses only C I/O + small Foundation calls (safe enough
 * for a crash path in practice; this mirrors common tweak crash guards).
 */
static void SIRecordCrash(void *addr) {
    NSString *plugin = SIPluginForAddress(addr);
    if (!plugin || !gSelfHeal) return;

    SIEnsureSandboxDir();
    NSString *logPath = [SISandboxDir() stringByAppendingPathComponent:kCrashLog];
    time_t now = time(NULL);
    NSString *line = [NSString stringWithFormat:@"%ld|%@\n", (long)now, plugin];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (!fh) {
        [[NSData data] writeToFile:logPath atomically:YES];
        fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    }
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }

    // Count this plugin's crashes inside the window.
    NSString *content = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSInteger hits = 0;
    for (NSString *row in [content componentsSeparatedByString:@"\n"]) {
        NSArray *parts = [row componentsSeparatedByString:@"|"];
        if (parts.count != 2 || ![parts[1] isEqualToString:plugin]) continue;
        time_t t = (time_t)[parts[0] longLongValue];
        if (now - t <= (time_t)gWindow) hits++;
    }
    if (hits >= gThreshold) {
        [[NSData data] writeToFile:SIDisableMarkerPath(plugin) atomically:YES];
    }
}

#pragma mark - Signal handlers

static struct sigaction gOldActions[NSIG];
static BOOL gHandlersInstalled = NO;

static void SISignalHandler(int sig, siginfo_t *info, void *context) {
    void *addr = info ? info->si_addr : NULL;
    // Prefer the faulting PC from ucontext when available.
    if (context) {
        ucontext_t *uc = (ucontext_t *)context;
#if defined(__arm64__) || defined(__aarch64__)
        addr = (void *)(uintptr_t)uc->uc_mcontext.pc;
#elif defined(__arm__)
        addr = (void *)(uintptr_t)uc->uc_mcontext.arm_pc;
#else
        addr = NULL;
#endif
    }
    SIRecordCrash(addr);

    // Chain to the previous handler (or restore default and re-raise).
    struct sigaction old = gOldActions[sig];
    if (old.sa_flags & SA_SIGINFO) {
        if (old.sa_sigaction) old.sa_sigaction(sig, info, context);
    } else if (old.sa_handler == SIG_DFL || old.sa_handler == SIG_IGN) {
        sigaction(sig, &old, NULL);
        raise(sig);
    } else if (old.sa_handler) {
        old.sa_handler(sig);
    }
}

static void SIInstallCrashGuard(void) {
    if (gHandlersInstalled) return;
    gHandlersInstalled = YES;
    int signals[] = {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE};
    for (int i = 0; i < 5; i++) {
        int sig = signals[i];
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = SISignalHandler;
        sa.sa_flags = SA_SIGINFO | SA_NODEFER;
        sigemptyset(&sa.sa_mask);
        sigaction(sig, &sa, &gOldActions[sig]);
    }

    // Also catch Objective-C exceptions (the common tweak crash source).
    NSSetUncaughtExceptionHandler(^(NSException *exception) {
        NSArray *frames = [exception callStackSymbols];
        for (NSString *frame in frames) {
            // Extract hex addresses and ask dladdr which plugin owns them.
            NSRange br = [frame rangeOfString:@"0x"];
            if (br.location == NSNotFound) continue;
            NSString *hex = [[frame substringFromIndex:br.location]
                             componentsSeparatedByString:@" "].firstObject;
            if (!hex) continue;
            void *addr = (void *)(uintptr_t)strtoull([hex UTF8String], NULL, 16);
            NSString *plugin = SIPluginForAddress(addr);
            if (plugin) { SIRecordCrash(addr); break; }
        }
    });
}

#pragma mark - Plugin loading

static void SILoadPlugins(void) {
    SIEnsureSandboxDir();
    gLoadedPluginPaths = [NSMutableArray array];

    NSString *frameworks = SILoaderDir();
    for (NSDictionary *plugin in gPluginConfig) {
        if (![plugin isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = plugin[@"fileName"];
        BOOL enabled = [plugin[@"enabled"] boolValue];
        BOOL autoDisabled = [plugin[@"autoDisabled"] boolValue];
        if (!enabled || !name) continue;

        // Crash-guard disable marker wins over embedded config.
        if ([[NSFileManager defaultManager] fileExistsAtPath:SIDisableMarkerPath(name)]) {
            autoDisabled = YES;
        }
        if (autoDisabled) continue;

        NSString *path = [frameworks stringByAppendingPathComponent:name];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;

        void *handle = dlopen([path UTF8String], RTLD_NOW | RTLD_GLOBAL);
        if (handle) {
            [gLoadedPluginPaths addObject:path];
        }
    }
}

#pragma mark - Entry point

__attribute__((constructor)) static void SILoaderInit(void) {
    @autoreleasepool {
        gPluginConfig = SIReadConfig(&gSelfHeal, &gWindow, &gThreshold);
        if (gSelfHeal) SIInstallCrashGuard();
        SILoadPlugins();
    }
}
