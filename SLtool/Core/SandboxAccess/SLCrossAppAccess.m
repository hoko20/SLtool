//
//  SLCrossAppAccess.m
//  SLtool
//
//  worse_query 的精简移植（原始技术：Taj C / forcequitOS，GPL-3.0-or-later）。
//
//  与 WQFiles 对齐的关键点：
//   1. App Group 根目录以「token 实际覆盖的路径」为准（LiveContainer 下
//      NSFileManager 返回的目录只是替身，交换它不会生效）。
//   2. 交换现场（marker + 保留目录 + 符号链接）记录设备号和 inode，
//      恢复时严格校验；中途被杀也能在下次启动修复。
//   3. 现场被其他进程弄乱时自动重置一次再重试，避免「一次失败永久失败」。
//   4. token 签发后用 open 验证真的能打开，否则换一组 flags 重试。
//

#import "SLCrossAppAccess.h"
#import <Security/Security.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <stdarg.h>
#import <string.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

typedef struct __SecTask *SecTaskRef;
extern SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task,
                                                CFStringRef entitlement,
                                                CFErrorRef *error);

@interface SLCrossAppAccess ()
+ (nullable NSString *)groupRootPath;
+ (BOOL)resetAccessCacheInternal:(NSString **)errorOut;
@end

#pragma mark - libxpc（全部 dlsym，避免链接期依赖）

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
    // 这些字符串对象由系统侧持有；参照原实现不主动释放，每次授权只占几十字节。
    return create ? create(value.UTF8String) : NULL;
}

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

/// 把 worse_query 的错误码翻译成能看懂的原因，界面直接展示。
static NSString *SLTokenErrorText(int64_t code) {
    switch (code) {
        case -1: return @"没有 App Group 或找不到容器目录";
        case -2: return @"系统容器管理器接口不可用";
        case -3: return @"无法创建容器查询";
        case -4: return @"访问缓存或锁不可用";
        case -5: return @"访问现场异常，已尝试自动修复";
        case -6: return @"容器管理器没有签发 token";
        case -7: return @"签发的 token 无法生效";
        case -8: return @"token 已签发但目标仍然打不开";
        case -9: return @"token 查询异常";
        case -10: return @"无法创建 App Group 标识";
        default: return @"申请访问权限失败";
    }
}

#pragma mark - 路径

/// 只处理 Apple 文档里的 /var 别名，避免把 '..' 之类提前标准化后绕过校验。
static NSString *SLNormalize(NSString *path) {
    if (!path.length) return path;
    if ([path isEqualToString:@"/var"] || [path hasPrefix:@"/var/"]) {
        return [@"/private" stringByAppendingString:path];
    }
    return path;
}

static BOOL SLExists(NSString *path, struct stat *out) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    if (out) *out = st;
    return YES;
}

static BOOL SLIsDir(NSString *path) {
    struct stat st;
    return SLExists(path, &st) && S_ISDIR(st.st_mode);
}

static BOOL SLIsSymlink(NSString *path) {
    struct stat st;
    return SLExists(path, &st) && S_ISLNK(st.st_mode);
}

static void SLFlushDirectory(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) { fsync(fd); close(fd); }
}

static void SLFlushFile(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) { fsync(fd); close(fd); }
}

/// LiveContainer 下 NSFileManager 返回的是替身目录，token 却签在真实组目录上。
static NSString *SLGroupRootForPath(NSString *path) {
    if (!path.length) return nil;
    NSRange range = [path rangeOfString:@"/LiveContainer/Data/AppGroup/"];
    if (range.location == NSNotFound) return path;
    NSString *real = [path substringToIndex:range.location];
    NSString *parent = SLNormalize([real stringByDeletingLastPathComponent]);
    if (![parent isEqualToString:@"/private/var/mobile/Containers/Shared/AppGroup"]) return path;
    return real;
}

/// 从 token 覆盖路径（.../AppGroup/<UUID>/Library/Caches）推出 App Group 根目录。
static NSString *SLGroupRootFromTokenPath(NSString *path) {
    if (!path.length) return nil;
    NSString *p = SLNormalize(path);
    if (![p hasSuffix:@"/Library/Caches"]) return nil;
    NSString *root = [p substringToIndex:p.length - @"/Library/Caches".length];
    if (![[root stringByDeletingLastPathComponent] isEqualToString:@"/private/var/mobile/Containers/Shared/AppGroup"]) return nil;
    NSString *name = root.lastPathComponent;
    if (!name.length || [name isEqualToString:@"."] || [name isEqualToString:@".."]) return nil;
    return root;
}

