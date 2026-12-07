//
//  SLCrossAppAccess.m
//  SLtool
//
//  worse_query 的精简移植（原始技术：Taj C / forcequitOS，GPL-3.0-or-later）。
//  只保留本 App 需要的部分：App Group 定位、Caches 交换与恢复、token 查询、
//  以及按 Bundle ID 查数据容器路径。
//

#import "SLCrossAppAccess.h"
#import <Security/Security.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <stdarg.h>
#import <string.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

// libxpc 在 iOS SDK 里没有独立的 tbd（属于 libSystem），
// 这里全部用 dlsym 调用，避免链接期依赖。
typedef void *(*SLXPCStringCreate)(const char *);

static void *SLNewXPCString(NSString *value) {
    static SLXPCStringCreate create = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/usr/lib/system/libxpc.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!handle) handle = dlopen("/usr/lib/libxpc.dylib", RTLD_NOW | RTLD_LOCAL);
        create = handle
            ? (SLXPCStringCreate)dlsym(handle, "xpc_string_create")
            : (SLXPCStringCreate)dlsym(RTLD_DEFAULT, "xpc_string_create");
    });
    // 这些字符串对象在查询完成后由系统侧持有；参照原实现不主动释放，
    // 每次授权只泄漏几十字节，换来更稳的兼容性。
    return create ? create(value.UTF8String) : NULL;
}

#pragma mark - SecTask

typedef struct __SecTask *SecTaskRef;
extern SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task,
                                                CFStringRef entitlement,
                                                CFErrorRef *error);

#pragma mark - 状态

static NSString *gLastError = nil;
static NSRecursiveLock *gLock = nil;

static NSRecursiveLock *SLLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLock = [NSRecursiveLock new]; });
    return gLock;
}

static void SLSetError(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    gLastError = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
}

static NSString *SLErrnoText(void) {
    return [NSString stringWithUTF8String:strerror(errno)] ?: @"未知错误";
}

#pragma mark - App Group

@implementation SLCrossAppAccess

+ (nullable NSString *)appGroupIdentifier {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *groups = nil;
        SecTaskRef task = SecTaskCreateFromSelf(NULL);
        if (task) {
            CFTypeRef value = SecTaskCopyValueForEntitlement(task,
                CFSTR("com.apple.security.application-groups"), NULL);
            if (value) groups = (__bridge_transfer NSArray *)value;
            CFRelease(task);
        }
        for (id candidate in groups) {
            if (![candidate isKindOfClass:NSString.class]) continue;
            NSURL *url = [NSFileManager.defaultManager
                containerURLForSecurityApplicationGroupIdentifier:candidate];
            if (url) { cached = candidate; break; }
        }
        if (!cached) {
            // 签名工具偶尔会重写组名；固定组作为兜底，仍以容器 URL 是否可用为准。
            NSString *fallback = @"group.com.hoko20.SLtool";
            if ([NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:fallback]) {
                cached = fallback;
            }
        }
    });
    return cached;
}

+ (BOOL)hasAppGroup {
    return [self appGroupIdentifier] != nil;
}

+ (nullable NSString *)lastError {
    @synchronized (self) {
        return gLastError;
    }
}

+ (nullable NSString *)groupRootPath {
    NSString *group = [self appGroupIdentifier];
    if (!group) return nil;
    NSURL *url = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
    return url.path;
}

#pragma mark - Caches 交换

static NSString *const SLSwapMarker = @".sl-caches-swap.plist";
static NSString *const SLSwapSaved = @".sl-caches-preserved";
static NSString *const SLSwapLock = @".sl-caches-lock";

static BOOL SLPathExists(NSString *path, struct stat *out) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    if (out) *out = st;
    return YES;
}

static BOOL SLIsSymlink(NSString *path) {
    struct stat st;
    return SLPathExists(path, &st) && S_ISLNK(st.st_mode);
}

static BOOL SLIsDirectory(NSString *path) {
    struct stat st;
    return SLPathExists(path, &st) && S_ISDIR(st.st_mode);
}

static void SLFlushDirectory(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) {
        fsync(fd);
        close(fd);
    }
}

/// 把 Caches 恢复成交换前的真实目录。可重复调用。
static BOOL SLRecoverSwap(NSString *library, NSString **errorOut) {
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
    NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];

    BOOL hasMarker = SLPathExists(marker, NULL);
    BOOL hasSaved = SLPathExists(saved, NULL);
    if (!hasMarker && !hasSaved) return YES;

    if (SLIsSymlink(caches)) {
        if (unlink(caches.fileSystemRepresentation) != 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"移除临时 Caches 链接失败：%@", SLErrnoText()];
            return NO;
        }
    }

    if (hasSaved) {
        if (SLPathExists(caches, NULL)) {
            if (errorOut) *errorOut = @"App Group 的 Caches 位置被其他内容占用，已保留现场";
            return NO;
        }
        if (rename(saved.fileSystemRepresentation, caches.fileSystemRepresentation) != 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"恢复 Caches 失败：%@", SLErrnoText()];
            return NO;
        }
    }

    if (hasMarker) unlink(marker.fileSystemRepresentation);
    SLFlushDirectory(library);
    return YES;
}

