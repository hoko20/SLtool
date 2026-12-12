import SwiftUI

/// 商店页的导航路由。统一用 NavigationPath 驱动，避免 NavigationLink 与 path 混用。
enum StoreRoute: Hashable {
    case search(String)
    case downloads
    case delisted
    case decryptArtifacts
    case installedApps
    case purchased
    case chart(SLStoreChart, String, SLStorePlatform) // 榜单、地区、平台
    case detail(SLStoreApp)
}