#pragma mark - 容器管理器

typedef void *(*SLCQCreate)(void);
typedef void (*SLCQSetU64)(void *, uint64_t);
typedef void (*SLCQSetIds)(void *, void *);
typedef void *(*SLCQResult)(void *);
typedef void (*SLCQFree)(void *);
typedef char *(*SLCQCopyToken)(void *);
typedef const char *(*SLCOGetPath)(void *);
typedef const char *(*SLCOGetId)(void *);
typedef void (*SLCQIterate)(void *, bool (^)(void *));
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
    SLCOGetId getIdentifier;
    SLCQIterate iterate;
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
            api.getIdentifier = (SLCOGetId)dlsym(api.handle, "container_object_get_identifier");
            if (!api.getIdentifier) {
                api.getIdentifier = (SLCOGetId)dlsym(api.handle, "container_result_get_identifier");
            }
            api.iterate = (SLCQIterate)dlsym(api.handle, "container_query_iterate_results_sync");
        }
        api.consume = (SLSandboxConsume)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
        api.release = (SLSandboxRelease)dlsym(RTLD_DEFAULT, "sandbox_extension_release");
        loaded = (api.create && api.setClass && api.setGroups && api.setFlags &&
                  api.setPart && api.single && api.freeQuery && api.copyToken &&
                  api.consume);
    });
    return loaded ? &api : NULL;
}

/// iOS 26 需要另一组 flags；调用方先试更可能命中的那组。
static const uint64_t SLStandardFlags = 0x0000008000000000ULL;
static const uint64_t SLAltFlags = 0x0000000800000000ULL;

/// 不 consume，只把 token 字符串复制出来（调用方负责 free）。
static char *SLCopyRawToken(NSString *group, BOOL altFlags) {
    SLCQAPI *api = SLContainerAPI();
    if (!api) return NULL;
    void *query = api->create();
    if (!query) return NULL;
    char *token = NULL;
    @try {
        api->setClass(query, 7);
        void *identifier = SLNewXPCString(group);
        if (!identifier) return NULL;
        api->setGroups(query, identifier);
        api->setPart(query, 3);
        api->setFlags(query, altFlags ? SLAltFlags : SLStandardFlags);
        void *result = api->single(query);
        token = result ? api->copyToken(result) : NULL;
    } @finally {
        api->freeQuery(query);
    }
    return token;
}

/// token 字符串最后一段就是它覆盖的路径。
static NSString *SLTokenCoveredPath(NSString *group, BOOL altFlags) {
    char *token = SLCopyRawToken(group, altFlags);
    if (!token) return nil;
    NSString *text = @(token) ?: @"";
    free(token);
    NSRange last = [text rangeOfString:@";" options:NSBackwardsSearch];
    if (last.location == NSNotFound) return nil;
    NSString *covered = [text substringFromIndex:NSMaxRange(last)];
    return covered.length ? covered : nil;
}

