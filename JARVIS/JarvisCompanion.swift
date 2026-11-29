import Foundation
import Observation
import SwiftUI
import UIKit

nonisolated enum JarvisChatLink {
    /// Save a private conversation address, never a public shared-chat snapshot.
    static func parse(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https",
              parts.host?.lowercased() == "chatgpt.com",
              parts.port == nil, parts.user == nil, parts.password == nil,
              !parts.percentEncodedPath.contains("%"),
              parts.query == nil, parts.fragment == nil else { return nil }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: true)
        let isConversation = path.count == 2 && path[0] == "c"
        let isProjectConversation = path.count == 4 && path[0] == "g" && path[2] == "c"
        guard isConversation || isProjectConversation,
              let identifier = path.last, (8...128).contains(identifier.count),
              identifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            return nil
        }
        let canonicalPath = "/" + path.joined(separator: "/")
        guard parts.path == canonicalPath || parts.path == canonicalPath + "/" else { return nil }
        parts.path = canonicalPath
        parts.scheme = "https"
        parts.host = "chatgpt.com"
        return parts.url
    }
}

nonisolated enum JarvisCompanionError: LocalizedError {
    case missingConversation, cannotOpen, missingShortcut, missingSnapshot

    var errorDescription: String? {
        switch self {
        case .missingConversation:
            "Save your private ChatGPT conversation link in JARVIS Settings first. Use the address of your Work chat, not a Share link."
        case .cannotOpen:
            "iOS could not open that destination. Open ChatGPT or Shortcuts directly and try again."
        case .missingShortcut:
            "Enter the name of an existing Apple shortcut in JARVIS Settings."
        case .missingSnapshot:
            "No saved glasses snapshot. Use Capture JARVIS snapshot first."
        }
    }
}

extension Notification.Name {
    static let jarvisWillOpenChatGPT = Notification.Name("JARVIS.willOpenChatGPT")
    static let jarvisOpenHome = Notification.Name("JARVIS.openHome")
}

@MainActor @Observable
final class JarvisCompanionSettings {
    static let shared = JarvisCompanionSettings()
    private static let conversationKey = "jarvis.companion.conversationURL"
    private static let shortcutKey = "jarvis.companion.voiceShortcut"
    private static let experimentalKey = "jarvis.companion.experimentalAssistant"

    private(set) var conversationURL: URL?
    var voiceShortcutName: String {
        didSet { UserDefaults.standard.set(voiceShortcutName, forKey: Self.shortcutKey) }
    }
    var experimentalAssistantEnabled: Bool {
        didSet { UserDefaults.standard.set(experimentalAssistantEnabled, forKey: Self.experimentalKey) }
    }

    private init() {
        conversationURL = JarvisChatLink.parse(UserDefaults.standard.string(forKey: Self.conversationKey) ?? "")
        voiceShortcutName = UserDefaults.standard.string(forKey: Self.shortcutKey) ?? ""
        experimentalAssistantEnabled = UserDefaults.standard.bool(forKey: Self.experimentalKey)
    }

    func saveConversation(_ text: String) -> Bool {
        guard let url = JarvisChatLink.parse(text) else { return false }
        conversationURL = url
        UserDefaults.standard.set(url.absoluteString, forKey: Self.conversationKey)
        return true
    }

    func clearConversation() {
        conversationURL = nil
        UserDefaults.standard.removeObject(forKey: Self.conversationKey)
    }

    func openConversation() async throws {
        guard let url = conversationURL else { throw JarvisCompanionError.missingConversation }
        NotificationCenter.default.post(name: .jarvisWillOpenChatGPT, object: nil)
        // Prefer the native app. An accepted URL is a navigation result, not proof
        // of the selected Work mode, an active call, or an accepted agent task.
        if await UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { return }
        guard await UIApplication.shared.open(url) else { throw JarvisCompanionError.cannotOpen }
    }

    func runVoiceShortcut() async throws {
        let name = voiceShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 100 else { throw JarvisCompanionError.missingShortcut }
        var parts = URLComponents()
        parts.scheme = "shortcuts"
        parts.host = "run-shortcut"
        parts.queryItems = [URLQueryItem(name: "name", value: name)]
        guard let url = parts.url else { throw JarvisCompanionError.cannotOpen }
        NotificationCenter.default.post(name: .jarvisWillOpenChatGPT, object: nil)
        guard await UIApplication.shared.open(url) else { throw JarvisCompanionError.cannotOpen }
    }
}

