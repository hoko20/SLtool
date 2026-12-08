#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 「替换文件」工具所需的最小文件操作集合。
/// 底层复用 WQAccess 的 wq_grant / wq_list / wq_stat / wq_write_from_file，
/// 因此跨 App 容器不需要额外沙盒逻辑，也不依赖 WQtool 的 XCTFileOps。
@interface SLReplaceFileOps : NSObject

/// 按后缀筛选文件；recursive 为 NO 时只看当前目录。
/// 返回数组元素：path / name / relative / bytes / mtime。
+ (NSArray<NSDictionary<NSString *, id> *> *)listFilesAtPath:(NSString *)path
                                                    suffixes:(NSArray<NSString *> *)suffixes
                                                   recursive:(BOOL)recursive;

/// 文件属性：size / mtime / mode / type（目录或文件）。
+ (NSDictionary<NSString *, id> *)attributesAtPath:(NSString *)path;

/// 用 source 的内容覆盖 target，保留 target 的路径、文件名和 inode。
/// 走 wq_write_from_file，内部自动备份原文件；成功返回 nil。
+ (nullable NSString *)overwriteFileAtPath:(NSString *)target
                                withFileAt:(NSString *)source;

@end

NS_ASSUME_NONNULL_END
