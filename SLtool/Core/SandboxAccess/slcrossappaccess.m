//
//  SLCrossAppAccess.m
//  SLtool
//
//  HD Files 0.9.63 的薄适配层。底层实现位于 ./Hotdog/：
//  HDAccess（枚举/扫描/读写）+ HDHotdog（sandbox token，hotd0g by lost_fnm，GPL-3.0-or-later）。
//
//  token 来源已从 worse_query 切到 hotd0g：不需要 App Group、不需要特殊
//  entitlement，免费签名即可跨 App 读写。App 列表仍依靠 HDAccess 的
//  LaunchServices 数据库枚举 / inode 扫描（fsgetpath，不受沙盒限制）。
//

#import "SLCrossAppAccess.h"
#import "Hotdog/HDAccess.h"
#import "Hotdog/HDHotdog.h"
#import "Hotdog/HDLaunchServices.h"
#import "ContainerAccess/XCTAppMetadata.h"
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <stdatomic.h>

static NSString *gLastError = nil;
static NSArray<NSString *> *gScannedPaths = nil;
static NSMutableDictionary<NSString *, NSString *> *gNameCache = nil;
static NSMutableDictionary<NSString *, NSArray<NSDictionary<NSString *, NSString *> *> *> *gRootContainers = nil;
static NSLock *gStateLock = nil;
static NSLock *gProgressLock = nil;
static void (^gProgressBlock)(double fraction, NSUInteger found) = nil;
static void (^gDetailedProgressBlock)(double fraction, NSUInteger found, NSUInteger total) = nil;
static void (^gAppFoundBlock)(NSDictionary<NSString *, id> *app, NSUInteger index, NSUInteger total) = nil;
static atomic_bool gScanning = 0;
static NSString *const kNameCacheKey = @"SLHotdogDisplayNames";

static NSLock *SLStateLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gStateLock = [NSLock new];
        gProgressLock = [NSLock new];
        gScannedPaths = @[];
        NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kNameCacheKey];
        gNameCache = saved ? [saved mutableCopy] : [NSMutableDictionary dictionary];
        // 早期版本可能把 identifier→identifier 当名字持久化下来，命中后会一直
        // 显示 Bundle ID。启动时剔除这类脏数据，让真名解析重新生效。
        NSMutableArray *stale = [NSMutableArray array];
        [gNameCache enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *__unused stop) {
            if (![value isKindOfClass:NSString.class] || !value.length || [value isEqualToString:key]) {
                [stale addObject:key];
            }
        }];
        if (stale.count) [gNameCache removeObjectsForKeys:stale];
        gRootContainers = [NSMutableDictionary dictionary];
    });
    return gStateLock;
}

static void SLSetLastError(NSString *_Nullable text) {
    [SLStateLock() lock];
    gLastError = [text copy];
    [SLStateLock() unlock];
}

static NSString *SLNormalizePath(NSString *path) {
    if (!path.length) return path;
    if ([path isEqualToString:@"/var"] || [path hasPrefix:@"/var/"]) {
        return [@"/private" stringByAppendingString:path];
    }
    return path;
}

static void SLCacheName(NSString *identifier, NSString *name) {
    if (!identifier.length || !name.length) return;
    [SLStateLock() lock];
    gNameCache[identifier] = name;
    [SLStateLock() unlock];
}

static void SLPersistNameCache(void) {
    [SLStateLock() lock];
    NSDictionary *snapshot = [gNameCache copy];
    [SLStateLock() unlock];
    if (snapshot.count) {
        [NSUserDefaults.standardUserDefaults setObject:snapshot forKey:kNameCacheKey];
    }
}

/// 对齐 HDtool 的 XCTReadInfo：先直读，读不到就对 bundle 目录与文件本身各 grant
/// 一次再读。侧载 App 的 bundle 分布在 /private/var/containers/Bundle/Application/<UUID>/，
/// 不 grant 时 NSData 拿到的永远是空——这正是「名称只剩 Bundle ID」的根因。
static NSData *SLReadFileWithGrant(NSString *path, NSUInteger limit) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || data.length > limit) {
        hd_grant(path.stringByDeletingLastPathComponent);
        hd_grant(path);
        data = [NSData dataWithContentsOfFile:path];
    }
    return (data.length && data.length <= limit) ? data : nil;
}

static NSDictionary *SLReadInfo(NSString *bundlePath) {
    NSString *path = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
    NSData *data = SLReadFileWithGrant(path, 8 * 1024 * 1024);
    if (!data.length) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                        options:0 format:NULL error:NULL];
    return [plist isKindOfClass:NSDictionary.class] ? (NSDictionary *)plist : nil;
}