nonisolated enum JarvisWorkInstructions {
    static let text = """
    You are JARVIS, my practical personal assistant. This ChatGPT Work conversation is our home for ongoing work. I may be talking through the Bluetooth microphone and speakers on my Meta glasses.

    Keep spoken replies clear, natural, and brief unless I ask for depth. Let me think aloud. Distinguish brainstorming from an instruction to act, using the conversation as context.

    When I ask you to do work, use the connected tools and permissions actually available in this conversation. Delegate independent, substantial tasks when that capability is available so we can continue talking. Keep the goal, current work, open decisions, and results organized in this conversation. Tell me when a real action is blocked and what is needed to finish it.

    Give concise progress updates when the platform supports them. Check the actual result before reporting completion, and include a link to the finished file or task. Do not claim an agent started, a message was sent, or a device is connected unless the tool result establishes that.

    Use my existing ChatGPT plan and connected tools. Do not enable paid API use, purchase credits, or change subscriptions. Follow my standing permissions and obtain any approval the platform requires for consequential actions.

    JARVIS on my iPhone provides local notes and explicit glasses snapshots. A snapshot is a still image from its capture time, not a continuous live view. Use an image only when it is actually attached or returned by an available tool. Do not assume access to the glasses camera, local JARVIS notes, or the phone just because this conversation is called JARVIS.

    Keep important decisions and working context in this conversation or project so they remain useful if I change my plan or use another supported assistant experience later.
    """
}

