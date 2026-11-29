#import "SLContainerRuntime.h"
#import "LCSharedUtils.h"

static NSString *const SLContainerGroupID = @"group.com.hoko20.SLtool";
static NSString *const SLContainerErrorDomain = @"SLContainer";

@implementation SLContainerRuntime

+ (BOOL)isAppGroupAvailable {
    return [self appGroupPath] != nil;
}

+ (NSString *)appGroupPath {
    NSURL *url = [[NSFileManager defaultManager]
                  containerURLForSecurityApplicationGroupIdentifier:SLContainerGroupID];
    return url.path;
}

+ (BOOL)validateGuestAtPath:(NSString *)bundlePath error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:bundlePath isDirectory:&isDir] || !isDir) {
        if (error) {
            *error = [NSError errorWithDomain:SLContainerErrorDomain code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"找不到容器内的应用目录"}];
        }
        return NO;
    }

    NSString *plist = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
    if (!info[@"CFBundleIdentifier"] || !info[@"CFBundleExecutable"]) {
        if (error) {
            *error = [NSError errorWithDomain:SLContainerErrorDomain code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"应用信息不完整（缺少 Bundle ID 或主程序）"}];
        }
        return NO;
    }

    return YES;
}

+ (BOOL)launchGuestAtPath:(NSString *)bundlePath error:(NSError **)error {
    if (![self isAppGroupAvailable]) {
        if (error) {
            *error = [NSError errorWithDomain:SLContainerErrorDomain code:3
                                     userInfo:@{NSLocalizedDescriptionKey:
                                        @"App Group 不可用：当前的描述文件没有包含 group.com.hoko20.SLtool，容器无法工作"}];
        }
        return NO;
    }

    if (![self validateGuestAtPath:bundlePath error:error]) {
        return NO;
    }

    // 进程入口接管（把控制权交给 LCBootstrap 加载 guest 的 main）在下一阶段实现，
    // 这里返回可区分的错误码，便于界面明确提示，而不是静默失败。
    if (error) {
        *error = [NSError errorWithDomain:SLContainerErrorDomain code:4
                                 userInfo:@{NSLocalizedDescriptionKey:
                                    @"运行时环境已就绪，但进程入口接管尚未接入（下一阶段）"}];
    }
    return NO;
}

@end
