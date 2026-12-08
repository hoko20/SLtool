#import "SLReplaceFileOps.h"
#import "../../Core/SandboxAccess/WQFiles/WQAccess.h"
#import <sys/stat.h>

static BOOL SLReplaceNameMatches(NSString *name, NSArray<NSString *> *suffixes) {
    if (suffixes.count == 0) return YES;
    NSString *lower = name.lowercaseString;
    for (NSString *raw in suffixes) {
        if (![raw isKindOfClass:[NSString class]] || !raw.length) continue;
        NSString *suffix = raw.lowercaseString;
        if (![suffix hasPrefix:@"."]) suffix = [@"." stringByAppendingString:suffix];
        if ([lower hasSuffix:suffix]) return YES;
    }
    return NO;
}

static void SLReplaceCollect(NSString *dir,
                             NSString *root,
                             NSArray<NSString *> *suffixes,
                             BOOL recursive,
                             NSMutableArray<NSDictionary<NSString *, id> *> *out,
                             NSUInteger *budget,
                             NSInteger depth) {
    if (*budget == 0 || depth > 8 || !dir.length) return;
    (*budget)--;

    wq_grant(dir);
    NSString *reason = nil;
    NSArray<NSString *> *names = wq_list(dir, &reason);
    if (!names) return;

    NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
    for (NSString *name in names) {
        if ([name isEqualToString:@"."] || [name isEqualToString:@".."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];

        struct stat st = {0};
        if (!wq_stat(full, &st)) {
            wq_grant(full);
            if (!wq_stat(full, &st)) continue;
        }
        if (S_ISDIR(st.st_mode)) {
            if (recursive) SLReplaceCollect(full, root, suffixes, recursive, out, budget, depth + 1);
            continue;
        }
        if (!S_ISREG(st.st_mode) || !SLReplaceNameMatches(name, suffixes)) continue;

        NSString *relative = [full hasPrefix:prefix] ? [full substringFromIndex:prefix.length] : name;
        [out addObject:@{ @"path": full,
                          @"name": name,
                          @"relative": relative,
                          @"bytes": @(st.st_size),
                          @"mtime": @(st.st_mtime) }];
        if (out.count >= 4000) return;
    }
}

@implementation SLReplaceFileOps

+ (NSArray<NSDictionary<NSString *, id> *> *)listFilesAtPath:(NSString *)path
                                                    suffixes:(NSArray<NSString *> *)suffixes
                                                   recursive:(BOOL)recursive {
    if (!path.length) return @[];
    wq_grant(path);
    NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];
    NSUInteger budget = 20000;
    SLReplaceCollect(path, path, suffixes ?: @[], recursive, result, &budget, 0);
    return result;
}

+ (NSDictionary<NSString *, id> *)attributesAtPath:(NSString *)path {
    if (!path.length) return @{};
    wq_grant([path stringByDeletingLastPathComponent]);
    wq_grant(path);
    struct stat st = {0};
    if (!wq_stat(path, &st)) return @{};
    NSString *type = S_ISDIR(st.st_mode) ? @"文件夹" : (S_ISREG(st.st_mode) ? @"文件" : @"其它");
    return @{ @"size": @(st.st_size),
              @"mtime": @(st.st_mtime),
              @"mode": @(st.st_mode),
              @"type": type };
}

+ (nullable NSString *)overwriteFileAtPath:(NSString *)target withFileAt:(NSString *)source {
    if (!target.length || !source.length) return @"目标或源文件路径为空";
    wq_grant([target stringByDeletingLastPathComponent]);
    wq_grant(target);
    wq_grant([source stringByDeletingLastPathComponent]);
    wq_grant(source);

    NSString *error = nil;
    BOOL ok = wq_write_from_file(target, source, &error);
    return ok ? nil : (error.length ? error : @"覆盖文件失败");
}

@end