/// 为 App Group 的 Library/Caches 签发 token 并 consume。
static int64_t SLQueryToken(NSString *group, BOOL altFlags) {
    SLCQAPI *api = SLContainerAPI();
    if (!api) return -2;
    void *query = api->create();
    if (!query) return -3;

    int64_t handle = -4;
    char *token = NULL;
    @try {
        api->setClass(query, 7);
        void *identifier = SLNewXPCString(group);
        if (!identifier) return -10;
        api->setGroups(query, identifier);
        api->setPart(query, 3);
        api->setFlags(query, altFlags ? SLAltFlags : SLStandardFlags);
        void *result = api->single(query);
        token = result ? api->copyToken(result) : NULL;
        if (!result) {
            handle = -5;
        } else if (!token) {
            handle = -6;
        } else {
            handle = api->consume(token);
            if (handle < 0) handle = -7;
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

/// 容器管理器眼中的 App Group 根目录。
static NSString *SLContainerManagerGroupPath(NSString *group) {
    SLCQAPI *api = SLContainerAPI();
    if (!api || !api->iterate || !api->getPath) return nil;
    void *query = api->create();
    if (!query) return nil;
    __block NSString *found = nil;
    @try {
        api->setClass(query, 7);
        void *identifier = SLNewXPCString(group);
        if (!identifier) return nil;
        api->setGroups(query, identifier);
        api->iterate(query, ^bool(void *object) {
            const char *path = object ? api->getPath(object) : NULL;
            if (path && path[0]) { found = [NSString stringWithUTF8String:path]; return false; }
            return true;
        });
    } @finally {
        api->freeQuery(query);
    }
    return found.length ? found : nil;
}

#pragma mark - App Group

@implementation SLCrossAppAccess

+ (NSArray<NSString *> *)entitledGroups {
    NSMutableArray *groups = [NSMutableArray array];
    SecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (task) {
        CFTypeRef value = SecTaskCopyValueForEntitlement(task,
            CFSTR("com.apple.security.application-groups"), NULL);
        if (value) {
            NSArray *list = (__bridge_transfer NSArray *)value;
            for (id candidate in list) {
                if ([candidate isKindOfClass:NSString.class]) [groups addObject:candidate];
            }
        }
        CFRelease(task);
    }
    return groups;
}

+ (nullable NSString *)appGroupIdentifier {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *groups = [self entitledGroups];
        NSString *agreed = nil;   // token 覆盖路径与 NSFileManager 路径一致
        NSString *tokenOnly = nil; // token 可签发，但路径不一致
        NSString *fileManagerOnly = nil;

        for (NSString *candidate in groups) {
            NSURL *url = [NSFileManager.defaultManager
                containerURLForSecurityApplicationGroupIdentifier:candidate];
            NSString *fm = url.path;

            NSString *tokenRoot = nil;
            for (int alt = 0; alt < 2 && !tokenRoot; alt++) {
                tokenRoot = SLGroupRootFromTokenPath(SLTokenCoveredPath(candidate, alt == 1));
            }

            if (tokenRoot && SLIsDir(tokenRoot)) {
                if (!tokenOnly) tokenOnly = candidate;
                if (fm.length && [tokenRoot isEqualToString:SLNormalize(fm)]) { agreed = candidate; break; }
            } else if (!fileManagerOnly && fm.length) {
                fileManagerOnly = candidate;
            }
        }

        cached = agreed ?: tokenOnly ?: fileManagerOnly;
        if (!cached) {
            // 签名工具偶尔会改写组名；固定组作为兜底，仍以容器 URL 是否可用为准。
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
    static NSString *cached = nil;
    @synchronized (self) {
        if (cached) return cached;
        NSString *group = [self appGroupIdentifier];
        if (!group) return nil;

        NSString *root = nil;
        // 1. token 实际覆盖的目录最可靠（LiveContainer 下 NSFileManager 只是替身）。
        for (int alt = 0; alt < 2 && !root; alt++) {
            NSString *candidate = SLGroupRootFromTokenPath(SLTokenCoveredPath(group, alt == 1));
            if (candidate && SLIsDir(candidate)) root = candidate;
        }
        // 2. 容器管理器给出的组目录。
        if (!root) {
            NSString *managed = SLContainerManagerGroupPath(group);
            if (managed) {
                managed = SLNormalize(managed);
                if (SLIsDir(managed)) root = managed;
            }
        }
        // 3. NSFileManager 的答案（必要时映射出 LiveContainer 替身）。
        if (!root) {
            NSString *fm = [NSFileManager.defaultManager
                containerURLForSecurityApplicationGroupIdentifier:group].path;
            NSString *candidate = SLGroupRootForPath(fm);
            if (SLIsDir(candidate)) root = candidate;
        }
        // 只缓存成功结果：失败时下次调用还能重新探测，避免永久卡死。
        if (root) cached = root;
        return root;
    }
}

+ (nullable NSString *)unavailableReason {
    if (![self hasAppGroup]) {
        return @"当前签名没有 App Group。请用 SideStore / AltStore 等保留 App Group 的工具安装 SLtool。";
    }
    if (![self groupRootPath]) {
        return @"找不到 App Group 容器目录。可以点「重置访问缓存」后重试。";
    }
    if (!SLContainerAPI()) {
        return @"系统容器管理器接口不可用，无法申请跨 App 访问权限。";
    }
    return nil;
}

#pragma mark - Caches 交换

static NSString *const SLSwapMarker = @".sl-caches-swap.plist";
static NSString *const SLSwapMarkerTemp = @".sl-caches-swap.plist.tmp";
static NSString *const SLSwapSaved = @".sl-caches-preserved";
static NSString *const SLSwapLock = @".sl-caches-lock";

/// 读取并校验交换标记；损坏或字段缺失返回 nil。
static NSDictionary *SLReadMarker(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || data.length > 65536) return nil;
    id record = [NSPropertyListSerialization propertyListWithData:data
                                                          options:0
                                                           format:NULL
                                                            error:nil];
    if (![record isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *dict = record;
    if (![dict[@"Format"] isEqual:@1]) return nil;
    if (![dict[@"Device"] isKindOfClass:NSNumber.class]) return nil;
    if (![dict[@"Inode"] isKindOfClass:NSNumber.class]) return nil;
    if (![dict[@"Target"] isKindOfClass:NSString.class]) return nil;
    return dict;
}

/// 标记损坏时，只有「没有保留目录、Caches 仍是普通目录」才允许直接丢弃。
static BOOL SLInvalidMarkerCanBeDiscarded(NSString *library) {
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
    NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];

    struct stat st;
    BOOL hasSaved = SLExists(saved, &st);
    int savedErr = hasSaved ? 0 : errno;
    if (savedErr != ENOENT) return NO;
    if (!SLExists(caches, &st)) return NO;
    if (!S_ISDIR(st.st_mode)) return NO;
    if (unlink(marker.fileSystemRepresentation) != 0) return NO;
    int fd = open(library.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    BOOL ok = fsync(fd) == 0;
    close(fd);
    return ok;
}

/// 把 Caches 恢复到交换前的真实目录。可重复调用。
static BOOL SLRecoverSwapAt(NSString *library, NSString **errorOut) {
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
    NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];

    struct stat markerStat;
    BOOL hasMarkerFile = SLExists(marker, &markerStat);
    int markerErr = hasMarkerFile ? 0 : errno;
    if (hasMarkerFile && !S_ISREG(markerStat.st_mode)) {
        if (errorOut) *errorOut = @"访问标记不是普通文件，需重置访问缓存";
        return NO;
    }
    if (!hasMarkerFile && markerErr != ENOENT) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"读取访问标记失败：%@", SLErrnoText()];
        return NO;
    }

    struct stat savedStat;
    BOOL hasSaved = SLExists(saved, &savedStat);
    int savedErr = hasSaved ? 0 : errno;
    if (!hasSaved && savedErr != ENOENT) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"读取保留目录失败：%@", SLErrnoText()];
        return NO;
    }

    if (!hasMarkerFile && !hasSaved) return YES;

    NSDictionary *record = hasMarkerFile ? SLReadMarker(marker) : nil;
    if (hasMarkerFile && !record) {
        if (SLInvalidMarkerCanBeDiscarded(library)) return YES;
        if (errorOut) *errorOut = @"访问标记损坏且现场无法安全恢复";
        return NO;
    }

    if (!hasSaved) {
        // 标记还在但保留目录不见了：只有 Caches 仍是原始 inode 才算恢复完成。
        struct stat st;
        if (record && SLExists(caches, &st) && S_ISDIR(st.st_mode)) {
            dev_t expectedDev = (dev_t)[record[@"Device"] intValue];
            ino_t expectedIno = (ino_t)[record[@"Inode"] unsignedLongLongValue];
            if (st.st_dev == expectedDev && st.st_ino == expectedIno) {
                if (unlink(marker.fileSystemRepresentation) == 0) return YES;
            }
        }
        if (errorOut) *errorOut = @"访问现场不完整，需重置访问缓存";
        return NO;
    }

    if (!S_ISDIR(savedStat.st_mode)) {
        if (errorOut) *errorOut = @"保留的 Caches 不是普通目录";
        return NO;
    }
    if (record) {
        dev_t expectedDev = (dev_t)[record[@"Device"] intValue];
        ino_t expectedIno = (ino_t)[record[@"Inode"] unsignedLongLongValue];
        if (savedStat.st_dev != expectedDev || savedStat.st_ino != expectedIno) {
            if (errorOut) *errorOut = @"保留的 Caches 已被替换，需重置访问缓存";
            return NO;
        }
    }

    struct stat cachesStat;
    BOOL hasCaches = SLExists(caches, &cachesStat);
    if (hasCaches) {
        if (!S_ISLNK(cachesStat.st_mode)) {
            if (errorOut) *errorOut = @"App Group 的 Caches 位置被其他内容占用";
            return NO;
        }
        char link[PATH_MAX] = {0};
        ssize_t count = readlink(caches.fileSystemRepresentation, link, sizeof(link) - 1);
        if (count < 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"读取临时链接失败：%@", SLErrnoText()];
            return NO;
        }
        link[count] = 0;
        NSString *recorded = record[@"Target"];
        BOOL ours = recorded.length &&
            (strcmp(link, recorded.fileSystemRepresentation) == 0 ||
             [recorded isEqualToString:[NSString stringWithUTF8String:link] ?: @""]);
        if (!ours) {
            if (errorOut) *errorOut = @"Caches 上还留着其他程序的链接，需重置访问缓存";
            return NO;
        }
        if (unlink(caches.fileSystemRepresentation) != 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"移除临时链接失败：%@", SLErrnoText()];
            return NO;
        }
    }

    if (rename(saved.fileSystemRepresentation, caches.fileSystemRepresentation) != 0) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"恢复 Caches 失败：%@", SLErrnoText()];
        return NO;
    }
    if (hasMarkerFile) unlink(marker.fileSystemRepresentation);
    SLFlushDirectory(library);
    return YES;
}

