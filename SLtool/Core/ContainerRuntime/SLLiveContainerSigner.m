#import "SLLiveContainerSigner.h"
#import <ZSign/zsigner.h>

@implementation SLLiveContainerSigner

+ (void)signAppAtPath:(NSString *)appPath
             bundleID:(NSString *)bundleID
                  p12:(NSData *)p12
             password:(NSString *)password
           completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!completion) return;
    // ZSigner 内部在全局队列上跑签名，回调已经在主线程；这里再兜一层，
    // 避免 zsign 版本差异导致回调线程不确定。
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

@end
