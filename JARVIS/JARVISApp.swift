import SwiftUI
import MWDATCore

@main
struct JARVISApp: App {
    @State private var glasses = GlassesModel()
    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView().tabItem { Label("Inbox", systemImage: "tray") }
                GlassesView(model: glasses).tabItem { Label("Glasses", systemImage: "eyeglasses") }
            }
            .onOpenURL { url in
                guard url.scheme == "everettetiejarvis",
                      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
                Task { await glasses.handle(url) }
            }
        }
    }
}