#ifndef SLSilkEncode_h
#define SLSilkEncode_h

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 把 16-bit 单声道 PCM 编码成 SILK v3 码流。
///
/// @param pcm          16-bit 单声道采样。
/// @param sampleCount  采样数。
/// @param sampleRate   8000 / 12000 / 16000 / 24000。
/// @param bitRate      目标码率（bps）。
/// @param headerMode   0 = 裸流；1 = "#!SILK_V3"；2 = 0x02 + "#!SILK_V3"；3 = 0x03 + "#!SILK_V3"。
/// @param outData      输出字节；成功时由本函数 malloc，调用方负责释放。
/// @param outLength    输出字节数。
/// @return 0 成功；-1 参数错误；-2 编码器初始化失败；-3 编码失败；-4 内存分配失败。
int SLSilkEncodePCM(const int16_t *pcm,
                    size_t sampleCount,
                    int sampleRate,
                    int bitRate,
                    int headerMode,
                    uint8_t **outData,
                    size_t *outLength);

void SLSilkFreeData(uint8_t *data);

#ifdef __cplusplus
}
#endif

#endif /* SLSilkEncode_h */
