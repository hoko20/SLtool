// Based on: https://blog.xpnsec.com/restoring-dyld-memory-loading
// https://github.com/xpn/DyldDeNeuralyzer/blob/main/DyldDeNeuralyzer/DyldPatch/dyldpatch.m

#define ASM(...) __asm__(#__VA_ARGS__)

// Signatures to search for
static const char mmapSig[] = {0xB0, 0x18, 0x80, 0xD2, 0x01, 0x10, 0x00, 0xD4};
static const char fcntlSig[] = {0x90, 0x0B, 0x80, 0xD2, 0x01, 0x10, 0x00, 0xD4};
static const char syscallSig[] = {0x01, 0x10, 0x00, 0xD4};
// 加 sl_ 前缀并改为 extern 声明：原名与 libidevice_ffi(Rust) 的全局符号冲突，
// 且 tentative definition 会让每个 include 的 .m 都生成一份，导致 35 duplicate symbols。
extern int (*sl_orig_dyld_fcntl)(int fildes, int cmd, void *param);
extern int (*sl_orig_dyld_mmap)(int fildes, int cmd, void *param);

extern void* __mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset);
extern int __fcntl(int fildes, int cmd, void* param);

void searchDyldFunctions(void);
char *searchDyldFunction(char *base, char *signature, int length);

/// 只安装「代码签名豁免」这一半：hook dyld 内部的 fcntl，
/// 让 F_ADDFILESIGS_RETURN / F_CHECK_LV 一律返回成功。
///
/// 与 init_bypassDyldLibValidation 的区别（也是能被 JITLess 复用的原因）：
///  - 不碰 mmap。hooked_mmap 需要把匿名页 mprotect 成可执行，没有 JIT 会直接失败；
///  - 不 assert。找不到 dyld 内部符号就安静跳过，绝不让宿主崩掉。
///
/// guest 的主程序是 SLtool 自己重签的，amfid 在容器进程里并不认识这份签名，
/// dyld 因此在 dlopen 阶段直接放弃。把这一步的结论改成「成功」后，
/// dyld 继续正常映射镜像，页哈希校验依旧生效（哈希本来就是对的）。
void sl_install_dyld_fcntl_bypass(void);

/// 当前进程的代码签名豁免是否装上了（用于日志/诊断）
bool sl_dyld_fcntl_bypass_active(void);
