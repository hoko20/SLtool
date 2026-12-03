#pragma once

#import <Foundation/Foundation.h>

typedef NS_ENUM(int64_t, LCLivePlugInCommand) {
    LCLivePlugInCommandLaunchConfiguration = 1,
    LCLivePlugInCommandError = 2,
    LCLivePlugInCommandConnect = 3,
};

static const NSTimeInterval LCLivePlugInLaunchTimeout = 30;

static inline NSString *LCLivePlugInServiceName(NSString *appGroup, pid_t hostPID) {
    // 必须用运行时真实 App Group：侧载工具重签后宿主拿到的 group 往往不是
    // group.com.hoko20.SLtool，写成固定字面量会让 bootstrap_check_in 直接
    // 返回 1100（NOT_PRIVILEGED）。带上 hostPID 区分多实例，这也是 0.6.135
    // 能成功拉到 guest 的原始组合。
    return [NSString stringWithFormat:@"%@.LiveContainer.LivePlugIn-%d",
            appGroup ?: @"", hostPID];
}

@interface LCLivePlugIn : NSObject
@property(nonatomic) pid_t pid;
+ (void)startServer;
+ (void)resolvePendingRequests;
/// 服务注册失败的原因（通常是签名里没有 App Group）。注册成功时为 nil。
/// 没有它时，launchd 仍可能把 appex 拉起来并返回 PID，但子进程永远连不回来，
/// 宿主就会误报"已在新窗口启动"，实际只有一条 PID。
+ (NSError * _Nullable)startupError;
/// 子进程是否已经连回来并取走启动配置。true 才代表 guest 真的开始接管。
- (BOOL)isConfigured;
- (instancetype)initWithUUID:(NSUUID*)identifier configuration:(NSDictionary *)configuration;
@end
