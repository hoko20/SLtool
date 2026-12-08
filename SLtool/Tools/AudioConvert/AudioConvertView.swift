import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

/// 音频转换：把微信语音（.aud / .amr，SILK v3）转换成可播放的 WAV。
///
/// 底层复用 Core/AudioCodec 的 SILK 解码器与 SLVoiceConverter，
/// 转换在后台进行、结果落磁盘缓存，避免重复解码和内存堆积。
/// 转换出的 WAV 可以试听、分享导出。
struct AudioConvertView: View {
    @State private var results: [ConvertEntry] = []
    @State private var showImporter = false
    @State private var busy = false
    @State private var notice: String?
    @State private var showShare = false
    @State private var shareItems: [URL] = []
    @State private var playing: ConvertEntry?

    private struct ConvertEntry: Identifiable {
        let id = UUID()
        let sourceName: String
        let wavURL: URL
        let durationText: String
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                introCard

                Button {
                    showImporter = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 16, weight: .semibold))
                        Text("选择语音文件")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(SLTheme.accent)
                    .padding(16)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                if busy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在转换语音…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }

                if let notice {
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !results.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("转换结果 \(results.count)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)

                        LazyVStack(spacing: 10) {
                            ForEach(results) { entry in
                                resultRow(entry)
                            }
                        }

                        Button {
                            shareAll()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "square.and.arrow.up")
                                Text("分享全部 WAV")
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(SLTheme.accent.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 40)
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle("音频转换")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): convert(urls)
            case .failure: notice = "没有选择文件"
            }
        }
        .sheet(isPresented: $showShare, onDismiss: {
            SLShareExport.clean(shareItems)
            shareItems = []
        }) {
            SLShareSheet(items: shareItems)
        }
        .sheet(item: $playing) { entry in
            NavigationStack {
                AudioConvertPlayer(wavURL: entry.wavURL, title: entry.sourceName)
            }
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                Text("微信语音转 WAV")
                    .font(.system(size: 15, weight: .semibold))
            }
            Text("选择 .aud / .amr 语音文件，内置 SILK v3 解码器会把它转换成标准 WAV，之后可试听与分享。转换在后台进行，结果缓存复用。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("注：真 AMR-NB 编码 iOS 无法直接解码，会在转换时给出提示；微信常见的 SILK 语音（.aud）可正常转换。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func resultRow(_ entry: ConvertEntry) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SLTheme.accent.opacity(0.12))
                Image(systemName: "waveform")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.sourceName)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Text("WAV · \(entry.durationText)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            Button {
                playing = entry
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(SLTheme.accent)
            }
            .buttonStyle(.plain)

            Button {
                let exported = SLShareExport.prepare([entry.wavURL])
                shareItems = exported
                showShare = !exported.isEmpty
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func convert(_ urls: [URL]) {
        let voices = urls.filter { SLVoiceConverter.isVoiceFile($0) }
        if voices.isEmpty {
            notice = "请选择 .aud / .amr / .slk 语音文件"
            return
        }
        busy = true
        notice = nil
        Task {
            var added: [ConvertEntry] = []
            var errors: [String] = []
            for url in voices {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let result = await SLVoiceConverter.convert(url)
                switch result {
                case .success(let converted):
                    // WAV 头 44 字节，16-bit 单声道 24kHz → 48000 字节/秒。
                    let fileBytes = (try? converted.wavURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let pcmBytes = max(0, fileBytes - 44)
                    let dur = String(format: "%.1f 秒", Double(pcmBytes) / 48000.0)
                    added.append(ConvertEntry(sourceName: url.lastPathComponent,
                                              wavURL: converted.wavURL,
                                              durationText: dur))
                case .failure(let error):
                    errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            await MainActor.run {
                results.append(contentsOf: added)
                busy = false
                if !errors.isEmpty { notice = errors.joined(separator: "\n") }
            }
        }
    }

    private func shareAll() {
        let exported = SLShareExport.prepare(results.map { $0.wavURL })
        shareItems = exported
        showShare = !exported.isEmpty
    }
}

/// 音频转换结果试听页。
private struct AudioConvertPlayer: View {
    let wavURL: URL
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        VStack(spacing: 24) {
            if let player {
                VideoPlayer(player: player)
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                ProgressView()
            }
            Image(systemName: "waveform")
                .font(.system(size: 44))
                .foregroundStyle(SLTheme.accent)
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
        }
        .padding(20)
        .navigationTitle("试听")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { dismiss() }
            }
        }
        .task {
            player = AVPlayer(url: wavURL)
        }
        .onDisappear { player?.pause() }
    }
}