/// 开始交换：先写标记，再把 Caches 改名为保留目录，最后建符号链接。
static BOOL SLBeginSwap(NSString *library, NSString *target, NSString **errorOut) {
    if (!SLRecoverSwapAt(library, errorOut)) return NO;

    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
    NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];
    NSString *temp = [library stringByAppendingPathComponent:SLSwapMarkerTemp];

    struct stat st;
    if (!SLExists(caches, &st)) {
        if (errno != ENOENT) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"读取 Caches 失败：%@", SLErrnoText()];
            return NO;
        }
        if (mkdir(caches.fileSystemRepresentation, 0755) != 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"创建 Caches 失败：%@", SLErrnoText()];
            return NO;
        }
        if (!SLExists(caches, &st)) {
            if (errorOut) *errorOut = @"创建 Caches 后仍无法读取";
            return NO;
        }
    }
    if (!S_ISDIR(st.st_mode)) {
        if (errorOut) *errorOut = @"App Group 的 Caches 不是普通目录，需重置访问缓存";
        return NO;
    }

    NSDictionary *record = @{ @"Format": @1,
                              @"Device": @(st.st_dev),
                              @"Inode": @(st.st_ino),
                              @"Target": target };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (!data) {
        if (errorOut) *errorOut = @"生成访问标记失败";
        return NO;
    }

    unlink(temp.fileSystemRepresentation);
    if (![data writeToFile:temp atomically:NO]) {
        unlink(temp.fileSystemRepresentation);
        if (errorOut) *errorOut = @"写入访问标记失败";
        return NO;
    }
    SLFlushFile(temp);
    if (rename(temp.fileSystemRepresentation, marker.fileSystemRepresentation) != 0) {
        unlink(temp.fileSystemRepresentation);
        if (errorOut) *errorOut = [NSString stringWithFormat:@"保存访问标记失败：%@", SLErrnoText()];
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

/// 把 Library/Caches 无条件恢复成普通目录；挡路的东西改名保留，绝不删除内容。
static BOOL SLResetSwapAt(NSString *library, NSMutableArray<NSString *> *done, NSString **errorOut) {
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
    NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];
    NSString *temp = [library stringByAppendingPathComponent:SLSwapMarkerTemp];

    if (unlink(temp.fileSystemRepresentation) == 0) {
        if (done) [done addObject:@"移除临时标记"];
    }
    NSString *(^asideName)(void) = ^NSString *{
        return [@".sl-caches-reset-" stringByAppendingString:[NSUUID UUID].UUIDString];
    };

    struct stat st;
    if (SLExists(caches, &st)) {
        if (S_ISLNK(st.st_mode)) {
            if (unlink(caches.fileSystemRepresentation) != 0) {
                if (errorOut) *errorOut = [NSString stringWithFormat:@"移除 Caches 链接失败：%@", SLErrnoText()];
                return NO;
            }
            if (done) [done addObject:@"移除 Caches 链接"];
        } else if (!S_ISDIR(st.st_mode)) {
            NSString *name = asideName();
            NSString *dest = [library stringByAppendingPathComponent:name];
            if (rename(caches.fileSystemRepresentation, dest.fileSystemRepresentation) != 0) {
                if (errorOut) *errorOut = [NSString stringWithFormat:@"移走异常 Caches 失败：%@", SLErrnoText()];
                return NO;
            }
            if (done) [done addObject:@"移走异常 Caches"];
        }
    } else if (errno != ENOENT) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"检查 Caches 失败：%@", SLErrnoText()];
        return NO;
    }

    if (SLExists(saved, &st)) {
        struct stat cachesStat;
        BOOL cachesFree = !SLExists(caches, &cachesStat) && errno == ENOENT;
        if (cachesFree) {
            if (rename(saved.fileSystemRepresentation, caches.fileSystemRepresentation) != 0) {
                if (errorOut) *errorOut = [NSString stringWithFormat:@"恢复保留 Caches 失败：%@", SLErrnoText()];
                return NO;
            }
            if (done) [done addObject:@"恢复原本的 Caches"];
        } else {
            NSString *name = asideName();
            NSString *dest = [library stringByAppendingPathComponent:name];
            if (rename(saved.fileSystemRepresentation, dest.fileSystemRepresentation) != 0) {
                if (errorOut) *errorOut = [NSString stringWithFormat:@"移走保留 Caches 失败：%@", SLErrnoText()];
                return NO;
            }
            if (done) [done addObject:@"移走保留 Caches"];
        }
    } else if (errno != ENOENT) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"检查保留目录失败：%@", SLErrnoText()];
        return NO;
    }

    if (unlink(marker.fileSystemRepresentation) == 0) {
        if (done) [done addObject:@"移除交换标记"];
    } else if (errno != ENOENT) {
        if (errorOut) *errorOut = [NSString stringWithFormat:@"移除交换标记失败：%@", SLErrnoText()];
        return NO;
    }

    struct stat cachesStat;
    if (!SLExists(caches, &cachesStat)) {
        if (errno != ENOENT || mkdir(caches.fileSystemRepresentation, 0755) != 0) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"重建 Caches 失败：%@", SLErrnoText()];
            return NO;
        }
        if (done) [done addObject:@"新建 Caches"];
    } else if (!S_ISDIR(cachesStat.st_mode)) {
        if (errorOut) *errorOut = @"Caches 仍不是普通目录";
        return NO;
    }
    SLFlushDirectory(library);
    return YES;
}