/// 开始交换。失败时尽力回滚，并留下 marker 让下次启动恢复。
static BOOL SLBeginSwap(NSString *library, NSString *target, NSString **errorOut) {
    if (!SLRecoverSwap(library, errorOut)) return NO;

    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
    NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];

    struct stat st;
    if (!SLPathExists(caches, &st)) {
        if (errno != ENOENT) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"读取 Caches 失败：%@", SLErrnoText()];
            return NO;
        }
        if (mkdir(caches.fileSystemRepresentation, 0755) != 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"创建 Caches 失败：%@", SLErrnoText()];
            return NO;
        }
    } else if (!S_ISDIR(st.st_mode)) {
        if (errorOut) *errorOut = @"App Group 的 Caches 不是普通目录";
        return NO;
    }

    NSDictionary *record = @{ @"Format": @1, @"Target": target };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (!data || ![data writeToFile:marker atomically:YES]) {
        if (errorOut) *errorOut = @"写入访问标记失败";
        return NO;
    }
    SLFlushDirectory(library);

    if (rename(caches.fileSystemRepresentation, saved.fileSystemRepresentation) != 0) {
        unlink(marker.fileSystemRepresentation);
        if (errorOut) *errorOut = [NSString stringWithFormat:@"暂存 Caches 失败：%@", SLErrnoText()];
        return NO;
    }

    if (symlink(target.fileSystemRepresentation, caches.fileSystemRepresentation) != 0) {
        int code = errno;
        rename(saved.fileSystemRepresentation, caches.fileSystemRepresentation);
        unlink(marker.fileSystemRepresentation);
        errno = code;
        if (errorOut) *errorOut = [NSString stringWithFormat:@"创建访问链接失败：%@", SLErrnoText()];
        return NO;
    }
    return YES;
}

#pragma mark - 容器管理器

typedef void *(*SLCQCreate)(void);
typedef void (*SLCQSetU64)(void *, uint64_t);
typedef void (*SLCQSetIds)(void *, void *);
typedef void *(*SLCQResult)(void *);
typedef void (*SLCQFree)(void *);
typedef char *(*SLCQCopyToken)(void *);
typedef const char *(*SLCOGetPath)(void *);
typedef int64_t (*SLSandboxConsume)(const char *);
typedef int (*SLSandboxRelease)(int64_t);

typedef struct {
    void *handle;
    SLCQCreate create;
    SLCQSetU64 setClass;
    SLCQSetU64 setFlags;
    SLCQSetU64 setPart;
    SLCQSetIds setGroups;
    SLCQSetIds setIdentifiers;
    SLCQResult single;
    SLCQFree freeQuery;
    SLCQCopyToken copyToken;
    SLCOGetPath getPath;
    SLSandboxConsume consume;
    SLSandboxRelease release;
} SLCQAPI;

static SLCQAPI *SLContainerAPI(void) {
    static SLCQAPI api;
    static BOOL loaded = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        memset(&api, 0, sizeof(api));
        api.handle = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
        if (api.handle) {
            api.create = (SLCQCreate)dlsym(api.handle, "container_query_create");
            api.setClass = (SLCQSetU64)dlsym(api.handle, "container_query_set_class");
            api.setFlags = (SLCQSetU64)dlsym(api.handle, "container_query_operation_set_flags");
            api.setPart = (SLCQSetU64)dlsym(api.handle, "container_query_operation_set_part");
            api.setGroups = (SLCQSetIds)dlsym(api.handle, "container_query_set_group_identifiers");
            api.setIdentifiers = (SLCQSetIds)dlsym(api.handle, "container_query_set_identifiers");
            api.single = (SLCQResult)dlsym(api.handle, "container_query_get_single_result");
            api.freeQuery = (SLCQFree)dlsym(api.handle, "container_query_free");
            api.copyToken = (SLCQCopyToken)dlsym(api.handle, "container_copy_sandbox_token");
            api.getPath = (SLCOGetPath)dlsym(api.handle, "container_object_get_path");
        }
        api.consume = (SLSandboxConsume)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
        api.release = (SLSandboxRelease)dlsym(RTLD_DEFAULT, "sandbox_extension_release");
        loaded = (api.create && api.setClass && api.setGroups && api.setFlags &&
                  api.setPart && api.single && api.freeQuery && api.copyToken &&
                  api.consume);
    });
    return loaded ? &api : NULL;
}

