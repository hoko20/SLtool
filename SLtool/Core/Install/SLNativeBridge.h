#ifndef SL_NATIVE_BRIDGE_H
#define SL_NATIVE_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Rust 静态库（Dependencies/NativeInstall，#[unsafe(no_mangle)] extern "C"）导出的符号。
// 这里声明原型供 Swift 直接静态链接调用：链接器必须在链接期解析这些符号，
// 因此不会被 DEAD_CODE_STRIPPING / strip 移除，也不依赖运行时的 dlsym 导出表。
//
// 之前用 dlsym 按字符串查找，但 iOS 主可执行文件（MH_EXECUTE）经
// STRIP_INSTALLED_PRODUCT + DEPLOYMENT_POSTPROCESSING 后符号表被 strip，
// -export_dynamic 对它不生效，导出 trie 里没有这些符号 —— dlsym 恒失败，
// 于是界面一直提示“当前构建不含原生安装组件”。直接链接彻底绕开这条链路。

typedef void (*SLNativeProgressCallback)(void *context, int32_t phase, uint64_t done, uint64_t total);
typedef void (*SLNativePairEventCallback)(void *context, int32_t kind, const char *payload);

char *iPadnNativeInstall(const char *request, SLNativeProgressCallback progress, void *context);
char *iPadnNativeLookup(const char *request);
char *iPadnNativeList(const char *request);
void iPadnNativeCancel(void);
void iPadnNativeFree(char *reply);
char *iPadnNativePair(const char *request, SLNativePairEventCallback events, void *context);
void iPadnNativePairCancel(void);

#ifdef __cplusplus
}
#endif

#endif /* SL_NATIVE_BRIDGE_H */
