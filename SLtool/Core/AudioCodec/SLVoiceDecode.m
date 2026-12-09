#import "SLVoiceDecode.h"

#include "Silk/interface/SKP_Silk_SDK_API.h"
#include "Silk/interface/SKP_Silk_control.h"
#include "Silk/interface/SKP_Silk_typedef.h"

#include <stdlib.h>
#include <string.h>

#define SL_SILK_MAX_FRAME_MS       20
#define SL_SILK_MAX_FRAME_SAMPLES  480
#define SL_SILK_MAX_PACKET_BYTES   1024
#define SL_SILK_API_FS_16K         16000
#define SL_SILK_API_FS_24K         24000

// 不含前缀的标准头。微信常在前面补一个版本字节。
static const char *kSilkHeader = "#!SILK_V3";  // 9 bytes
static const char *kSilkHeaderNoHash = "SILK_V3"; // 7 bytes
static const uint8_t kAmrMagic[] = { '#', '!', 'A', 'M', 'R', '\n' };

static int slStartsWith(const uint8_t *bytes, size_t length, size_t offset,
                        const void *prefix, size_t prefixLength) {
    if (!bytes || !prefix) return 0;
    if (offset > length || prefixLength > length - offset) return 0;
    return memcmp(bytes + offset, prefix, prefixLength) == 0;
}

/// 校验裸 SILK 的帧链：至少两帧长度合法，降低把随机二进制误判为语音的概率。
static int slLooksLikeBareSilk(const uint8_t *bytes, size_t length) {
    if (!bytes || length < 6) return 0;
    size_t pos = 0;
    int frames = 0;
    while (pos + 2 <= length && frames < 8) {
        uint16_t nBytes = (uint16_t)bytes[pos] | ((uint16_t)bytes[pos + 1] << 8);
        pos += 2;
        if (nBytes == 0 || nBytes == 0xFFFF) break;
        if (nBytes > SL_SILK_MAX_PACKET_BYTES || nBytes > length - pos) break;
        pos += nBytes;
        frames++;
    }
    return frames >= 2;
}

/// 统一探测：返回 SILK payload 偏移与采样率。
/// 采样率 0 表示头里没有版本标记，调用方需要回退解码。
static void slInspect(const uint8_t *bytes, size_t length,
                      int *format, size_t *payloadOffset, int *sampleRate) {
    if (format) *format = 0;
    if (payloadOffset) *payloadOffset = 0;
    if (sampleRate) *sampleRate = 0;
    if (!bytes || length < 4) return;

    // 真 AMR-NB：标准魔数，允许微信式 0x02/0x03 前缀。
    if (slStartsWith(bytes, length, 0, kAmrMagic, sizeof(kAmrMagic))) {
        if (format) *format = 2;
        if (payloadOffset) *payloadOffset = sizeof(kAmrMagic);
        return;
    }
    if ((bytes[0] == 0x02 || bytes[0] == 0x03) &&
        slStartsWith(bytes, length, 1, kAmrMagic, sizeof(kAmrMagic))) {
        if (format) *format = 2;
        if (payloadOffset) *payloadOffset = 1 + sizeof(kAmrMagic);
        return;
    }

    const size_t headerLength = strlen(kSilkHeader);
    const size_t altLength = strlen(kSilkHeaderNoHash);

    // 标准 SILK 头：#!SILK_V3
    if (slStartsWith(bytes, length, 0, kSilkHeader, headerLength)) {
        if (format) *format = 1;
        if (payloadOffset) *payloadOffset = headerLength;
        if (sampleRate) *sampleRate = SL_SILK_API_FS_24K;
        return;
    }

    // 微信常见：0x02/0x03 + #!SILK_V3。0x02 = 16 kHz，0x03 = 24 kHz。
    if ((bytes[0] == 0x02 || bytes[0] == 0x03) &&
        slStartsWith(bytes, length, 1, kSilkHeader, headerLength)) {
        if (format) *format = 1;
        if (payloadOffset) *payloadOffset = 1 + headerLength;
        if (sampleRate) {
            *sampleRate = bytes[0] == 0x02 ? SL_SILK_API_FS_16K : SL_SILK_API_FS_24K;
        }
        return;
    }

    // 少数导出工具会去掉 '#'，或只保留 SILK_V3。
    if (slStartsWith(bytes, length, 0, kSilkHeaderNoHash, altLength)) {
        if (format) *format = 1;
        if (payloadOffset) *payloadOffset = altLength;
        if (sampleRate) *sampleRate = SL_SILK_API_FS_24K;
        return;
    }
    if ((bytes[0] == 0x02 || bytes[0] == 0x03) &&
        slStartsWith(bytes, length, 1, kSilkHeaderNoHash, altLength)) {
        if (format) *format = 1;
        if (payloadOffset) *payloadOffset = 1 + altLength;
        if (sampleRate) {
            *sampleRate = bytes[0] == 0x02 ? SL_SILK_API_FS_16K : SL_SILK_API_FS_24K;
        }
        return;
    }

    // 裸 SILK 码流。
    if (slLooksLikeBareSilk(bytes, length)) {
        if (format) *format = 1;
        if (payloadOffset) *payloadOffset = 0;
        if (sampleRate) *sampleRate = 0;
    }
}

