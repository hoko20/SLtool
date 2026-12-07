import SwiftUI

/// 应用图标占位：WQtool-main 同款确定性彩色渐变块 + 白色 app.fill。
///
/// 按需求不再解析真图标：签名环境下 iconPNG 解析失败时会返回灰色 gearshape
/// 占位 PNG，覆盖渐变底后反而变成一片灰色设置图标。统一用彩色块，颜色由
/// bundle ID 的 FNV-1a 哈希决定——同一个 App 每次颜色固定，不同 App 分散。
struct WQFilesAppIcon: View {
    let bundleID: String
    var size: CGFloat = 36

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(LinearGradient(colors: tileColors, startPoint: .top, endPoint: .bottom))
            Image(systemName: "app.fill")
                .font(.system(size: size * 0.40, weight: .medium))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }

    private var tileColors: [Color] {
        var hash: UInt64 = 1469598103934665603
        for byte in bundleID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hue = Double(hash % 360) / 360.0
        let hue2 = (hue + 0.07).truncatingRemainder(dividingBy: 1.0)
        return [
            Color(hue: hue, saturation: 0.52, brightness: 0.95),
            Color(hue: hue2, saturation: 0.66, brightness: 0.78)
        ]
    }
}
