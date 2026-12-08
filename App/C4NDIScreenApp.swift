import SwiftUI

@main
struct C4NDIScreenApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear { LocalNetworkPermission.shared.trigger() }
        }
    }
}
