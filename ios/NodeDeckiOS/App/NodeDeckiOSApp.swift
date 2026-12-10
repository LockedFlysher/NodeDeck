import SwiftUI

@main
struct NodeDeckiOSApp: App {
    @StateObject private var store = AppStore()
    @ObservedObject private var i18n = LocalizationStore.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .preferredColorScheme(i18n.appearance.colorScheme)
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        store.handleSceneDidBecomeActive()
                    }
                }
                .onOpenURL { url in
                    store.handleIncomingDeepLink(url)
                }
        }
    }
}
