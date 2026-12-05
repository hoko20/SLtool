#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 重启进入 guest 失败（系统拒绝打开 SLtool 本体）时发出。
/// 这类失败是异步回来的，发起启动的界面已经收起 loading，需要靠通知把错误补上。
extern NSString *const SLGuestRestartDidFailNotification;

/// 容器运行时的对外入口。
/// 底层使用 LiveContainer 的 LCBootstrap（Dependencies/LiveContainerRuntime），
/// guest 应用与本机数据都放在 App Group 容器里。
@interface SLContainerRuntime : NSObject

/// 宿主（SLtool 本体）的主程序路径与 .app 路径，在进程启动的第一时间抓取。
///
/// 不能用 `Bundle.main` 代替：进过一次 guest 之后，NSBundle.mainBundle 已经被换成
/// 容器里的那个 App，再拿它去判断"宿主签名是什么"就会得出完全相反的结论。
+ (nullable NSString *)hostExecutablePath;
+ (nullable NSString *)hostBundlePath;


/// 兼容旧调用。App Group 不再是运行前提，免费账号下恒为 YES。
+ (BOOL)isAppGroupAvailable;

/// App Group 的实际路径，不可用时为 nil（免费账号描述文件不含 App Group）
+ (nullable NSString *)appGroupPath;

/// 容器是否可运行：JITLess 证书密码已写入（iOS 26 强制要求）
+ (BOOL)isRuntimeReady;

/// 校验一个已解包的应用能否交给运行时
+ (BOOL)validateGuestAtPath:(NSString *)bundlePath error:(NSError *_Nullable *_Nullable)error;

/// 写入 JITLess 模式所需的证书密码（SLtool 本地 p12 的密码）。
/// iOS 26 起 LiveContainer 强制要求该值，否则 guest 无法启动。
+ (BOOL)setCertificatePassword:(NSString *)password error:(NSError *_Nullable *_Nullable)error;

/// 按 LiveContainer 的目录契约准备 guest：
///   ~/Documents/Applications/<bundleID>  -> 解包后的 .app（符号链接）
///   <app>/LCAppInfo.plist                -> LC 读取的元数据
///   ~/Documents/Data/Application/<UUID>  -> guest 的数据容器
/// 返回本次创建的容器 UUID。
+ (nullable NSString *)prepareGuestAtPath:(NSString *)bundlePath
                                 bundleID:(NSString *)bundleID
                                    error:(NSError *_Nullable *_Nullable)error;

/// 同上，但用 selectedKey 作为 `~/Documents/Applications/<key>` 的链接名。
///
/// 同一个 bundle id 可以有多份副本（「再存一份」）。LiveContainer 重启后靠
/// defaults 里的 `selected` 去 `Applications/<selected>` 找应用包；如果 selected
/// 只存 bundle id，两份副本会共用同一个符号链接，点哪一份都进最后准备的那一份，
/// 数据容器也会跟着错位。这里让 key 用副本目录名（folder）唯一标识。
+ (nullable NSString *)prepareGuestAtPath:(NSString *)bundlePath
                                 bundleID:(NSString *)bundleID
                              selectedKey:(nullable NSString *)selectedKey
                                    error:(NSError *_Nullable *_Nullable)error;

/// 重启进入 guest。成功后当前进程会被 SIGKILL，由系统拉起并交给 guest 的 main。
+ (BOOL)launchGuestAtPath:(NSString *)bundlePath
                 bundleID:(NSString *)bundleID
              selectedKey:(nullable NSString *)selectedKey
                    error:(NSError *_Nullable *_Nullable)error;

+ (BOOL)launchGuestAtPath:(NSString *)bundlePath
                 bundleID:(NSString *)bundleID
                    error:(NSError *_Nullable *_Nullable)error;

/// guest 主可执行文件的代码签名是否仍然有效。
/// dylibify 会改写 Mach-O 头部，必须用同一张证书重新签名后才能 dlopen。
+ (BOOL)isGuestSignatureValid:(NSString *)bundlePath;

/// 当前进程可用内存摘要（MB）。写进启动快照，用来判断 boot 阶段被掐是否因为内存超限。
+ (NSString *)processMemorySummary;

/// 上一次 guest 启动是否失败。宿主冷启动后据此自动跳回 APP 页展示错误。
+ (BOOL)guestLaunchDidFail;

/// 上一次 guest 启动失败的错误（宿主 UI 下次起来后读取并展示）
+ (nullable NSString *)guestLaunchError;

/// 清除 guest 启动标记与错误（只清 defaults + 失败文件，不动崩溃日记）
+ (void)clearGuestLaunchState;

/// 只清「上一次加载残留的脏错误」（例如 JITLess 提示），保留真正的启动失败报告。
/// 冷启动同步证书之后调用它 —— 用 clearGuestLaunchState 会连失败报告一起清掉，
/// 用户就永远看不到错误卡片。
+ (void)clearStaleContainerError;

/// 重置「连续失败保护」与加载策略：让下一次启动可以重新从第一条加载路径试。
+ (void)resetLaunchGuard;

/// 是否还有一次「已请求重启、但还没有结论」的启动。
/// 冷启动时用它拦住自动对齐 / 自动续签（那两条会覆盖安装自身并重启进程，
/// 插进启动握手里会把用户的启动请求连同错误一起吞掉）。
+ (BOOL)hasPendingGuestLaunch;

/// 最近几次启动的决策链（宿主请求重启 → 新进程接管 → 失败原因），供诊断文件使用
+ (NSString *)bootTrace;

/// 告诉 guest 侧「这次的容器应用和宿主是不是同一张证书签的」。
///
/// 身份一致时不该装 dyld 签名豁免，让内核走真实校验（与 JITLess 下的 LiveContainer 一致）；
/// 身份不一致时只能靠豁免把加载推过去。
/// 结果写到 Documents 下的标记文件 —— defaults 跨 SIGKILL 重启不一定落盘，文件更可靠。
+ (void)setGuestIdentityMatched:(BOOL)matched;

/// 上一次启动时 guest 与宿主是否同一张证书签的。
/// 界面用它决定要不要提示「换证书」—— 身份一致还提示，只会把排查方向带偏。
+ (BOOL)guestIdentityMatched;

/// 当前加载策略编号（0=纯 dyld，1=JITLess 钩子，2=钩子+fcntl 豁免）。用于启动快照。
+ (NSInteger)guestLoadMode;

/// 把加载策略拨回 0（纯 dyld）。签名修好之后要重新从最干净的一条路验证。
+ (void)resetGuestLoadMode;

/// 用户已经看到失败报告：连崩溃日记一起清掉，避免下次再弹一遍
+ (void)acknowledgeGuestFailure;

@end

NS_ASSUME_NONNULL_END
