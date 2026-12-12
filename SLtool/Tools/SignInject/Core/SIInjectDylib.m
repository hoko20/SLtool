#import "SIInjectDylib.h"

#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <mach/machine.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

/*
 * 从 zsign-1.1.3 的 ZArchO::InjectDylib (archo.cpp:666) 抽出的纯 C 实现，
 * 只保留"往 Mach-O 追加 LC_LOAD_DYLIB"这一件事，签名完全交给上层 Swift/CodeSignKit。
 *
 * 与 zsign 原实现的差别：
 *  - zsign 的 m_pBase 指向单个 slice；这里自己解析 fat/thin、32/64 位、大小端，
 *    对每个可执行 slice 分别注入。
 *  - 用绝对路径读写文件，不依赖 ZFile/ZLog 等 zsign 基础设施。
 */

static void si_seterr(char *err, int errLen, const char *msg) {
    if (err && errLen > 0) {
        strncpy(err, msg, (size_t)(errLen - 1));
        err[errLen - 1] = '\0';
    }
}

static uint32_t si_bo32(uint32_t v, int bigEndian) {
    if (!bigEndian) return v;
    return ((v & 0xFFu) << 24) | ((v & 0xFF00u) << 8) | ((v >> 8) & 0xFF00u) | ((v >> 24) & 0xFFu);
}

static uint16_t si_bo16(uint16_t v, int bigEndian) {
    if (!bigEndian) return v;
    return (uint16_t)((v << 8) | (v >> 8));
}

