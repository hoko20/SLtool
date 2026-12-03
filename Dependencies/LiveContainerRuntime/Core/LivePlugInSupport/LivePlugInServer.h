#pragma once

#import <Foundation/Foundation.h>

typedef NS_ENUM(int64_t, LCLivePlugInCommand) {
    LCLivePlugInCommandLaunchConfiguration = 1,
    LCLivePlugInCommandError = 2,
    LCLivePlugInCommandConnect = 3,
};

static const NSTimeInterval LCLivePlugInLaunchTimeout = 30;

static inline NSString *LCLivePlugInServiceName(NSString *appGroup, pid_t hostPID) {
    // 不能把 hostPID 拼进服务名：SLtool 的 appex 走 PKHost 回退时，
    // launchd 提供的 XPCExtensionHostPID 可能为 0，appex 算出的名字就和宿主
    // 注册的不一致，bootstrap_look_up 失败后在进 LCRunGuestExtension 之前就退出
    // （宿主只看到 Process is no longer running）。
    // SLtool 只有单一宿主进程，去掉 PID 后两边必然一致；多实例仍按 peer PID 区分。
    (void)hostPID;
    return [NSString stringWithFormat:@"%@.LiveContainer.LivePlugIn", appGroup ?: @""];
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
