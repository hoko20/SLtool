//
//  LivePlugIn.m
//  LiveProcess
//
//  Created by Duy Tran on 3/5/25.
//

#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#include <notify.h>
#import "utils.h"
#import "Tweaks.h"
#import "XPCServer.h"
#import "LivePlugInSupport/PrivateXPC.h"
#import "LivePlugInSupport/LivePlugInServer.h"
#import "LCSharedUtils.h"

/// appex 最早期的落盘日志。此时还没有 LCRunGuestExtension 的 guest journal，
/// 用它区分「连不上宿主 XPC」「配置解析失败」「guest 代码秒退」三种死法。
static void LCEarlyTrace(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length == 0) return;
    NSLog(@"[SLtool][liveprocess] %@", body);
    NSURL *group = [NSFileManager.defaultManager
        containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
    if (!group) return;
    NSString *path = [group.path stringByAppendingPathComponent:@"LiveProcess-early.log"];
    NSString *line = [NSString stringWithFormat:@"%.2f %@\n",
                      [[NSDate date] timeIntervalSince1970], body];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (!handle) return;
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (__unused NSException *exception) {
    }
}

@interface LivePlugInHandler : NSObject

@end

@implementation LivePlugInHandler
static NSDictionary *retrievedAppInfo;
static xpc_connection_t hostConnection;

+ (NSDictionary *)retrievedAppInfo {
    return retrievedAppInfo;
}

+ (void)reportLivePlugInError:(NSString *)error {
    if (!hostConnection) {
        return;
    }
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_int64(message, "cmd", LCLivePlugInCommandError);
    xpc_dictionary_set_string(message, "error", error.UTF8String);
    dispatch_semaphore_t delivered = dispatch_semaphore_create(0);
    xpc_connection_send_message_with_reply(hostConnection, message, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(xpc_object_t reply) {
        dispatch_semaphore_signal(delivered);
    });
    dispatch_semaphore_wait(delivered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
}

+ (NSString*)retrieveLaunchConfiguration {
    xpc_object_t properties = launch_copy_extension_properties_for_pid(getpid());
    pid_t expectedHostPID = (pid_t)xpc_dictionary_get_int64(properties, "XPCExtensionHostPID");

    NSString *appGroup = LCSharedUtils.appGroupID;

    NSString *service = LCLivePlugInServiceName(appGroup, expectedHostPID);
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t status = bootstrap_look_up(bootstrap_port, service.UTF8String, &port);
    if (status != KERN_SUCCESS || !MACH_PORT_VALID(port)) {
        if (MACH_PORT_VALID(port)) mach_port_deallocate(mach_task_self(), port);
        return @"bootstrap_look_up failed";
    }
    xpc_object_t pipe = xpc_pipe_create_from_port(port, 0);
    // The pipe retains its own send reference.
    mach_port_deallocate(mach_task_self(), port);

    dispatch_queue_t queue = dispatch_queue_create("com.kdt.livecontainer.liveprocess.launch", DISPATCH_QUEUE_SERIAL);
//    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, LCLiveProcessLaunchTimeout * NSEC_PER_SEC);
    dispatch_time_t deadline = DISPATCH_TIME_FOREVER;
    dispatch_semaphore_t connected = dispatch_semaphore_create(0);
    __block xpc_endpoint_t listenerEndpoint;
    // A pipe routine has no timeout. Bound startup's wait and keep a late reply
    // local to this block, so it cannot revive an abandoned connection.
    dispatch_async(queue, ^{ @autoreleasepool {
        xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_int64(request, "cmd", LCLivePlugInCommandConnect);
        xpc_object_t reply = nil;
        int error = xpc_pipe_routine(pipe, request, &reply);
        if (!error && reply && xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
            audit_token_t audit = {{0}};
            xpc_dictionary_get_audit_token(reply, &audit);
            xpc_object_t endpoint = xpc_dictionary_get_value(reply, "listener");
            if ((pid_t)audit.val[5] == expectedHostPID && endpoint && xpc_get_type(endpoint) == XPC_TYPE_ENDPOINT) {
                listenerEndpoint = endpoint;
            }
        }
        dispatch_semaphore_signal(connected);
    } });
    if (dispatch_semaphore_wait(connected, deadline) != 0 || !listenerEndpoint) {
        return @"Unable to connect to the LiveProcess bootstrap service";
    }
    xpc_connection_t connection = xpc_connection_create_from_endpoint(listenerEndpoint);

    hostConnection = connection;
    xpc_connection_set_target_queue(connection, queue);
    __block BOOL configured = NO;
    __block BOOL acceptingConfiguration = YES;
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            
            return;
        }
        
    });
    xpc_connection_resume(connection);
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_int64(message, "cmd", LCLivePlugInCommandLaunchConfiguration);
    dispatch_semaphore_t received = dispatch_semaphore_create(0);
    __block NSDictionary *configuration;
    xpc_connection_send_message_with_reply(connection, message, queue, ^(xpc_object_t reply) {
        if (!acceptingConfiguration) return;
        if (LCXPCConnectionGetPID(connection) == expectedHostPID && xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
            size_t length = 0;
            const void *bytes = xpc_dictionary_get_data(reply, "payload", &length);
            if (bytes && length) {
                NSData *data = [NSData dataWithBytes:bytes length:length];
                NSError* err;
                
                NSSet *allowedClasses = [NSSet setWithArray:@[
                    [NSDictionary class],
                    [NSArray class],
                    [NSString class],
                    [NSNumber class],
                    [NSDate class],
                    [NSData class]
                ]];
                
                NSDictionary *payload = [NSKeyedUnarchiver unarchivedObjectOfClasses:allowedClasses
                                                                            fromData:data
                                                                               error:&err];
                
                if ([payload isKindOfClass:NSDictionary.class]) {
                    configuration = payload;
                }
            }
        }
        configured = configuration != nil;
        dispatch_semaphore_signal(received);
    });
    
    if (dispatch_semaphore_wait(received, deadline) != 0) {
        dispatch_sync(queue, ^{
            acceptingConfiguration = NO;
            configured = NO;
            xpc_connection_cancel(connection);
        });
        hostConnection = nil;
        return @"Timed out retrieving LiveProcess launch parameters";
    }
    if (!configuration) {
        xpc_connection_cancel(connection);
        hostConnection = nil;
        return @"LivePlugIn configuration failed";
    }

    retrievedAppInfo = configuration;
    return nil;
}