/// 对单个 slice 注入。base 指向 slice 起始，sliceLen 是该 slice 长度。
/// 返回 0 新增，1 已存在，负数失败。
static int si_inject_slice(uint8_t *base, uint64_t sliceLen,
                           const char *loadPath, int weak,
                           int bigEndian, int is64,
                           char *err, int errLen) {
    if (!base || sliceLen < 32) {
        si_seterr(err, errLen, "Mach-O slice 过小");
        return -1;
    }

    uint32_t magic = *(uint32_t *)base;
    int be = bigEndian;
    // magic 本身也要按字节序解读：MH_MAGIC=0xfeedface（小端存储），
    // 读到 0xcefaedfe 说明文件是大端。
    if (magic == MH_CIGAM || magic == MH_CIGAM_64) be = 1;
    else if (magic == MH_MAGIC || magic == MH_MAGIC_64) be = 0;
    else {
        si_seterr(err, errLen, "不是可识别的 Mach-O 切片");
        return -1;
    }

    uint32_t headerSize = is64 ? (uint32_t)sizeof(struct mach_header_64)
                               : (uint32_t)sizeof(struct mach_header);
    if (sliceLen < headerSize) {
        si_seterr(err, errLen, "Mach-O 头部不完整");
        return -1;
    }

    uint32_t ncmds = si_bo32(((struct mach_header *)base)->ncmds, be);
    uint32_t sizeofcmds = si_bo32(((struct mach_header *)base)->sizeofcmds, be);
    uint64_t cmdsEnd = (uint64_t)headerSize + sizeofcmds;
    if (cmdsEnd > sliceLen) {
        si_seterr(err, errLen, "Mach-O load commands 越界");
        return -1;
    }

    uint8_t *p = base + headerSize;
    uint32_t freeSpace = 0;

    for (uint32_t i = 0; i < ncmds; i++) {
        if ((uint64_t)(p - base) + sizeof(struct load_command) > cmdsEnd) {
            si_seterr(err, errLen, "Mach-O load commands 数量与长度不一致");
            return -1;
        }
        struct load_command *lc = (struct load_command *)p;
        uint32_t cmd = si_bo32(lc->cmd, be);
        uint32_t cmdsize = si_bo32(lc->cmdsize, be);
        if (cmdsize < (uint32_t)sizeof(struct load_command) ||
            (uint64_t)(p - base) + cmdsize > cmdsEnd) {
            si_seterr(err, errLen, "Mach-O load command 长度非法");
            return -1;
        }

        if (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB) {
            struct dylib_command *dlc = (struct dylib_command *)p;
            uint32_t nameOff = si_bo32(dlc->dylib.name.offset, be);
            if ((uint64_t)nameOff < cmdsize) {
                const char *name = (const char *)(p + nameOff);
                if (strcmp(name, loadPath) == 0) {
                    // 已注入：只在 weak/strong 需求变化时改 cmd，不新增。
                    uint32_t want = weak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB;
                    if (cmd != want) {
                        dlc->cmd = si_bo32(want, be);
                    }
                    return 1;
                }
            }
        }

        // 计算 __TEXT/__text 前的空闲空间：与 zsign 一致。
        if (cmd == (is64 ? LC_SEGMENT_64 : LC_SEGMENT)) {
            const char *segname;
            uint32_t nsects;
            uint8_t *sectBase;
            uint32_t sectSize;
            if (is64) {
                struct segment_command_64 *seg = (struct segment_command_64 *)p;
                segname = seg->segname;
                nsects = si_bo32(seg->nsects, be);
                sectBase = p + sizeof(struct segment_command_64);
                sectSize = (uint32_t)sizeof(struct section_64);
            } else {
                struct segment_command *seg = (struct segment_command *)p;
                segname = seg->segname;
                nsects = si_bo32(seg->nsects, be);
                sectBase = p + sizeof(struct segment_command);
                sectSize = (uint32_t)sizeof(struct section);
            }
            if (strncmp(segname, "__TEXT", 16) == 0) {
                for (uint32_t j = 0; j < nsects; j++) {
                    uint8_t *s = sectBase + (size_t)j * sectSize;
                    if ((uint64_t)(s - base) + sectSize > (uint64_t)(p - base) + cmdsize) break;
                    const char *sectname = is64 ? ((struct section_64 *)s)->sectname
                                                : ((struct section *)s)->sectname;
                    if (strncmp(sectname, "__text", 16) == 0) {
                        uint32_t off = is64 ? si_bo32(((struct section_64 *)s)->offset, be)
                                            : si_bo32(((struct section *)s)->offset, be);
                        if (off > cmdsEnd) freeSpace = off - (uint32_t)cmdsEnd;
                    }
                }
            }
        }

        p += cmdsize;
    }

    uint32_t nameLen = (uint32_t)strlen(loadPath);
    uint32_t pad = (8 - nameLen % 8) % 8;
    uint32_t cmdSize = (uint32_t)sizeof(struct dylib_command) + nameLen + pad;
    if (freeSpace > 0 && freeSpace < cmdSize) {
        si_seterr(err, errLen, "Load Commands 空闲区不足，无法注入（该二进制没有可用的 __text 前 padding）");
        return -2;
    }
    // freeSpace == 0 表示没找到 __text padding。zsign 后会整体重排，
    // 这里不做重排，直接拒绝，避免覆盖真实 section 数据。
    if (freeSpace == 0) {
        si_seterr(err, errLen, "找不到 Load Commands 空闲区（__text 前无 padding），无法静态注入");
        return -2;
    }

    struct dylib_command *dlc = (struct dylib_command *)p;
    memset(dlc, 0, cmdSize);
    dlc->cmd = si_bo32(weak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB, be);
    dlc->cmdsize = si_bo32(cmdSize, be);
    dlc->dylib.name.offset = si_bo32((uint32_t)sizeof(struct dylib_command), be);
    dlc->dylib.timestamp = si_bo32(2, be);
    // current_version / compatibility_version 保持 0，与 zsign 一致。
    memcpy((uint8_t *)dlc + sizeof(struct dylib_command), loadPath, nameLen);

    ((struct mach_header *)base)->ncmds = si_bo32(ncmds + 1, be);
    ((struct mach_header *)base)->sizeofcmds = si_bo32(sizeofcmds + cmdSize, be);
    return 0;
}

