#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 容器运行时的对外入口。
/// 底层使用 LiveContainer 的 LCBootstrap（Dependencies/LiveContainerRuntime），
/// guest 应用与本机数据都放在 App Group 容器里。
@interface SLContainerRuntime : NSObject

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

/// 重启进入 guest。成功后当前进程会被 SIGKILL，由系统拉起并交给 guest 的 main。
+ (BOOL)launchGuestAtPath:(NSString *)bundlePath
                 bundleID:(NSString *)bundleID
                    error:(NSError *_Nullable *_Nullable)error;

/// guest 主可执行文件的代码签名是否仍然有效。
/// dylibify 会改写 Mach-O 头部，必须用同一张证书重新签名后才能 dlopen。
+ (BOOL)isGuestSignatureValid:(NSString *)bundlePath;

/// 上一次 guest 启动是否失败。宿主冷启动后据此自动跳回 APP 页展示错误。
+ (BOOL)guestLaunchDidFail;

/// 上一次 guest 启动失败的错误（宿主 UI 下次起来后读取并展示）
+ (nullable NSString *)guestLaunchError;

/// 清除 guest 启动标记与错误（只清 defaults，不动崩溃日记）
+ (void)clearGuestLaunchState;

/// 告诉 guest 侧「这次的容器应用和宿主是不是同一张证书签的」。
///
/// 身份一致时不该装 dyld 签名豁免，让内核走真实校验（与 JITLess 下的 LiveContainer 一致）；
/// 身份不一致时只能靠豁免把加载推过去。
/// 结果写到 Documents 下的标记文件 —— defaults 跨 SIGKILL 重启不一定落盘，文件更可靠。
+ (void)setGuestIdentityMatched:(BOOL)matched;

/// 用户已经看到失败报告：连崩溃日记一起清掉，避免下次再弹一遍
+ (void)acknowledgeGuestFailure;

@end

NS_ASSUME_NONNULL_END