/// 打开（必要时隔离）跨进程锁文件。
static int SLOpenLockForRepair(NSString *library, NSMutableArray<NSString *> *done) {
    NSString *lockPath = [library stringByAppendingPathComponent:SLSwapLock];
    int fd = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
    if (fd >= 0) return fd;

    struct stat st;
    if (lstat(lockPath.fileSystemRepresentation, &st) != 0) return -1;
    if (S_ISREG(st.st_mode)) return -1;   // 普通文件却打不开：交给调用方报错
    NSString *name = [@".sl-caches-lock-quarantine-" stringByAppendingString:[NSUUID UUID].UUIDString];
    NSString *dest = [library stringByAppendingPathComponent:name];
    if (rename(lockPath.fileSystemRepresentation, dest.fileSystemRepresentation) != 0) return -1;
    if (done) [done addObject:@"隔离异常锁文件"];
    return open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL, 0600);
}

#pragma mark - token 缓存

static NSMutableDictionary<NSString *, NSNumber *> *gHandles = nil;
static NSMutableArray<NSString *> *gOrder = nil;
static const NSUInteger SLMaxHandles = 96;

static void SLReleaseHandle(int64_t handle) {
    SLCQAPI *api = SLContainerAPI();
    if (api && api->release && handle >= 0) api->release(handle);
}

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
        if (value) SLReleaseHandle(value.longLongValue);
    }
}

