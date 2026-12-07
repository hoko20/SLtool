//
//  SLCrossAppAccess.m
//  SLtool
//
//  WQ Files 0.9.5 的薄适配层。底层实现位于 ./WQFiles/：
//  WQAccess（worse_query，Taj C / forcequitOS，GPL-3.0-or-later）。
//
//  这样做的原因：iOS 26 上系统容器父目录无法直接授权，App 列表必须依靠
//  WQAccess 的 LaunchServices 数据库枚举 / inode 扫描，自己实现很难对齐。
//

#import "SLCrossAppAccess.h"
#import "WQFiles/WQAccess.h"
#import "WQFiles/WQLaunchServices.h"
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
static atomic_bool gScanning = 0;
static NSString *const kNameCacheKey = @"SLWQFilesDisplayNames";

static NSLock *SLStateLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gStateLock = [NSLock new];
        gProgressLock = [NSLock new];
        gScannedPaths = @[];
        NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kNameCacheKey];
        gNameCache = saved ? [saved mutableCopy] : [NSMutableDictionary dictionary];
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

/// 从 App 包读取显示名；Info.plist 没有时再看当前语言的 InfoPlist.strings。
static NSString *SLNameFromBundle(NSString *bundlePath) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *display = info[@"CFBundleDisplayName"];
    if (![display isKindOfClass:NSString.class] || !display.length) {
        display = info[@"CFBundleName"];
    }
    if ([display isKindOfClass:NSString.class] && display.length) return display;

    for (NSString *language in NSLocale.preferredLanguages) {
        NSString *folder = [language stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
        NSString *path = [bundlePath stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"%@.lproj/InfoPlist.strings", folder]];
        NSDictionary *strings = [NSDictionary dictionaryWithContentsOfFile:path];
        NSString *localized = strings[@"CFBundleDisplayName"] ?: strings[@"CFBundleName"];
        if ([localized isKindOfClass:NSString.class] && localized.length) return localized;
    }
    return nil;
}

/// LaunchServices 名称库有时拿不到名字（签名环境不保留数据库时尤其常见）。
/// 这里再用 LSApplicationWorkspace.allInstalledApplications 逐个取 localizedName，
/// 一次构建全局表，之后按 Bundle ID 查表，避免重复遍历。
static NSDictionary<NSString *, NSString *> *SLWorkspaceDisplayNames(void) {
    static dispatch_once_t onceToken;
    static NSDictionary<NSString *, NSString *> *names = nil;
    dispatch_once(&onceToken, ^{
        NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
        SEL appsSel = NSSelectorFromString(@"allInstalledApplications");
        SEL idSel = NSSelectorFromString(@"bundleIdentifier");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSel]) {
            @try {
                id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
                id workspace = send(workspaceClass, defaultSel);
                NSArray *apps = [workspace respondsToSelector:appsSel] ? send(workspace, appsSel) : nil;
                for (id proxy in apps) {
                    if (![proxy respondsToSelector:idSel]) continue;
                    NSString *bid = send(proxy, idSel);
                    if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
                    NSString *name = nil;
                    // 直接用消息发送而不是 KVC：iOS 26 的私有 proxy 对部分键的
                    // valueForKey: 会抛异常，消息发送能覆盖更多系统版本。
                    for (NSString *key in @[@"localizedDisplayName", @"localizedName", @"name"]) {
                        SEL nameSel = NSSelectorFromString(key);
                        @try {
                            id (*nameSend)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
                            name = nameSend(proxy, nameSel);
                        } @catch (__unused NSException *exception) { name = nil; }
                        if (![name isKindOfClass:NSString.class] || !name.length) {
                            @try { name = [proxy valueForKey:key]; }
                            @catch (__unused NSException *exception) { name = nil; }
                        }
                        if ([name isKindOfClass:NSString.class] && name.length) break;
                        name = nil;
                    }
                    if (name.length) map[bid] = name;
                }
            } @catch (__unused NSException *exception) {
            }
        }
        names = [map copy];
    });
    return names;
}

