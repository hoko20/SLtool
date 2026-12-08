#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 跨 App 容器访问：基于 WQ Files 0.9.5 的 WQAccess（worse_query，GPL-3.0-or-later）。
///
/// 原理：把自己的 App Group 里 `Library/Caches` 临时换成指向目标目录的符号链接，
/// 再让 containermanager 为「App Group 的 Library/Caches」签发 sandbox token。
/// token 覆盖的是链接解析后的目标目录，consume 之后本进程就能直接读写它。
///
/// 限制：
///   - 必须由保留 App Group 的签名工具安装（SideStore / AltStore 等）；
///   - iOS 26 只能访问单个 App / 插件 / 守护进程 / App Group 容器，不能访问系统父目录；
///   - iOS 27.3 beta 2 起 Apple 已修复 worse_query，届时会返回失败原因。
@interface SLCrossAppAccess : NSObject

/// 冷启动时调用：恢复上一次被中断的 Caches 交换。没有残留时几乎零开销。
+ (void)prepare;

/// 当前签名是否拿到了 App Group。
+ (BOOL)hasAppGroup;

/// 拿到的 App Group 标识；没有时为 nil。
+ (nullable NSString *)appGroupIdentifier;

/// 不可用的原因（缺少 App Group、系统版本过低等）；可用时为 nil。
+ (nullable NSString *)unavailableReason;

/// 最近一次失败的详细原因，供界面展示。
+ (nullable NSString *)lastError;

/// 扫描 App 容器（兼容旧调用）。
/// progress 在后台线程回调：0..1 的进度与已发现数量。
+ (NSArray<NSDictionary<NSString *, id> *> *)scanApplicationsWithRefresh:(BOOL)refresh
                                                               progress:(void (^ _Nullable)(double fraction, NSUInteger found))progress;

/// 扫描 App 容器，带完整进度与逐应用发现回调。
/// progress: fraction 0..1、已发现容器数、当前扫描范围（inode/条目总数）。
/// onAppFound: 每解析出一个可访问 App 立即回调，index/total 为已发现序号与总数。
/// 两个 block 都在后台扫描线程回调，界面层需要切回主线程刷新。
+ (NSArray<NSDictionary<NSString *, id> *> *)scanApplicationsWithRefresh:(BOOL)refresh
                                                               progress:(void (^ _Nullable)(double fraction, NSUInteger found, NSUInteger total))progress
                                                             onAppFound:(void (^ _Nullable)(NSDictionary<NSString *, id> *app, NSUInteger index, NSUInteger total))onAppFound;

/// 是否正在完整扫描。
+ (BOOL)isScanning;

/// 停止正在运行的完整扫描。
+ (void)stopScanning;

/// 上次列表为空是否因为完整扫描未被确认。
+ (BOOL)fullScanWasDeclined;

/// 兼容旧调用：等价于增量扫描。
+ (NSArray<NSDictionary<NSString *, id> *> *)installedApplications;

/// LaunchServices 数据库 + 已扫描结果里的容器（路径 → 标识符）。
/// 用于系统容器父目录的子容器列表（iOS 26 不能直接授权父目录）。
+ (NSDictionary<NSString *, NSString *> *)containerIdentifiers;

/// 某个系统容器父目录下的直接子容器（path / identifier / name）。
/// 由 WQAccess 的廉价来源提供：共享扫描缓存、App Group 的 LaunchServices 列表、
/// Bundle 容器表；不会为单个父目录触发分钟级全盘扫描。结果按父目录缓存。
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)containersUnderRoot:(NSString *)root;

/// 清空系统容器列表缓存（重置访问缓存后调用）。
+ (void)clearContainerRootCache;

/// 清除记住的 LaunchServices 数据库位置与名称缓存，下次扫描重新定位（对齐 WQtool）。
+ (void)forgetLaunchServicesStore;

/// 确保 LaunchServices 名称库已加载（读磁盘，调用方应放在后台线程）。
+ (void)loadDisplayNamesIfNeeded;

/// LaunchServices 数据库里的 App 显示名。
+ (nullable NSString *)localizedNameForBundleID:(NSString *)bundleID;

/// App 图标（48pt PNG，内存 + 磁盘缓存）。解析不到时返回占位图，不会为 nil。
+ (nullable NSData *)iconPNGForBundleID:(NSString *)bundleID;

/// 按 Bundle ID 找数据容器路径（来自已扫描结果）。
+ (nullable NSString *)dataContainerPathForBundleID:(NSString *)bundleID;

/// 为目标路径申请 sandbox token。成功返回 YES，之后 NSFileManager 可直接访问。
+ (BOOL)grantAccessToPath:(NSString *)path;

/// 修复被弄乱的访问缓存（不删除文件，冲突项改名保留）。
+ (BOOL)resetAccessCache;

@end

NS_ASSUME_NONNULL_END
