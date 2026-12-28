import SwiftUI
import LinkMeKit

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
        LinkMe.shared.handle(userActivity: userActivity)
    }
    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey : Any] = [:]) -> Bool {
        LinkMe.shared.handle(url: url)
    }
}

@main
struct ExampleAppApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()
    @State private var unsubscribe: (() -> Void)?
    
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appState)
                .onAppear {
                    initializeLinkMe()
                }
        }
    }
    
    private func initializeLinkMe() {
        guard unsubscribe == nil else { return }
        let env = ProcessInfo.processInfo.environment
        guard let baseUrl = URL(string: env["LINKME_BASE_URL"] ?? "https://li-nk.me"),
              let appId = env["LINKME_APP_ID"], !appId.isEmpty else { return }
        unsubscribe = LinkMe.shared.addListener { payload in
            DispatchQueue.main.async {
                appState.lastPayload = payload
                if let path = payload.path { appState.navigateToPath(path) }
            }
        }
        LinkMe.shared.configure(config: .init(
            baseUrl: baseUrl,
            appId: appId,
            appKey: env["LINKME_APP_KEY"],
            sendDeviceInfo: false,
            includeVendorId: false
        ))
    }
}