/// 列出单个 slice 已加载的 dylib。返回追加到 outBuf 的字节数，失败返回 -1。
static int si_list_slice(uint8_t *base, uint64_t sliceLen, int bigEndian,
                         int is64, char *outBuf, int outBufLen) {
    (void)is64;
    if (!base || sliceLen < 32 || !outBuf || outBufLen <= 0) return -1;
    uint32_t magic = *(uint32_t *)base;
    int be = bigEndian;
    if (magic == MH_CIGAM || magic == MH_CIGAM_64) be = 1;
    else if (magic == MH_MAGIC || magic == MH_MAGIC_64) be = 0;
    else return -1;

    uint32_t headerSize = (magic == MH_MAGIC_64 || magic == MH_CIGAM_64)
                            ? (uint32_t)sizeof(struct mach_header_64)
                            : (uint32_t)sizeof(struct mach_header);
    uint32_t ncmds = si_bo32(((struct mach_header *)base)->ncmds, be);
    uint32_t sizeofcmds = si_bo32(((struct mach_header *)base)->sizeofcmds, be);
    uint64_t cmdsEnd = (uint64_t)headerSize + sizeofcmds;
    if (cmdsEnd > sliceLen) return -1;

    size_t used = strlen(outBuf);
    uint8_t *p = base + headerSize;
    for (uint32_t i = 0; i < ncmds; i++) {
        if ((uint64_t)(p - base) + sizeof(struct load_command) > cmdsEnd) break;
        struct load_command *lc = (struct load_command *)p;
        uint32_t cmd = si_bo32(lc->cmd, be);
        uint32_t cmdsize = si_bo32(lc->cmdsize, be);
        if (cmdsize < (uint32_t)sizeof(struct load_command) ||
            (uint64_t)(p - base) + cmdsize > cmdsEnd) break;
        if (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_ID_DYLIB ||
            cmd == LC_LOAD_UPWARD_DYLIB || cmd == LC_REEXPORT_DYLIB) {
            struct dylib_command *dlc = (struct dylib_command *)p;
            uint32_t nameOff = si_bo32(dlc->dylib.name.offset, be);
            if (nameOff < cmdsize) {
                const char *name = (const char *)(p + nameOff);
                size_t nlen = strnlen(name, cmdsize - nameOff);
                if (used + nlen + 2 < (size_t)outBufLen) {
                    memcpy(outBuf + used, name, nlen);
                    used += nlen;
                    outBuf[used++] = '\n';
                    outBuf[used] = '\0';
                }
            }
        }
        p += cmdsize;
    }
    return (int)used;
}

#pragma mark - 文件级入口

static uint8_t *si_read_file(const char *path, uint64_t *outLen) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long n = ftell(f);
    if (n <= 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }
    uint8_t *buf = (uint8_t *)malloc((size_t)n);
    if (!buf) { fclose(f); return NULL; }
    if (fread(buf, 1, (size_t)n, f) != (size_t)n) { free(buf); fclose(f); return NULL; }
    fclose(f);
    *outLen = (uint64_t)n;
    return buf;
}

static int si_write_file(const char *path, const uint8_t *buf, uint64_t len) {
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    size_t wrote = fwrite(buf, 1, (size_t)len, f);
    if (fclose(f) != 0 || wrote != (size_t)len) return -1;
    return 0;
}

