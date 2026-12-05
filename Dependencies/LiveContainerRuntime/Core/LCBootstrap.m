#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"
#import "dyld_bypass_validation.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdlib.h>
#include <notify.h>
#include "litehook.h"
#import "Tweaks.h"
#include <mach-o/ldsyms.h>

// SLtool: guest 启动阶段埋点（实现在 SLtool/Core/ContainerRuntime/SLGuestJournal.m）。
// guest 崩在 dyld 里时进程直接被信号杀掉，宿主拿不到任何返回值，
// 只能靠这些「最后走到哪一步」的记录来判断死因。用 extern 声明避免依赖头文件搜索路径。
extern void slGuestJournalMarkStage(const char *stage);
extern void slGuestJournalWriteInfo(const char *text);
extern void slGuestJournalBegin(NSString *hostHomeDirectory);
extern void slGuestJournalActivate(NSString *hostHomeDirectory);
extern BOOL slGuestJournalIsActive(void);
extern void slGuestJournalFinish(int resultCode);
/// guest 收到切后台通知时记一条标记：证明进程真的活着跑起来过，
/// 用来把「用户点启动后立刻划掉」和「进去即死」区分开（见 SLGuestJournal.h）。
extern void slGuestJournalMarkBackground(void);
/// guest 抛未捕获异常时把原因写进 journal。LC 原来只把 reason 写进 lcUserDefaults，
/// 但 SIGABRT 后信号处理器 _exit(70)，LiveContainerMain 永不返回，宿主读不到那份 error。
/// 这是「只看到 SIGABRT、看不到真正异常原因」的根因，必须在这里转发。
extern void slGuestJournalWriteException(NSException *exception);
/// guest 真的活下来了，抹掉「正在接管」的意图记号（实现在 SLContainerRuntime.m）
extern void slClearGuestIntentMarker(void);
/// LC 原版由 TweakLoader 在 guest dlopen 时触发；SLtool 链进宿主后需在这里显式调用
extern void UIKitGuestHooksInit(void);
/// LC 原版由 TweakLoader.dylib 的 constructor 在 guest dlopen 时加载用户 dylib 插件；
/// SLtool 链进宿主后由这里显式调用，时机同样是 guest 已加载、main 尚未进入。
extern void SLLoadGuestTweaks(void);

