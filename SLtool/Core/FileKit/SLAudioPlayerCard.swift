import SwiftUI
import AVFoundation

/// 共享的音频播放卡片：文件查看器与音频转换试听共用同一套 UI。
///
/// 微信语音（.aud / .amr / .slk / .silk）先经 SLVoiceConverter 解码成 WAV，
/// 其余格式直接交给 AVAudioPlayer。整段音频不会进内存，解码结果落磁盘缓存。
///
/// 注意：iOS 的 AVAudioPlayer 不支持 SILK 编解码，.aud 无法「直接播放」，
/// 必须转成 PCM/WAV。转换工具生成语音时已用现成 PCM 预热缓存，
/// 因此试听自己的产物是零解码、秒开；外部语音只解码一次并落缓存。
struct SLAudioPlayerCard: View {
    let url: URL
    /// 底部提示文案；文件查看器不需要重复文件名时传 nil。
    var hint: String? = "点按播放可循环试听，拖动进度条可定位。"

    @State private var status: Status = .preparing
    @State private var player: AVAudioPlayer?
    @State private var isPlaying = false
    @State private var progress: Double = 0
    @State private var ticker = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    private enum Status {
        case preparing, ready, failed(String)
    }

    private var duration: TimeInterval { player?.duration ?? 0 }

    var body: some View {
        // 卡片本身只负责内容高度；垂直定位交给调用方，避免在这里塞 maxHeight
        // 造成「上方一大片空白、卡片沉到中间」的错觉。
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(SLTheme.accent.opacity(0.10))
                Image(systemName: "waveform")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
            }
            .frame(width: 88, height: 88)

            switch status {
            case .preparing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在准备播放…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(height: 44)
            case .failed(let message):
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 20))
                        .foregroundStyle(SLTheme.warning)
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: 44)
            case .ready:
                if let player {
                    VStack(spacing: 10) {
                        HStack(spacing: 12) {
                            Button { toggle(player) } label: {
                                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(SLTheme.accent)
                            }
                            .buttonStyle(.plain)

                            Slider(value: Binding(
                                get: { progress },
                                set: { newValue in
                                    progress = newValue
                                    player.currentTime = newValue
                                }
                            ), in: 0...max(duration, 0.1))

                            Text("\(Self.timeText(progress)) / \(Self.timeText(duration))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(width: 78, alignment: .trailing)
                        }
                    }
                    .frame(minHeight: 44)

                    // 提示文案放到卡片内部、用 .infinity 撑满可用宽度，
                    // 避免文字只占中间一小段、两侧露出卡片背景像「残留阴影」。
                    if let hint {
                        Text(hint)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }
        }
        .padding(18)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .task(id: url) { await prepare() }
        .onReceive(ticker) { _ in
            guard let player, player.isPlaying else { return }
            progress = player.currentTime
        }
        .onDisappear {
            player?.stop()
            player = nil
        }
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func toggle(_ player: AVAudioPlayer) {
        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if progress >= duration - 0.1 {
                progress = 0
                player.currentTime = 0
            }
            player.numberOfLoops = -1
            player.play()
            isPlaying = true
        }
    }

    private func prepare() async {
        status = .preparing
        progress = 0
        isPlaying = false
        player?.stop()
        player = nil

        let playable: URL
        if SLVoiceConverter.isVoiceFile(url) {
            switch await SLVoiceConverter.convert(url) {
            case .success(let converted):
                playable = converted.wavURL
            case .failure(let error):
                await MainActor.run { status = .failed(error.localizedDescription) }
                return
            }
        } else {
            playable = url
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
            let p = try AVAudioPlayer(contentsOf: playable)
            p.prepareToPlay()
            await MainActor.run {
                player = p
                status = .ready
            }
        } catch {
            await MainActor.run {
                status = .failed("系统无法播放这个音频：\(error.localizedDescription)")
            }
        }
    }
}