/// 从 App 包读取显示名；Info.plist 没有时再看当前语言的 InfoPlist.strings。
static NSString *SLNameFromBundle(NSString *bundlePath) {
    if (!bundlePath.length) return nil;
    // 真机沙盒里 bundle 路径可能是 /var/...，grant 需要用 /private/var/...。
    NSString *canonical = bundlePath;
    if ([canonical hasPrefix:@"/var/"]) canonical = [@"/private" stringByAppendingString:canonical];

    NSDictionary *info = SLReadInfo(canonical);
    NSString *display = info[@"CFBundleDisplayName"];
    if (![display isKindOfClass:NSString.class] || !display.length) display = info[@"CFBundleName"];
    if ([display isKindOfClass:NSString.class] && display.length) return display;

    // Info.plist 里 CFBundleDisplayName 常写成 __CFBundleDisplayName 这类 key，
    // 或需要本地化字符串。逐个语言读 InfoPlist.strings（同样带 grant）。
    NSArray *languages = NSLocale.preferredLanguages ?: @[];
    for (NSString *language in languages) {
        NSString *folder = [language stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
        for (NSString *base in @[folder, [folder componentsSeparatedByString:@"_"].firstObject]) {
            if (!base.length) continue;
            NSString *path = [canonical stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"%@.lproj/InfoPlist.strings", base]];
            NSData *data = SLReadFileWithGrant(path, 2 * 1024 * 1024);
            if (!data.length) continue;
            id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                options:0 format:NULL error:NULL];
            if (![plist isKindOfClass:NSDictionary.class]) continue;
            NSString *localized = ((NSDictionary *)plist)[@"CFBundleDisplayName"]
                                  ?: ((NSDictionary *)plist)[@"CFBundleName"];
            if ([localized isKindOfClass:NSString.class] && localized.length) return localized;
        }
    }
    return nil;
}

/// 从 LSApplicationWorkspace 直接读已安装 App 的显示名。
/// 这条路径不依赖 LaunchServices csstore 数据库——签名环境里数据库常常定位失败，
/// 但 Workspace 服务始终能列出已安装 App 及其 localizedName。
///
/// 关键：不能用 dispatch_once 永久缓存。冷启动时 Workspace 服务可能尚未就绪，
/// 第一次查询拿到空表后再也不会重试，第三方 App 就永远只剩 Bundle ID。
/// 改成带 TTL 的可重建缓存，扫描开始时强制重建一次。
static NSDictionary<NSString *, NSString *> *SLWorkspaceDisplayNames(BOOL force) {
    static NSDictionary<NSString *, NSString *> *names = nil;
    static CFAbsoluteTime builtAt = 0;
    static BOOL hasNames = NO;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [SLStateLock() lock];
    // 拿到过名称 → 缓存 5 分钟；一直拿不到 → 15 秒就重试，避免冷启动空窗。
    NSTimeInterval ttl = hasNames ? 300 : 15;
    BOOL fresh = names && (now - builtAt) < ttl;
    NSDictionary *cached = fresh ? names : nil;
    [SLStateLock() unlock];
    if (cached && !force) return cached;

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
    SEL appsSel = NSSelectorFromString(@"allInstalledApplications");
    SEL idSel = NSSelectorFromString(@"bundleIdentifier");
    SEL pathSel = NSSelectorFromString(@"bundlePath");
    if (workspaceClass && [workspaceClass respondsToSelector:defaultSel]) {
        @try {
            id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
            id workspace = send(workspaceClass, defaultSel);
            NSArray *apps = [workspace respondsToSelector:appsSel] ? send(workspace, appsSel) : nil;
            for (id proxy in apps) {
                @autoreleasepool {
                    if (![proxy respondsToSelector:idSel]) continue;
                    NSString *bid = send(proxy, idSel);
                    if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
                    NSString *name = nil;
                    // localizedName 是 iOS 上最稳定的键；先 KVC，再消息发送兜底。
                    for (NSString *key in @[@"localizedName", @"localizedDisplayName", @"name"]) {
                        SEL keySel = NSSelectorFromString(key);
                        id value = nil;
                        @try { value = [proxy valueForKey:key]; }
                        @catch (__unused NSException *exception) { value = nil; }
                        if (![value isKindOfClass:NSString.class] || !((NSString *)value).length) {
                            if ([proxy respondsToSelector:keySel]) {
                                @try {
                                    id (*nameSend)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
                                    value = nameSend(proxy, keySel);
                                } @catch (__unused NSException *exception) { value = nil; }
                            }
                        }
                        if ([value isKindOfClass:NSString.class] && ((NSString *)value).length) {
                            name = (NSString *)value;
                            break;
                        }
                    }
                    // 再兜底：从 App 包 Info.plist 读 CFBundleDisplayName / CFBundleName。
                    if (!name.length && [proxy respondsToSelector:pathSel]) {
                        NSString *bundlePath = send(proxy, pathSel);
                        if ([bundlePath isKindOfClass:NSString.class] && bundlePath.length) {
                            name = SLNameFromBundle(bundlePath);
                        }
                    }
                    if (name.length) map[bid] = name;
                }
            }
        } @catch (__unused NSException *exception) {
        }
    }
    NSDictionary *built = [map copy];
    [SLStateLock() lock];
    // 拿到结果就更新并重置短 TTL；空表保留上次的有效结果不覆盖。
    if (built.count) {
        names = built;
        hasNames = YES;
        builtAt = CFAbsoluteTimeGetCurrent();
    } else if (!names) {
        names = built;
        builtAt = CFAbsoluteTimeGetCurrent();
    }
    NSDictionary *result = names;
    [SLStateLock() unlock];
    return result;
}