int SLVoiceDetectFormat(const uint8_t *inBytes, size_t inLength) {
    int format = 0;
    slInspect(inBytes, inLength, &format, NULL, NULL);
    return format;
}

int SLVoiceDetectedSampleRate(const uint8_t *inBytes, size_t inLength) {
    int rate = 0;
    slInspect(inBytes, inLength, NULL, NULL, &rate);
    return rate;
}

size_t SLVoicePayloadOffset(const uint8_t *inBytes, size_t inLength) {
    size_t offset = 0;
    slInspect(inBytes, inLength, NULL, &offset, NULL);
    return offset;
}

static void slPutLE16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static void slPutLE32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void slWriteWavHeader(uint8_t *hdr, uint32_t pcmBytes, uint32_t sampleRate) {
    memcpy(hdr, "RIFF", 4);
    slPutLE32(hdr + 4, 36 + pcmBytes);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    slPutLE32(hdr + 16, 16);
    slPutLE16(hdr + 20, 1);                 // PCM
    slPutLE16(hdr + 22, 1);                 // mono
    slPutLE32(hdr + 24, sampleRate);
    slPutLE32(hdr + 28, sampleRate * 2);    // byte rate
    slPutLE16(hdr + 32, 2);                 // block align
    slPutLE16(hdr + 34, 16);                // bits per sample
    memcpy(hdr + 36, "data", 4);
    slPutLE32(hdr + 40, pcmBytes);
}

static int slBuildWav(const int16_t *pcm, size_t samples, int sampleRate,
                      uint8_t **outWav, size_t *outLength) {
    if (!pcm || samples == 0 || !outWav || !outLength) return -3;
    uint64_t pcmBytes64 = (uint64_t)samples * sizeof(int16_t);
    if (pcmBytes64 > UINT32_MAX - 44) return -3;

    uint32_t pcmBytes = (uint32_t)pcmBytes64;
    size_t wavLength = 44 + (size_t)pcmBytes;
    uint8_t *wav = (uint8_t *)malloc(wavLength);
    if (!wav) return -4;
    slWriteWavHeader(wav, pcmBytes, (uint32_t)sampleRate);
    memcpy(wav + 44, pcm, pcmBytes);
    *outWav = wav;
    *outLength = wavLength;
    return 0;
}

