#import "SLCodeSignature.h"
#import "LCMachOUtils.h"
#import <CommonCrypto/CommonDigest.h>

// 常量不依赖系统头，避免与 LCMachOUtils 里的定义冲突
static const uint32_t SL_LC_CODE_SIGNATURE   = 0x1d;
static const uint32_t SL_CSMAGIC_EMBEDDED_SIGNATURE = 0xfade0cc0;
static const uint32_t SL_CSMAGIC_CODEDIRECTORY      = 0xfade0c02;
static const uint32_t SL_CSSLOT_CODEDIRECTORY       = 0;
static const uint32_t SL_CSSLOT_ALTERNATE_CODEDIRECTORIES = 0x1000;
static const uint32_t SL_CS_ADHOC = 0x00000002;

static inline BOOL SLRangeOK(NSUInteger total, NSUInteger off, NSUInteger len) {
    return off <= total && len <= total - off;
}

static inline uint32_t SLLittle(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint32_t SLBig(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline NSString *SLHex(const uint8_t *bytes, NSUInteger len) {
    NSMutableString *s = [NSMutableString stringWithCapacity:len * 2];
    for (NSUInteger i = 0; i < len; i++) {
        [s appendFormat:@"%02x", bytes[i]];
    }
    return s;
}

/// 定位 arm64 切片。fat 二进制里每个切片各自独立签名，
/// CodeDirectory 里记录的是「相对切片起点」的偏移与长度。
static BOOL SLFindArm64Slice(NSData *data, NSUInteger *sliceOff, NSUInteger *sliceLen,
                             NSString **problem) {
    const uint8_t *b = data.bytes;
    NSUInteger total = data.length;
    if (total < 32) {
        *problem = @"可执行文件过小，不是有效的 Mach-O";
        return NO;
    }

    BOOL isFat = (b[0] == 0xCA && b[1] == 0xFE && b[2] == 0xBA && (b[3] == 0xBE || b[3] == 0xBF));
    if (isFat) {
        BOOL is64 = (b[3] == 0xBF);
        NSUInteger entrySize = is64 ? 32 : 20;
        uint32_t count = SLBig(b + 4);
        if (!SLRangeOK(total, 8, (NSUInteger)count * entrySize)) {
            *problem = @"fat 头信息损坏";
            return NO;
        }
        for (uint32_t i = 0; i < count; i++) {
            const uint8_t *e = b + 8 + (NSUInteger)i * entrySize;
            uint32_t cputype = SLBig(e);
            uint64_t off = is64 ? (((uint64_t)SLBig(e + 8) << 32) | SLBig(e + 12)) : SLBig(e + 8);
            uint64_t size = is64 ? (((uint64_t)SLBig(e + 16) << 32) | SLBig(e + 20)) : SLBig(e + 12);
            if (cputype != 0x0100000C) continue; // CPU_TYPE_ARM64
            if (!SLRangeOK(total, (NSUInteger)off, (NSUInteger)size)) {
                *problem = @"fat 切片范围超出文件";
                return NO;
            }
            *sliceOff = (NSUInteger)off;
            *sliceLen = (NSUInteger)size;
            return YES;
        }
        *problem = @"fat 二进制里没有 arm64 切片";
        return NO;
    }

    if (b[0] == 0xCF && b[1] == 0xFA && b[2] == 0xED && b[3] == 0xFE) { // MH_MAGIC_64 (LE)
        *sliceOff = 0;
        *sliceLen = total;
        return YES;
    }
    *problem = @"不是 arm64 Mach-O（或字节序不支持）";
    return NO;
}

/// 解析出来的 CodeDirectory 关键字段
typedef struct {
    NSUInteger cdAbs;        // CodeDirectory blob 在文件里的绝对偏移
    uint32_t   cdLength;
    uint32_t   version;
    uint32_t   flags;
    uint32_t   hashOffset;
    uint32_t   identOffset;
    uint32_t   nSpecialSlots;
    uint32_t   nCodeSlots;
    uint32_t   codeLimit;
    uint8_t    hashSize;
    uint8_t    hashType;
    uint8_t    pageShift;
    uint32_t   teamOffset;
    uint64_t   execSegBase;   // CD v0x20400+ offset 64
    uint64_t   execSegLimit;  // offset 72
    uint64_t   execSegFlags;  // offset 80；内核要求主程序带 CS_EXECSEG_MAIN_BINARY(0x1)
} SLCodeDirectoryInfo;

@interface SLCodeSignature ()
+ (BOOL)sl_findSlice:(NSData *)data
              offset:(NSUInteger *)off
              length:(NSUInteger *)len
             problem:(NSString **)problem;
+ (BOOL)sl_locateCodeSignature:(NSData *)data
                         slice:(NSUInteger)sliceOff
                       sigStart:(NSUInteger *)sigStart
                        sigSize:(NSUInteger *)sigSize
                       problem:(NSString **)problem;
+ (BOOL)sl_readCodeDirectory:(NSData *)data
                    sigStart:(NSUInteger)sigStart
                     sigSize:(NSUInteger)sigSize
                        info:(SLCodeDirectoryInfo *)info
                     problem:(NSString **)problem;
+ (nullable NSString *)sl_stringAt:(NSUInteger)abs
                         maxLength:(NSUInteger)maxLength
                              data:(NSData *)data;
@end

@implementation SLCodeSignature

+ (BOOL)sl_locateCodeSignature:(NSData *)data
                         slice:(NSUInteger)sliceOff
                       sigStart:(NSUInteger *)sigStart
                        sigSize:(NSUInteger *)sigSize
                       problem:(NSString **)problem {
    const uint8_t *b = data.bytes;
    NSUInteger total = data.length;
    NSUInteger ncmds = SLLittle(b + sliceOff + 16);
    NSUInteger cur = sliceOff + 32;
    BOOL found = NO;

    for (NSUInteger i = 0; i < ncmds; i++) {
        if (!SLRangeOK(total, cur, 8)) break;
        uint32_t cmd = SLLittle(b + cur);
        uint32_t cmdsize = SLLittle(b + cur + 4);
        if (cmdsize < 8 || !SLRangeOK(total, cur, cmdsize)) break;
        if (cmd == SL_LC_CODE_SIGNATURE) {
            uint32_t dataoff = SLLittle(b + cur + 8);
            uint32_t datasize = SLLittle(b + cur + 12);
            if (dataoff == 0 || datasize == 0) {
                *problem = @"签名指令存在但长度是 0（签名已被清空）";
                return NO;
            }
            if (!SLRangeOK(total, sliceOff + dataoff, datasize)) {
                *problem = [NSString stringWithFormat:
                            @"签名区域超出文件结尾（偏移 %u + 长度 %u > 文件 %lu），签名被截断",
                            dataoff, datasize, (unsigned long)(total - sliceOff)];
                return NO;
            }
            *sigStart = sliceOff + dataoff;
            *sigSize = datasize;
            found = YES;
            break;
        }
        cur += cmdsize;
    }

    if (!found) {
        *problem = @"没有找到代码签名（LC_CODE_SIGNATURE 缺失，dylibify 后未重签）";
        return NO;
    }
    return YES;
}

+ (BOOL)sl_readCodeDirectory:(NSData *)data
                    sigStart:(NSUInteger)sigStart
                     sigSize:(NSUInteger)sigSize
                        info:(SLCodeDirectoryInfo *)info
                     problem:(NSString **)problem {
    const uint8_t *b = data.bytes;
    if (!SLRangeOK(sigSize, 0, 12)) {
        *problem = @"签名区域太小，连超级块头都不完整";
        return NO;
    }
    if (SLBig(b + sigStart) != SL_CSMAGIC_EMBEDDED_SIGNATURE) {
        *problem = [NSString stringWithFormat:@"签名超级块魔数不正确（0x%08x）", SLBig(b + sigStart)];
        return NO;
    }
    uint32_t count = SLBig(b + sigStart + 8);
    if (!SLRangeOK(sigSize, 12, (NSUInteger)count * 8)) {
        *problem = @"签名超级块索引越界";
        return NO;
    }

    uint32_t bestType = 0xFFFFFFFF;
    uint32_t bestOff = 0;
    BOOL hasPrimary = NO;

    for (uint32_t i = 0; i < count; i++) {
        if (SLBig(b + sigStart + 12 + i * 8) == SL_CSSLOT_CODEDIRECTORY) hasPrimary = YES;
    }
    for (uint32_t i = 0; i < count; i++) {
        uint32_t type = SLBig(b + sigStart + 12 + i * 8);
        uint32_t off = SLBig(b + sigStart + 16 + i * 8);
        uint32_t wanted = hasPrimary ? SL_CSSLOT_CODEDIRECTORY : SL_CSSLOT_ALTERNATE_CODEDIRECTORIES;
        if (type == wanted && SLRangeOK(data.length, sigStart + off, 44)) {
            bestType = type;
            bestOff = off;
            break;
        }
    }
    if (bestType == 0xFFFFFFFF) {
        *problem = @"签名里没有 CodeDirectory 块";
        return NO;
    }

    NSUInteger cd = sigStart + bestOff;
    if (!SLRangeOK(data.length, cd, 44)) {
        *problem = @"CodeDirectory 头部越界";
        return NO;
    }
    if (SLBig(b + cd) != SL_CSMAGIC_CODEDIRECTORY) {
        *problem = [NSString stringWithFormat:@"CodeDirectory 魔数不正确（0x%08x）", SLBig(b + cd)];
        return NO;
    }

    info->cdAbs        = cd;
    info->cdLength     = SLBig(b + cd + 4);
    info->version      = SLBig(b + cd + 8);
    info->flags        = SLBig(b + cd + 12);
    info->hashOffset   = SLBig(b + cd + 16);
    info->identOffset  = SLBig(b + cd + 20);
    info->nSpecialSlots= SLBig(b + cd + 24);
    info->nCodeSlots   = SLBig(b + cd + 28);
    info->codeLimit    = SLBig(b + cd + 32);
    info->hashSize     = b[cd + 36];
    info->hashType     = b[cd + 37];
    info->pageShift    = b[cd + 39];
    info->teamOffset   = (info->version >= 0x20200 && SLRangeOK(data.length, cd, 52)) ? SLBig(b + cd + 48) : 0;
    // CD v0x20400 起才有 execSeg*（各 8 字节，大端）。CodeSignKit 对 dylibify 后的
    // MH_DYLIB 会写 execSegFlags=0，而 guest 是当主程序执行的 —— 内核在
    // F_ADDFILESIGS_RETURN 时会因为缺 CS_EXECSEG_MAIN_BINARY 返回 EPERM。
    info->execSegBase  = 0;
    info->execSegLimit = 0;
    info->execSegFlags = 0;
    if (info->version >= 0x20400 && SLRangeOK(data.length, cd, 88)) {
        const uint8_t *e = b + cd + 64;
        info->execSegBase  = ((uint64_t)SLBig(e)      << 32) | SLBig(e + 4);
        info->execSegLimit = ((uint64_t)SLBig(e + 8)  << 32) | SLBig(e + 12);
        info->execSegFlags = ((uint64_t)SLBig(e + 16) << 32) | SLBig(e + 20);
    }

    if (info->cdLength == 0 || !SLRangeOK(data.length, cd, info->cdLength)) {
        *problem = @"CodeDirectory 长度不合法";
        return NO;
    }
    if (info->hashSize != CC_SHA1_DIGEST_LENGTH && info->hashSize != CC_SHA256_DIGEST_LENGTH) {
        *problem = [NSString stringWithFormat:@"不支持的摘要长度 %u", info->hashSize];
        return NO;
    }
    NSUInteger codeHashesEnd = (NSUInteger)info->hashOffset + (NSUInteger)info->nCodeSlots * info->hashSize;
    if (codeHashesEnd > info->cdLength) {
        *problem = [NSString stringWithFormat:
                    @"CodeDirectory 里 %u 个页哈希超出块长度（需要 %lu / 只有 %u）",
                    info->nCodeSlots, (unsigned long)codeHashesEnd, info->cdLength];
        return NO;
    }
    return YES;
}

+ (nullable NSString *)problemOfExecutable:(NSString *)execPath
                                expectedID:(nullable NSString *)expectedID
                                    teamID:(nullable NSString *)expectedTeamID {
    NSData *data = [NSData dataWithContentsOfFile:execPath options:NSDataReadingMappedIfSafe error:nil];
    if (data.length == 0) return @"读不到可执行文件";

    NSString *problem = nil;
    NSUInteger sliceOff = 0, sliceLen = 0;
    if (![self sl_findSlice:data offset:&sliceOff length:&sliceLen problem:&problem]) return problem;

    NSUInteger sigStart = 0, sigSize = 0;
    if (![self sl_locateCodeSignature:data slice:sliceOff sigStart:&sigStart sigSize:&sigSize problem:&problem])
        return problem;

    SLCodeDirectoryInfo info = {0};
    if (![self sl_readCodeDirectory:data sigStart:sigStart sigSize:sigSize info:&info problem:&problem])
        return problem;

    const uint8_t *b = data.bytes;

    // LC_CODE_SIGNATURE 声明的 datasize 必须能装下签名块本身：
    // dyld 把 datasize 原样交给内核（F_ADDFILESIGS_RETURN.fs_blob_size），
    // 声明小了就是"签名被截断"，内核直接 EPERM，dlerror 显示 code signature invalid。
    uint32_t blobLength = SLBig(b + sigStart + 4);
    if (blobLength > sigSize) {
        return [NSString stringWithFormat:@"签名被截断：加载命令声明 %u 字节，签名块实际 %u 字节",
                sigSize, blobLength];
    }
    if (!SLRangeOK(data.length, sigStart, MAX((NSUInteger)blobLength, (NSUInteger)sigSize))) {
        return [NSString stringWithFormat:@"签名区域超出文件末尾（偏移 %lu，声明 %u，文件 %lu）",
                (unsigned long)sigStart, sigSize, (unsigned long)data.length];
    }

    if (info.codeLimit > sliceLen) {
        return [NSString stringWithFormat:@"签名覆盖范围(%u)超过文件长度(%lu)，签名已损坏",
                info.codeLimit, (unsigned long)sliceLen];
    }

    NSUInteger pageSize = info.pageShift == 0 ? (NSUInteger)info.codeLimit : ((NSUInteger)1 << info.pageShift);
    if (pageSize == 0) pageSize = (NSUInteger)info.codeLimit;
    if (pageSize == 0) return @"签名页大小为 0";

    NSUInteger expectedSlots = ((NSUInteger)info.codeLimit + pageSize - 1) / pageSize;
    if ((NSUInteger)info.nCodeSlots < expectedSlots) {
        return [NSString stringWithFormat:@"页哈希数量不足（签名声明 %u 页，覆盖范围需要 %lu 页）",
                info.nCodeSlots, (unsigned long)expectedSlots];
    }
    NSUInteger slots = MIN((NSUInteger)info.nCodeSlots, expectedSlots);

    NSUInteger mismatches = 0;
    NSUInteger firstMismatch = NSNotFound;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];

    for (NSUInteger i = 0; i < slots; i++) {
        NSUInteger start = i * pageSize;
        if (start >= info.codeLimit) break;
        NSUInteger len = MIN(pageSize, (NSUInteger)info.codeLimit - start);

        const uint8_t *page = b + sliceOff + start;
        if (info.hashType == 1) {
            CC_SHA1(page, (CC_LONG)len, digest);
        } else {
            CC_SHA256(page, (CC_LONG)len, digest);
        }

        const uint8_t *stored = b + info.cdAbs + info.hashOffset + i * info.hashSize;
        if (memcmp(stored, digest, info.hashSize) != 0) {
            mismatches++;
            if (firstMismatch == NSNotFound) firstMismatch = i;
        }
    }

    if (mismatches > 0) {
        return [NSString stringWithFormat:@"签名哈希不匹配：第 %lu 页起共有 %lu/%u 页不符（签名与文件内容不一致）",
                (unsigned long)firstMismatch, (unsigned long)mismatches, info.nCodeSlots];
    }

    NSString *ident = [self sl_stringAt:info.cdAbs + info.identOffset maxLength:info.cdLength - info.identOffset data:data];
    if (expectedID.length > 0 && ident.length > 0 && ![ident isEqualToString:expectedID]) {
        return [NSString stringWithFormat:@"签名标识是 %@，应为 %@", ident, expectedID];
    }

    NSString *team = info.teamOffset > 0 && info.teamOffset < info.cdLength
        ? [self sl_stringAt:info.cdAbs + info.teamOffset maxLength:info.cdLength - info.teamOffset data:data]
        : nil;
    if (expectedTeamID.length > 0 && team.length > 0 && ![team isEqualToString:expectedTeamID]) {
        return [NSString stringWithFormat:@"签名团队是 %@，应为 %@", team, expectedTeamID];
    }

    if ((info.flags & SL_CS_ADHOC) != 0) {
        return @"签名是 ad-hoc（无证书），无法在设备上加载";
    }

    return nil;
}

+ (nullable NSString *)sampledPageProblemOfExecutable:(NSString *)execPath {
    NSData *data = [NSData dataWithContentsOfFile:execPath options:NSDataReadingMappedIfSafe error:nil];
    if (data.length == 0) return @"读不到可执行文件";

    NSString *problem = nil;
    NSUInteger sliceOff = 0, sliceLen = 0;
    if (![self sl_findSlice:data offset:&sliceOff length:&sliceLen problem:&problem]) return problem;

    NSUInteger sigStart = 0, sigSize = 0;
    if (![self sl_locateCodeSignature:data slice:sliceOff sigStart:&sigStart sigSize:&sigSize problem:&problem])
        return problem;

    SLCodeDirectoryInfo info = {0};
    if (![self sl_readCodeDirectory:data sigStart:sigStart sigSize:sigSize info:&info problem:&problem])
        return problem;

    if (info.codeLimit > sliceLen) {
        return [NSString stringWithFormat:@"签名覆盖范围(%u)超过文件长度(%lu)，签名已损坏",
                info.codeLimit, (unsigned long)sliceLen];
    }

    NSUInteger pageSize = info.pageShift == 0 ? (NSUInteger)info.codeLimit : ((NSUInteger)1 << info.pageShift);
    if (pageSize == 0) pageSize = (NSUInteger)info.codeLimit;
    if (pageSize == 0) return @"签名页大小为 0";

    NSUInteger expectedSlots = ((NSUInteger)info.codeLimit + pageSize - 1) / pageSize;
    if ((NSUInteger)info.nCodeSlots == 0) return @"页哈希数量为 0";
    NSUInteger slots = MIN((NSUInteger)info.nCodeSlots, expectedSlots);
    if (slots == 0) return nil;

    // 抽样页：头 4 页（含 Mach-O 头，捕获 dylibify/注入改头）+ 尾 2 页 + 中间等距若干页。
    NSMutableIndexSet *samples = [NSMutableIndexSet indexSet];
    NSUInteger headCount = MIN(slots, (NSUInteger)4);
    for (NSUInteger i = 0; i < headCount; i++) [samples addIndex:i];
    NSUInteger tailCount = MIN(slots, (NSUInteger)2);
    for (NSUInteger i = 0; i < tailCount; i++) [samples addIndex:slots - 1 - i];
    NSUInteger step = MAX(slots / 14, (NSUInteger)1);
    for (NSUInteger i = 0; i < slots; i += step) [samples addIndex:i];

    const uint8_t *b = data.bytes;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    NSUInteger mismatch = NSNotFound;
    for (NSUInteger idx = [samples firstIndex];
         idx != NSNotFound;
         idx = [samples indexGreaterThanIndex:idx]) {
        if (idx >= slots) continue;
        NSUInteger start = idx * pageSize;
        if (start >= info.codeLimit) continue;
        NSUInteger len = MIN(pageSize, (NSUInteger)info.codeLimit - start);
        const uint8_t *page = b + sliceOff + start;
        if (info.hashType == 1) {
            CC_SHA1(page, (CC_LONG)len, digest);
        } else {
            CC_SHA256(page, (CC_LONG)len, digest);
        }
        const uint8_t *stored = b + info.cdAbs + info.hashOffset + idx * info.hashSize;
        if (memcmp(stored, digest, info.hashSize) != 0) {
            mismatch = idx;
            break;
        }
    }

    if (mismatch != NSNotFound) {
        return [NSString stringWithFormat:@"正文抽样校验失败：第 %lu 页内容与签名不一致",
                (unsigned long)mismatch];
    }
    return nil;
}

+ (BOOL)sl_findSlice:(NSData *)data
              offset:(NSUInteger *)off
              length:(NSUInteger *)len
             problem:(NSString **)problem {
    return SLFindArm64Slice(data, off, len, problem);
}

+ (nullable NSString *)sl_stringAt:(NSUInteger)abs
                         maxLength:(NSUInteger)maxLength
                              data:(NSData *)data {
    if (!SLRangeOK(data.length, abs, 1) || maxLength == 0) return nil;
    const uint8_t *p = (const uint8_t *)data.bytes + abs;
    NSUInteger limit = MIN(maxLength, data.length - abs);
    NSUInteger n = 0;
    while (n < limit && p[n] != 0) n++;
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
}

+ (BOOL)kernelTrustsExecutable:(NSString *)execPath {
    return checkCodeSignature(execPath.fileSystemRepresentation);
}

+ (BOOL)fixBlobLength:(NSString *)execPath {
    NSData *data = [NSData dataWithContentsOfFile:execPath];
    if (data.length == 0) return NO;

    NSString *problem = nil;
    NSUInteger sliceOff = 0, sliceLen = 0, sigStart = 0, sigSize = 0;
    if (![self sl_findSlice:data offset:&sliceOff length:&sliceLen problem:&problem]) return NO;
    if (![self sl_locateCodeSignature:data slice:sliceOff
                            sigStart:&sigStart sigSize:&sigSize problem:&problem]) return NO;
    if (!SLRangeOK(data.length, sigStart, sigSize) || sigSize < 16) return NO;

    const uint8_t *b = data.bytes;
    if (SLBig(b + sigStart) != SL_CSMAGIC_EMBEDDED_SIGNATURE) return NO;
    uint32_t blobLength = SLBig(b + sigStart + 4);
    // 长度本来就一致 = 没有做任何修正，必须返回 NO。
    // 之前这里返回 YES，调用方据此以为"修好了签名"并重置全局加载策略，
    // 导致旧 App 第一次启动被强行打回最严格的 dyld 校验 → 黑屏一次，
    // 下次失败自动换路后才正常。只有真的改了字节才该返回 YES。
    if (blobLength == (uint32_t)sigSize) return NO;
    // 实际签名比声明长 —— 这是真的截断，补长度只会让内核解析到文件外面去
    if (blobLength > (uint32_t)sigSize) return NO;

    NSMutableData *fixed = [data mutableCopy];
    uint8_t *p = (uint8_t *)fixed.mutableBytes + sigStart;
    uint32_t declared = (uint32_t)sigSize;
    p[4] = (uint8_t)(declared >> 24);
    p[5] = (uint8_t)(declared >> 16);
    p[6] = (uint8_t)(declared >> 8);
    p[7] = (uint8_t)declared;
    // 中间多出来的几字节是上一版签名留下的残骸，清零，别让内核看到杂数据
    memset(p + blobLength, 0, (size_t)(declared - blobLength));

    NSString *tmp = [execPath stringByAppendingFormat:@".slsig-%@", NSUUID.UUID.UUIDString];
    if (![fixed writeToFile:tmp atomically:YES]) return NO;
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:tmp error:nil];
    NSURL *resultURL = nil;
    NSError *replaceError = nil;
    BOOL ok = [[NSFileManager defaultManager] replaceItemAtURL:[NSURL fileURLWithPath:execPath]
                                                 withItemAtURL:[NSURL fileURLWithPath:tmp]
                                                  backupItemName:nil
                                                         options:NSFileManagerItemReplacementUsingNewMetadataOnly
                                                resultingItemURL:&resultURL
                                                           error:&replaceError];
    if (!ok) {
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        NSLog(@"[SL] 修正签名块长度失败：%@", replaceError.localizedDescription);
        return NO;
    }
    NSLog(@"[SL] 修正签名块长度：SuperBlob %u → LC 声明 %u（+%u 字节补零）", blobLength, declared, declared - blobLength);
    return YES;
}