/// 用 LSApplicationWorkspace 的 applicationForBundleIdentifier: 精确查询单个 App。
/// 这是图标解析（XCTSystemIconData）已验证在侧载 App 上能拿到 proxy 的路径；
/// allInstalledApplications 对侧载 App 常常拿不到 localizedName，但精确查询可以。
/// 同时把 proxy 的 bundlePath 记下来，供真名与图标共用。
static NSString *SLNameFromWorkspaceProxy(NSString *identifier) {
    if (!identifier.length) return nil;
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!wsClass) return nil;
    id (*send0)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id (*send1)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;

    id workspace = nil;
    for (NSString *sel in @[@"defaultWorkspace", @"sharedWorkspace"]) {
        SEL s = NSSelectorFromString(sel);
        if ([wsClass respondsToSelector:s]) {
            @try { workspace = send0(wsClass, s); } @catch (__unused NSException *e) { workspace = nil; }
            if (workspace) break;
        }
    }
    if (!workspace) return nil;

    id proxy = nil;
    for (NSString *sel in @[@"applicationForBundleIdentifier:",
                            @"applicationWithBundleIdentifier:",
                            @"applicationForIdentifier:"]) {
        SEL s = NSSelectorFromString(sel);
        if ([workspace respondsToSelector:s]) {
            @try { proxy = send1(workspace, s, identifier); } @catch (__unused NSException *e) { proxy = nil; }
            if (proxy) break;
        }
    }
    if (!proxy) return nil;

    // 侧载 App 的 localizedName 往往就是系统里显示的中文名。
    for (NSString *key in @[@"localizedName", @"localizedDisplayName", @"name", @"_displayName"]) {
        SEL s = NSSelectorFromString(key);
        id value = nil;
        @try { value = [proxy valueForKey:key]; } @catch (__unused NSException *e) { value = nil; }
        if (![value isKindOfClass:NSString.class] || !((NSString *)value).length) {
            if ([proxy respondsToSelector:s]) {
                @try { value = send0(proxy, s); } @catch (__unused NSException *e) { value = nil; }
            }
        }
        if ([value isKindOfClass:NSString.class] && ((NSString *)value).length &&
            ![((NSString *)value) isEqualToString:identifier]) {
            return (NSString *)value;
        }
    }

    // 名称字段为空时，从 proxy 的 bundlePath 读 Info.plist（带两级 grant）。
    for (NSString *key in @[@"bundlePath", @"_bundlePath", @"path"]) {
        SEL s = NSSelectorFromString(key);
        id value = nil;
        @try { value = [proxy valueForKey:key]; } @catch (__unused NSException *e) { value = nil; }
        if (![value isKindOfClass:NSString.class] || !((NSString *)value).length) {
            if ([proxy respondsToSelector:s]) {
                @try { value = send0(proxy, s); } @catch (__unused NSException *e) { value = nil; }
            }
        }
        if ([value isKindOfClass:NSString.class] && ((NSString *)value).length) {
            NSString *name = SLNameFromBundle((NSString *)value);
            if (name.length && ![name isEqualToString:identifier]) return name;
        }
    }
    return nil;
}

/// 从 bundle 容器目录直读 Info.plist 的 bundleID → 显示名映射。
/// 这条路径完全不依赖 LaunchServices csstore 数据库，也不依赖一次性 inode 搜索：
/// iOS 上 /private/var/containers/Bundle/Application/<UUID>/<App>.app 普遍可读，
/// 侧载 App 的真名几乎都在各自的 Info.plist 里。只有在识别到 bundle 时才 grant，
/// 避免冷启动就对上百个容器授权。结果带 TTL 缓存，滚动列表不会重复扫盘。
static NSDictionary<NSString *, NSString *> *SLBundleNamesFromDisk(BOOL force) {
    static NSDictionary<NSString *, NSString *> *names = nil;
    static CFAbsoluteTime builtAt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [SLStateLock() lock];
    BOOL fresh = names && (now - builtAt) < 300;
    NSDictionary *cached = (fresh && !force) ? names : nil;
    [SLStateLock() unlock];
    if (cached) return cached;

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    NSString *bundleRoot = @"/private/var/containers/Bundle/Application";

    // 两个来源：① 直接列目录；② HDtool 已验证可用的 bundle 容器表。
    // 某些系统版本下 bundleRoot 不能直接列举，②能兜住。
    NSMutableArray<NSString *> *containers = [NSMutableArray array];
    NSArray<NSString *> *uuids = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:bundleRoot error:nil];
    for (NSString *uuid in uuids ?: @[]) {
        [containers addObject:[bundleRoot stringByAppendingPathComponent:uuid]];
    }
    for (NSString *known in (hd_ls_bundle_containers() ?: @[])) {
        NSString *path = SLNormalizePath(known);
        if (path.length && ![containers containsObject:path]) [containers addObject:path];
    }

    for (NSString *container in containers) {
        @autoreleasepool {
            NSArray<NSString *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:container error:nil];
            NSString *bundle = nil;
            for (NSString *item in items ?: @[]) {
                if ([item.pathExtension isEqualToString:@"app"]) { bundle = [container stringByAppendingPathComponent:item]; break; }
            }
            if (!bundle.length) continue;
            NSDictionary *info = SLReadInfo(bundle);
            NSString *bid = info[@"CFBundleIdentifier"];
            if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
            NSString *display = SLNameFromBundle(bundle);
            if (display.length && ![display isEqualToString:bid]) map[bid] = display;
        }
    }

    [SLStateLock() lock];
    if (map.count) { names = [map copy]; builtAt = CFAbsoluteTimeGetCurrent(); }
    NSDictionary *result = names;
    [SLStateLock() unlock];
    return result;
}