/// token 是否真的能打开目标。EPERM = 沙盒仍拦截；EACCES 只是 Unix 权限，token 改变不了。
static BOOL SLOpensPath(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    return errno != EPERM;
}

#pragma mark - 申请访问

/// 一次完整的「交换 → 查询 → 恢复」。失败码与 WQFiles 对齐：
/// -5 现场无法开始查询（可以自动重置），-8 拿到 token 但打不开。
static int64_t SLGrantQuery(NSString *path, BOOL altFlags, NSString **errorOut) {
    NSString *group = [SLCrossAppAccess appGroupIdentifier];
    if (!group) {
        if (errorOut) *errorOut = @"当前签名没有 App Group";
        return -1;
    }
    NSString *root = [SLCrossAppAccess groupRootPath];
    if (!root) {
        if (errorOut) *errorOut = @"找不到 App Group 容器";
        return -1;
    }
    NSString *library = [root stringByAppendingPathComponent:@"Library"];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:library
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil]) {
        if (errorOut) *errorOut = @"无法创建 App Group 的 Library 目录";
        return -4;
    }

    [SLLock() lock];
    @try {
        NSString *lockPath = [library stringByAppendingPathComponent:SLSwapLock];
        int lockFD = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
        if (lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0) {
            int code = errno;
            if (lockFD >= 0) close(lockFD);
            if (lockFD < 0 && (code == EINVAL || code == ELOOP || code == EISDIR)) {
                if (errorOut) *errorOut = @"访问缓存锁不是普通文件，需重置访问缓存";
                return -5;
            }
            if (errorOut) *errorOut = @"另一个进程正在使用跨 App 访问，请稍后重试";
            return -4;
        }

        int64_t handle = -4;
        NSString *swapError = nil;
        @try {
            if (!SLBeginSwap(library, path, &swapError)) {
                if (errorOut) *errorOut = swapError ?: @"准备访问链接失败";
                handle = -5;
            } else {
                handle = SLQueryToken(group, altFlags);
            }
        } @finally {
            NSString *recoverError = nil;
            if (!SLRecoverSwapAt(library, &recoverError)) {
                NSLog(@"[SLCrossAppAccess] 恢复 Caches 失败：%@", recoverError ?: @"未知");
                if (handle >= 0) {
                    SLReleaseHandle(handle);
                    handle = -8;
                } else if (handle != -5) {
                    handle = -8;
                }
                if (recoverError && errorOut) *errorOut = recoverError;
            }
            flock(lockFD, LOCK_UN);
            close(lockFD);
        }
        return handle;
    } @finally {
        [SLLock() unlock];
    }
}