int SLVoiceDecodeToWAVWithRate(const uint8_t *inBytes,
                               size_t inLength,
                               size_t payloadOffset,
                               int sampleRate,
                               uint8_t **outWav,
                               size_t *outLength) {
    if (outWav) *outWav = NULL;
    if (outLength) *outLength = 0;
    if (!inBytes || !outWav || !outLength || inLength == 0) return -1;
    if (payloadOffset >= inLength) return -3;
    if (sampleRate != SL_SILK_API_FS_16K && sampleRate != SL_SILK_API_FS_24K) return -3;

    SKP_int32 decSizeBytes = 0;
    if (SKP_Silk_SDK_Get_Decoder_Size(&decSizeBytes) != 0 || decSizeBytes <= 0) return -3;
    void *decState = calloc(1, (size_t)decSizeBytes);
    if (!decState) return -4;
    if (SKP_Silk_SDK_InitDecoder(decState) != 0) {
        free(decState);
        return -3;
    }

    SKP_SILK_SDK_DecControlStruct decControl;
    memset(&decControl, 0, sizeof(decControl));
    decControl.API_sampleRate = sampleRate;
    decControl.framesPerPacket = 1;

    size_t pcmCapacitySamples = 4096;
    int16_t *pcm = (int16_t *)malloc(pcmCapacitySamples * sizeof(int16_t));
    if (!pcm) {
        free(decState);
        return -4;
    }
    size_t pcmSamples = 0;

    SKP_uint8 payload[SL_SILK_MAX_PACKET_BYTES];
    SKP_int16 samplesOut[SL_SILK_MAX_FRAME_SAMPLES * 5];

    size_t pos = payloadOffset;
    while (pos + 2 <= inLength) {
        uint16_t nBytes = (uint16_t)inBytes[pos] | ((uint16_t)inBytes[pos + 1] << 8);
        pos += 2;

        // 标准 SILK 文件以 0xFFFF 结束；微信导出通常没有 footer。
        if (nBytes == 0xFFFF) break;
        if (nBytes == 0) continue;
        if (nBytes > SL_SILK_MAX_PACKET_BYTES || (size_t)nBytes > inLength - pos) break;

        memcpy(payload, inBytes + pos, nBytes);
        pos += nBytes;

        SKP_int16 nSamplesOut = SL_SILK_MAX_FRAME_SAMPLES * 5;
        SKP_int ret = SKP_Silk_SDK_Decode(decState, &decControl, 0,
                                          payload, (SKP_int)nBytes,
                                          samplesOut, &nSamplesOut);
        if (ret != 0 || nSamplesOut <= 0) continue;

        size_t needSamples = pcmSamples + (size_t)nSamplesOut;
        if (needSamples > pcmCapacitySamples) {
            while (pcmCapacitySamples < needSamples) pcmCapacitySamples *= 2;
            int16_t *grown = (int16_t *)realloc(pcm, pcmCapacitySamples * sizeof(int16_t));
            if (!grown) {
                free(pcm);
                free(decState);
                return -4;
            }
            pcm = grown;
        }
        memcpy(pcm + pcmSamples, samplesOut, (size_t)nSamplesOut * sizeof(int16_t));
        pcmSamples += (size_t)nSamplesOut;
    }

    free(decState);

    if (pcmSamples == 0) {
        free(pcm);
        return -3;
    }

    int result = slBuildWav(pcm, pcmSamples, sampleRate, outWav, outLength);
    free(pcm);
    return result;
}

int SLVoiceDecodeToWAV(const uint8_t *inBytes,
                       size_t inLength,
                       uint8_t **outWav,
                       size_t *outLength) {
    if (outWav) *outWav = NULL;
    if (outLength) *outLength = 0;
    if (!inBytes || !outWav || !outLength || inLength == 0) return -1;

    int format = 0;
    size_t offset = 0;
    int rate = 0;
    slInspect(inBytes, inLength, &format, &offset, &rate);

    if (format == 2) return -2;   // 真 AMR-NB
    if (format != 1) return -2;

    // 头明确给出采样率时优先用它；失败或裸流再回退另一个采样率。
    int rates[2];
    int count = 0;
    if (rate == SL_SILK_API_FS_16K || rate == SL_SILK_API_FS_24K) {
        rates[count++] = rate;
        rates[count++] = rate == SL_SILK_API_FS_16K ? SL_SILK_API_FS_24K : SL_SILK_API_FS_16K;
    } else {
        rates[count++] = SL_SILK_API_FS_16K;
        rates[count++] = SL_SILK_API_FS_24K;
    }

    uint8_t *best = NULL;
    size_t bestLength = 0;
    int lastCode = -3;
    for (int i = 0; i < count; i++) {
        uint8_t *candidate = NULL;
        size_t candidateLength = 0;
        int code = SLVoiceDecodeToWAVWithRate(inBytes, inLength, offset, rates[i],
                                              &candidate, &candidateLength);
        if (code == 0 && candidate) {
            // 两个采样率都能解出 PCM 时，采样数更多的通常是正确码率。
            if (!best || candidateLength > bestLength) {
                if (best) free(best);
                best = candidate;
                bestLength = candidateLength;
            } else {
                free(candidate);
            }
            // 头里明确给出采样率时，首选成功即可；裸流仍要比较 16 kHz / 24 kHz。
            if (i == 0 && rate != 0) break;
        } else {
            lastCode = code;
            if (candidate) free(candidate);
        }
    }

    if (!best) return lastCode;
    *outWav = best;
    *outLength = bestLength;
    return 0;
}

void SLVoiceFreeWAV(uint8_t *wav) {
    free(wav);
}

void SLVoiceFreeData(uint8_t *data) {
    free(data);
}