/// 真实显示名：本地缓存 → Workspace 名称表 → LaunchServices 库 → LSApplicationProxy
/// → App 包 Info.plist → 磁盘 bundle 目录直读 → Bundle ID。
/// 磁盘直读是最终兜底：即使 csstore 数据库与 Workspace 都拿不到（签名环境常见），
/// 直接从 .app/Info.plist 读 CFBundleDisplayName 仍能得到真名。
static NSString *SLDisplayName(NSString *identifier) {
    if (!identifier.length) return identifier;

    [SLStateLock() lock];
    NSString *cached = gNameCache[identifier];
    [SLStateLock() unlock];
    if (cached.length && ![cached isEqualToString:identifier]) return cached;

    // 精确 Workspace 查询优先：图标解析已证明这条路径在侧载 App 上能拿到 proxy。
    // 侧载 App 不进 csstore，hd_display_name/allInstalledApplications 都拿不到真名，
    // 只有 applicationForBundleIdentifier: 能查到 localizedName / bundlePath。
    NSString *proxyName = SLNameFromWorkspaceProxy(identifier);
    if (proxyName.length && ![proxyName isEqualToString:identifier]) {
        SLCacheName(identifier, proxyName);
        return proxyName;
    }

    // 磁盘直读兜底：它是侧载 App 稳定拿到真名的第二条来源。
    NSDictionary<NSString *, NSString *> *diskNames = SLBundleNamesFromDisk(NO);
    NSString *diskName = diskNames[identifier];
    if (!diskName.length) {
        // 容器 identifier 与 Info.plist 的 CFBundleIdentifier 可能大小写/后缀不同，
        // 做一次不区分大小写的匹配兜底。
        for (NSString *key in diskNames) {
            if ([key caseInsensitiveCompare:identifier] == NSOrderedSame) {
                diskName = diskNames[key];
                break;
            }
        }
    }
    if (diskName.length && ![diskName isEqualToString:identifier]) {
        SLCacheName(identifier, diskName);
        return diskName;
    }

    NSDictionary<NSString *, NSString *> *workspaceNames = SLWorkspaceDisplayNames(NO);
    NSString *workspaceName = workspaceNames[identifier];
    if ([workspaceName isKindOfClass:NSString.class] && workspaceName.length &&
        ![workspaceName isEqualToString:identifier]) {
        SLCacheName(identifier, workspaceName);
        return workspaceName;
    }

    NSString *name = hd_display_name(identifier);
    if (name.length && ![name isEqualToString:identifier]) {
        SLCacheName(identifier, name);
        return name;
    }

    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxyClass && [proxyClass respondsToSelector:factory]) {
        @try {
            id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, factory, identifier);
            NSString *localized = [proxy valueForKey:@"localizedName"];
            if (localized.length && ![localized isEqualToString:identifier]) {
                SLCacheName(identifier, localized);
                return localized;
            }
        } @catch (__unused NSException *exception) {
        }
    }

    // 名称库不可用时直接读 App 包；SLNameFromBundle 内部已按 HDtool 方式两级授权。
    NSString *bundlePath = hd_bundle_path_for_id(identifier);
    if (!bundlePath.length && [identifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        bundlePath = NSBundle.mainBundle.bundlePath;
    }
    if (bundlePath.length) {
        NSString *display = SLNameFromBundle(bundlePath);
        if (display.length && ![display isEqualToString:identifier]) {
            SLCacheName(identifier, display);
            return display;
        }
    }

    return name.length ? name : identifier;
}

/// HD Files 在 main() 里注册三个 hook；SwiftUI 没有显式 main，用 dyld 构造器更早注册。
static BOOL SLConfirmFullScan(NSString *what, int64_t ids, double seconds) {
    hd_log(@"允许完整扫描：%@ | %lld 个文件 ID | 约 %.0f 秒", what, (long long)ids, seconds);
    return YES;
}

static void SLForwardScanProgress(int64_t done, int64_t total, NSUInteger found, BOOL finished) {
    double fraction = total > 0
        ? MIN(1.0, MAX(0.0, (double)done / (double)total))
        : (finished ? 1.0 : 0.0);
    void (^legacy)(double, NSUInteger) = nil;
    void (^detailed)(double, NSUInteger, NSUInteger) = nil;
    [gProgressLock lock];
    legacy = gProgressBlock;
    detailed = gDetailedProgressBlock;
    [gProgressLock unlock];
    NSUInteger totalCount = total > 0 ? (NSUInteger)total : 0;
    if (legacy) legacy(fraction, found);
    if (detailed) detailed(fraction, found, totalCount);
}

