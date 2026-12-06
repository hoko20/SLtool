#import "SLLiveContainerSigner.h"

/// ZSigner 的接口声明（与 Dependencies/ZSign/Sources/include/zsigner.h 完全一致）。
/// 不 import 那个头文件是因为 SPM public header 的 module map 在主 target 里
/// 没有稳定路径；ObjC 方法的链接符号只由 selector 决定，重复声明等价。
/// 用编译期调用而不是 NSClassFromString，是为了让链接器一定保留 ZSigner 的实现。
@interface ZSigner : NSObject
+ (id)signWithAppPath:(NSString *)appPath
             bundleId:(NSString *)bundleId
                 cert:(NSData *)key
                 pass:(NSString *)pass
    completionHandler:(void (^)(BOOL success, NSError *error))completionHandler;
+ (id)signMachOPathArr:(NSArray<NSString *> *)machoPathArr
              bundleId:(NSString *)bundleId
                  cert:(NSData *)key
                  pass:(NSString *)pass
     completionHandler:(void (^)(BOOL success, NSError *error))completionHandler;
@end

@implementation SLLiveContainerSigner

+ (void)signAppAtPath:(NSString *)appPath
             bundleID:(NSString *)bundleID
                  p12:(NSData *)p12
             password:(NSString *)password
           completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!completion) return;

    [ZSigner signWithAppPath:appPath
                    bundleId:bundleID
                        cert:p12
                        pass:password
           completionHandler:^(BOOL success, NSError *error) {
        NSString *message = error.localizedDescription;
        if (success) {
            completion(YES, nil);
        } else {
            completion(NO, message.length > 0 ? message : @"zsign 签名失败（无详细错误）");
        }
    }];
}

+ (void)signMachOsAtPaths:(NSArray<NSString *> *)paths
                 bundleID:(NSString *)bundleID
                      p12:(NSData *)p12
                 password:(NSString *)password
               completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!completion) return;
    if (paths.count == 0) {
        completion(YES, nil);
        return;
    }

    [ZSigner signMachOPathArr:paths
                     bundleId:bundleID
                         cert:p12
                         pass:password
            completionHandler:^(BOOL success, NSError *error) {
        NSString *message = error.localizedDescription;
        if (success) {
            completion(YES, nil);
        } else {
            completion(NO, message.length > 0 ? message : @"zsign 签名失败（无详细错误）");
        }
    }];
}

@end