/// 真实显示名：本地缓存 → LaunchServices 库 → LSApplicationProxy → Workspace 名称表 → App 包 Info.plist → Bundle ID。
static NSString *SLDisplayName(NSString *identifier) {
    if (!identifier.length) return identifier;

    [SLStateLock() lock];
    NSString *cached = gNameCache[identifier];
    [SLStateLock() unlock];
    if (cached.length) return cached;

    NSString *name = wq_display_name(identifier);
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
            if (localized.length) {
                SLCacheName(identifier, localized);
                return localized;
            }
        } @catch (__unused NSException *exception) {
        }
    }

    NSString *workspaceName = SLWorkspaceDisplayNames()[identifier];
    if (workspaceName.length) {
        SLCacheName(identifier, workspaceName);
        return workspaceName;
    }

    // 名称库不可用时直接读 App 包；读之前必须先授权 bundle 容器。
    NSString *bundlePath = wq_bundle_path_for_id(identifier);
    if (!bundlePath.length && [identifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        bundlePath = NSBundle.mainBundle.bundlePath;
    }
    if (bundlePath.length) {
        NSString *container = [bundlePath stringByDeletingLastPathComponent];
        if (container.length) wq_grant(container);
        NSString *display = SLNameFromBundle(bundlePath);
        if (display.length) {
            SLCacheName(identifier, display);
            return display;
        }
    }
    return name.length ? name : identifier;
}

/// WQ Files 在 main() 里注册三个 hook；SwiftUI 没有显式 main，用 dyld 构造器更早注册。
static BOOL SLConfirmFullScan(NSString *what, int64_t ids, double seconds) {
    wq_log(@"允许完整扫描：%@ | %lld 个文件 ID | 约 %.0f 秒", what, (long long)ids, seconds);
    return YES;
}

static void SLForwardScanProgress(int64_t done, int64_t total, NSUInteger found, BOOL finished) {
    double fraction = total > 0
        ? MIN(1.0, MAX(0.0, (double)done / (double)total))
        : (finished ? 1.0 : 0.0);
    void (^block)(double, NSUInteger) = nil;
    [gProgressLock lock];
    block = gProgressBlock;
    [gProgressLock unlock];
    if (block) block(fraction, found);
}

static void SLScanProgressHook(int64_t done, int64_t total, BOOL finished) {
    SLForwardScanProgress(done, total, 0, finished);
}

__attribute__((constructor))
static void SLCrossAppAccessBootstrap(void) {
    (void)SLStateLock();
    // 和 WQtool 一样打开 Assets.car 图标解析，否则只有系统 App 能显示图标。
    XCTSetCatalogIconsEnabled(YES);
    wq_set_container_label_resolver(wq_bundle_id_for_container);
    wq_set_container_list_provider(wq_ls_container_paths);
    wq_set_full_scan_ui(SLConfirmFullScan, SLScanProgressHook);
}

@implementation SLCrossAppAccess

+ (void)prepare {
    // wq_app_group() 会恢复上次中断的 Caches 交换；第一次调用有少量开销。
    (void)wq_app_group();
}

+ (BOOL)hasAppGroup {
    return wq_app_group() != nil;
}

+ (nullable NSString *)appGroupIdentifier {
    return wq_app_group();
}

+ (nullable NSString *)lastError {
    [SLStateLock() lock];
    NSString *text = gLastError;
    [SLStateLock() unlock];
    return text;
}

+ (nullable NSString *)unavailableReason {
    if (!wq_app_group()) {
        return @"当前签名没有 App Group。请用 SideStore / AltStore 等保留 App Group 的工具安装 SLtool。";
    }
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26) {
        return @"跨 App 容器访问需要 iOS 26 或更新版本。";
    }
    return nil;
}

#pragma mark - 扫描

+ (BOOL)isScanning {
    return atomic_load(&gScanning);
}

+ (void)stopScanning {
    wq_full_scan_stop();
}

+ (BOOL)fullScanWasDeclined {
    return wq_full_scan_was_declined();
}