/// 每解析出一个可访问 App 就通知 Swift 层，让缓存页可以边扫描边显示应用。
static void SLNotifyAppFound(NSDictionary<NSString *, id> *app, NSUInteger index, NSUInteger total) {
    void (^block)(NSDictionary<NSString *, id> *, NSUInteger, NSUInteger) = nil;
    [gProgressLock lock];
    block = gAppFoundBlock;
    [gProgressLock unlock];
    if (block) block(app, index, total);
}

static void SLScanProgressHook(int64_t done, int64_t total, BOOL finished) {
    SLForwardScanProgress(done, total, 0, finished);
}

__attribute__((constructor))
static void SLCrossAppAccessBootstrap(void) {
    (void)SLStateLock();
    // 和 HDtool 一样打开 Assets.car 图标解析，否则只有系统 App 能显示图标。
    XCTSetCatalogIconsEnabled(YES);
    hd_set_container_label_resolver(hd_bundle_id_for_container);
    hd_set_container_list_provider(hd_ls_container_paths);
    hd_set_full_scan_ui(SLConfirmFullScan, SLScanProgressHook);
}

@implementation SLCrossAppAccess

+ (void)prepare {
    // hd_app_group() 会恢复上次中断的 Caches 交换；第一次调用有少量开销。
    (void)hd_app_group();
}

+ (nullable NSString *)lastError {
    [SLStateLock() lock];
    NSString *text = gLastError;
    [SLStateLock() unlock];
    return text;
}

+ (nullable NSString *)unavailableReason {
    // hotd0g 不依赖 App Group，也不需要 iOS 26+。真正的前置条件是
    // Siri Shortcuts 的 XPC 服务可用，且（iOS 18/27）有 FileProvider carrier。
    if (!hd_available()) {
        if (hd_service_refused()) {
            return @"Siri Shortcuts 服务被拒绝（EPERM）。请重启设备后重试。";
        }
        return [NSString stringWithFormat:@"hotd0g 当前不可用：%@", hd_status()];
    }
    return nil;
}

#pragma mark - 扫描

+ (BOOL)isScanning {
    return atomic_load(&gScanning);
}

+ (void)stopScanning {
    hd_full_scan_stop();
}

+ (BOOL)fullScanWasDeclined {
    return hd_full_scan_was_declined();
}

+ (NSArray<NSDictionary<NSString *, id> *> *)scanApplicationsWithRefresh:(BOOL)refresh
                                                               progress:(void (^ _Nullable)(double, NSUInteger))progress {
    return [self scanApplicationsWithRefresh:refresh
                                    progress:^(double fraction, NSUInteger found, NSUInteger total) {
        if (progress) progress(fraction, found);
    } onAppFound:nil];
}