/// 让 containermanager 为 App Group 的 Library/Caches 签发 token，并 consume。
static int64_t SLQueryToken(NSString *group, BOOL altFlags) {
    SLCQAPI *api = SLContainerAPI();
    if (!api) return -2;

    void *query = api->create();
    if (!query) return -3;

    int64_t handle = -1;
    char *token = NULL;
    @try {
        api->setClass(query, 7);  // App Group 容器
        void *identifier = SLNewXPCString(group);
        if (!identifier) return -10;
        api->setGroups(query, identifier);
        api->setPart(query, 3);   // Library/Caches
        // iOS 26 需要另一组 flags；调用方会先试更可能命中的那组。
        api->setFlags(query, altFlags ? 0x0000000800000000ULL : 0x0000008000000000ULL);
        void *result = api->single(query);
        token = result ? api->copyToken(result) : NULL;
        if (token) {
            handle = api->consume(token);
            if (handle < 0) handle = -7;
        } else {
            handle = result ? -6 : -5;
        }
    } @catch (NSException *exception) {
        SLSetError(@"token 查询异常：%@", exception.reason ?: @"未知");
        handle = -9;
    } @finally {
        if (token) free(token);
        api->freeQuery(query);
    }
    return handle;
}

/// token 是否真的能打开目标。EPERM = 沙盒仍然拦截；EACCES 只是 Unix 权限，
/// token 也改变不了，按「不是 token 的问题」处理。
static BOOL SLOpensPath(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    return errno != EPERM;
}

#pragma mark - token 缓存

static NSMutableDictionary<NSString *, NSNumber *> *gHandles = nil;
static NSMutableArray<NSString *> *gOrder = nil;
static const NSUInteger SLMaxHandles = 96;

static void SLRememberHandle(NSString *path, int64_t handle) {
    if (!gHandles) {
        gHandles = [NSMutableDictionary new];
        gOrder = [NSMutableArray new];
    }
    gHandles[path] = @(handle);
    [gOrder removeObject:path];
    [gOrder addObject:path];
    while (gOrder.count > SLMaxHandles) {
        NSString *oldest = gOrder.firstObject;
        [gOrder removeObjectAtIndex:0];
        NSNumber *value = gHandles[oldest];
        [gHandles removeObjectForKey:oldest];
        SLCQAPI *api = SLContainerAPI();
        if (value && api && api->release) api->release(value.longLongValue);
    }
}

#pragma mark - 实现

+ (void)prepare {
    @autoreleasepool {
        NSString *root = [self groupRootPath];
        if (!root) return;
        NSString *library = [root stringByAppendingPathComponent:@"Library"];
        if (!SLPathExists(library, NULL)) return;
        [SLLock() lock];
        @try {
            NSString *error = nil;
            if (!SLRecoverSwap(library, &error) && error.length) {
                NSLog(@"[SLCrossAppAccess] 恢复 Caches 失败：%@", error);
            }
        } @finally {
            [SLLock() unlock];
        }
    }
}

+ (nullable NSString *)unavailableReason {
    if (![self hasAppGroup]) {
        return @"当前签名没有 App Group。请用 SideStore / AltStore 等保留 App Group 的工具安装 SLtool。";
    }
    if (!SLContainerAPI()) {
        return @"系统容器管理器接口不可用，无法申请跨 App 访问权限。";
    }
    return nil;
}

