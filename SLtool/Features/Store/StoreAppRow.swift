import SwiftUI

/// 商店应用列表行：异步图标 + 名称/开发者/版本 + 价格。图标懒加载并写入 storeIcons 缓存。
struct StoreAppRow: View {
    let app: SLStoreApp
    @State private var image: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(SLTheme.accent.opacity(0.10))
                        Image(systemName: "app.fill").foregroundStyle(SLTheme.accent.opacity(0.6))
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .task {
                guard image == nil, let url = app.iconURL else { return }
                let loaded = await SLStoreIconCache.load(appID: app.id, from: url)
                if let loaded { image = loaded }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(app.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if !app.category.isEmpty { Text(app.category) }
                    if !app.version.isEmpty { Text("· \(app.version)") }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 3) {
                Text(app.priceLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(app.isFree ? SLTheme.success : SLTheme.accent)
                if !app.sizeText.isEmpty {
                    Text(app.sizeText).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
