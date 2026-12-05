#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// guest 启动日记：把「上一次 guest 启动到底走到哪一步、怎么死的」写进宿主的 Caches 目录。
///
/// 为什么需要它：guest 崩溃时进程是被直接杀掉的（SIGSEGV / SIGBUS / 内核 SIGKILL），
/// LiveContainerMain 不会返回，宿主没有任何机会写错误信息，用户看到的就是"闪退"。
/// 这里在进入 guest 之前先落一条记录，再用信号处理器/异常处理器补上死因；
/// 下次宿主起来时读回来，就能给出「在哪个阶段、被什么信号终止」而不是一片空白。
///
/// Begin 只做「读上次结果」：宿主每次冷启动都调用，不装信号处理器。
/// 只有真的要接管 guest 时才调用 slGuestJournalActivate，否则宿主自己崩了
/// 也会被写成「容器应用在 init 阶段崩溃」，把排查方向带偏。
void slGuestJournalBegin(NSString *hostHomeDirectory);

/// 真正进入 guest 前调用：截断日记、写 BEGIN / 镜像表、装信号与异常处理器。
void slGuestJournalActivate(NSString *hostHomeDirectory);

/// 上一次运行是否没走完（崩溃或被强杀）。宿主据此决定要不要自动跳回 APP 页。
BOOL slGuestJournalPreviousRunFailed(void);

/// 上一次运行的失败描述（含阶段、信号、调用栈地址）。成功/首次运行时为 nil。
NSString *_Nullable slGuestJournalPreviousFailureReport(void);

/// 连续失败次数已经达到上限，本次不要再进入 guest（否则就是无限闪退循环）。
BOOL slGuestJournalShouldBlockLaunch(void);

/// 本次该用哪条加载策略（0/1/2）。连续失败会自动换下一条，跑通过一次就停在那条。
int slGuestJournalLoadMode(void);

/// 用户主动「重新尝试」时把策略拨回 0。
void slGuestJournalResetLoadMode(void);

/// 标记当前阶段（在 LCBootstrap 里逐段调用）
void slGuestJournalMarkStage(const char *stage);

/// 给信号处理器设一个兜底落盘路径。
/// 原生 NSExtension 路径不会调用 slGuestJournalActivate，gJournalFD 始终是 -1，
/// 于是 slSignalHandler 里所有 write 都被跳过，最后 _exit(70) —— 既没有日志，
/// 也阻止了 iOS 生成 crash report，表现为「窗口开几秒白屏、分析数据里查无此项」。
/// 传入宿主 Caches 下的绝对路径（async-signal-safe，只存 C 字符串）。
void slGuestJournalSetCrashFallbackPath(const char *path);

/// journal 是否真的打开了（gJournalFD >= 0）。
/// 用来区分「appex 写不进去」和「宿主读错路径」这两种完全不同的失败。
BOOL slGuestJournalIsActive(void);

/// 写一条诊断信息行（前缀 "I "），不覆盖当前 stage、不影响失败判定。
/// 用于一次性记录 JITLess 相关开关：hookDlopen / 证书密码 / dyld mmap 解析结果。
void slGuestJournalWriteInfo(const char *text);

/// 宿主自己切到后台时调用（RootView scenePhase == .background）。
/// 用来区分「guest 真的启动失败」和「用户把宿主滑掉、guest 跟着被系统杀掉」：
/// 后者会在 journal 里停在 boot 阶段，看起来和 amfid 强杀一模一样。
void slHostSessionMarkBackgrounded(void);

/// guest 收到 didEnterBackground 时调用：这是「进程真的活着跑起来过」的强证据。
/// 内核 cs_invalid_page 在 guest 第一条指令就杀进程，绝不可能走到切后台。
/// 用户点启动后立刻划掉 APP 时，alive 心跳可能还没到点，靠这条把「主动离开」
/// 和「进去即死」区分开，避免误报启动失败。
void slGuestJournalMarkBackground(void);

/// guest 抛未捕获异常时调用（由 LCBootstrap 的 exceptionHandler 转发）。
/// 必须写 journal 文件：LC 原来只把 reason 写进 guest 域的 defaults，
/// SIGABRT 后信号处理器直接 _exit(70)，LiveContainerMain 不会返回，
/// 宿主那段读 defaults 的代码永远执行不到，用户只看得到一行 "SIGABRT"。
void slGuestJournalWriteException(NSException *exception);

/// guest 正常返回时调用（LiveContainerMain 返回了），认为是软失败，不计入崩溃循环
void slGuestJournalFinish(int resultCode);

/// 放弃本次进入 guest（没有用户意图 / 崩溃循环保护触发）。
/// 会把这次记为"正常结束"，避免下次启动又算一次失败，但保留本次要展示的报告。
void slGuestJournalAbort(void);

/// 清掉全部状态（用户主动清除错误时调用）
void slGuestJournalClear(void);

/// 用户已经看过这次失败（界面消费完错误）时调用：只清内存状态，**保留 journal 文件**。
/// 日记本身是下一次失败时唯一能说明「死在哪一步」的现场，删掉诊断就只剩一行结论；
/// 重复上报靠 Begin 里的 alreadyReported 标记抑制，不需要靠删文件。
void slGuestJournalAcknowledge(void);

NS_ASSUME_NONNULL_END
