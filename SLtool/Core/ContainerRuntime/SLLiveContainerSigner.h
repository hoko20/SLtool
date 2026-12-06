#import <Foundation/Foundation.h>

/// LiveContainer 原版 zsign 的 Swift 友好包装。
/// 直接把 ZSigner 暴露给 Swift 时，Clang importer 对首参标签的推断不稳定
/// （signWithAppPath: → withAppPath / appPath），这里用一个确定的 OC 方法名兜住。
@interface SLLiveContainerSigner : NSObject

/// 用 LiveContainer 完全一致的方式给 guest bundle 签名。
/// - bundleID: 宿主 bundle id（LC 传 NSBundle.mainBundle.bundleIdentifier）
/// - completion: 主线程回调
+ (void)signAppAtPath:(NSString *)appPath
             bundleID:(NSString *)bundleID
                  p12:(NSData *)p12
             password:(NSString *)password
           completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// 用 zsign 给一批单独的 Mach-O（插件 dylib / framework 内二进制）签名。
/// Gnoix 的做法：ZSignAsset::InitSimple(p12, 无描述文件) + 宿主 bundle id，
/// 不注入 App 的 entitlements，避免 AMFI 以 code signature invalid 拒绝。
+ (void)signMachOsAtPaths:(NSArray<NSString *> *)paths
                 bundleID:(NSString *)bundleID
                      p12:(NSData *)p12
                 password:(NSString *)password
               completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

@end
