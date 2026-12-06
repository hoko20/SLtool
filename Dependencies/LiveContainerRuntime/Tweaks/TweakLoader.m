#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <unistd.h>
#include <limits.h>
#include <objc/runtime.h>
#import "utils.h"

/// 加载失败记录。guest 写、宿主读：模块页据此把出错的模块标红。
/// 放在 Tweaks 根目录，但遍历时要显式跳过，否则会把自己当成模块去 dlopen、
/// 并在「全部成功」分支把上一轮的失败记录清掉。
static NSString *const SLLoadErrorFileName = @".load-errors.json";

/// 本轮已经加载过的插件真实路径。
/// 旧版本给根目录插件建过 App 专属链接，同一个文件会从根目录和 ByApp 各加载一次；
/// 按真实路径去重后只 dlopen 一次，不影响不同文件夹里的同名插件各自生效。
static NSMutableSet<NSString *> *SLLoadedTweakKeys(void) {
    static NSMutableSet *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = [NSMutableSet new];
    });
    return keys;
}

/// Dyld.m 提供的 JITLess 加载入口。
/// 多窗口的 appex 只允许映射自己容器里的文件，插件在宿主 Documents 会被沙盒拦；
/// 必须走 jitless_hook_dlopen，它会在本次 dlopen 期间给当前线程装上 mmap 断点，
/// jitless_hook_mmap 才有机会把插件搬到可执行目录再映射。
/// 经典模式 hookDlopen 可能为 0，此时直接用系统 dlopen。
extern bool hookedDlopen;
extern void *jitless_hook_dlopen(const char *path, int mode);

static NSString *loadTweakAtURL(NSURL *url) {
    NSString *tweakPath = url.path;
    NSString *tweak = tweakPath.lastPathComponent;
    if (![tweakPath hasSuffix:@".dylib"] && ![tweakPath hasSuffix:@".framework"]) {
        return nil;
    }
    NSString *resolved = url.URLByResolvingSymlinksInPath.path ?: tweakPath;
    NSMutableSet *loadedPaths = SLLoadedTweakKeys();
    if ([loadedPaths containsObject:resolved]) {
        NSLog(@"Skipping already loaded tweak %@ (%@)", tweak, resolved);
        return nil;
    }
    [loadedPaths addObject:resolved];
    if ([tweakPath hasSuffix:@".framework"]) {
        NSURL* infoPlistURL = [url URLByAppendingPathComponent:@"Info.plist"];
        NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfURL:infoPlistURL];
        NSString* binary = infoDict[@"CFBundleExecutable"];
        if(!binary || ![binary isKindOfClass:NSString.class]) {
            return [NSString stringWithFormat:@"Unable to load %@: Unable to read Info.Plist", tweak];
        }
        tweakPath = [[url URLByAppendingPathComponent:binary] path];
    }
    
    void *handle = hookedDlopen
        ? jitless_hook_dlopen(tweakPath.UTF8String, RTLD_LAZY | RTLD_GLOBAL)
        : dlopen(tweakPath.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    const char *error = dlerror();
    if (handle) {
        NSLog(@"Loaded tweak %@", tweak);
        return nil;
    } else if (error) {
        NSLog(@"Error: %s", error);
        return @(error);
    } else {
        NSLog(@"Error: dlopen(%@): Unknown error because dlerror() returns NULL", tweak);
        return [NSString stringWithFormat:@"dlopen(%@): unknown error, handle is NULL", tweakPath];
    }
}

static void loadTweaksRecursively(NSURL *folderURL, NSString *prefix, NSMutableArray *errors) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folderURL includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:0 error:nil];
    for (NSURL *fileURL in items) {
        NSString *name = fileURL.lastPathComponent;
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled tweak %@", name);
            continue;
        }
        NSString *module = prefix.length > 0 ? [prefix stringByAppendingPathComponent:name] : name;
        NSNumber *isDirectory = nil;
        [fileURL getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
        // a .framework is a directory but loads as a single tweak
        if (isDirectory.boolValue && ![name hasSuffix:@".framework"]) {
            loadTweaksRecursively(fileURL, module, errors);
        } else {
            NSString *error = loadTweakAtURL(fileURL);
            if (error) {
                // 带上相对 Tweaks 根目录的路径，宿主才能把失败精确归到文件夹里的插件；
                // 只写文件名时，两个同名插件（根目录 / 文件夹）会互相串错误。
                [errors addObject:@{@"module": module, @"error": error}];
            }
        }
    }
}

