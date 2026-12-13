#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 跨 App 容器访问：基于 HD Files 0.9.63 的 HDAccess + hotd0g（GPL-3.0-or-later）。
///
/// 原理：连接 Siri Shortcuts 的 XPC 服务，用伪造的 FileProvider bookmark 让它
/// 签发一个 sandbox extension token；consume 之后本进程就能直接读写目标目录。
/// 不需要 App Group、不需要特殊 entitlement，免费签名即可。
///
/// 限制（hotd0g 相对 worse_query 覆盖更窄）：
///   - 只能到 /private/var/mobile 及其 Containers / Media / Library 子树；
///   - 到不了 App 包（Bundle/Application）、系统数据（Data/System）、SystemGroup；
///   - iOS 18 / 27 需要用户在「文件」App 里选一个文件夹作为 FileProvider carrier。
@interface SLCrossAppAccess : NSObject

/// 冷启动时调用：恢复上一次被中断的 Caches 交换。没有残留时几乎零开销。
+ (void)prepare;

/// 不可用的原因（hotd0g 服务不可用、carrier 缺失等）；可用时为 nil。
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
/// 由 HDAccess 的廉价来源提供：共享扫描缓存、App Group 的 LaunchServices 列表、
/// Bundle 容器表；不会为单个父目录触发分钟级全盘扫描。结果按父目录缓存。
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)containersUnderRoot:(NSString *)root;

/// 快速枚举同一父目录：只列路径 + 标识符，不定位名称库、不解析中文名（name 为空）。
/// 用于列表页首屏秒开；已有完整缓存时直接返回（带名字）。调用方拿到后再用
/// containersUnderRoot 在后台补名。结果不写入缓存，避免用无名字结果污染缓存。
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)containersUnderRootQuick:(NSString *)root;

/// 清空系统容器列表缓存（重置访问缓存后调用）。
+ (void)clearContainerRootCache;

/// 清除记住的 LaunchServices 数据库位置与名称缓存，下次扫描重新定位（对齐 HDtool）。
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

#pragma mark - hotd0g 路由与状态

/// hotd0g 服务当前是否可用（会不会连上 Siri Shortcuts XPC）。
+ (BOOL)hotdogAvailable;

/// 一句话描述 hotd0g 最近的状态（含失败原因），供界面展示。
+ (nonnull NSString *)hotdogStatus;

/// 探测 Siri Shortcuts 服务。阻塞最多数秒，勿在主线程调用。
/// 返回状态枚举：0=应答 1=未运行 2=无应答 3=拒绝 4=未知。
+ (NSInteger)probeHotdogService:(NSTimeInterval *)seconds detail:(NSString *_Nullable *_Nullable)detail;

/// 是否已有可用的 FileProvider carrier。
+ (BOOL)hotdogHasCarrier;

/// 用 UIDocumentPicker 选出的文件夹 URL 设置 carrier。
+ (BOOL)setHotdogCarrierURL:(nonnull NSURL *)url;

/// 重置 hotd0g 的连接与 carrier 缓存。
+ (void)resetHotdog;

/// 当前签名是否带 Siri / get-task-allow entitlement（仅日志参考）。
+ (BOOL)hotdogEntitled;

@end

NS_ASSUME_NONNULL_END