+ (BOOL)executable:(NSString *)execPath embedsCertificate:(NSData *)der {
    if (execPath.length == 0 || der.length < 64) return NO;

    NSData *data = [NSData dataWithContentsOfFile:execPath options:NSDataReadingMappedIfSafe error:nil];
    if (data.length == 0) return NO;

    NSString *problem = nil;
    NSUInteger sliceOff = 0, sliceLen = 0;
    if (![self sl_findSlice:data offset:&sliceOff length:&sliceLen problem:&problem]) return NO;

    NSUInteger sigStart = 0, sigSize = 0;
    if (![self sl_locateCodeSignature:data slice:sliceOff sigStart:&sigStart sigSize:&sigSize problem:&problem]) {
        return NO;
    }
    if (!SLRangeOK(data.length, sigStart, sigSize)) return NO;

    // CMS 的 ContentInfo 是「把证书 DER 原样包进 OCTET STRING」，
    // 所以整体字节序列一定出现在签名区里，直接按字节搜索即可。
    const uint8_t *hay = (const uint8_t *)data.bytes + sigStart;
    NSUInteger hayLen = sigSize;
    const uint8_t *needle = (const uint8_t *)der.bytes;
    NSUInteger needleLen = der.length;
    if (needleLen > hayLen) return NO;

    for (NSUInteger i = 0; i + needleLen <= hayLen; i++) {
        if (hay[i] == needle[0] && memcmp(hay + i, needle, needleLen) == 0) return YES;
    }
    return NO;
}