+ (BOOL)grantAccessToPath:(NSString *)path {
    if (!path.length) {
        SLSetError(@"目标路径为空");
        return NO;
    }
    NSString *key = SLNormalize(path);
    if (![self appGroupIdentifier]) {
        SLSetError(@"当前签名没有 App Group");
        return NO;
    }

    [SLLock() lock];
    @try {
        if (gHandles[key]) return YES;

        struct stat st;
        if (lstat(key.fileSystemRepresentation, &st) != 0) {
            SLSetError(@"目标不存在：%@", key);
            return NO;
        }

        // 这次运行里成功过的 flags 直接优先；iOS 26 默认先用另一组。
        static int preferAlt = -1;
        BOOL altFirst = preferAlt >= 0
            ? (preferAlt == 1)
            : (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27);

        NSString *error = nil;
        int64_t handle = SLGrantQuery(key, altFirst, &error);

        // 现场被弄乱时自动修复一次（每分钟最多一次），再重试。
        if (handle == -5) {
            static CFAbsoluteTime lastRepair;
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - lastRepair > 60) {
                lastRepair = now;
                NSString *resetError = nil;
                if ([self resetAccessCacheInternal:&resetError]) {
                    error = nil;
                    handle = SLGrantQuery(key, altFirst, &error);
                } else if (resetError) {
                    error = resetError;
                }
            }
        }

        BOOL usedAlt = altFirst;
        if (handle >= 0 && !SLOpensPath(key)) {
            SLReleaseHandle(handle);
            handle = -8;
            error = @"token 已签发但目标仍然打不开";
        }

        if (handle < 0 && handle != -1 && handle != -2) {
            NSString *altError = nil;
            int64_t alt = SLGrantQuery(key, !altFirst, &altError);
            if (alt >= 0 && !SLOpensPath(key)) {
                SLReleaseHandle(alt);
                alt = -8;
                altError = @"token 已签发但目标仍然打不开";
            }
            if (alt >= 0) {
                handle = alt;
                usedAlt = !altFirst;
                error = nil;
            } else if (!error) {
                error = altError;
            }
        }

        if (handle >= 0) {
            if (preferAlt < 0) preferAlt = usedAlt ? 1 : 0;
            SLRememberHandle(key, handle);
            return YES;
        }

        SLSetError(@"%@（错误码 %lld）", error ?: SLTokenErrorText(handle), (long long)handle);
        return NO;
    } @finally {
        [SLLock() unlock];
    }
}

