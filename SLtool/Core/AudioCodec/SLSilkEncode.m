#import "SLSilkEncode.h"

#include "Silk/interface/SKP_Silk_SDK_API.h"
#include "Silk/interface/SKP_Silk_control.h"
#include "Silk/interface/SKP_Silk_typedef.h"

#include <stdlib.h>
#include <string.h>

#define SL_SILK_ENCODE_MAX_PACKET 1024

typedef struct {
    uint8_t *bytes;
    size_t length;
    size_t capacity;
} SLByteBuilder;

static int slBuilderReserve(SLByteBuilder *builder, size_t extra) {
    if (!builder) return -1;
    size_t need = builder->length + extra;
    if (need <= builder->capacity) return 0;
    size_t capacity = builder->capacity ? builder->capacity : 4096;
    while (capacity < need) capacity *= 2;
    uint8_t *grown = (uint8_t *)realloc(builder->bytes, capacity);
    if (!grown) return -1;
    builder->bytes = grown;
    builder->capacity = capacity;
    return 0;
}

static int slBuilderAppend(SLByteBuilder *builder, const void *bytes, size_t length) {
    if (!builder || !bytes || length == 0) return 0;
    if (slBuilderReserve(builder, length) != 0) return -1;
    memcpy(builder->bytes + builder->length, bytes, length);
    builder->length += length;
    return 0;
}

static void slPutLE16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

int SLSilkEncodePCM(const int16_t *pcm,
                    size_t sampleCount,
                    int sampleRate,
                    int bitRate,
                    int headerMode,
                    uint8_t **outData,
                    size_t *outLength) {
    if (outData) *outData = NULL;
    if (outLength) *outLength = 0;
    if (!pcm || !outData || !outLength || sampleCount == 0) return -1;
    if (sampleRate != 8000 && sampleRate != 12000 &&
        sampleRate != 16000 && sampleRate != 24000) return -1;
    if (bitRate < 6000 || bitRate > 100000) return -1;

    SKP_int32 encSizeBytes = 0;
    if (SKP_Silk_SDK_Get_Encoder_Size(&encSizeBytes) != 0 || encSizeBytes <= 0) return -2;
    void *encState = calloc(1, (size_t)encSizeBytes);
    if (!encState) return -4;

    SKP_SILK_SDK_EncControlStruct encControl;
    memset(&encControl, 0, sizeof(encControl));
    if (SKP_Silk_SDK_InitEncoder(encState, &encControl) != 0) {
        free(encState);
        return -2;
    }

    encControl.API_sampleRate = sampleRate;
    encControl.maxInternalSampleRate = sampleRate;
    encControl.packetSize = sampleRate / 50; // 20 ms
    encControl.bitRate = bitRate;
    encControl.packetLossPercentage = 0;
    encControl.complexity = 2;
    encControl.useInBandFEC = 0;
    encControl.useDTX = 0;

    SLByteBuilder builder = {0};
    static const char *kSilkHeader = "#!SILK_V3";
    size_t headerLength = 0;
    if (headerMode == 1) headerLength = strlen(kSilkHeader);
    else if (headerMode == 2 || headerMode == 3) headerLength = 1 + strlen(kSilkHeader);

    if (headerLength > 0) {
        uint8_t prefix = (uint8_t)(headerMode == 2 ? 0x02 : headerMode == 3 ? 0x03 : 0);
        if (prefix && slBuilderAppend(&builder, &prefix, 1) != 0) {
            free(encState);
            free(builder.bytes);
            return -4;
        }
        if (slBuilderAppend(&builder, kSilkHeader, strlen(kSilkHeader)) != 0) {
            free(encState);
            free(builder.bytes);
            return -4;
        }
    }

    SKP_uint8 packet[SL_SILK_ENCODE_MAX_PACKET];
    const size_t frameSamples = (size_t)encControl.packetSize;
    int16_t padded[SL_SILK_ENCODE_MAX_PACKET]; // 24 kHz * 20 ms = 480 samples，留足余量。
    size_t pos = 0;
    int result = 0;

    while (pos < sampleCount) {
        size_t take = sampleCount - pos;
        if (take > frameSamples) take = frameSamples;
        memcpy(padded, pcm + pos, take * sizeof(int16_t));
        for (size_t i = take; i < frameSamples; i++) padded[i] = 0;

        SKP_int16 nBytesOut = SL_SILK_ENCODE_MAX_PACKET;
        SKP_int ret = SKP_Silk_SDK_Encode(encState, &encControl,
                                          (const SKP_int16 *)padded,
                                          (SKP_int)frameSamples,
                                          packet, &nBytesOut);
        if (ret != 0 || nBytesOut <= 0) {
            result = -3;
            break;
        }

        uint8_t lengthBytes[2];
        slPutLE16(lengthBytes, (uint16_t)nBytesOut);
        if (slBuilderAppend(&builder, lengthBytes, 2) != 0 ||
            slBuilderAppend(&builder, packet, (size_t)nBytesOut) != 0) {
            result = -4;
            break;
        }
        pos += take;
    }

    free(encState);

    if (result != 0 || builder.length == 0) {
        free(builder.bytes);
        return result == 0 ? -3 : result;
    }

    *outData = builder.bytes;
    *outLength = builder.length;
    return 0;
}

void SLSilkFreeData(uint8_t *data) {
    free(data);
}
