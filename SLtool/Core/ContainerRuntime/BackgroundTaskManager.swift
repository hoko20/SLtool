import AVFoundation

/// 后台续签时播放 0 音量的循环音频，让 iOS 在后台不挂起当前进程。
///
/// SideStore 的做法是 `AVAudioEngine` + 循环 schedule `Silence.m4a`；
/// 这里改成循环 schedule 一段全 0 的 PCM buffer，省掉随包携带音频文件。
/// SLtool 的 Info.plist 已声明 `UIBackgroundModes = audio`，无需额外配置。
///
/// 覆盖安装自身时进程必须活着：installd 需要宿主在前台或持有 audio session，
/// 否则写到一半进程被挂起，安装失败。静音保活就是给这段窗口争取时间。
final class BackgroundTaskManager {
    static let shared = BackgroundTaskManager()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "SLtool.BackgroundTaskManager")
    private var running = false

    /// 开后台保活。重复调用无副作用。
    func start() {
        queue.sync {
            guard !running else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, options: [.mixWithOthers])
                try session.setActive(true)

                let format = engine.outputNode.outputFormat(forBus: 0)
                guard format.sampleRate > 0,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                                    frameCapacity: UInt32(format.sampleRate)) else {
                    return
                }
                // 1 秒全 0 样本，循环播放；音量为 0，用户完全听不到
                buffer.frameLength = UInt32(format.sampleRate)

                engine.mainMixerNode.outputVolume = 0.0
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                try engine.start()
                player.scheduleBuffer(buffer, at: nil, options: [.loops])
                player.play()
                running = true
            } catch {
                // 保活失败不能阻断续签：前台路径照常可用，只是失去后台窗口
                NSLog("[KeepAlive] 启动失败：\(error.localizedDescription)")
            }
        }
    }

    /// 关后台保活，重复调用无副作用。
    func stop() {
        queue.sync {
            guard running else { return }
            player.stop()
            engine.stop()
            running = false
            try? AVAudioSession.sharedInstance().setActive(false,
                                                            options: .notifyOthersOnDeactivation)
        }
    }
}