+ (NSArray<NSDictionary<NSString *, id> *> *)scanApplicationsWithRefresh:(BOOL)refresh
                                                               progress:(void (^ _Nullable)(double, NSUInteger))progress {
    [SLStateLock() lock];
    [gProgressLock lock];
    gProgressBlock = [progress copy];
    [gProgressLock unlock];
    [SLStateLock() unlock];

    atomic_store(&gScanning, 1);
    @try {
        NSString *group = wq_app_group();
        if (!group) {
            SLSetLastError(@"当前签名没有 App Group。请用 SideStore / AltStore 等保留 App Group 的工具安装 SLtool。");
            return @[];
        }
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26) {
            SLSetLastError(@"跨 App 容器访问需要 iOS 26 或更新版本。");
            return @[];
        }

        // WQ Files 的顺序：先 invalidate 再 enumerate，最后才加载名称库。
        if (refresh) {
            wq_display_names_reset_miss();
            wq_enumerate_invalidate();
        }

        NSArray<NSString *> *paths = wq_enumerate(@"/private/var/mobile/Containers/Data/Application",
                                                  0,
                                                  nil,
                                                  ^(int64_t done, int64_t total, NSUInteger found) {
            SLForwardScanProgress(done, total, found, NO);
        });

        // 名称库只认记住的 LaunchServices 数据库路径；后台发现是异步的，签名环境下
        // 经常来不及完成，第三方 App 就只剩 Bundle ID。在扫描线程同步补一次定位，
        // 成功一次后路径会持久化，之后进页面零额外开销。
        (void)wq_ensure_ls_store_for_names();

        [SLStateLock() lock];
        gScannedPaths = [paths copy] ?: @[];
        [SLStateLock() unlock];

        if (!paths.count) {
            NSString *hint = wq_full_scan_was_declined()
                ? @"完整 inode 扫描被拒绝，请重试。"
                : @"请检查 App Group、系统版本，或先点「重置访问缓存」。";
            SLSetLastError([NSString stringWithFormat:@"没有取得应用容器列表（%@）。%@", group, hint]);
            return @[];
        }

        if (!wq_display_names_loaded()) wq_load_display_names();

        // 名称库若在上次错误时机加载失败过，第一次扫描时强制重试一次。
        static BOOL nameRepairTried = NO;
        if (!nameRepairTried) {
            nameRepairTried = YES;
            NSString *sample = nil;
            for (NSString *rawPath in paths) {
                NSString *identifier = wq_container_label(SLNormalizePath(rawPath));
                if (identifier.length && ![identifier hasPrefix:@"com.apple."]) {
                    sample = identifier;
                    break;
                }
            }
            if (sample.length && !wq_display_name(sample).length) {
                wq_display_names_reset_miss();
                wq_load_display_names();
            }
        }

        NSMutableArray<NSDictionary<NSString *, id> *> *result =
            [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *rawPath in paths) {
            @autoreleasepool {
                NSString *path = SLNormalizePath(rawPath);
                NSString *identifier = wq_container_label(path);
                if (!identifier.length) identifier = wq_bundle_id_for_container(path);
                if (!identifier.length) continue;
                // 先确认这个容器真的能拿到 token，拿不到的就不显示。
                if (!wq_grant(path)) continue;
                NSString *name = SLDisplayName(identifier);
                [result addObject:@{ @"bundleID": identifier,
                                     @"name": name,
                                     @"dataPath": path,
                                     @"system": @([identifier hasPrefix:@"com.apple."]) }];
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

    NSArray<NSString *> *listed = wq_ls_container_paths(nil);
    for (NSString *raw in listed) {
        @autoreleasepool {
            NSString *path = SLNormalizePath(raw);
            if (!path.length || map[path]) continue;
            NSString *label = wq_container_label(path);
            if (!label.length) label = wq_bundle_id_for_container(path);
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
            NSString *label = wq_container_label(path);
            if (!label.length) label = wq_bundle_id_for_container(path);
            map[path] = label ?: @"";
        }
    }
    return map;
}

+ (void)loadDisplayNamesIfNeeded {
    if (!wq_display_names_loaded()) wq_load_display_names();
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
    NSArray<NSString *> *listed = wq_ls_container_paths(nil);
    if (listed.count) [candidates addObjectsFromArray:listed];

    for (NSString *raw in candidates) {
        NSString *path = SLNormalizePath(raw);
        NSString *label = wq_container_label(path);
        if (!label.length) label = wq_bundle_id_for_container(path);
        if ([label isEqualToString:bundleID]) return path;
    }
    return nil;
}

#pragma mark - 系统容器根目录

/// 容器身份：LaunchServices 映射 → 容器元数据里的 MCMMetadataIdentifier。
/// App Group 容器不属于某个 App，数据库不会映射 owner，只有元数据里有 group id。
static NSString *SLContainerIdentifier(NSString *path) {
    NSString *label = wq_container_label(path);
    if (label.length) return label;
    label = wq_bundle_id_for_container(path);
    if (label.length) return label;

    NSString *meta = [path stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    wq_grant(path);
    NSData *data = wq_read(meta, 0, nil);
    if (!data.length) return nil;
    id info = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:NULL];
    if (![info isKindOfClass:NSDictionary.class]) return nil;
    NSString *identifier = ((NSDictionary *)info)[@"MCMMetadataIdentifier"];
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

/// 只走 WQAccess 的廉价来源：共享扫描缓存、App Group 的 LS 列表、Bundle 容器表。
/// 绝不在这里对 Bundle/System 目录做分钟级 inode 扫描。
static NSArray<NSString *> *SLPathsUnderRoot(NSString *root) {
    static NSString *const bundleRoot = @"/private/var/containers/Bundle/Application";
    static NSString *const appGroupRoot = @"/private/var/mobile/Containers/Shared/AppGroup";
    static NSString *const dataRoot = @"/private/var/mobile/Containers/Data/Application";
    static NSString *const pluginRoot = @"/private/var/mobile/Containers/Data/PluginKitPlugin";
    static NSString *const daemonRoot = @"/private/var/mobile/Containers/Data/InternalDaemon";

    if ([root isEqualToString:bundleRoot]) {
        return wq_ls_bundle_containers() ?: @[];
    }
    BOOL cheap = [root isEqualToString:appGroupRoot] || [root isEqualToString:dataRoot] ||
                 [root isEqualToString:pluginRoot] || [root isEqualToString:daemonRoot];
    if (cheap) {
        return wq_enumerate(root, 0, nil, nil) ?: @[];
    }
    // System Data 等其它路径：从已知列表里筛，避免触发全盘扫描。
    NSMutableArray<NSString *> *known = [NSMutableArray array];
    NSArray<NSString *> *listed = wq_ls_container_paths(nil);
    if (listed.count) [known addObjectsFromArray:listed];
    [SLStateLock() lock];
    NSArray<NSString *> *scanned = gScannedPaths;
    [SLStateLock() unlock];
    if (scanned.count) [known addObjectsFromArray:scanned];
    return [known filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id path, NSDictionary *__unused bindings) {
        return [SLNormalizePath((NSString *)path).stringByDeletingLastPathComponent isEqualToString:root];
    }]];
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)containersUnderRoot:(NSString *)root {
    NSString *base = SLNormalizePath(root);
    if (!base.length) return @[];

    [SLStateLock() lock];
    NSArray *cached = gRootContainers[base];
    [SLStateLock() unlock];
    if (cached) return cached;

    if (!wq_display_names_loaded()) wq_load_display_names();

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *raw in SLPathsUnderRoot(base)) {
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
    if (!wq_app_group()) {
        SLSetLastError(@"当前签名没有 App Group");
        return NO;
    }
    BOOL ok = wq_grant(SLNormalizePath(path));
    if (!ok) {
        SLSetLastError(@"申请访问权限失败：当前容器没有签发可用的 sandbox token");
    }
    return ok;
}

/// 对齐 WQtool 的 forgetLaunchServicesStore：清掉记住的数据库位置与各类冷却，
/// 让下一次扫描重新定位名称库。名字缓存也一起清空，避免重置后仍显示旧解析结果。
+ (void)forgetLaunchServicesStore {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:@"WQLaunchServicesStore"];
    [defaults removeObjectForKey:@"WQLaunchServicesStoreMissedAt"];
    wq_display_names_reset_miss();
    wq_enumerate_invalidate();
    [SLStateLock() lock];
    [gNameCache removeAllObjects];
    [SLStateLock() unlock];
    SLPersistNameCache();
    [self clearContainerRootCache];
}

+ (BOOL)resetAccessCache {
    NSString *reason = nil;
    if (wq_reset_access_cache(&reason)) {
        SLSetLastError(nil);
        [self forgetLaunchServicesStore];
        return YES;
    }
    SLSetLastError(reason ?: @"重置访问缓存失败");
    return NO;
}

@end
