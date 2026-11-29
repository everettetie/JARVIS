import SwiftUI
import Combine

@main
struct JARVISApp: App {
    @State private var glasses = GlassesModel.shared
    @State private var companion = JarvisCompanionSettings.shared
    @State private var backend = JarvisBackend()
    @State private var audio = JarvisAudio()
    @State private var memory = PersonalMemoryStore()
    @State private var actions = JarvisActions()
    @State private var attachment: JarvisAttachment?
    @State private var selectedTab: Page = .companion
    @State private var launchError: String?

    private enum Page: Hashable {
        case companion, conversation, glasses, inbox, memory, activity, settings
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                Tab("JARVIS", systemImage: "waveform", value: .companion) {
                    JarvisCompanionView(
                        settings: companion, glasses: glasses,
                        onOpenSettings: { selectedTab = .settings },
                        onOpenGlasses: { selectedTab = .glasses },
                        onOpenInbox: { selectedTab = .inbox }
                    )
                }
                if companion.experimentalAssistantEnabled {
                    Tab("Separate assistant", systemImage: "bubble.left", value: .conversation) {
                        JarvisConversationView(
                            backend: backend, audio: audio, memory: memory, actions: actions,
                            attachment: $attachment, onOpenSettings: { selectedTab = .settings },
                            onOpenGlasses: { selectedTab = .glasses }
                        )
                    }
                }
                Tab("Glasses", systemImage: "eyeglasses", value: .glasses) {
                    GlassesView(model: glasses, onAttachToConversation: companion.experimentalAssistantEnabled ? { image in
                        attachment = JarvisAttachment(image: image, source: .glasses)
                        selectedTab = .conversation
                    } : nil)
                }
                Tab("Inbox", systemImage: "tray", value: .inbox) { ContentView() }
                Tab("Memory", systemImage: "brain", value: .memory) { PersonalMemoryView(store: memory) }
                Tab("Activity", systemImage: "checklist", value: .activity) { JarvisActionsView(actions: actions) }
                Tab("Settings", systemImage: "gear", value: .settings) {
                    JarvisCompanionSettingsView(settings: companion, backend: backend)
                }
            }
            .tint(Color(red: 0.02, green: 0.53, blue: 0.72))
            .onReceive(NotificationCenter.default.publisher(for: .jarvisWillOpenChatGPT)) { _ in
                // Relinquish any explicitly enabled local assistant before handing
                // foreground control to ChatGPT. Never activate audio here.
                audio.cancelListening()
                audio.stopSpeaking()
                selectedTab = .companion
            }
            .onReceive(NotificationCenter.default.publisher(for: .jarvisOpenHome)) { _ in
                selectedTab = .companion
            }
            .onChange(of: companion.experimentalAssistantEnabled) { _, enabled in
                if !enabled, selectedTab == .conversation { selectedTab = .companion }
            }
            .onOpenURL { url in
                guard url.scheme == "everettetiejarvis" else { return }
                // Only the active system authentication session consumes its return.
                if url.host == CompanionMedia.pairing.callbackHost || url.host == CompanionMedia.glasses.callbackHost { return }
                if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .contains(where: { $0.name == "metaWearablesAction" }) == true {
                    Task { await glasses.handle(url) }
                } else {
                    switch url.host {
                    case "home": selectedTab = .companion
                    case "glasses": selectedTab = .glasses
                    case "chat":
                        Task {
                            do { try await companion.openConversation() }
                            catch { launchError = error.localizedDescription }
                        }
                    default: break
                    }
                }
            }
            .alert("Could not open conversation", isPresented: Binding(
                get: { launchError != nil }, set: { if !$0 { launchError = nil } }
            )) { Button("OK", role: .cancel) {} }
            message: { Text(launchError ?? "") }
        }
    }
}
