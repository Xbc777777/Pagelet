import SwiftUI

@main
struct FuyeApp: App {
    @StateObject private var store = AppStore()

    init() {
        // 后台预热 Legado JVM（未链接 xcframework 时为空操作，不阻塞启动）。
        LegadoRuntime.shared.warmUp()
        // startBrowserAwait/startBrowser 全局呈现器：登录/设置中心
        // 等书源页面靠它弹出并等待用户确认，缺了直接报未确认。
        SourceBrowserPresenter.install()
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
        }
    }
}
