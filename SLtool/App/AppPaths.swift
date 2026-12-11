import Foundation

/// 应用私有目录。所有数据都放在 App 沙盒内，不依赖 App Group。
enum AppPaths {
    private static let rootName = "SLtool"

    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(rootName, isDirectory: true)
    }

    /// 缓存的 IPA，用于刷新时重签
    static var ipaCache: URL { support.appendingPathComponent("IPAs", isDirectory: true) }

    /// 刷新时复用的已解包目录
    static var staging: URL { support.appendingPathComponent("Staging", isDirectory: true) }

    // MARK: - 商店（应用获取链）缓存
    //
    // 按「能不能删、删了会怎样」分三类，绝不混在一起：
    //   · 账号凭据放钥匙串（StoreAccountStore），不是文件夹，删了要重新登录；
    //   · 下载下来的持久内容放 support/Store，可手动清理，删了会重新拉取但不丢账号；
    //   · 下载中/解密中的中间产物放 tmp/StoreWork，冷启动自动清，进程被杀不留垃圾。
    // 这样缓存页可以按目录逐项列出大小与清理后果，用户心里有数。

    /// 商店数据的持久根目录（Application Support/SLtool/Store）
    static var store: URL { support.appendingPathComponent("Store", isDirectory: true) }

    /// 商店下载下来的 IPA（历史版本 / 已购 / TestFlight）
    static var storeIPAs: URL { store.appendingPathComponent("IPAs", isDirectory: true) }

    /// 商店元数据：版本列表、应用详情、价格等，删了会重新拉取
    static var storeMetadata: URL { store.appendingPathComponent("Metadata", isDirectory: true) }

    /// 应用图标缓存
    static var storeIcons: URL { store.appendingPathComponent("Icons", isDirectory: true) }

    /// 已购项目清单快照
    static var storeOwned: URL { store.appendingPathComponent("Owned", isDirectory: true) }

    /// TestFlight 缓存
    static var storeTestFlight: URL { store.appendingPathComponent("TestFlight", isDirectory: true) }

    /// FairPlay 解密记录与结果
    static var storeDecrypt: URL { store.appendingPathComponent("Decrypt", isDirectory: true) }

    /// 商店的临时工作目录（下载中 / 解密中），跟随 work 的冷启动清理策略
    static var storeWork: URL { work.appendingPathComponent("StoreWork", isDirectory: true) }

    /// 本地 Anisette（ODA）所需的 ADI 原生库目录。
    ///
    /// 这两个 .so 不在 IPA 里，由用户从外部导入（文件选择器 / Documents 拖入），
    /// 放在 Application Support 下跟其它重要数据一起，随 App 走、不进 iCloud 备份。
    /// AnisetteKit 用 Unicorn 把它们当数据解释执行，因此不需要可执行权限 / 签名 / 公证。
    static var anisetteLocalLibs: URL { support.appendingPathComponent("AnisetteLocal", isDirectory: true) }

    /// 本地 Anisette 的 provisioning 状态（ADI blob 的落盘目录，AnisetteKit 自己读写）。
    static var anisetteLocalProvisioning: URL { anisetteLocalLibs.appendingPathComponent("provisioning", isDirectory: true) }

    /// 用户可见的导入落点（文件共享只暴露 Documents）。用户把 .so 拖到这里，
    /// App 在设置页点「从导入目录载入」即可搬到 anisetteLocalLibs。
    static var anisetteImport: URL { documents.appendingPathComponent("SLtool-Anisette", isDirectory: true) }

    /// 容器应用库（已解包的应用）
    ///
    /// 必须放在 Documents 下 —— 这是能不能跑起来的硬约束，不是审美问题：
    /// iOS 只允许从 Documents 这类用户数据目录 mmap 可执行页；放在 Application Support 里，
    /// dyld 映射 guest 的 __TEXT 会被沙盒拒绝，LiveContainer 的 `jitless_hook_mmap`
    /// 正是靠「把文件临时 rename 到 $HOME/Documents/.fdN.dylib 再 mmap」才绕过这一点的。
    /// 那个 rename 是拿文件本体在赌：进程在 rename 与 rename back 之间被杀，
    /// guest 的主程序就留在了 Documents 里、原路径变空，下一次启动直接「找不到主程序」。
    /// 把应用直接放进 Documents，映射路径天生合法，不必再赌。
    ///
    /// 注意目录名不能叫 Applications：下面 prepareGuest 会在 ~/Documents/Applications/<bundleID>
    /// 建一条指向应用目录的符号链接，若应用本身也在 Applications/<bundleID>，链接会指向自己。
    static var container: URL { documents.appendingPathComponent("Apps", isDirectory: true) }

    /// 0.6.46 及更早版本的容器位置（Application Support/SLtool/Container）
    private static var legacyContainer: URL {
        support.appendingPathComponent("Container", isDirectory: true)
    }

    /// 解包、重签过程中的临时目录
    static var work: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(rootName, isDirectory: true)
    }

    /// 系统缓存目录（网络/图片等）
    static var caches: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// 交给 minimuxer 的 docs 路径（DDI 镜像会下载到这里）
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    @discardableResult
    static func prepare() -> Bool {
        migrateContainerIfNeeded()
        var ok = true
        for url in [support, ipaCache, container, staging, work, anisetteLocalLibs, anisetteImport,
                    store, storeIPAs, storeMetadata, storeIcons, storeOwned, storeTestFlight,
                    storeDecrypt, storeWork] {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                ok = false
            }
        }
        return ok
    }

    /// 把老位置（Application Support/SLtool/Container）的容器搬到 Documents/Apps。
    ///
    /// 只搬一次，逐个子项处理：某个应用搬失败就留在旧位置，绝不删 ——
    /// 用户在容器里存的是登录态和聊天记录，宁可多占一份空间也不能让它消失。
    static func migrateContainerIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyContainer.path) else { return }
        do {
            try fm.createDirectory(at: container, withIntermediateDirectories: true)
        } catch {
            return
        }

        let children = (try? fm.contentsOfDirectory(at: legacyContainer,
                                                    includingPropertiesForKeys: nil)) ?? []
        var moved = 0
        for child in children {
            let target = container.appendingPathComponent(child.lastPathComponent, isDirectory: true)
            // 新位置已有同名（之前搬过一半）：以新位置为准，旧的不动
            guard !fm.fileExists(atPath: target.path) else { continue }
            do {
                try fm.moveItem(at: child, to: target)
                moved += 1
            } catch {
                // 跨卷 / 权限问题退化成复制，只有失败时才付这份拷贝代价
                if (try? fm.copyItem(at: child, to: target)) != nil {
                    try? fm.removeItem(at: child)
                    moved += 1
                } else {
                    LogStore.shared.warn("容器迁移失败：\(child.lastPathComponent)（保留在旧位置）")
                }
            }
        }

        // 只剩空壳才删旧目录；还有内容说明没搬完，留着下次再试
        if let left = try? fm.contentsOfDirectory(atPath: legacyContainer.path), left.isEmpty {
            try? fm.removeItem(at: legacyContainer)
        }
        if moved > 0 {
            LogStore.shared.info("容器已迁到 Documents/Apps（\(moved) 个应用）")
        }
    }

    /// 临时工作目录只该存在「当前正在做的事」。
    ///
    /// 体积失控有两个来源：
    ///   1. 应用数据导出的 zip 会一直留在 work 里等着分享，用户不点分享就永远不删；
    ///   2. 解包/备份/重签的 `defer removeItem` 在进程被强杀时不会执行，留下 UUID 目录。
    /// 所以冷启动时清掉超过 1 小时的残留，并且导出 zip 只保留最近 2 份。
    static func cleanStaleWork() {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: work,
                                                         includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        var removed = 0
        var freed: Int64 = 0
        for url in children {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            guard modified < cutoff else { continue }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            let size = values?.isDirectory == true
                ? sizeOfDirectory(url)
                : Int64(values?.fileSize ?? 0)
            if (try? fm.removeItem(at: url)) != nil {
                removed += 1
                freed += size
            }
        }
        if removed > 0 {
            LogStore.shared.info("已清理 \(removed) 项过期临时文件，释放 \(freed / 1024 / 1024) MB")
        }
    }

    /// 应用数据导出 zip 最多保留最近 keep 份（按修改时间）。
    static func pruneDataExports(keep: Int = 2) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: work,
                                                         includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let zips = children.filter {
            $0.pathExtension.lowercased() == "zip" && $0.lastPathComponent.contains("-data-")
        }
        guard zips.count > keep else { return }
        let sorted = zips.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for stale in sorted.dropFirst(keep) {
            try? fm.removeItem(at: stale)
        }
    }

    static func sizeOfDirectory(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url,
                                                              includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}