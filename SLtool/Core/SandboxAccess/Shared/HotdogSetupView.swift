import SwiftUI

/// hotd0g 本地设置：Siri Shortcuts 服务状态 + FileProvider carrier。
///
/// sandbox token 由 Siri Shortcuts 的 XPC 服务签发。iOS 18 / 27 需要一个
/// 真实的 FileProvider bookmark 作为载体，用户只需在「文件」App 里选一个
/// 「我的 iPhone」下的任意文件夹；选一次保存在本机，之后自动复用。
struct HotdogSetupView: View {
    @State private var available = false
    @State private var status = "检查中…"
    @State private var hasCarrier = false
    @State private var probing = false
    @State private var probeResult: String?
    @State private var showPicker = false
    @State private var toast: String?
    @State private var didLoad = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    Circle()
                        .fill(available ? SLTheme.success : SLTheme.danger)
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(available ? "服务可用" : "服务不可用")
                            .font(.system(size: 14, weight: .medium))
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)

                Button {
                    probe()
                } label: {
                    HStack {
                        Label("重新探测服务", systemImage: "waveform.path.ecg")
                        Spacer()
                        if probing { ProgressView().scaleEffect(0.8) }
                    }
                }
                .disabled(probing)
            } header: {
                Text("Siri Shortcuts 服务")
            } footer: {
                Text("探测最多数秒。若显示被拒绝或无应答，重启设备即可恢复。")
                    .font(.system(size: 11))
            }

            if let probeResult {
                Section("上次探测") {
                    Text(probeResult)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                HStack {
                    Label("Carrier", systemImage: "folder.badge.person.crop")
                    Spacer()
                    Text(hasCarrier ? "已设置" : "未设置")
                        .font(.system(size: 12))
                        .foregroundStyle(hasCarrier ? SLTheme.success : SLTheme.warning)
                }
                Button {
                    showPicker = true
                } label: {
                    Label("从「文件」App 选择文件夹", systemImage: "folder.badge.plus")
                }
                Button(role: .destructive) {
                    SandboxAccessService.resetHotdog()
                    refresh()
                    withAnimation { toast = "已重置 carrier 与连接缓存" }
                } label: {
                    Label("重置 carrier 与缓存", systemImage: "arrow.counterclockwise")
                }
            } header: {
                Text("FileProvider carrier")
            } footer: {
                Text("iOS 18 / 27 必填；iOS 15–17 不需要。选「我的 iPhone」下任意文件夹即可，无需 iCloud。选中的文件夹不会被读取，只保存书签前缀。")
                    .font(.system(size: 11))
            }

            Section("说明") {
                Label("hotd0g 不需要 App Group 或特殊签名权限，免费 Apple ID 签名即可跨 App 读写容器。",
                      systemImage: "checkmark.shield")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Label("服务卡死时 Siri Shortcuts 会拒绝所有请求，此时重启设备是唯一的恢复方式。",
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("hotd0g 本地设置")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !didLoad else { return }
            didLoad = true
            refresh()
        }
        .sheet(isPresented: $showPicker) {
            DocumentPicker(types: [.folder], asCopy: false) { url in
                showPicker = false
                // wq_hotdog_set_carrier_url 内部会 start/stop security scope 并生成
                // bookmark，这里不再重复 access，避免权限状态互相干扰。
                let saved = SandboxAccessService.setHotdogCarrier(url: url)
                refresh()
                withAnimation { toast = saved ? "Carrier 已保存" : "该文件夹不能作为 carrier，请换一个" }
            }
            .ignoresSafeArea()
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(SLTheme.card)
                    .clipShape(Capsule())
                    .shadow(radius: 4)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                            withAnimation { self.toast = nil }
                        }
                    }
            }
        }
    }

    /// 轻量刷新：可用性与 carrier 都是本地判断，不阻塞。
    private func refresh() {
        available = SandboxAccessService.hotdogAvailable
        status = SandboxAccessService.hotdogStatus
        hasCarrier = SandboxAccessService.hotdogHasCarrier
    }

    /// 完整探测放后台线程，避免阻塞主线程。
    private func probe() {
        probing = true
        Task.detached(priority: .userInitiated) {
            let result = SandboxAccessService.probeHotdogService()
            let text: String
            switch result.state {
            case 0: text = String(format: "服务应答（%.1f 秒）", result.seconds)
            case 1: text = "服务未运行（4097）：重启设备后恢复"
            case 2: text = "服务无应答：可能卡死，重启设备"
            case 3: text = "服务拒绝（EPERM）：重启设备后恢复"
            default: text = result.detail ?? "未知状态"
            }
            await MainActor.run {
                self.probeResult = text
                self.probing = false
                self.refresh()
            }
        }
    }
}