int si_inject_dylib(const char *path, const char *loadPath, int weak, char *err, int errLen) {
    si_seterr(err, errLen, "");
    if (!path || !loadPath || loadPath[0] == '\0') {
        si_seterr(err, errLen, "注入参数不完整");
        return -1;
    }

    uint64_t fileLen = 0;
    uint8_t *buf = si_read_file(path, &fileLen);
    if (!buf) {
        si_seterr(err, errLen, "无法读取目标文件");
        return -1;
    }
    if (fileLen < 4) {
        free(buf);
        si_seterr(err, errLen, "目标文件过小");
        return -1;
    }

    uint32_t magic = *(uint32_t *)buf;
    int changedAny = 0;
    int rc = 0;

    if (magic == FAT_MAGIC || magic == FAT_CIGAM || magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64) {
        int be = (magic == FAT_CIGAM || magic == FAT_CIGAM_64);
        int is64Fat = (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64);
        uint32_t nfat = si_bo32(((struct fat_header *)buf)->nfat_arch, be);
        size_t archSize = is64Fat ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (sizeof(struct fat_header) + (size_t)nfat * archSize > fileLen) {
            free(buf);
            si_seterr(err, errLen, "FAT 头部越界");
            return -1;
        }
        for (uint32_t i = 0; i < nfat; i++) {
            uint8_t *a = buf + sizeof(struct fat_header) + (size_t)i * archSize;
            uint32_t off, size;
            cpu_type_t cputype;
            if (is64Fat) {
                struct fat_arch_64 *fa = (struct fat_arch_64 *)a;
                cputype = (cpu_type_t)si_bo32((uint32_t)fa->cputype, be);
                off = si_bo32(fa->offset, be);
                uint64_t sz64 = 0;
                memcpy(&sz64, &fa->size, sizeof(sz64));
                if (be) sz64 = ((sz64 & 0xFFull) << 56) | ((sz64 & 0xFF00ull) << 40) |
                              ((sz64 & 0xFF0000ull) << 24) | ((sz64 & 0xFF000000ull) << 8) |
                              ((sz64 >> 8) & 0xFF000000ull) | ((sz64 >> 24) & 0xFF0000ull) |
                              ((sz64 >> 40) & 0xFF00ull) | ((sz64 >> 56) & 0xFFull);
                size = (uint32_t)sz64;
            } else {
                struct fat_arch *fa = (struct fat_arch *)a;
                cputype = (cpu_type_t)si_bo32((uint32_t)fa->cputype, be);
                off = si_bo32(fa->offset, be);
                size = si_bo32(fa->size, be);
            }
            if ((uint64_t)off + size > fileLen || size < 32) continue;
            // CPU_TYPE_ARM64 = 0x0100000C；只注入可执行切片（arm64/arm64e/x86_64），跳过 armv7 等 32 位切片也能工作，
            // 但为兼容性对所有切片都尝试，失败(空间不足)的切片不影响其它切片。
            (void)cputype;
            uint32_t m = *(uint32_t *)(buf + off);
            int slice64 = (m == MH_MAGIC_64 || m == MH_CIGAM_64);
            int r = si_inject_slice(buf + off, size, loadPath, weak, be, slice64, err, errLen);
            if (r < 0) {
                // 单个切片失败（例如该切片没有 padding）：记下但不整体失败，
                // 只要至少有一个切片成功即可。
                continue;
            }
            if (r == 0) changedAny = 1;
        }
        if (!changedAny) {
            free(buf);
            if (err[0] == '\0') si_seterr(err, errLen, "所有切片均已注入或都无可用空间");
            return -3;
        }
    } else if (magic == MH_MAGIC || magic == MH_CIGAM || magic == MH_MAGIC_64 || magic == MH_CIGAM_64) {
        int slice64 = (magic == MH_MAGIC_64 || magic == MH_CIGAM_64);
        rc = si_inject_slice(buf, fileLen, loadPath, weak, 0, slice64, err, errLen);
        if (rc < 0) { free(buf); return rc; }
        changedAny = (rc == 0) ? 1 : 0;
    } else {
        free(buf);
        si_seterr(err, errLen, "不是 Mach-O 可执行文件（magic 不匹配）");
        return -1;
    }

    if (changedAny && si_write_file(path, buf, fileLen) != 0) {
        free(buf);
        si_seterr(err, errLen, "写回文件失败");
        return -1;
    }
    free(buf);
    return changedAny ? 0 : 1;
}

int si_list_dylibs(const char *path, char *outBuf, int outBufLen) {
    if (!outBuf || outBufLen <= 0) return -1;
    outBuf[0] = '\0';
    if (!path) return -1;

    uint64_t fileLen = 0;
    uint8_t *buf = si_read_file(path, &fileLen);
    if (!buf) return -1;
    if (fileLen < 4) { free(buf); return -1; }

    uint32_t magic = *(uint32_t *)buf;
    if (magic == FAT_MAGIC || magic == FAT_CIGAM || magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64) {
        int be = (magic == FAT_CIGAM || magic == FAT_CIGAM_64);
        int is64Fat = (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64);
        uint32_t nfat = si_bo32(((struct fat_header *)buf)->nfat_arch, be);
        size_t archSize = is64Fat ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (sizeof(struct fat_header) + (size_t)nfat * archSize > fileLen) { free(buf); return -1; }
        for (uint32_t i = 0; i < nfat; i++) {
            uint8_t *a = buf + sizeof(struct fat_header) + (size_t)i * archSize;
            uint32_t off, size;
            if (is64Fat) {
                struct fat_arch_64 *fa = (struct fat_arch_64 *)a;
                off = si_bo32(fa->offset, be);
                uint64_t sz64 = 0;
                memcpy(&sz64, &fa->size, sizeof(sz64));
                size = (uint32_t)sz64;
            } else {
                struct fat_arch *fa = (struct fat_arch *)a;
                off = si_bo32(fa->offset, be);
                size = si_bo32(fa->size, be);
            }
            if ((uint64_t)off + size > fileLen || size < 32) continue;
            uint32_t m = *(uint32_t *)(buf + off);
            si_list_slice(buf + off, size, 0, m == MH_MAGIC_64 || m == MH_CIGAM_64, outBuf, outBufLen);
            if (strlen(outBuf) > 0) break; // 列出第一个有效切片即可，避免重复。
        }
    } else {
        si_list_slice(buf, fileLen, 0, magic == MH_MAGIC_64 || magic == MH_CIGAM_64, outBuf, outBufLen);
    }
    free(buf);
    return 0;
}