+ (NSDictionary<NSString *, id> *)summaryOfExecutable:(NSString *)execPath {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"path"] = execPath;

    NSData *data = [NSData dataWithContentsOfFile:execPath options:NSDataReadingMappedIfSafe error:nil];
    if (data.length == 0) { out[@"error"] = @"无法读取"; return out; }

    NSString *problem = nil;
    NSUInteger sliceOff = 0, sliceLen = 0;
    if (![self sl_findSlice:data offset:&sliceOff length:&sliceLen problem:&problem]) {
        out[@"error"] = problem ?: @"未知错误";
        return out;
    }
    out[@"slice"] = @{ @"offset": @(sliceOff), @"length": @(sliceLen) };

    NSUInteger sigStart = 0, sigSize = 0;
    if (![self sl_locateCodeSignature:data slice:sliceOff sigStart:&sigStart sigSize:&sigSize problem:&problem]) {
        out[@"error"] = problem ?: @"未知错误";
        return out;
    }

    SLCodeDirectoryInfo info = {0};
    if (![self sl_readCodeDirectory:data sigStart:sigStart sigSize:sigSize info:&info problem:&problem]) {
        out[@"error"] = problem ?: @"未知错误";
        return out;
    }

    uint8_t cdhash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes + info.cdAbs, info.cdLength, cdhash);

    out[@"cdhash"] = SLHex(cdhash, 20);
    out[@"flags"] = [NSString stringWithFormat:@"0x%08x", info.flags];
    out[@"adhoc"] = @((info.flags & SL_CS_ADHOC) != 0);
    out[@"pages"] = @(info.nCodeSlots);
    out[@"codeLimit"] = @(info.codeLimit);
    out[@"cdVersion"] = [NSString stringWithFormat:@"0x%05x", info.version];
    out[@"execSegBase"] = @(info.execSegBase);
    out[@"execSegLimit"] = @(info.execSegLimit);
    out[@"execSegFlags"] = [NSString stringWithFormat:@"0x%llx", (unsigned long long)info.execSegFlags];
    out[@"hasMainBinary"] = @((info.execSegFlags & 0x1) != 0);
    out[@"signatureOffset"] = @(sigStart);
    out[@"signatureSize"] = @(sigSize);

    // 与 dyld 看到的一致：加载命令声明的长度 vs 签名块自身长度、是否落在文件内
    const uint8_t *raw = data.bytes;
    uint32_t blobLength = SLBig(raw + sigStart + 4);
    out[@"signatureBlobLength"] = @(blobLength);
    out[@"fileSize"] = @(data.length);
    out[@"datasizeOK"] = @(blobLength <= sigSize);
    out[@"inFile"] = @(SLRangeOK(data.length, sigStart, MAX((NSUInteger)blobLength, (NSUInteger)sigSize)));

    // CMS 证书链：没有它内核/amfid 一律判签名无效（ad-hoc 也算没有）
    uint32_t cmsBytes = 0;
    uint32_t count = SLBig(raw + sigStart + 8);
    for (uint32_t i = 0; i < count; i++) {
        NSUInteger entry = sigStart + 12 + (NSUInteger)i * 8;
        if (!SLRangeOK(data.length, entry, 8)) break;
        uint32_t type = SLBig(raw + entry);
        uint32_t off = SLBig(raw + entry + 4);
        if (type != 0x10000) continue;                    // CSSLOT_SIGNATURESLOT
        NSUInteger abs = sigStart + off;
        if (!SLRangeOK(data.length, abs, 8)) break;
        if (SLBig(raw + abs) == 0xfade0b01) cmsBytes = SLBig(raw + abs + 4);
        break;
    }
    out[@"cmsBytes"] = @(cmsBytes);

    NSString *ident = [self sl_stringAt:info.cdAbs + info.identOffset maxLength:info.cdLength - info.identOffset data:data];
    if (ident) out[@"identifier"] = ident;
    if (info.teamOffset > 0 && info.teamOffset < info.cdLength) {
        NSString *team = [self sl_stringAt:info.cdAbs + info.teamOffset maxLength:info.cdLength - info.teamOffset data:data];
        if (team) out[@"teamID"] = team;
    }
    return out;
}