+ (BOOL)resetAccessCacheInternal:(NSString **)errorOut {
    NSString *root = [self groupRootPath];
    if (!root) {
        if (errorOut) *errorOut = @"找不到 App Group 容器";
        return NO;
    }
    NSString *library = [root stringByAppendingPathComponent:@"Library"];
    [[NSFileManager defaultManager] createDirectoryAtPath:library
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    [SLLock() lock];
    @try {
        NSMutableArray<NSString *> *done = [NSMutableArray array];
        int lockFD = SLOpenLockForRepair(library, done);
        if (lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0) {
            int code = errno;
            if (lockFD >= 0) close(lockFD);
            if (errorOut) *errorOut = [NSString stringWithFormat:@"重置时无法取得锁：%@", strerror(code)];
            return NO;
        }
        NSString *resetError = nil;
        BOOL ok = SLResetSwapAt(library, done, &resetError);
        flock(lockFD, LOCK_UN);
        close(lockFD);
        if (!ok) {
            if (errorOut) *errorOut = resetError ?: @"重置访问缓存失败";
            return NO;
        }
        NSLog(@"[SLCrossAppAccess] 访问缓存已重置：%@",
              done.count ? [done componentsJoinedByString:@"、"] : @"无需处理");
        return YES;
    } @finally {
        [SLLock() unlock];
    }
}

+ (BOOL)resetAccessCache {
    NSString *error = nil;
    BOOL ok = [self resetAccessCacheInternal:&error];
    if (!ok) SLSetError(@"%@", error ?: @"重置访问缓存失败");
    return ok;
}

+ (void)prepare {
    @autoreleasepool {
        NSString *root = [self groupRootPath];
        if (!root) return;
        NSString *library = [root stringByAppendingPathComponent:@"Library"];
        NSString *marker = [library stringByAppendingPathComponent:SLSwapMarker];
        NSString *saved = [library stringByAppendingPathComponent:SLSwapSaved];
        if (!SLExists(marker, NULL) && !SLExists(saved, NULL)) return;

        [SLLock() lock];
        @try {
            NSString *lockPath = [library stringByAppendingPathComponent:SLSwapLock];
            int lockFD = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
            if (lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0) {
                NSString *error = nil;
                if (!SLRecoverSwapAt(library, &error)) {
                    NSMutableArray<NSString *> *done = [NSMutableArray array];
                    NSString *resetError = nil;
                    if (SLResetSwapAt(library, done, &resetError)) {
                        NSLog(@"[SLCrossAppAccess] 启动时自动重置访问缓存：%@",
                              done.count ? [done componentsJoinedByString:@"、"] : @"无需处理");
                    } else {
                        NSLog(@"[SLCrossAppAccess] 启动时恢复失败：%@", resetError ?: error);
                    }
                }
                flock(lockFD, LOCK_UN);
            }
            if (lockFD >= 0) close(lockFD);
        } @finally {
            [SLLock() unlock];
        }
    }
}

#pragma mark - 查询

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

+ (nullable NSString *)localizedNameForBundleID:(NSString *)bundleID {
    if (!bundleID.length) return nil;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!proxyClass || ![proxyClass respondsToSelector:factory]) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, factory, bundleID);
    if (!proxy) return nil;
    @try {
        id name = [proxy valueForKey:@"localizedName"];
        if ([name isKindOfClass:NSString.class] && [(NSString *)name length]) return name;
    } @catch (NSException *exception) {
        // 这个版本没有该属性。
    }
    return nil;
}

+ (NSDictionary<NSString *, NSString *> *)containerIdentifiers {
    static NSDictionary *cached = nil;
    static CFAbsoluteTime cachedAt = 0;
    @synchronized (self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (cached && now - cachedAt < 30) return cached;

        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        SLCQAPI *api = SLContainerAPI();
        if (api && api->iterate && api->getPath) {
            // 与 WQFiles 相同：遍历 1~14 类容器（App、插件、守护进程、App Group、应用包等）。
            for (uint64_t cls = 1; cls <= 14; cls++) {
                void *query = api->create();
                if (!query) continue;
                @try {
                    api->setClass(query, cls);
                    api->iterate(query, ^bool(void *object) {
                        if (!object) return true;
                        const char *rawPath = api->getPath(object);
                        const char *rawID = api->getIdentifier ? api->getIdentifier(object) : NULL;
                        if (!rawPath || !rawPath[0]) return true;
                        NSString *path = SLNormalize([NSString stringWithUTF8String:rawPath] ?: @"");
                        if (!path.length) return true;
                        NSString *identifier = (rawID && rawID[0])
                            ? ([NSString stringWithUTF8String:rawID] ?: @"")
                            : @"";
                        if (!map[path]) map[path] = identifier;
                        return true;
                    });
                } @finally {
                    api->freeQuery(query);
                }
            }
        }

        cached = map.copy;
        cachedAt = now;
        return cached;
    }
}

@end