+ (NSArray<NSDictionary<NSString *, id> *> *)scanApplicationsWithRefresh:(BOOL)refresh
                                                               progress:(void (^ _Nullable)(double, NSUInteger, NSUInteger))progress
                                                             onAppFound:(void (^ _Nullable)(NSDictionary<NSString *, id> *, NSUInteger, NSUInteger))onAppFound {
    [SLStateLock() lock];
    [gProgressLock lock];
    gDetailedProgressBlock = [progress copy];
    gAppFoundBlock = [onAppFound copy];
    [gProgressLock unlock];
    [SLStateLock() unlock];

    atomic_store(&gScanning, 1);
    @try {
        // hotd0g 扫描不依赖 App Group / iOS 26+。若服务不可用，给出明确原因，
        // 但仍返回空列表由界面展示（SandboxHealthStore 会带上 unavailableReason）。
        if (!hd_available()) {
            SLSetLastError([NSString stringWithFormat:@"hotd0g 不可用：%@", hd_status()]);
            return @[];
        }

        // 与 HDtool 完全一致：每次扫描都先 reset miss + invalidate，再 enumerate，
        // 最后才加载名称库。只在 refresh 时做会让名称库一次定位失败后进入 24 小时
        // 冷却，第三方 App 就永远只剩 Bundle ID。
        hd_display_names_reset_miss();
        hd_enumerate_invalidate();

        NSArray<NSString *> *paths = hd_enumerate(@"/private/var/mobile/Containers/Data/Application",
                                                  0,
                                                  nil,
                                                  ^(int64_t done, int64_t total, NSUInteger found) {
            SLForwardScanProgress(done, total, found, NO);
        });

        [SLStateLock() lock];
        gScannedPaths = [paths copy] ?: @[];
        [SLStateLock() unlock];

        if (!paths.count) {
            NSString *hint = hd_full_scan_was_declined()
                ? @"完整 inode 扫描被拒绝，请重试。"
                : @"请检查 hotd0g 服务状态与 carrier，或先点「重置访问缓存」。";
            SLSetLastError([NSString stringWithFormat:@"没有取得应用容器列表。%@", hint]);
            return @[];
        }

        // 关键顺序（对齐 Hotdog）：枚举完成后立刻加载 csstore 名称库。
        // 上面 hd_enumerate 已通过 gContainerListProvider 定位了数据库，
        // 这里必须紧跟加载，不能先做别的名称查询消耗一次性搜索机会。
        if (!hd_display_names_loaded()) hd_load_display_names();
        // 名称库仍为空：清掉「发现失败」的 24 小时冷却，再同步定位一次（最多 20 秒）。
        // 不清冷却的话，一次失败后下拉刷新也会直接返回 NO，永远拿不到真名。
        if (!hd_display_names_loaded()) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"HDLaunchServicesDiscoveryMissedAt"];
            (void)hd_ensure_ls_store_for_names();
        }
        if (!hd_display_names_loaded()) hd_load_display_names();

        // 名称库就绪后再预热另外两条来源：Workspace 精确查询 + 磁盘 Info.plist 直读。
        // 它们不依赖 csstore，用于补上不在数据库里的侧载 App。
        (void)SLWorkspaceDisplayNames(YES);
        (void)SLBundleNamesFromDisk(YES);

        NSMutableArray<NSDictionary<NSString *, id> *> *result =
            [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *rawPath in paths) {
            @autoreleasepool {
                NSString *path = SLNormalizePath(rawPath);
                NSString *identifier = hd_container_label(path);
                if (!identifier.length) identifier = hd_bundle_id_for_container(path);
                if (!identifier.length) continue;
                // 先确认这个容器真的能拿到 token，拿不到的就不显示。
                if (!hd_grant(path)) continue;
                NSString *name = SLDisplayName(identifier);
                NSDictionary<NSString *, id> *app = @{ @"bundleID": identifier,
                                                       @"name": name,
                                                       @"dataPath": path,
                                                       @"system": @([identifier hasPrefix:@"com.apple."]) };
                [result addObject:app];
                SLNotifyAppFound(app, result.count - 1, (NSUInteger)paths.count);
            }
        }

        if (!result.count) {
            SLSetLastError([NSString stringWithFormat:@"找到 %lu 个容器路径，但没有一个能取得 token 或身份标识。",
                            (unsigned long)paths.count]);
        } else {
            SLSetLastError(nil);
        }
        SLPersistNameCache();
        return result;
    } @finally {
        [gProgressLock lock];
        gProgressBlock = nil;
        gDetailedProgressBlock = nil;
        gAppFoundBlock = nil;
        [gProgressLock unlock];
        atomic_store(&gScanning, 0);
    }
}

+ (NSArray<NSDictionary<NSString *, id> *> *)installedApplications {
    return [self scanApplicationsWithRefresh:NO progress:nil];
}

#pragma mark - 查询

+ (NSDictionary<NSString *, NSString *> *)containerIdentifiers {
    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];

    NSArray<NSString *> *listed = hd_ls_container_paths(nil);
    for (NSString *raw in listed) {
        @autoreleasepool {
            NSString *path = SLNormalizePath(raw);
            if (!path.length || map[path]) continue;
            NSString *label = hd_container_label(path);
            if (!label.length) label = hd_bundle_id_for_container(path);
            map[path] = label ?: @"";
        }
    }

    [SLStateLock() lock];
    NSArray<NSString *> *scanned = gScannedPaths;
    [SLStateLock() unlock];
    for (NSString *raw in scanned) {
        @autoreleasepool {
            NSString *path = SLNormalizePath(raw);
            if (!path.length || map[path]) continue;
            NSString *label = hd_container_label(path);
            if (!label.length) label = hd_bundle_id_for_container(path);
            map[path] = label ?: @"";
        }
    }
    return map;
}

+ (void)loadDisplayNamesIfNeeded {
    if (!hd_display_names_loaded()) hd_load_display_names();
}

+ (nullable NSString *)localizedNameForBundleID:(NSString *)bundleID {
    if (!bundleID.length) return nil;
    return SLDisplayName(bundleID);
}

+ (nullable NSData *)iconPNGForBundleID:(NSString *)bundleID {
    if (!bundleID.length) return nil;
    return XCTAppIconPNG(bundleID);
}

+ (nullable NSString *)dataContainerPathForBundleID:(NSString *)bundleID {
    if (!bundleID.length) return nil;

    [SLStateLock() lock];
    NSArray<NSString *> *scanned = gScannedPaths;
    [SLStateLock() unlock];

    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithArray:scanned ?: @[]];
    NSArray<NSString *> *listed = hd_ls_container_paths(nil);
    if (listed.count) [candidates addObjectsFromArray:listed];

    for (NSString *raw in candidates) {
        NSString *path = SLNormalizePath(raw);
        NSString *label = hd_container_label(path);
        if (!label.length) label = hd_bundle_id_for_container(path);
        if ([label isEqualToString:bundleID]) return path;
    }
    return nil;
}

#pragma mark - 系统容器根目录

