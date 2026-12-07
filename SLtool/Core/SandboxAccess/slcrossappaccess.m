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
static NSLock *gStateLock = nil;
static NSLock *gProgressLock = nil;
static void (^gProgressBlock)(double fraction, NSUInteger found) = nil;
static atomic_bool gScanning = 0;

static NSLock *SLStateLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gStateLock = [NSLock new];
        gProgressLock = [NSLock new];
        gScannedPaths = @[];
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

/// 真实显示名：优先 LaunchServices 数据库，其次 LSApplicationProxy，最后退回 Bundle ID。
static NSString *SLDisplayName(NSString *identifier) {
    if (!identifier.length) return identifier;

    NSString *name = wq_display_name(identifier);
    if (name.length && ![name isEqualToString:identifier]) return name;

    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxyClass && [proxyClass respondsToSelector:factory]) {
        @try {
            id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, factory, identifier);
            NSString *localized = [proxy valueForKey:@"localizedName"];
            if (localized.length) return localized;
        } @catch (__unused NSException *exception) {
        }
    }

    // 名称库不可用时，直接读 App 包里的 Info.plist。
    NSString *bundlePath = wq_bundle_path_for_id(identifier);
    if (!bundlePath.length && [identifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        bundlePath = NSBundle.mainBundle.bundlePath;
    }
    if (bundlePath.length) {
        NSString *infoPath = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        NSString *display = info[@"CFBundleDisplayName"];
        if (![display isKindOfClass:NSString.class] || !display.length) {
            display = info[@"CFBundleName"];
        }
        if ([display isKindOfClass:NSString.class] && display.length) return display;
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

    // 第一次调用时定位 LaunchServices 数据库，之后直接读记录（不扫描）。
    if (!wq_display_names_loaded()) wq_load_display_names();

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

+ (BOOL)resetAccessCache {
    NSString *reason = nil;
    if (wq_reset_access_cache(&reason)) {
        SLSetLastError(nil);
        return YES;
    }
    SLSetLastError(reason ?: @"重置访问缓存失败");
    return NO;
}

@end
