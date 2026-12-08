#ifndef SLVoiceDecode_h
#define SLVoiceDecode_h

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 把微信语音（.aud / .amr）解码成可播放的 16-bit PCM WAV。
///
/// 支持：
///   - SILK v3：以 "#!SILK_V3" 开头，或微信常见的「首字节为 0x02 变体」裸流。
///   - 其余格式（真 AMR-NB 等）返回对应错误码，调用方给出明确提示。
///
/// @param inBytes    输入文件原始字节。
/// @param inLength   输入字节数。
/// @param outWav     输出 WAV 数据指针；成功时由本函数 malloc，调用方负责 free()。
/// @param outLength  输出 WAV 字节数。
/// @return 0 成功；-1 参数错误；-2 无法识别的格式；-3 解码失败；-4 输出内存分配失败。
int SLVoiceDecodeToWAV(const uint8_t *inBytes,
                       size_t inLength,
                       uint8_t **outWav,
                       size_t *outLength);

/// 释放由 SLVoiceDecodeToWAV 分配的内存。
void SLVoiceFreeWAV(uint8_t *wav);

/// 探测输入字节的语音格式，便于 UI 给出准确提示。
/// 返回：1 = SILK v3；2 = 真 AMR-NB；0 = 未知。
int SLVoiceDetectFormat(const uint8_t *inBytes, size_t inLength);

#ifdef __cplusplus
}
#endif

#endif /* SLVoiceDecode_h */
