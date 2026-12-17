import SwiftUI

@main
struct FuyeApp: App {
    @StateObject private var store = AppStore()

    init() {
        // 后台预热 Legado JVM（未链接 xcframework 时为空操作，不阻塞启动）。
        LegadoRuntime.shared.warmUp()
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
        }
    }
}