/// 容器身份：LaunchServices 映射 → 容器元数据里的 MCMMetadataIdentifier。
/// App Group 容器不属于某个 App，数据库不会映射 owner，只有元数据里有 group id。
static NSString *SLContainerIdentifier(NSString *path) {
    NSString *label = hd_container_label(path);
    if (label.length) return label;
    label = hd_bundle_id_for_container(path);
    if (label.length) return label;

    NSString *meta = [path stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    hd_grant(path);
    NSData *data = hd_read(meta, 0, nil);
    if (!data.length) return nil;
    id info = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:NULL];
    if (![info isKindOfClass:NSDictionary.class]) return nil;
    NSString *identifier = ((NSDictionary *)info)[@"MCMMetadataIdentifier"];
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

/// 列出某个容器父目录的直接子容器。
///
/// 关键：这些父目录全部位于 hotd0g 可达的 /private/var/mobile/Containers 下。
/// 直接用 hotd0g 原生的 hd_list_dir（token 授权后 opendir/readdir，毫秒级），
/// 取代老的 hd_enumerate 全卷 inode 扫描——后者首次/TTL 过期时要几十秒到数小时，
/// 正是「正在读取容器列表」长时间转圈的根因。
/// 只有 hd_list_dir 拿不到结果时才回退到老扫描，保证兼容。
static NSArray<NSString *> *SLPathsUnderRoot(NSString *root) {
    static NSString *const bundleRoot = @"/private/var/containers/Bundle/Application";
    static NSString *const appGroupRoot = @"/private/var/mobile/Containers/Shared/AppGroup";
    static NSString *const dataRoot = @"/private/var/mobile/Containers/Data/Application";
    static NSString *const pluginRoot = @"/private/var/mobile/Containers/Data/PluginKitPlugin";
    static NSString *const daemonRoot = @"/private/var/mobile/Containers/Data/InternalDaemon";

    if ([root isEqualToString:bundleRoot]) {
        return hd_ls_bundle_containers() ?: @[];
    }
    BOOL hotdogListable = [root isEqualToString:appGroupRoot] || [root isEqualToString:dataRoot] ||
                          [root isEqualToString:pluginRoot] || [root isEqualToString:daemonRoot];
    if (hotdogListable) {
        // ① hotd0g 原生直列：token + readdir，秒级。hd_list_dir 返回子项全路径。
        NSArray<NSString *> *direct = hd_list_dir(root);
        if (direct.count) return direct;
        // ② 已持有 token 时 NSFileManager 可直接读，无需再走全卷扫描。
        NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:nil];
        if (names.count) {
            NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:names.count];
            for (NSString *name in names) {
                if ([name hasPrefix:@"."]) continue;
                [paths addObject:[root stringByAppendingPathComponent:name]];
            }
            if (paths.count) return paths;
        }
        // ③ 兜底：老的全卷 inode 扫描（仅前两种都拿不到时）。
        return hd_enumerate(root, 0, nil, nil) ?: @[];
    }
    // System Data 等其它路径：从已知列表里筛，避免触发全盘扫描。
    NSMutableArray<NSString *> *known = [NSMutableArray array];
    NSArray<NSString *> *listed = hd_ls_container_paths(nil);
    if (listed.count) [known addObjectsFromArray:listed];
    [SLStateLock() lock];
    NSArray<NSString *> *scanned = gScannedPaths;
    [SLStateLock() unlock];
    if (scanned.count) [known addObjectsFromArray:scanned];
    return [known filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id path, NSDictionary *__unused bindings) {
        return [SLNormalizePath((NSString *)path).stringByDeletingLastPathComponent isEqualToString:root];
    }]];
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)containersUnderRootQuick:(NSString *)root {
    NSString *base = SLNormalizePath(root);
    if (!base.length) return @[];

    // 已有完整结果（带名字）直接用，不必再枚举。
    [SLStateLock() lock];
    NSArray *cached = gRootContainers[base];
    [SLStateLock() unlock];
    if (cached) return cached;

    // 只走廉价来源枚举路径，不碰名称库（这正是慢点：有界 inode 搜索最多 20 秒）。
    NSArray<NSString *> *paths = SLPathsUnderRoot(base) ?: @[];
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *raw in paths) {
        @autoreleasepool {
            NSString *path = SLNormalizePath(raw);
            if (!path.length || [seen containsObject:path]) continue;
            if (![path.stringByDeletingLastPathComponent isEqualToString:base]) continue;
            [seen addObject:path];
            NSString *identifier = SLContainerIdentifier(path) ?: @"";
            // name 留空：Swift 层 displayName 会退回 identifier / 路径末段先显示。
            [rows addObject:@{ @"path": path, @"identifier": identifier, @"name": @"" }];
        }
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *an = ((NSString *)a[@"identifier"]).length ? (NSString *)a[@"identifier"] : ((NSString *)a[@"path"]).lastPathComponent;
        NSString *bn = ((NSString *)b[@"identifier"]).length ? (NSString *)b[@"identifier"] : ((NSString *)b[@"path"]).lastPathComponent;
        return [an localizedStandardCompare:bn];
    }];
    // 故意不写 gRootContainers：无名字结果不能污染带名字的缓存。
    return [rows copy];
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)containersUnderRoot:(NSString *)root {
    NSString *base = SLNormalizePath(root);
    if (!base.length) return @[];

    // 名称库若刚变为可用，之前缓存的都是「只有 Bundle ID」的旧结果，必须重算。
    BOOL namesWereLoaded = hd_display_names_loaded();

    [SLStateLock() lock];
    NSArray *cached = gRootContainers[base];
    [SLStateLock() unlock];
    if (cached && namesWereLoaded) return cached;

    // 容器枚举已走 hotd0g 原生 hd_list_dir（token + readdir，秒级），
    // 不再像老 WQFiles 逻辑依赖 hd_enumerate 全卷 inode 扫描来顺带加载 csstore。
    NSArray<NSString *> *paths = SLPathsUnderRoot(base) ?: @[];

    // 名称补全只走廉价来源：Workspace proxy + App 包磁盘直读（均带 TTL 缓存），
    // SLDisplayName 内部逐个尝试。不再主动触发 hd_ensure_ls_store_for_names 的
    // 有界 inode 搜索（最多 20 秒），也不再每次清 24h 冷却强制重扫——
    // 彻底去掉后台补名的长耗时与重复扫描。名称库若此前已加载会被自然复用。
    (void)SLWorkspaceDisplayNames(NO);
    (void)SLBundleNamesFromDisk(NO);

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *raw in paths) {
        @autoreleasepool {
            NSString *path = SLNormalizePath(raw);
            if (!path.length || [seen containsObject:path]) continue;
            if (![path.stringByDeletingLastPathComponent isEqualToString:base]) continue;
            [seen addObject:path];
            NSString *identifier = SLContainerIdentifier(path) ?: @"";
            NSString *name = identifier.length ? SLDisplayName(identifier) : @"";
            if (!name.length || [name isEqualToString:identifier]) name = @"";
            [rows addObject:@{ @"path": path, @"identifier": identifier, @"name": name }];
        }
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *an = ((NSString *)a[@"name"]).length ? (NSString *)a[@"name"] : ((NSString *)a[@"path"]).lastPathComponent;
        NSString *bn = ((NSString *)b[@"name"]).length ? (NSString *)b[@"name"] : ((NSString *)b[@"path"]).lastPathComponent;
        return [an localizedStandardCompare:bn];
    }];
    SLPersistNameCache();

    NSArray *result = [rows copy];
    [SLStateLock() lock];
    gRootContainers[base] = result;
    [SLStateLock() unlock];
    return result;
}

