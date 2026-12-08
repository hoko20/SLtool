#import "SLVoiceDecode.h"

#include "Silk/interface/SKP_Silk_SDK_API.h"
#include "Silk/interface/SKP_Silk_control.h"
#include "Silk/interface/SKP_Silk_typedef.h"

#include <stdlib.h>
#include <string.h>

#define SL_SILK_MAX_FRAME_MS     20
#define SL_SILK_API_FS_HZ        24000
#define SL_SILK_MAX_FRAME_SAMPLES 480
#define SL_SILK_MAX_PACKET_BYTES  1024

// 微信 .aud：以 "#!SILK_V3" 开头。也有一种是首字节 0x02 + "SILK_V3" 的变体。
static const char *kSilkHeader = "#!SILK_V3";

int SLVoiceDetectFormat(const uint8_t *inBytes, size_t inLength) {
    if (!inBytes || inLength < 6) return 0;
    // 真 AMR-NB 魔数 "#!AMR\n"。
    static const uint8_t amrMagic[] = { '#', '!', 'A', 'M', 'R', '\n' };
    if (inLength >= sizeof(amrMagic) && memcmp(inBytes, amrMagic, sizeof(amrMagic)) == 0) {
        return 2;
    }
    // 标准 SILK v3 头。
    size_t hlen = strlen(kSilkHeader);
    if (inLength >= hlen && memcmp(inBytes, kSilkHeader, hlen) == 0) {
        return 1;
    }
    // 微信变体：0x02 后跟 "!SILK_V3"。
    if (inBytes[0] == 0x02 && inLength >= 1 + 8 &&
        memcmp(inBytes + 1, "!SILK_V3", 8) == 0) {
        return 1;
    }
    // 裸 SILK 流：首字节是合理的帧长度（小端 uint16），且数据长度足够。
    // 微信部分 .aud 直接以长度前缀开头，无文本头。
    if (inLength >= 4) {
        uint16_t first = (uint16_t)inBytes[0] | ((uint16_t)inBytes[1] << 8);
        if (first > 0 && first <= SL_SILK_MAX_PACKET_BYTES && (size_t)(2 + first) <= inLength) {
            return 1;
        }
    }
    return 0;
}

/// 找到 SILK payload 起点（跳过文本头）。
static size_t slSilkPayloadOffset(const uint8_t *inBytes, size_t inLength) {
    size_t hlen = strlen(kSilkHeader);
    if (inLength >= hlen && memcmp(inBytes, kSilkHeader, hlen) == 0) return hlen;
    if (inBytes[0] == 0x02 && inLength >= 1 + 8 &&
        memcmp(inBytes + 1, "!SILK_V3", 8) == 0) {
        return 1 + 8;
    }
    return 0; // 裸流，无头。
}

/// 小端写 16/32 位到 WAV 头。
static void slPutLE16(uint8_t *p, uint16_t v) { p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; }
static void slPutLE32(uint8_t *p, uint32_t v) {
    p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; p[2] = (v >> 16) & 0xFF; p[3] = (v >> 24) & 0xFF;
}

/// 生成 44 字节标准 PCM WAV 头。
static void slWriteWavHeader(uint8_t *hdr, uint32_t pcmBytes, uint32_t sampleRate) {
    memcpy(hdr, "RIFF", 4);
    slPutLE32(hdr + 4, 36 + pcmBytes);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    slPutLE32(hdr + 16, 16);              // fmt chunk size
    slPutLE16(hdr + 20, 1);               // PCM
    slPutLE16(hdr + 22, 1);               // mono
    slPutLE32(hdr + 24, sampleRate);
    slPutLE32(hdr + 28, sampleRate * 2);  // byte rate
    slPutLE16(hdr + 32, 2);               // block align
    slPutLE16(hdr + 34, 16);              // bits per sample
    memcpy(hdr + 36, "data", 4);
    slPutLE32(hdr + 40, pcmBytes);
}

int SLVoiceDecodeToWAV(const uint8_t *inBytes,
                       size_t inLength,
                       uint8_t **outWav,
                       size_t *outLength) {
    if (outWav) *outWav = NULL;
    if (outLength) *outLength = 0;
    if (!inBytes || !outWav || !outLength || inLength == 0) return -1;

    int fmt = SLVoiceDetectFormat(inBytes, inLength);
    if (fmt == 2) {
        return -2; // 真 AMR-NB：本解码器不支持。
    }
    if (fmt != 1) {
        return -2;
    }

    // 初始化解码器。
    SKP_int32 decSizeBytes = 0;
    if (SKP_Silk_SDK_Get_Decoder_Size(&decSizeBytes) != 0) return -3;
    if (decSizeBytes <= 0) return -3;
    void *decState = calloc(1, (size_t)decSizeBytes);
    if (!decState) return -4;
    if (SKP_Silk_SDK_InitDecoder(decState) != 0) {
        free(decState);
        return -3;
    }

    SKP_SILK_SDK_DecControlStruct decControl;
    memset(&decControl, 0, sizeof(decControl));
    decControl.API_sampleRate = SL_SILK_API_FS_HZ;
    decControl.framesPerPacket = 1;

    size_t pos = slSilkPayloadOffset(inBytes, inLength);
    // 动态 PCM 缓冲（16-bit 单声道）。
    size_t pcmCapacity = 64 * 1024; // 以字节计，初始 32K 采样。
    int16_t *pcm = (int16_t *)malloc(pcmCapacity);
    if (!pcm) { free(decState); return -4; }
    size_t pcmSamples = 0;

    SKP_uint8 payload[SL_SILK_MAX_PACKET_BYTES];
    // 单包最多 5 帧，每帧最多 480 采样（24kHz/20ms），留足余量避免溢出。
    SKP_int16 samplesOut[SL_SILK_MAX_FRAME_SAMPLES * 5];

    while (pos + 2 <= inLength) {
        uint16_t nBytes = (uint16_t)inBytes[pos] | ((uint16_t)inBytes[pos + 1] << 8);
        pos += 2;
        if (nBytes == 0) continue;
        if (nBytes > SL_SILK_MAX_PACKET_BYTES || pos + nBytes > inLength) break;
        memcpy(payload, inBytes + pos, nBytes);
        pos += nBytes;

        SKP_int16 nSamplesOut = SL_SILK_MAX_FRAME_SAMPLES * 5;
        SKP_int ret = SKP_Silk_SDK_Decode(decState, &decControl, 0,
                                          payload, (SKP_int)nBytes,
                                          samplesOut, &nSamplesOut);
        if (ret != 0 || nSamplesOut <= 0) continue;

        size_t needSamples = pcmSamples + (size_t)nSamplesOut;
        size_t needBytes = needSamples * sizeof(int16_t);
        if (needBytes > pcmCapacity) {
            while (pcmCapacity < needBytes) pcmCapacity *= 2;
            int16_t *grown = (int16_t *)realloc(pcm, pcmCapacity);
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

    uint32_t pcmBytes = (uint32_t)(pcmSamples * sizeof(int16_t));
    size_t wavLen = 44 + pcmBytes;
    uint8_t *wav = (uint8_t *)malloc(wavLen);
    if (!wav) {
        free(pcm);
        return -4;
    }
    slWriteWavHeader(wav, pcmBytes, SL_SILK_API_FS_HZ);
    memcpy(wav + 44, pcm, pcmBytes);
    free(pcm);

    *outWav = wav;
    *outLength = wavLen;
    return 0;
}

void SLVoiceFreeWAV(uint8_t *wav) {
    free(wav);
}
