#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// LiveProcess.appex 的启动器（多任务用）。
///
/// 默认不启用：只有 `PlugIns/LiveProcess.appex` 真的打进包时 `isAvailable` 才为 YES。
/// NSExtension 相关调用全部走 NSClassFromString + objc_msgSend，不声明类，
/// 所以包里没有 appex 时这段代码完全不参与运行，对现有单进程链路零影响。
///
/// 启动链路（两条路，先主后备）：
///   LCLivePlugIn.startServer（注册 XPC 服务）
///   → 主路 PKHost：discover → createInstanceWithUUID → readyPlugIns 拿到 pid
///     （与上游 NSExtension+GuestHooks.m 的 hook 一致，createInstance 这一步不能少，
///      漏掉它 launchd 会以 Code=137 "Service does not support..." 拒绝）
///   → 回退 NSExtension：extensionWithIdentifier + beginExtensionRequest 拿到 pid
///   → 设置 LCLivePlugIn.pid 并 resolvePendingRequests
///   → appex 通过 bootstrap 连回来取配置，自己跑 guest
/// 两条路都失败时把各自的 launchd 错误拼进 NSError，便于定位。
@interface LiveProcessLauncher : NSObject

/// 包里有没有可用的 appex
+ (BOOL)isAvailable;

/// 为一个已解包的 guest 启动独立进程。
/// @param bundlePath    guest `.app` 的绝对路径
/// @param containerPath guest 的 HOME（数据容器），不存在会创建
/// @param completion    主线程回调；成功时 pid > 0
- (void)launchGuestAtBundlePath:(NSString *)bundlePath
                  containerPath:(NSString *)containerPath
                     completion:(void (^)(pid_t pid, NSError * _Nullable error))completion;

/// 结束这个 guest 进程
- (void)terminate;

@property (nonatomic, readonly) pid_t pid;

@end

NS_ASSUME_NONNULL_END