extern char **environ;
static int (*appMain)(int, char**, char**);
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;
/// LCRunGuestExtension 里读到的「宿主随配置带来的密码长度」。
/// invokeAppMain 是另一个函数，看不到局部变量，用它在 diag.hooks 里带出去。
static NSUInteger slProvidedPasswordLength = 0;
/// 换 HOME / NUDGuestHooksInit 之前抓的证书密码快照。
/// 之后 standardUserDefaults 指向 guest 容器，原路径就读不到了。
static NSString *slEarlyCertificatePassword = nil;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcSharedDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    if([lcUserDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static uint64_t rnd64(uint64_t v, uint64_t r) {
    r--;
    return (v + r) & ~r;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

NSString *LCRunGuestExtension(NSDictionary *request, int argc, char *argv[], char *envp[], char *apple[]) {
    lcMainBundle = NSBundle.mainBundle;
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    [LCSharedUtils certificatePassword];
    isLiveProcess = true;
    lcAppUrlScheme = @"liveprocess";
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    lcAppGroupPath = [request[@"appGroupPath"] length] ? request[@"appGroupPath"] : nil;
    guestAppInfo = request[@"guestAppInfo"];
    guestContainerInfo = request[@"guestContainerInfo"];

    // LiveProcess 的 appex 可能读不到宿主的 shared defaults（没 App Group entitlement），
    // 而 certificatePassword 在换 HOME 之前就要用。宿主把密码直接放进启动配置，
    // 这里先写进当前进程的 defaults，再让 LCSharedUtils 正常读到。
    NSString *providedPassword = request[@"certificatePassword"];
    slProvidedPasswordLength = providedPassword.length;
    // XPC 路径同样要抢在换 HOME / NUDGuestHooksInit 之前留快照，
    // 否则 invokeAppMain 里 standard 已被重定向，读不到这份密码。
    if (providedPassword.length > 0) {
        slEarlyCertificatePassword = providedPassword;
    } else if (!slEarlyCertificatePassword) {
        slEarlyCertificatePassword = [LCSharedUtils certificatePassword];
    }
    if ([providedPassword isKindOfClass:NSString.class] && providedPassword.length > 0) {
        [lcUserDefaults setObject:providedPassword forKey:@"LCCertificatePassword"];
        [lcUserDefaults synchronize];
        if (lcSharedDefaults) {
            [lcSharedDefaults setObject:providedPassword forKey:@"LCCertificatePassword"];
            [lcSharedDefaults synchronize];
        }
    }
    // 诊断：请求里的密码长度 + 写入后 LCSharedUtils 读到的长度。
    // 这条路径（LivePlugIn/XPC）没有 guest journal，用 notify state 直接送宿主 trace。
    {
        int token = 0;
        if (notify_register_check("com.hoko20.sltool.lp.diag.pass", &token) == NOTIFY_STATUS_OK) {
            uint64_t state = (providedPassword.length ? 1ULL << 0 : 0)
                           | (LCSharedUtils.certificatePassword.length ? 1ULL << 1 : 0);
            notify_set_state(token, state);
            notify_post("com.hoko20.sltool.lp.diag.pass");
        }
    }

    static NSMutableArray<NSURL *> *accessedURLs;
    accessedURLs = [NSMutableArray array];
    for (NSData *bookmark in request[@"bookmarks"]) {
        NSError *error = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (!url || ![url startAccessingSecurityScopedResource]) {
            return error.localizedDescription ?: @"Unable to access the guest extension or its container";
        }
        [accessedURLs addObject:url];
    }
    NSString *bundlePath = request[@"bundlePath"];
    NSString *homePath = request[@"containerPath"];
    NSString *lcHomePath = request[@"lcHomePath"];

    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];

    lcGuestAppId = bundle.bundleIdentifier;
    NSString *originalHome = NSHomeDirectory();
    setenv("LP_HOME_PATH", originalHome.fileSystemRepresentation, 1);
    setenv("LC_HOME_PATH", lcHomePath.fileSystemRepresentation, 1);
    setenv("HOME", homePath.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", homePath.fileSystemRepresentation, 1);
    setenv("TMPDIR", [[homePath stringByAppendingPathComponent:@"tmp"] stringByAppendingString:@"/"].fileSystemRepresentation, 1);

    // LiveProcess 之前完全没开 guest journal，进程秒退时宿主只能看到
    // “Process is no longer running”。日记写到 guest 数据容器（宿主可读），
    // 下一次失败能直接看到卡在 bundle/hooks/dlopen/entry 哪一步。
    if (homePath.length > 0) {
        slGuestJournalBegin(homePath);
        slGuestJournalActivate(homePath);
        slGuestJournalMarkStage("liveprocess");
    }

    overwriteMainNSBundle(bundle);
    overwriteMainCFBundle();
    const char *executablePath = strdup(bundle.executablePath.fileSystemRepresentation);
    *_CFGetProcessPath() = executablePath;
    overwriteExecPath(executablePath);
    NUDGuestHooksInit();
    NSFMGuestExtensionHooksInit(request[@"parentContainerPath"]);
    NSURLSCGuestHooksInit();
    // UIKitGuestHooksInit 是 constructor，在 appex 进程启动时就跑过了，那时
    // lcGuestAppId 还是空，会直接 return。这里补一次显式初始化，否则 LiveProcess
    // 模式下窗口/scene 修正和「界面已出现」标记都不会装上：
    // 表现就是进程有 PID、屏幕上却没有应用。
    UIKitGuestHooksInit();
    GuestExtensionHooksInit();

    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        if (checkJITEnabled()) init_bypassDyldLibValidation();
    }
    DyldHooksInit(false, true, 0);
    appMainImageIndex = _dyld_image_count();
    __block void *handle = NULL;
    void (^load)(void) = ^{
        handle = dlopen_nolock(bundle.executablePath.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    NSDictionary *patchInfo = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"LCAppExtension.plist"]];
    if (@available(iOS 27.0, *)) {
        if ([patchInfo[@"segCountMismatch"] boolValue]) bypass_linkedit_checks(load);
        else load();
    } else {
        load();
    }
    if (!handle) {
        const char *error = dlerror();
        return error ? @(error) : @"Unable to load the guest extension";
    }
    appExecutableHandle = handle;
    
    appMain = getAppEntryPoint(handle);
    if (!appMain) {
        return @"Could not find the main entry point";
    }

    // 给宿主一个"guest 真的接管了"的证据。
    // launchd 返回 PID 只代表 appex 进程起来了；如果扩展没连回 XPC / 没拿到配置，
    // 进程会空转，宿主却会弹"已在新窗口启动"，用户只看到一条 PID。
    // 宿主在拉起后轮询这个文件：出现才算成功，超时就杀掉进程并报错。
    if (isLiveProcess && homePath.length > 0) {
        NSString *cacheDir = [homePath stringByAppendingPathComponent:@"Library/Caches"];
        [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        NSString *marker = [cacheDir stringByAppendingPathComponent:@"sl-liveprocess-ready"];
        [[NSString stringWithFormat:@"%.0f", [[NSDate date] timeIntervalSince1970]]
            writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }

    appMain(argc, argv, envp);
    
    return nil;
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    // 原生 NSExtension 路径此前从不初始化 journal：gJournalFD 恒为 -1，
    // slGuestJournalMarkStage 全部空操作，信号处理器也写不出去，
    // 于是「开 2 秒白屏」既没有阶段日志、也没有崩溃栈、还没有 crash report。
    // 注意落盘位置：appex 对宿主容器只有 security-scoped 读权限，
    // 往 LC_HOME_PATH 写 open(O_WRONLY|O_CREAT) 会失败（实测 journal 一直为空）。
    // App Group 才是 appex 可写、宿主也能读到同一份的共享区。
    //
    // 经典模式（宿主进程直接接管 guest）里 journal 在 constructor 阶段已经打开，
    // 文件就在宿主自己的 Library/Caches。这里若再 Begin/Activate 一次，journal 会被
    // 换到 guest 数据目录，宿主那份就永远停在 "S boot"；下次冷启动按它判断失败，
    // 明明跑成功过的会话也会被报成「boot 阶段被系统强制终止」，失败计数还会一路上涨。
    // 所以只在 journal 尚未打开时（appex / 原生 NSExtension）才重建。
    if (!slGuestJournalIsActive()) {
        // 落盘位置必须同时满足：appex 能写、宿主能读。
        //  - guest 数据容器（宿主 Documents/Data/Application/<uuid>）：appex 通过宿主给的
        //    security-scoped bookmark 可写，宿主本来就有读权限 —— 唯一两边都通的目录；
        //  - App Group：appex 可写，但自签重签后宿主可能没有同一份 entitlement，实测读不到；
        //  - 宿主 HOME：appex 只有读权限，写不进去，只作为最后兜底。
        // 逐个探测「能创建 Library/Caches + 能落盘」，用第一个真的写得进去的。
        NSFileManager *slFM = NSFileManager.defaultManager;
        const char *slHostHomeC = getenv("LC_HOME_PATH");
        if (!slHostHomeC || slHostHomeC[0] == '\0') slHostHomeC = getenv("HOME");
        NSString *slHostHome = (slHostHomeC && slHostHomeC[0] != '\0') ? @(slHostHomeC) : nil;

        NSMutableArray<NSString *> *slJournalHomes = [NSMutableArray array];
        if (slHostHome.length > 0 && selectedContainer.length > 0) {
            NSString *guestHome = [[slHostHome stringByAppendingPathComponent:@"Documents/Data/Application"]
                                   stringByAppendingPathComponent:selectedContainer];
            [slJournalHomes addObject:guestHome];
        }
        NSString *slDerivedGroup = LCSharedUtils.appGroupID;
        if (slDerivedGroup.length > 0) {
            NSURL *u = [slFM containerURLForSecurityApplicationGroupIdentifier:slDerivedGroup];
            if (u) [slJournalHomes addObject:u.path];
        }
        NSURL *slLiteralGroup = [slFM containerURLForSecurityApplicationGroupIdentifier:@"group.com.hoko20.SLtool"];
        if (slLiteralGroup) [slJournalHomes addObject:slLiteralGroup.path];

        NSString *slJournalHome = nil;
        for (NSString *home in slJournalHomes) {
            NSString *caches = [home stringByAppendingPathComponent:@"Library/Caches"];
            [slFM createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *probe = [caches stringByAppendingPathComponent:@".sl-probe"];
            if ([[NSData data] writeToFile:probe atomically:YES]) {
                [slFM removeItemAtPath:probe error:nil];
                slJournalHome = home;
                break;
            }
        }
        if (slJournalHome.length == 0 && slHostHome.length > 0) {
            slJournalHome = slHostHome;
        }
        if (slJournalHome.length > 0) {
            slGuestJournalBegin(slJournalHome);
            slGuestJournalActivate(slJournalHome);
        }
    }
    slGuestJournalMarkStage("invoke");

    if([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use LiveContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        CFRelease(taskSelf);
        if (value) {
            NSString *entStr = (__bridge NSString *)value;
            CFRelease(value);
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [appGroupFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
        symlink(target.UTF8String, tweakLoaderPath.UTF8String);
    }

    // If JIT is enabled, bypass library validation so we can load arbitrary binaries
    bool isJitEnabled = checkJITEnabled();
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [@"Bookmark resolution failed or unable to access the container. You might need to readd the data storage. %@" stringByAppendingString:err.localizedDescription];
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // 换 HOME + 后面 NUDGuestHooksInit 会把 standardUserDefaults 重定向到 guest 容器，
    // 之后 LCSharedUtils.certificatePassword 就再也读不到 appex 自己那份密码了。
    // 而 hookDlopen 的判定和 diag.hooks 都在这之后，必须先把密码抓一份。
    // 这就是「main.m 明明写入成功、hookDlopen 却是 0」的真正原因。
    if (!slEarlyCertificatePassword) {
        slEarlyCertificatePassword = [LCSharedUtils certificatePassword];
    }
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    slGuestJournalMarkStage("bundle");
    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    // LC 原版同一步由 TweakLoader 加载 UIKit guest hooks；这里同位置显式接回。
    UIKitGuestHooksInit();
    if ([guestAppInfo[@"helperProcessesSupport"] boolValue]) {
        NSExtensionGuestHooksInit(appBundle.bundleURL, [NSURL fileURLWithPath:newHomePath isDirectory:YES]);
    }
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    // LiveContainer 原版的 dlopen 决策，原样保留：
    // JITLess 只在「非 SideStore / 非 shared bundle / 有证书密码 / 未开 JIT」
    // 这四项同时成立时接管 dyld 的 mmap。SLtool 不再插手选择加载路径。
    // 唯一补强：此处 standardUserDefaults 已被 NUDGuestHooksInit 重定向到 guest，
    // 直接读 LCSharedUtils 会漏掉 appex 自己那份，用换 HOME 前的快照兜底。
    NSString *slCertPassword = LCSharedUtils.certificatePassword ?: slEarlyCertificatePassword;
    BOOL hookDlopen = !isSideStore && !isSharedBundle && slCertPassword &&
                      (isLiveProcess || !checkJITEnabled());
    slGuestJournalMarkStage("hooks");
    // JITLess 三个开关一次性落盘，下次看 sl-guest.log 的 "I jitless-flags" 行即可定性。
    NSString *slFlags = [NSString stringWithFormat:
        @"jitless-flags hookDlopen=%d certPassword=%d sideStore=%d sharedBundle=%d liveProcess=%d",
        hookDlopen ? 1 : 0,
        slCertPassword.length > 0 ? 1 : 0,
        isSideStore ? 1 : 0,
        isSharedBundle ? 1 : 0,
        isLiveProcess ? 1 : 0];
    slGuestJournalWriteInfo(slFlags.UTF8String);
    // 原生 NSExtension 路径不初始化 guest journal；用 notify state 把开关送到宿主 trace。
    // bit0=hookDlopen bit1=certPassword bit2=sideStore bit3=sharedBundle bit4=liveProcess bit5=jitEnabled
    // bit8-15=request 带来的密码长度 bit16-23=换 HOME 前抓到/写入后读到的密码长度
    // bit24-31=appGroupID 长度 bit32=appex 能否拿到 App Group 容器
    // （diag.pass 单独发一条容易在宿主 observer 注册前丢掉，这里直接塞进 hooks，
    //   保证「密码到没到、写入后读不读得到、App Group 在不在」跟 hooks 一起到达）
    {
        int token = 0;
        if (notify_register_check("com.hoko20.sltool.lp.diag.hooks", &token) == NOTIFY_STATUS_OK) {
            NSString *slAppGroup = LCSharedUtils.appGroupID;
            BOOL slGroupUsable = slAppGroup.length > 0 &&
                [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:slAppGroup] != nil;
            // 原生路径由 main.m 把 userInfo 里的密码写进 appex 自己的 standard；
            // XPC 路径由 LCRunGuestExtension 写。两边都看，才能区分
            // 「宿主压根没送来」和「送来了但 LCSharedUtils 读不到」。
            NSUInteger slStdPwdLen =
                [[[NSUserDefaults standardUserDefaults] objectForKey:@"LCCertificatePassword"] length];
            NSUInteger slPayloadLen = slProvidedPasswordLength ?: slStdPwdLen;
            NSUInteger slSnapshotLen = slEarlyCertificatePassword.length;
            uint64_t state = (hookDlopen ? 1ULL << 0 : 0)
                           | (slCertPassword.length > 0 ? 1ULL << 1 : 0)
                           | (isSideStore ? 1ULL << 2 : 0)
                           | (isSharedBundle ? 1ULL << 3 : 0)
                           | (isLiveProcess ? 1ULL << 4 : 0)
                           | (checkJITEnabled() ? 1ULL << 5 : 0)
                           | ((uint64_t)(slPayloadLen & 0xFF) << 8)
                           | ((uint64_t)(slSnapshotLen & 0xFF) << 16)
                           | ((uint64_t)(slAppGroup.length & 0xFF) << 24)
                           | (slGroupUsable ? 1ULL << 32 : 0)
                           | (slGuestJournalIsActive() ? 1ULL << 33 : 0);
            notify_set_state(token, state);
            notify_post("com.hoko20.sltool.lp.diag.hooks");
        }
    }
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    
    if([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }
    
    // LC 原版：dyld 的签名结论照收内核的，这里不装任何 fcntl 豁免。
    NSLog(@"[LC] hookDlopen=%d", hookDlopen);

    // Preload executable to bypass RT_NOLOAD
    slGuestJournalMarkStage("dlopen");
    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();

    slGuestJournalMarkStage("dlopen-returned");
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    
    if([guestAppInfo[@"dontInjectTweakLoader"] boolValue] && ![guestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        if([guestAppInfo[@"hideLiveContainer"] boolValue]) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // LC 原版：TweakLoader.dylib 随 guest 一起被 dyld 加载，constructor 在这里触发，
    // 把 ~/Documents/Tweaks 下的 dylib/framework 注入进程（早于 guest 的 main）。
    SLLoadGuestTweaks();

    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    slGuestJournalMarkStage("entry");
    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    // Go!
    slGuestJournalMarkStage("entered-main");

    // 切后台标记：用户点启动后立刻上划杀掉 APP 时，下面 2 秒心跳还没到点，
    // 单靠 alive 会把这种「主动离开」误判成「进去即死」。
    // didEnterBackground 是 UIKit 发给真正活着的应用的通知，内核 cs_invalid_page
    // 在 guest 第一条指令就 SIGKILL，绝不可能走到这里；所以它是最可靠的成功信号。
    // observer token 存在静态变量里保活，guest 进程生命周期内都有效。
    static id bgObserverToken = nil;
    static dispatch_once_t bgOnce;
    dispatch_once(&bgOnce, ^{
        bgObserverToken = [NSNotificationCenter.defaultCenter
            addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                        object:nil
                           queue:[NSOperationQueue mainQueue]
                      usingBlock:^(NSNotification * __unused note) {
            // 只写 G 标记（ranSuccessfully 靠它成立），不伪造 alive stage 污染阶段序列。
            // 必须清 intent：否则下次冷启动时 constructor 见 intent 仍停在 entering、
            // 且 journal 判定为成功（无报告），会另报一条「上次接管被终止」的误报。
            slGuestJournalMarkBackground();
            slClearGuestIntentMarker();
        }];
    });

    // 心跳：2 秒后进程还活着说明 guest 真的被内核允许执行了。
    // 下一次启动只有看到这条才认为"上次是正常运行过"，否则判定为"进了 main 就死"。
    // 用后台队列而不是主队列：某些 app 的 main 会长时间占住主线程。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        slGuestJournalMarkStage("alive");
        // 跑到这里说明内核真的允许执行 guest 的代码页了，这次接管算成功。
        // 抹掉意图，否则下次冷启动会把这份残留当成"上次死在接管中"。
        slClearGuestIntentMarker();
    });
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    // 给信号处理器准备兜底落盘路径。
    // 原生 NSExtension 路径不调用 slGuestJournalActivate，gJournalFD 恒为 -1，
    // 崩溃时 handler 既写不出日志、_exit(70) 又阻止 iOS 生成 crash report，
    // 结果就是「开几秒白屏 + 分析数据里查无此项」。写进宿主 Caches，与
    // sl-multitask-trace.log 同目录，用户导出一份就能定位崩溃帧。
    {
        extern void slGuestJournalSetCrashFallbackPath(const char *path);
        // 同样必须落在 appex 可写的 App Group；写宿主容器会静默失败，
        // 崩溃栈就又没了。宿主从同一处读，见 LiveProcessLauncher 的 SLDumpGuestJournalTail。
        NSString *slCrashHome = nil;
        NSString *slGroup = LCSharedUtils.appGroupID;
        NSURL *slGroupURL = slGroup.length > 0
            ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:slGroup]
            : nil;
        if (slGroupURL) {
            slCrashHome = slGroupURL.path;
        } else {
            const char *slLcHome = getenv("LC_HOME_PATH");
            if (!slLcHome) slLcHome = getenv("HOME");
            if (slLcHome && slLcHome[0] != '\0') slCrashHome = @(slLcHome);
        }
        if (slCrashHome.length > 0) {
            NSString *cacheDir = [slCrashHome stringByAppendingPathComponent:@"Library/Caches"];
            [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            NSString *crashPath = [cacheDir stringByAppendingPathComponent:@"sl-crash.log"];
            slGuestJournalSetCrashFallbackPath(crashPath.fileSystemRepresentation);
        }
    }
    // 诊断：确认 guest 到底进没进 main、main 有没有返回。
    // 只收到 state=1 后进程就中断 → 崩在 main 内部（信号打死，不走返回路径）；
    // 收到 state=3 → main 正常返回，返回码在 bit8-15。
    {
        int token = 0;
        if (notify_register_check("com.hoko20.sltool.lp.diag.main", &token) == NOTIFY_STATUS_OK) {
            notify_set_state(token, 1ULL);
            notify_post("com.hoko20.sltool.lp.diag.main");
        }
    }
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    {
        int token = 0;
        if (notify_register_check("com.hoko20.sltool.lp.diag.main", &token) == NOTIFY_STATUS_OK) {
            notify_set_state(token, 3ULL | ((uint64_t)(ret & 0xFF) << 8));
            notify_post("com.hoko20.sltool.lp.diag.main");
        }
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    // 先把原因落盘到 journal：SIGABRT 之后信号处理器直接 _exit(70)，
    // LiveContainerMain 不会返回，下面写进 lcUserDefaults 的 error 宿主永远读不到。
    slGuestJournalWriteException(exception);
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);
    // classic JITLess 下 jitless_hook_mmap 需要 LP_HOME_PATH 作为临时路径，
    // 原版只有 LiveProcess 子进程会设置；这里补上，否则 getenv 为 NULL 会拼出 "(null)/Documents/..."。
    setenv("LP_HOME_PATH", getenv("HOME"), 0);

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR")) withIntermediateDirectories:YES attributes:nil error:nil];
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }
    
    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }
    
    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // SLtool 是单实例容器：同一份容器数据不可能被"另一个 LiveContainer 实例"占用。
    // 原版这段的用途是多开时把运行请求转给持有该容器的那个实例（openURL 到自己的 scheme）。
    // 在 SLtool 里它只会让进程再走一遍 openURL → 重启发，用户看到的就是
    // "再点一次运行就闪退 / 打开了桌面上同 bundle id 的那个 App"。
    static const BOOL slAllowInstanceHop = NO;
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC && slAllowInstanceHop) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // put back cookies
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *libraryURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;;
    NSURL *cookies2URL = [libraryURL URLByAppendingPathComponent:@"Cookies2"];
    
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:cookies2URL.path isDirectory:&isDir] && isDir) {
        NSError *error = nil;
        NSURL *cookiesURL  = [libraryURL URLByAppendingPathComponent:@"Cookies"];
        // Remove old Caches folder if exists
        if ([fm fileExistsAtPath:cookiesURL.path]) {
            if ([fm removeItemAtURL:cookiesURL error:&error]) {
                [fm moveItemAtURL:cookies2URL toURL:cookiesURL error:&error];
            } else{
                NSLog(@"Failed to remove old Cookies folder: %@", error);
            }
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());
    
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
        NSString *tweakFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            tweakFolder = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        }
        setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
    }

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}