+ (nullable NSString *)dataContainerPathForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return nil;

    // 1. LaunchServices：大多数版本可以直接给出数据容器 URL。
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxyClass && [proxyClass respondsToSelector:factory]) {
        id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, factory, bundleID);
        if (proxy) {
            for (NSString *key in @[@"dataContainerURL", @"containerURL"]) {
                @try {
                    id value = [proxy valueForKey:key];
                    if ([value isKindOfClass:NSURL.class]) return [(NSURL *)value path];
                    if ([value isKindOfClass:NSString.class] && [value length]) return value;
                } @catch (NSException *exception) {
                    // 这个版本没有该属性，继续尝试下一个。
                }
            }
        }
    }

    // 2. containermanager：按 identifier 查 App 数据容器。
    SLCQAPI *api = SLContainerAPI();
    if (!api || !api->setIdentifiers) return nil;

    for (uint64_t cls = 2; cls <= 3; cls++) {
        void *query = api->create();
        if (!query) continue;
        @try {
            api->setClass(query, cls);
            void *identifier = SLNewXPCString(bundleID);
            if (!identifier) {
                api->freeQuery(query);
                continue;
            }
            api->setIdentifiers(query, identifier);
            void *result = api->single(query);
            const char *path = result ? api->getPath(result) : NULL;
            if (path && path[0]) {
                api->freeQuery(query);
                return [NSString stringWithUTF8String:path];
            }
        } @catch (NSException *exception) {
            SLSetError(@"容器查询异常：%@", exception.reason ?: @"未知");
        }
        api->freeQuery(query);
    }
    return nil;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)installedApplications {
    NSMutableArray *result = [NSMutableArray array];
    NSArray *proxies = nil;

    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
    if (workspaceClass && [workspaceClass respondsToSelector:defaultSel]) {
        id workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, defaultSel);
        SEL allSel = NSSelectorFromString(@"allInstalledApplications");
        if (workspace && [workspace respondsToSelector:allSel]) {
            proxies = ((id (*)(id, SEL))objc_msgSend)(workspace, allSel);
        }
    }

    for (id proxy in proxies) {
        @autoreleasepool {
            @try {
                NSString *bundleID = nil;
                @try { bundleID = [proxy valueForKey:@"bundleIdentifier"]; } @catch (NSException *e) {}
                if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;

                NSString *name = nil;
                @try { name = [proxy valueForKey:@"localizedName"]; } @catch (NSException *e) {}
                if (![name isKindOfClass:NSString.class] || name.length == 0) name = bundleID;

                NSURL *dataURL = nil;
                @try { dataURL = [proxy valueForKey:@"dataContainerURL"]; } @catch (NSException *e) {}
                NSString *dataPath = [dataURL isKindOfClass:NSURL.class] ? dataURL.path : nil;

                NSMutableDictionary *item = [NSMutableDictionary dictionary];
                item[@"bundleID"] = bundleID;
                item[@"name"] = name;
                if (dataPath.length) item[@"dataPath"] = dataPath;
                item[@"system"] = @([bundleID hasPrefix:@"com.apple."]);
                [result addObject:item];
            } @catch (NSException *exception) {
                // 单个 App 元数据读取失败不影响整个列表。
            }
        }
    }

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    return result;
}

+ (BOOL)grantAccessToPath:(NSString *)path {
    if (path.length == 0) {
        SLSetError(@"目标路径为空");
        return NO;
    }
    NSString *group = [self appGroupIdentifier];
    if (!group) {
        SLSetError(@"当前签名没有 App Group");
        return NO;
    }
    NSString *root = [self groupRootPath];
    if (!root) {
        SLSetError(@"找不到 App Group 容器");
        return NO;
    }
    NSString *library = [root stringByAppendingPathComponent:@"Library"];
    if (![NSFileManager.defaultManager createDirectoryAtPath:library
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil]) {
        SLSetError(@"无法创建 App Group 的 Library 目录");
        return NO;
    }

    [SLLock() lock];
    @try {
        if (gHandles[path]) return YES;

        // 同一时刻只允许一个交换；App Group 里再放一把文件锁，
        // 防止宿主与 appex 同时操作 Caches。
        NSString *lockPath = [library stringByAppendingPathComponent:SLSwapLock];
        int lockFD = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
        if (lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) != 0) {
            close(lockFD);
            SLSetError(@"另一个进程正在使用跨 App 访问，请稍后重试");
            return NO;
        }

        BOOL ok = NO;
        @try {
            NSString *swapError = nil;
            if (!SLBeginSwap(library, path, &swapError)) {
                SLSetError(@"%@", swapError ?: @"准备访问链接失败");
                return NO;
            }

            // iOS 26 用另一组 flags 命中率更高；失败后再试标准组。
            BOOL altFirst = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27;
            int64_t handle = -1;
            for (int attempt = 0; attempt < 2 && handle < 0; attempt++) {
                BOOL alt = (attempt == 0) ? altFirst : !altFirst;
                int64_t candidate = SLQueryToken(group, alt);
                if (candidate >= 0 && !SLOpensPath(path)) {
                    SLCQAPI *api = SLContainerAPI();
                    if (api && api->release) api->release(candidate);
                    candidate = -8;
                }
                if (candidate >= 0) handle = candidate;
            }

            if (handle >= 0) {
                SLRememberHandle(path, handle);
                ok = YES;
            } else {
                SLSetError(@"申请访问权限失败（错误码 %lld）。可能是签名缺少 App Group，或系统已修复该漏洞。",
                           (long long)handle);
            }
        } @finally {
            NSString *recoverError = nil;
            if (!SLRecoverSwap(library, &recoverError) && recoverError.length) {
                NSLog(@"[SLCrossAppAccess] 恢复 Caches 失败：%@", recoverError);
            }
            if (lockFD >= 0) {
                flock(lockFD, LOCK_UN);
                close(lockFD);
            }
        }
        return ok;
    } @finally {
        [SLLock() unlock];
    }
}

@end