static void showDlerrAlert(NSString *error) {
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Failed to load tweaks" message:error preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        UIPasteboard.generalPasteboard.string = error;
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = 1000;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// LC 原版把本文件编进 TweakLoader.dylib，由 guest 的 LC_LOAD_DYLIB 在 dyld
// 加载 guest 时触发 constructor。SLtool 把它链进宿主，改为由 invokeAppMain
// 在 guest dlopen 成功、进入 main 之前显式调用（见 LCBootstrap.m）。
void SLLoadGuestTweaks(void) {
    const char *tweakFolderC = getenv("LC_GLOBAL_TWEAKS_FOLDER");
    if (!tweakFolderC) return;
    NSString *globalTweakFolder = @(tweakFolderC);
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");

    // 单 App 无插件模式：用于 A/B 定位"插件加载成功但 hook 后崩溃"的问题。
    // 必须早于任何 dlopen；同时清掉上一轮的失败清单，否则插件页会继续标红。
    if ([NSUserDefaults.guestAppInfo[@"SLToolDisableTweaks"] boolValue]) {
        NSString *errorLogPath = [globalTweakFolder stringByAppendingPathComponent:SLLoadErrorFileName];
        if (errorLogPath.length > 0) {
            [[NSFileManager defaultManager] removeItemAtPath:errorLogPath error:nil];
        }
        NSLog(@"[SLtool] no-tweaks mode for %@, skip all plugins", NSUserDefaults.guestAppInfo[@"LCDataUUID"] ?: @"guest");
        return;
    }

    NSMutableArray *errors = [NSMutableArray new];
    
    NSArray<NSURL *> *globalTweaks = [NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:globalTweakFolder]
    includingPropertiesForKeys:@[] options:0 error:nil];
    NSString *tweakFolderName = NSUserDefaults.guestAppInfo[@"LCTweakFolder"];
    
    // 元数据文件不算可加载项，否则「只有失败记录」也会走完整流程并把自己清掉
    NSUInteger loadableCount = 0;
    for (NSURL *u in globalTweaks) {
        NSString *n = u.lastPathComponent;
        // ByApp 是 App 专属链接目录，不是可加载项；元数据文件也不算
        if ([n isEqualToString:@"ByApp"]
            || [n isEqualToString:@"TweakLoader.dylib"]
            || [n isEqualToString:SLLoadErrorFileName]) continue;
        loadableCount++;
    }
    if(loadableCount == 0 && tweakFolderName.length == 0) {
        // nothing to load
        return;
    }

    // Load CydiaSubstrate
    const char *lcMainBundlePath;
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation;
    } else {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation;
    }
    char substratePath[PATH_MAX];
    snprintf(substratePath, sizeof(substratePath), "%s/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", lcMainBundlePath);
    // SLtool 不随包分发 CydiaSubstrate：只有用户自己放进 Frameworks 时才加载，
    // 否则每次启动插件都会弹一条无意义的 "image not found" 报错。
    if (access(substratePath, F_OK) == 0) {
        dlopen(substratePath, RTLD_LAZY | RTLD_GLOBAL);
        const char *substrateError = dlerror();
        if (substrateError) {
            [errors addObject:@(substrateError)];
        }
    }

    // Load global tweaks
    NSLog(@"Loading tweaks from the global folder");

    for (NSURL *fileURL in globalTweaks) {
        NSString *name = fileURL.lastPathComponent;
        if ([name isEqualToString:@"TweakLoader.dylib"]) {
            // skip loading myself
            continue;
        }
        if ([name isEqualToString:@"ByApp"] || [name isEqualToString:SLLoadErrorFileName]) {
            continue;
        }
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled global tweak %@", name);
            continue;
        }
        NSString *error = loadTweakAtURL(fileURL);
        if (error) {
            [errors addObject:@{@"module": name, @"error": error}];
        }
    }

    // Load selected tweak folder, recursively
    if (tweakFolderName.length > 0) {
        NSLog(@"Loading tweaks from the selected folder");
        NSString *tweakFolder = [globalTweakFolder stringByAppendingPathComponent:tweakFolderName];
        loadTweaksRecursively([NSURL fileURLWithPath:tweakFolder], @"", errors);
    }

    // 失败清单回写给宿主：模块页据此把出错的模块标红。
    // guest 的 NSHomeDirectory 被 hook 到自己的容器，这里用 LC_GLOBAL_TWEAKS_FOLDER
    // 这个绝对路径（宿主 Documents/Tweaks），宿主读的是同一个文件。
    NSString *errorLogPath = [globalTweakFolder stringByAppendingPathComponent:SLLoadErrorFileName];
    if (errors.count > 0) {
        NSDictionary *payload = @{
            @"time": @([[NSDate date] timeIntervalSince1970]),
            @"errors": errors
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:payload
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:nil];
        [json writeToFile:errorLogPath atomically:YES];

        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *messages = [errors valueForKey:@"error"];
            NSString *error = [messages componentsJoinedByString:@"\n"];
            showDlerrAlert(error);
        });
    } else {
        // 本轮全部加载成功，清掉上一轮留下的失败记录
        [NSFileManager.defaultManager removeItemAtPath:errorLogPath error:nil];
    }
}
