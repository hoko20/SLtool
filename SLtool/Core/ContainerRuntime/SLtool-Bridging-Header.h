#import "SLContainerRuntime.h"
#import "SLGuestJournal.h"
#import "SLCodeSignature.h"
// 签名前要给 arm64e 切片补齐 CPU_SUBTYPE_LIB64，ModuleSigner 直接用这里的 C 函数。
#import "LCMachOUtils.h"
// Security.framework 签名器（SecCodeSigner）：容器 App 与插件统一走它，与 LiveContainer 最新核心一致。
#import "CodeSigner.h"
#import "LiveProcessLauncher.h"
#import "../SandboxAccess/SLCrossAppAccess.h"
#import "../../Tools/ReplaceFile/SLReplaceFileOps.h"
// FairPlayCore：砸壳解密的 C 原语（mremap_encrypted / Mach-O 切片解析）。
#import "FairPlayCore.h"
// 微信语音（SILK v3）解码为 WAV，供查看器播放与音频转换工具复用。
#import "../AudioCodec/SLVoiceDecode.h"
// 常规音频编码为 SILK v3（NB / WB / .aud），供音频转换工具复用。
#import "../AudioCodec/SLSilkEncode.h"
// 原生安装引擎（Rust 静态库）的 C ABI 声明。用直接静态链接替代 dlsym：
// 符号必须在链接期解析，不会被 strip 掉，彻底修复「当前构建不含原生安装组件」。
#import "../Install/SLNativeBridge.h"
// 签名注入工具的 Mach-O 静态注入原语（纯 C，只做 LC_LOAD_DYLIB 追加）。
#import "../../Tools/SignInject/Core/SIInjectDylib.h"