struct JarvisCompanionView: View {
    let settings: JarvisCompanionSettings
    let glasses: GlassesModel
    let onOpenSettings: () -> Void
    let onOpenGlasses: () -> Void
    let onOpenInbox: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var latestSnapshot: JarvisSnapshot?
    @State private var sharingSnapshot: JarvisSnapshot?
    @State private var captureTask: Task<Void, Never>?
    @State private var capturing = false
    @State private var launching = false
    @State private var errorMessage: String?
    @State private var showInstructions = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 64))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text("ChatGPT, through your glasses.")
                            .font(.largeTitle.bold())
                        Text("Keep your conversation and background work in ChatGPT. Capture a view or an idea here when you need it.")
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Label(settings.conversationURL == nil ? "Choose your Work conversation" : "Your conversation is saved",
                              systemImage: "bubble.left.and.bubble.right")
                            .font(.headline)
                        Text(settings.conversationURL == nil
                             ? "Open a Work chat in your JARVIS project, then save its private link in Settings."
                             : "Open your saved chat, then tap Voice inside it to continue with its context and tools.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button {
                            if settings.conversationURL == nil { onOpenSettings() }
                            else { launch { try await settings.openConversation() } }
                        } label: {
                            Label(settings.conversationURL == nil ? "Set up ChatGPT" : "Open my Work chat",
                                  systemImage: "arrow.up.forward.app")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(launching || capturing)
                        if !settings.voiceShortcutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("Run my voice shortcut", systemImage: "mic") {
                                launch { try await settings.runVoiceShortcut() }
                            }
                            .disabled(launching || capturing)
                        }
                    }
                    .padding(20)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 24))

                    VStack(alignment: .leading, spacing: 14) {
                        Text("Bring something with you").font(.title3.bold())
                        Button(capturing ? "Capturing from glasses…" : "Capture a glasses snapshot", systemImage: "camera") {
                            capture()
                        }
                        .disabled(capturing || launching)
                        NavigationLink("Dot camera companion") { JarvisDotCompanionView(glasses: glasses) }
                            .disabled(capturing || launching)
                        Button("Connect or preview glasses", systemImage: "eyeglasses", action: onOpenGlasses)
                            .disabled(capturing)
                        if let latestSnapshot {
                            Button("Share saved snapshot", systemImage: "square.and.arrow.up") {
                                sharingSnapshot = latestSnapshot
                            }
                            .disabled(capturing)
                            Text("Captured \(latestSnapshot.capturedAt.formatted(date: .abbreviated, time: .shortened)). Choose ChatGPT in the share sheet to attach it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button("Open saved ideas", systemImage: "tray", action: onOpenInbox)
                        Button("JARVIS conversation instructions", systemImage: "text.bubble") {
                            showInstructions = true
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))

                    Text("ChatGPT handles voice and task execution using your plan. JARVIS does not start its own microphone or paid AI session when you open this screen. Camera capture needs the iPhone awake with JARVIS open.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("JARVIS")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Settings", systemImage: "gear", action: onOpenSettings)
                }
            }
            .sheet(item: $sharingSnapshot) { snapshot in
                JarvisSnapshotShareSheet(snapshot: snapshot)
            }
            .sheet(isPresented: $showInstructions) { JarvisInstructionsView() }
            .alert("JARVIS", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
            .task { loadSnapshot() }
            .onReceive(NotificationCenter.default.publisher(for: JarvisSnapshotStore.didSaveNotification)) { _ in
                loadSnapshot()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { loadSnapshot() }
                if phase == .background { captureTask?.cancel() }
            }
            .onDisappear { captureTask?.cancel() }
        }
    }

    private func loadSnapshot() {
        do { latestSnapshot = try JarvisSnapshotStore.latest() }
        catch { errorMessage = "The saved snapshot could not be read. " + error.localizedDescription }
    }

    private func capture() {
        capturing = true
        captureTask = Task { @MainActor in
            defer { capturing = false; captureTask = nil }
            do {
                let snapshot = try await glasses.captureSnapshot()
                guard !Task.isCancelled else { return }
                latestSnapshot = snapshot
                sharingSnapshot = snapshot
            } catch is CancellationError {
                // Leaving the app cancels an unfinished capture.
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func launch(_ operation: @escaping @MainActor () async throws -> Void) {
        launching = true
        Task { @MainActor in
            defer { launching = false }
            do { try await operation() }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

struct JarvisCompanionSettingsView: View {
    @Bindable var settings: JarvisCompanionSettings
    let backend: JarvisBackend
    @State private var chatLink = ""
    @State private var message: String?
    @State private var confirmClearSnapshots = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://chatgpt.com/c/…", text: $chatLink, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save conversation") {
                        message = settings.saveConversation(chatLink)
                            ? "Saved. JARVIS will open this conversation."
                            : "Use the private address of your chat on chatgpt.com. Public Share links, extra query parameters, and other websites are not accepted."
                    }
                    .disabled(chatLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if settings.conversationURL != nil {
                        Button("Clear saved link", role: .destructive) {
                            settings.clearConversation()
                            chatLink = ""
                            message = nil
                        }
                    }
                    if let message { Text(message).font(.footnote) }
                } header: {
                    Text("Your ChatGPT Work conversation")
                } footer: {
                    Text("On ChatGPT web, open your Work conversation and copy its address from the browser. Save that address here. A Share link is a shared copy, not your working conversation. JARVIS cannot select Work or start Voice on ChatGPT's behalf.")
                }

                Section {
                    TextField("Existing shortcut name", text: $settings.voiceShortcutName)
                        .autocorrectionDisabled()
                        .onChange(of: settings.voiceShortcutName) { _, value in
                            if value.count > 100 { settings.voiceShortcutName = String(value.prefix(100)) }
                        }
                } header: {
                    Text("Optional voice shortcut")
                } footer: {
                    Text("JARVIS can run a shortcut you already saved in Apple's Shortcuts app. For Dot, use ChatGPT's Open your dot action with Call mode if your account has access. Choose a shortcut that launches ChatGPT directly, not one that calls this JARVIS launcher again.")
                }

                Section("Shortcuts actions") {
                    Label("Open my JARVIS chat", systemImage: "bubble.left.and.bubble.right")
                    Label("Capture JARVIS snapshot", systemImage: "camera")
                    Label("Get latest JARVIS snapshot", systemImage: "photo")
                    Label("Get JARVIS instructions", systemImage: "text.bubble")
                    Label("Get recent JARVIS ideas", systemImage: "tray")
                    Label("Save a JARVIS idea", systemImage: "tray.and.arrow.down")
                    Text("Capture returns an image file for the next action. Get latest returns a saved still, without using the camera. Each action keeps its output available to your next Shortcut step.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button("Clear saved snapshots", role: .destructive) { confirmClearSnapshots = true }
                        .disabled(GlassesModel.shared.capturingSnapshot)
                } header: {
                    Text("Local snapshot storage")
                } footer: {
                    Text("Explicit captures stay on this iPhone until you clear them. Clearing snapshots removes the local JPEGs and the latest-snapshot reference. Copies you already shared are managed by their destination app.")
                }

                Section {
                    Toggle("Enable separate assistant", isOn: $settings.experimentalAssistantEnabled)
                    if settings.experimentalAssistantEnabled {
                        NavigationLink("Separate assistant backend") { JarvisSettingsView(backend: backend) }
                    }
                } header: {
                    Text("Advanced")
                } footer: {
                    Text("The separate assistant uses on-device AI or your configured API backend. It does not share ChatGPT's conversation, tools, or subscription. API use may incur separate charges. Leave it off for the ChatGPT companion experience.")
                }

                Section("Guides") {
                    NavigationLink("JARVIS conversation instructions") { JarvisInstructionsView() }
                    Link("ChatGPT Work and Voice", destination: URL(string: "https://help.openai.com/en/articles/20001275-chatgpt-work-and-codex")!)
                    Link("JARVIS setup guide", destination: URL(string: "https://github.com/everettetie/JARVIS/blob/main/docs/CHATGPT_WORK_SETUP.md")!)
                }
            }
            .navigationTitle("Settings")
            .onAppear { chatLink = settings.conversationURL?.absoluteString ?? "" }
            .confirmationDialog("Clear all saved JARVIS snapshots?", isPresented: $confirmClearSnapshots) {
                Button("Clear snapshots", role: .destructive) {
                    do {
                        try JarvisSnapshotStore.clear()
                        message = "Saved snapshots cleared."
                    } catch { message = "Could not clear snapshots. " + error.localizedDescription }
                }
            } message: {
                Text("This removes captures stored inside JARVIS. Your Photos library and notes are not affected.")
            }
        }
    }
}

struct JarvisInstructionsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Add these to your JARVIS project instructions or paste them into your Work conversation once.")
                        .foregroundStyle(.secondary)
                    Text(JarvisWorkInstructions.text).textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy instructions", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = JarvisWorkInstructions.text
                        copied = true
                    }
                    .buttonStyle(.borderedProminent)
                    ShareLink(item: JarvisWorkInstructions.text) { Label("Share instructions", systemImage: "square.and.arrow.up") }
                }
                .padding()
            }
            .navigationTitle("JARVIS instructions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
