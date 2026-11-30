// Based on: https://blog.xpnsec.com/restoring-dyld-memory-loading
// https://github.com/xpn/DyldDeNeuralyzer/blob/main/DyldDeNeuralyzer/DyldPatch/dyldpatch.m

#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach/mach.h>
#include <sys/syscall.h>

#include "dyld_bypass_validation.h"
#include "litehook.h"
#include "utils.h"

static int (*orig_fcntl)(int fildes, int cmd, void *param) = 0;

static bool sl_fcntlBypassActive = false;

// 全工程唯一定义（头文件里是 extern 声明）
int (*sl_orig_dyld_fcntl)(int fildes, int cmd, void *param) = 0;
int (*sl_orig_dyld_mmap)(int fildes, int cmd, void *param) = 0;

// Originated from _kernelrpc_mach_vm_protect_trap
ASM(
.global _builtin_vm_protect \n
_builtin_vm_protect:     \n
    mov x16, #-0xe       \n
    svc #0x80            \n
    ret
);

static bool redirectFunction(char *name, void *patchAddr, void *target) {
    kern_return_t kr = litehook_hook_function(patchAddr, target);
    if (kr == KERN_SUCCESS) {
        NSLog(@"[DyldLVBypass] hook %s succeed!", name);
    } else {
        NSLog(@"[DyldLVBypass] hook %s failed: %d", name, kr);
    }
    return kr == KERN_SUCCESS;
}

static bool hasProtection(vm_address_t regionAddress, vm_prot_t requiredProtection) {
    vm_size_t regionSize = 0;
    natural_t depth = 0;
    vm_region_submap_short_info_data_64_t regionInfo;
    mach_msg_type_number_t infoCount = VM_REGION_SUBMAP_SHORT_INFO_COUNT_64;
    kern_return_t kr = vm_region_recurse_64(mach_task_self(), &regionAddress, &regionSize,
                                            &depth, (vm_region_recurse_info_t)&regionInfo,
                                            &infoCount);
    if (kr != KERN_SUCCESS || regionSize == 0 ||
        (regionInfo.protection & requiredProtection) != requiredProtection ||
        (regionInfo.max_protection & requiredProtection) != requiredProtection) {
        return false;
    }
    return true;
}

static void* hooked_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset) {
    void *map = __mmap(addr, len, prot, flags, fd, offset);
    if (fd && (prot & PROT_EXEC) && (map == MAP_FAILED || !hasProtection((vm_address_t)map, PROT_EXEC))) {
        map = __mmap(addr, len, PROT_READ | PROT_WRITE, flags | MAP_PRIVATE | MAP_ANON, 0, 0);
        void *memoryLoadedFile = __mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, offset);
        memcpy(map, memoryLoadedFile, len);
        munmap(memoryLoadedFile, len);
        mprotect(map, len, prot);
        assert(hasProtection((vm_address_t)map, PROT_EXEC));
    }
    return map;
}

static int hooked___fcntl(int fildes, int cmd, void *param) {
    if (cmd == F_ADDFILESIGS_RETURN) {
#if !(TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR)
        // attempt to attach code signature on iOS only as the binaries may have been signed
        // on macOS, attaching on unsigned binaries without CS_DEBUGGED will crash
        orig_fcntl(fildes, cmd, param);
#endif
        fsignatures_t *fsig = (fsignatures_t*)param;
        // called to check that cert covers file.. so we'll make it cover everything ;)
        fsig->fs_file_start = 0xFFFFFFFF;
        return 0;
    }

    // Signature sanity check by dyld
    else if (cmd == F_CHECK_LV) {
        //orig_fcntl(fildes, cmd, param);
        // Just say everything is fine
        return 0;
    }
    
    // If for another command or file, we pass through
    return orig_fcntl(fildes, cmd, param);
}

char *searchDyldFunction(char *base, char *signature, int length) {
    char *patchAddr = NULL;
    for(int i=0; i < 0x80000; i+=4) {
        if (base[i] == signature[0] && memcmp(base+i, signature, length) == 0) {
            patchAddr = base + i;
            break;
        }
    }
    return patchAddr;
}

