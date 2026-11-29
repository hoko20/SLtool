#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 容器运行时的对外入口。
/// 底层使用 LiveContainer 的 LCBootstrap（Dependencies/LiveContainerRuntime），
/// guest 应用与本机数据都放在 App Group 容器里。
@interface SLContainerRuntime : NSObject

/// App Group 是否可用（容器依赖它存放 guest 应用与数据）
+ (BOOL)isAppGroupAvailable;

/// App Group 的实际路径，不可用时为 nil
+ (nullable NSString *)appGroupPath;

/// 校验一个已解包的应用能否交给运行时
+ (BOOL)validateGuestAtPath:(NSString *)bundlePath error:(NSError *_Nullable *_Nullable)error;

/// 启动容器内的应用。
/// 目前只完成环境校验，进程入口接管在下一阶段接入。
+ (BOOL)launchGuestAtPath:(NSString *)bundlePath error:(NSError *_Nullable *_Nullable)error;

@end

NS_ASSUME_NONNULL_END
