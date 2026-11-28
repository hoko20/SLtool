import SwiftUI

@main
struct SLtoolApp: App {
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .tint(SLTheme.accent)
                .preferredColorScheme(nil)
        }
    }
}