void init_bypassDyldLibValidation(void) {
    static BOOL bypassed;
    if (bypassed) return;
    bypassed = YES;
    // supporting this on 26 requires other apps to use universal JIT script, sadly not the case now
    if (@available(iOS 19.0, *)) return;

    NSLog(@"[DyldLVBypass] init");
    
    // Modifying exec page during execution may cause SIGBUS, so ignore it now
    // Only comment this out if only one thread (main) is running
    //signal(SIGBUS, SIG_IGN);
    
    orig_fcntl = __fcntl;
    //redirectFunction("mmap", mmap, hooked_mmap);
    //redirectFunction("fcntl", fcntl, hooked_fcntl);

    searchDyldFunctions();

    assert(sl_orig_dyld_mmap);
    assert(sl_orig_dyld_fcntl);

    redirectFunction("dyld_fcntl", sl_orig_dyld_fcntl, hooked___fcntl);
    redirectFunction("dyld_mmap", sl_orig_dyld_mmap, hooked_mmap);
}

void searchDyldFunctions(void) {
    if(sl_orig_dyld_fcntl && sl_orig_dyld_mmap) return;
    
    // TODO: cache offset and litehook_find_dsc_symbol
    char *dyldBase = (char *)_alt_dyld_get_all_image_infos()->dyldImageLoadAddress;
    sl_orig_dyld_fcntl = (void *)searchDyldFunction(dyldBase, fcntlSig, sizeof(fcntlSig));
    sl_orig_dyld_mmap = (void *)searchDyldFunction(dyldBase, mmapSig, sizeof(mmapSig));
    
    // dopamine already hooked it, try to find its hook instead
    if(!sl_orig_dyld_fcntl) {
        char* fcntlAddr = 0;
        // search all syscalls and see if the the instruction before it is a branch instruction
        for(int i=0; i < 0x80000; i+=4) {
            if (dyldBase[i] == syscallSig[0] && memcmp(dyldBase+i, syscallSig, 4) == 0) {
                char* syscallAddr = dyldBase + i;
                uint32_t* prev = (uint32_t*)(syscallAddr - 4);
                if(*prev >> 26 == 0x5) {
                    fcntlAddr = (char*)prev;
                    break;
                }
            }
        }
        
        if(fcntlAddr) {
            uint32_t* inst = (uint32_t*)fcntlAddr;
            int32_t offset = ((int32_t)((*inst)<<6))>>4;
            NSLog(@"[DyldLVBypass] Dopamine hook offset = %x", offset);
            orig_fcntl = (void*)((char*)fcntlAddr + offset);
            sl_orig_dyld_fcntl = (void *)fcntlAddr;
        } else {
            NSLog(@"[DyldLVBypass] Dopamine hook not found");
        }
    }
}

#pragma mark - SLtool: 只装 fcntl 的签名豁免（JITLess 可用）

bool sl_dyld_fcntl_bypass_active(void) {
    return sl_fcntlBypassActive;
}

/// 见头文件说明。可以重复调用，只装一次。
/// 失败（dyld 结构变了、符号找不到）时返回，不 assert、不影响后续流程。
///
/// **iOS 26 及以上不装**，与 LiveContainer 原版一致：
/// 原版 `init_bypassDyldLibValidation()` 开头就是
///     if (@available(iOS 19.0, *)) return;   // 19.0 == iOS 26
/// 因为 26 上这套 universal JIT 脚本已经不成立。我们之前绕过了这个护栏，
/// 结果是「F_ADDFILESIGS_RETURN 假成功 + 原始 mmap」：
/// 内核没有登记这份 vnode 的签名，dyld 随后访问代码页时走 cs_invalid_page()
/// 直接 kill(SIGKILL)，用户态收不到任何信号 —— 这正是 dlopen/m1、m2 的现场。
/// 不装它，dlopen 至少会返回一条可读的 dlerror，问题才有得查。
void sl_install_dyld_fcntl_bypass(void) {
    if (@available(iOS 19.0, *)) {
        NSLog(@"[SLDyldBypass] iOS 26+ 不支持 dyld 签名豁免（与 LiveContainer 一致），跳过");
        return;
    }
    static void (^once)(void) = ^{
        searchDyldFunctions();
        if (!sl_orig_dyld_fcntl) {
            NSLog(@"[SLDyldBypass] dyld fcntl 未找到，跳过签名豁免");
            return;
        }
        if (!orig_fcntl) orig_fcntl = __fcntl;
        if (!orig_fcntl) return;
        if (redirectFunction("dyld_fcntl", sl_orig_dyld_fcntl, hooked___fcntl)) {
            sl_fcntlBypassActive = true;
            NSLog(@"[SLDyldBypass] 签名豁免已生效（fcntl @ %p）", sl_orig_dyld_fcntl);
        }
    };
    static dispatch_once_t token;
    dispatch_once(&token, once);
}
