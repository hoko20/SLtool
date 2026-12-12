#ifndef SI_INJECT_DYLIB_H
#define SI_INJECT_DYLIB_H

#ifdef __cplusplus
extern "C" {
#endif

/// 向一个 Mach-O 文件（thin 或 fat，32/64 位，大/小端）追加一条 LC_LOAD_DYLIB
/// 或 LC_LOAD_WEAK_DYLIB，加载路径写成 loadPath（通常是 @executable_path/Frameworks/x.dylib）。
///
/// 注入是原地写：只在 __TEXT/__text 之前的 load-command 空闲区追加命令，
/// 文件大小不变。注入后必须重新签名，否则原有 CodeSignature 失效。
///
/// @param path      Mach-O 文件路径
/// @param loadPath  写入的 dylib 加载路径
/// @param weak      1 = LC_LOAD_WEAK_DYLIB，0 = LC_LOAD_DYLIB
/// @param err       错误缓冲区
/// @param errLen    错误缓冲区长度
/// @return 0 成功并新增；1 已存在（必要时已修正 weak 标志）；负数失败
int si_inject_dylib(const char *path, const char *loadPath, int weak, char *err, int errLen);

/// 列出 Mach-O 已经加载的 dylib 路径，用 "\n" 分隔写入 outBuf。
/// @return 0 成功；负数失败
int si_list_dylibs(const char *path, char *outBuf, int outBufLen);

#ifdef __cplusplus
}
#endif

#endif