+ (void)clearContainerRootCache {
    [SLStateLock() lock];
    [gRootContainers removeAllObjects];
    [SLStateLock() unlock];
}

#pragma mark - 访问

+ (BOOL)grantAccessToPath:(NSString *)path {
    if (!path.length) {
        SLSetLastError(@"目标路径为空");
        return NO;
    }
    NSString *normalized = SLNormalizePath(path);
    // hotd0g 只能覆盖 /private/var/mobile 及其 Containers / Media / Library。
    // 提前挡掉到不了的路径，避免每次都走一轮注定失败的 XPC。
    if (!hd_supports(normalized)) {
        SLSetLastError(@"hotd0g 无法到达该路径（仅限 /private/var/mobile 及其 Containers/Media/Library）");
        return NO;
    }
    BOOL ok = hd_grant(normalized);
    if (!ok) {
        SLSetLastError([NSString stringWithFormat:@"hotd0g 申请访问权限失败：%@", hd_status()]);
    }
    return ok;
}

/// 对齐 HDtool 的 forgetLaunchServicesStore：清掉记住的数据库位置与各类冷却，
/// 让下一次扫描重新定位名称库。名字缓存也一起清空，避免重置后仍显示旧解析结果。
+ (void)forgetLaunchServicesStore {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:@"HDLaunchServicesStore"];
    [defaults removeObjectForKey:@"HDLaunchServicesStoreMissedAt"];
    hd_display_names_reset_miss();
    hd_enumerate_invalidate();
    [SLStateLock() lock];
    [gNameCache removeAllObjects];
    [SLStateLock() unlock];
    SLPersistNameCache();
    [self clearContainerRootCache];
}

+ (BOOL)resetAccessCache {
    NSString *reason = nil;
    if (hd_reset_access_cache(&reason)) {
        SLSetLastError(nil);
        [self forgetLaunchServicesStore];
        return YES;
    }
    SLSetLastError(reason ?: @"重置访问缓存失败");
    return NO;
}

#pragma mark - hotd0g 路由与状态

+ (BOOL)hotdogAvailable {
    return hd_available();
}

+ (nonnull NSString *)hotdogStatus {
    return hd_status() ?: @"未知";
}

+ (NSInteger)probeHotdogService:(NSTimeInterval *)seconds detail:(NSString *_Nullable *_Nullable)detail {
    return (NSInteger)hd_probe_service(seconds, detail);
}

+ (BOOL)hotdogHasCarrier {
    return hd_has_carrier();
}

+ (BOOL)setHotdogCarrierURL:(NSURL *)url {
    BOOL ok = hd_set_carrier_url(url);
    if (!ok) SLSetLastError(@"该文件夹不能作为 FileProvider carrier，请换一个「我的 iPhone」下的文件夹");
    return ok;
}

+ (void)resetHotdog {
    hd_reset();
}

+ (BOOL)hotdogEntitled {
    return hd_entitled();
}

@end
