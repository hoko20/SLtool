#ifndef SLVoiceDecode_h
#define SLVoiceDecode_h

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 把微信语音（.aud / .amr）解码成可播放的 16-bit PCM WAV。
///
/// 支持的文件头：
///   - "#!SILK_V3"
///   - 0x02 + "#!SILK_V3"（微信 16 kHz 原生录音）
///   - 0x03 + "#!SILK_V3"（24 kHz 变体）
///   - 无文本头的裸 SILK 码流（按 16 kHz / 24 kHz 回退解码）
/// 真 AMR-NB（"#!AMR\n"）返回 -2，由 Swift 层给出明确提示。
///
/// @param inBytes    输入文件原始字节。
/// @param inLength   输入字节数。
/// @param outWav     输出 WAV 数据指针；成功时由本函数 malloc，调用方负责释放。
/// @param outLength  输出 WAV 字节数。
/// @return 0 成功；-1 参数错误；-2 无法识别的格式；-3 解码失败；-4 内存分配失败。
int SLVoiceDecodeToWAV(const uint8_t *inBytes,
                       size_t inLength,
                       uint8_t **outWav,
                       size_t *outLength);

/// 按指定采样率解码，payloadOffset 为 SILK 帧序列起始位置。
/// 供裸流 / 非标准头回退使用。
int SLVoiceDecodeToWAVWithRate(const uint8_t *inBytes,
                               size_t inLength,
                               size_t payloadOffset,
                               int sampleRate,
                               uint8_t **outWav,
                               size_t *outLength);

/// 释放由本文件分配的内存。
void SLVoiceFreeWAV(uint8_t *wav);
void SLVoiceFreeData(uint8_t *data);

/// 探测输入字节的语音格式。
/// 返回：1 = SILK v3；2 = 真 AMR-NB；0 = 未知。
int SLVoiceDetectFormat(const uint8_t *inBytes, size_t inLength);

/// 探测到的 SILK 采样率：16000 / 24000；未知返回 0。
int SLVoiceDetectedSampleRate(const uint8_t *inBytes, size_t inLength);

/// 探测到的 SILK 帧序列起始偏移；非 SILK 返回 0。
size_t SLVoicePayloadOffset(const uint8_t *inBytes, size_t inLength);

#ifdef __cplusplus
}
#endif

#endif /* SLVoiceDecode_h */
