#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 用户态代码签名校验器。
///
/// 为什么不直接用内核的 F_CHECK_LV：那条路径把结果压缩成一个 BOOL，
/// 失败时完全不知道是「没有签名」「哈希不匹配」还是「签名身份不被当前进程信任」，
/// 在使用中表现为一句"签名仍无效"，无从定位。
///
/// 这里自己做 codesign 的核心校验：
///   1. 解析 LC_CODE_SIGNATURE → SuperBlob → CodeDirectory
///   2. 按 CodeDirectory 的 pageSize 逐页重算 SHA-1/SHA-256，与 code slot 比对
///   3. 校验 identifier / teamID 与预期一致
/// 可以精确说出第几页不符、共几页不符，以及真实的 cdhash。
@interface SLCodeSignature : NSObject

/// 校验主可执行文件的签名是否自洽且属于预期身份。
/// - Returns: nil 表示通过；否则是可直接展示给用户的问题描述。
+ (nullable NSString *)problemOfExecutable:(NSString *)execPath
                                expectedID:(nullable NSString *)expectedID
                                    teamID:(nullable NSString *)expectedTeamID;

/// 抽样复核主可执行文件的正文页哈希（头部 4 页 + 尾部 2 页 + 中间等距若干页）。
///
/// cdhash 只能证明「签名块本身没被改动」，覆盖不到主程序正文。若签名之后正文又被
/// 改写（例如 dylibify 再次改 Mach-O 头、tweak 注入），cdhash 仍一致但页哈希已失效，
/// dyld 加载时会被内核直接杀掉（表现为首启黑屏）。这里只哈希几十页，微秒级，
/// 用于 cdhash 快路径的兜底，不代替需要时的逐页全量校验。
/// - Returns: nil 表示抽样页全部一致；否则返回问题描述。
+ (nullable NSString *)sampledPageProblemOfExecutable:(NSString *)execPath;

/// 内核（与 dyld 相同的 F_ADDFILESIGS_RETURN + F_CHECK_LV）是否接受该可执行文件。
/// 对 guest / 插件来说这正是 dlopen 会走的那套校验，所以插件签名后必须用它复核；
/// 它会把「身份是否被当前进程信任」也算进去，宿主自身的结构校验不能用它代替。
+ (BOOL)kernelTrustsExecutable:(NSString *)execPath;

/// 签名摘要（identifier / teamID / cdhash / 页数 / 是否 ad-hoc），用于日志与界面展示。
+ (NSDictionary<NSString *, id> *)summaryOfExecutable:(NSString *)execPath;

/// 解析签名里的 entitlements（CSSLOT_ENTITLEMENTS）。
///
/// 容器能不能跑，除了「证书是不是同一张」，还取决于宿主有没有 `get-task-allow`：
/// JITLess 的断点钩子要靠它才允许对自身线程下硬件断点。缺了它，
/// 表现就是 dlopen 阶段直接被系统掐死，且一句日志都不留。
+ (nullable NSDictionary<NSString *, id> *)entitlementsOfExecutable:(NSString *)execPath;

/// 该可执行文件的签名里 `get-task-allow` 是否为真。
+ (BOOL)executableAllowsDebugger:(NSString *)execPath;

/// 修正 CodeSignKit 两遍签名留下的「LC 声明长度 ≠ SuperBlob 实际长度」。
///
/// CodeSignKit 第一遍用 dummy CodeDirectory 预估签名块大小并写进 LC_CODE_SIGNATURE.datasize，
/// 第二遍真签时 ECDSA 的 DER 长度会差几个字节。dyld 把 datasize 原样交给内核
/// F_ADDFILESIGS_RETURN，两边不一致就返回 EPERM，dlerror 显示
/// "code signature invalid (errno=1)"。
/// 签名区在 codeLimit 之外，不受 CodeDirectory 页哈希覆盖，补头部长度不会破坏签名。
+ (BOOL)fixBlobLength:(NSString *)execPath;

/// 该可执行文件的 CMS 签名链里是否包含这张证书（按 DER 字节比对）。
///
/// 这是判断「导入的 p12 是不是签我自己的那张」的唯一准确办法：
/// 团队 ID 相同不代表同一把 key，而内核在 dlopen 时比的是证书本身。
/// - Parameter der: X.509 证书的完整 DER（`X509Certificate.rawDER`）。
+ (BOOL)executable:(NSString *)execPath embedsCertificate:(NSData *)der;

@end

NS_ASSUME_NONNULL_END