+ (nullable NSDictionary<NSString *, id> *)entitlementsOfExecutable:(NSString *)execPath {
    NSData *data = [NSData dataWithContentsOfFile:execPath options:NSDataReadingMappedIfSafe error:nil];
    if (data.length == 0) return nil;

    NSString *problem = nil;
    NSUInteger sliceOff = 0, sliceLen = 0;
    if (![self sl_findSlice:data offset:&sliceOff length:&sliceLen problem:&problem]) return nil;

    NSUInteger sigStart = 0, sigSize = 0;
    if (![self sl_locateCodeSignature:data slice:sliceOff sigStart:&sigStart sigSize:&sigSize problem:&problem])
        return nil;

    const uint8_t *raw = data.bytes;
    uint32_t count = SLBig(raw + sigStart + 8);
    for (uint32_t i = 0; i < count; i++) {
        NSUInteger entry = sigStart + 12 + (NSUInteger)i * 8;
        if (!SLRangeOK(data.length, entry, 8)) break;
        uint32_t type = SLBig(raw + entry);
        uint32_t off = SLBig(raw + entry + 4);
        if (type != 5) continue;                        // CSSLOT_ENTITLEMENTS
        NSUInteger abs = sigStart + off;
        if (!SLRangeOK(data.length, abs, 8)) return nil;
        // CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xfade7171，后面直接跟一段 XML plist
        if (SLBig(raw + abs) != 0xfade7171) return nil;
        uint32_t len = SLBig(raw + abs + 4);
        if (len < 8 || !SLRangeOK(data.length, abs + 8, len - 8)) return nil;
        NSData *plist = [data subdataWithRange:NSMakeRange(abs + 8, len - 8)];
        id obj = [NSPropertyListSerialization propertyListWithData:plist
                                                           options:0
                                                            format:NULL
                                                             error:NULL];
        return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
    }
    return nil;
}

+ (BOOL)executableAllowsDebugger:(NSString *)execPath {
    NSDictionary *ents = [self entitlementsOfExecutable:execPath];
    return [ents[@"get-task-allow"] boolValue];
}

@end
