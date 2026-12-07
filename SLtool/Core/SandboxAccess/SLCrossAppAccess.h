#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 跨 App 容器访问：worse_query 技术的精简移植（GPL-3.0-or-later）。
///
/// 原理：把自己的 App Group 里 `Library/Caches` 临时换成指向目标目录的符号链接，
/// 再让 containermanager 为「App Group 的 Library/Caches」签发 sandbox token。
/// token 覆盖的是链接解析后的目标目录，consume 之后本进程就能直接读写它。
/// 查询完成立刻把 Caches 换回；中途被杀由下次启动的 `prepare` 恢复。
///
/// 限制：
///   - 必须由保留 App Group 的签名工具安装（SideStore / AltStore 等）；
///   - iOS 27.3 beta 2 起 Apple 已修复 worse_query，届时会返回失败原因。
@interface SLCrossAppAccess : NSObject

/// 冷启动时调用：恢复上一次被中断的 Caches 交换。没有残留时几乎零开销。
+ (void)prepare;

/// 当前签名是否拿到了 App Group。
+ (BOOL)hasAppGroup;

/// 拿到的 App Group 标识；没有时为 nil。
+ (nullable NSString *)appGroupIdentifier;

/// 不可用的原因（缺少 App Group、容器管理器符号缺失等）；可用时为 nil。
+ (nullable NSString *)unavailableReason;

/// 最近一次失败的详细原因，供界面展示。
+ (nullable NSString *)lastError;

/// 通过 LaunchServices / containermanager 查询某个 Bundle ID 的数据容器路径。
+ (nullable NSString *)dataContainerPathForBundleID:(NSString *)bundleID;

/// 枚举设备上已安装的 App（LaunchServices）。
/// 每项包含：bundleID、name、dataPath（可能为空）、system（NSNumber）。
/// 拿不到列表时返回空数组，界面应回退到扫描容器目录。
+ (NSArray<NSDictionary<NSString *, id> *> *)installedApplications;

/// 用 container manager 直接列出所有容器（路径 → 标识符）。
/// iOS 26 上父目录无法授权，必须靠这份列表才能看到其他 App 的容器。
+ (NSDictionary<NSString *, NSString *> *)containerIdentifiers;

/// 通过 LaunchServices 取单个 App 的显示名（列表接口失效时的补充）。
+ (nullable NSString *)localizedNameForBundleID:(NSString *)bundleID;

/// 为目标路径申请 sandbox token。成功返回 YES，之后 NSFileManager 可直接访问。
+ (BOOL)grantAccessToPath:(NSString *)path;

/// 把 App Group 的 Library/Caches 恢复到普通目录（不删除文件，冲突项改名保留）。
/// 访问缓存被其他进程弄乱导致所有 token 都失败时调用；成功后应重新尝试。
+ (BOOL)resetAccessCache;

@end

NS_ASSUME_NONNULL_END
