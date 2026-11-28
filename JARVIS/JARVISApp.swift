import SwiftUI

@main
struct JARVISApp: App {
    @State private var glasses = GlassesModel()
    @State private var backend = JarvisBackend()
    @State private var audio = JarvisAudio()
    @State private var memory = PersonalMemoryStore()
    @State private var actions = JarvisActions()
    @State private var attachment: JarvisAttachment?
    @State private var selectedTab: Page = .inbox

    private enum Page: Hashable {
        case conversation, glasses, inbox, memory, activity, settings
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                Tab("JARVIS", systemImage: "waveform", value: .conversation) {
                    JarvisConversationView(
                        backend: backend, audio: audio, memory: memory, actions: actions,
                        attachment: $attachment, onOpenSettings: { selectedTab = .settings },
                        onOpenGlasses: { selectedTab = .glasses }
                    )
                }
                Tab("Glasses", systemImage: "eyeglasses", value: .glasses) {
                    GlassesView(model: glasses, onAttachToConversation: { image in
                        attachment = JarvisAttachment(image: image, source: .glasses)
                        selectedTab = .conversation
                    })
                }
                Tab("Inbox", systemImage: "tray", value: .inbox) { ContentView() }
                Tab("Memory", systemImage: "brain", value: .memory) { PersonalMemoryView(store: memory) }
                Tab("Activity", systemImage: "checklist", value: .activity) { JarvisActionsView(actions: actions) }
                Tab("Settings", systemImage: "gear", value: .settings) { JarvisSettingsView(backend: backend) }
            }
            .tint(Color(red: 0.02, green: 0.53, blue: 0.72))
            .onOpenURL { url in
                guard url.scheme == "everettetiejarvis",
                      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                        .contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
                Task { await glasses.handle(url) }
            }
        }
    }
}