@end

extern NSString *LCRunGuestExtension(NSDictionary *request, int argc, char *argv[], char *envp[], char *apple[]);

static NSString *LCEnv(NSString *key) {
    const char *value = getenv(key.UTF8String);
    return value ? @(value) : nil;
}

/// XPC 服务连不上时的兜底：宿主机已经把同一份配置放进 PKHost 的 environment。
/// 这条路径不依赖 App Group、不依赖 XPCExtensionHostPID，也不依赖 XPC 握手。
static NSDictionary *LCConfigFromEnvironment(void) {
    NSString *bundlePath = LCEnv(@"SL_BUNDLE_PATH");
    NSString *containerPath = LCEnv(@"SL_CONTAINER_PATH");
    if (bundlePath.length == 0 || containerPath.length == 0) return nil;

    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    NSString *encodedList = LCEnv(@"SL_BOOKMARKS_B64");
    if (encodedList.length > 0) {
        for (NSString *encoded in [encodedList componentsSeparatedByString:@","]) {
            if (encoded.length == 0) continue;
            NSData *data = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
            if (data) [bookmarks addObject:data];
        }
    }

    NSDictionary *guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:
        [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};
    NSDictionary *guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:
        [containerPath stringByAppendingPathComponent:@"LCContainerInfo.plist"]] ?: @{};
    NSString *lcHome = LCEnv(@"SL_LC_HOME") ?: NSHomeDirectory();

    return @{
        @"bundlePath": bundlePath,
        @"containerPath": containerPath,
        @"bookmarks": bookmarks,
        @"guestAppInfo": guestAppInfo,
        @"guestContainerInfo": guestContainerInfo,
        @"appGroupPath": LCEnv(@"SL_APP_GROUP_PATH") ?: @"",
        @"parentContainerPath": lcHome,
        @"lcHomePath": lcHome,
        @"selected": LCEnv(@"SL_SELECTED") ?: @"",
        @"selectedContainer": LCEnv(@"SL_DATA_UUID") ?: @"",
        @"hostUrlScheme": @"",
        @"certificatePassword": LCEnv(@"SL_CERT_PASSWORD") ?: @"",
    };
}

int LivePlugInMain(int argc, char *argv[], char *envp[], char *apple[]) {
    notify_post("com.hoko20.sltool.lp.main");
    LCEarlyTrace(@"enter pid=%d", getpid());
    NSString* configError = [LivePlugInHandler retrieveLaunchConfiguration];
    NSDictionary *appInfo = nil;
    if (configError) {
        LCEarlyTrace(@"config failed: %@", configError);
        appInfo = LCConfigFromEnvironment();
        if (appInfo) {
            LCEarlyTrace(@"using environment config bundle=%@", appInfo[@"bundlePath"] ?: @"-");
            configError = nil;
        }
    } else {
        appInfo = LivePlugInHandler.retrievedAppInfo;
    }
    if (configError) {
        notify_post("com.hoko20.sltool.lp.configfail");
        [LivePlugInHandler reportLivePlugInError:configError];
        return 1;
    }
    notify_post("com.hoko20.sltool.lp.configok");
    LCEarlyTrace(@"config ok bundle=%@ container=%@",
                 appInfo[@"bundlePath"] ?: @"-", appInfo[@"containerPath"] ?: @"-");

    configError = LCRunGuestExtension(appInfo, argc, argv, envp, apple);
    
    if(configError) {
        LCEarlyTrace(@"guest failed: %@", configError);
        [LivePlugInHandler reportLivePlugInError:configError];
    } else {
        LCEarlyTrace(@"guest returned");
    }
    return 1;
}
