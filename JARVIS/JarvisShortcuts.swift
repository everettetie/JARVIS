import AppIntents
import Foundation
import UniformTypeIdentifiers

struct SaveJarvisIdeaIntent: AppIntent {
    static var title: LocalizedStringResource = "Save a JARVIS idea"
    static var description = IntentDescription("Save an idea to the local JARVIS Inbox.")
    static let supportedModes: IntentModes = .background
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Idea", requestValueDialog: "What would you like to save?")
    var idea: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = idea.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4_000).contains(text.count) else {
            return .result(dialog: "Enter an idea of up to 4,000 characters.")
        }
        try JarvisInbox.shared.save(kind: "Idea", text: text, id: UUID().uuidString)
        return .result(dialog: "Saved to your JARVIS Inbox.")
    }
}

struct OpenJarvisChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Open my JARVIS chat"
    static var description = IntentDescription("Open your saved private ChatGPT conversation. Start Voice inside that conversation.")
    static let supportedModes: IntentModes = .foreground(.immediate)
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        try await JarvisCompanionSettings.shared.openConversation()
        return .result()
    }
}

struct CaptureJarvisSnapshotIntent: AppIntent {
    static var title: LocalizedStringResource = "Capture JARVIS snapshot"
    static var description = IntentDescription("Capture a fresh still from your registered Meta glasses and return the JPEG to the next Shortcut action. Keep JARVIS open during capture.")
    static let supportedModes: IntentModes = .foreground(.immediate)
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let snapshot = try await GlassesModel.shared.captureSnapshot()
        return .result(value: IntentFile(fileURL: snapshot.fileURL, filename: snapshot.fileName, type: .jpeg))
    }
}

struct GetLatestJarvisSnapshotIntent: AppIntent {
    static var title: LocalizedStringResource = "Get latest JARVIS snapshot"
    static var description = IntentDescription("Return the most recently saved still image. This does not turn on the camera or capture a new image.")
    static let supportedModes: IntentModes = .background
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard let snapshot = try JarvisSnapshotStore.latest() else { throw JarvisCompanionError.missingSnapshot }
        return .result(value: IntentFile(fileURL: snapshot.fileURL, filename: snapshot.fileName, type: .jpeg))
    }
}

struct GetJarvisInstructionsIntent: AppIntent {
    static var title: LocalizedStringResource = "Get JARVIS instructions"
    static var description = IntentDescription("Return portable instructions for your JARVIS Work conversation as text.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: JarvisWorkInstructions.text)
    }
}

struct GetRecentJarvisIdeasIntent: AppIntent {
    static var title: LocalizedStringResource = "Get recent JARVIS ideas"
    static var description = IntentDescription("Return up to ten recent local Inbox entries as text for your next Shortcut action.")
    static let supportedModes: IntentModes = .background
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard !JarvisInbox.shared.loadError else { throw CocoaError(.fileReadCorruptFile) }
        let entries = JarvisInbox.shared.entries.prefix(10)
        let text = entries.isEmpty ? "No saved JARVIS ideas." : entries.map {
            "\($0.capturedAt.formatted(date: .abbreviated, time: .shortened)) | \($0.kind)\n\($0.text)"
        }.joined(separator: "\n\n")
        return .result(value: text)
    }
}

struct JarvisShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenJarvisChatIntent(),
            phrases: ["Open my \(.applicationName) chat"],
            shortTitle: "Open my chat",
            systemImageName: "bubble.left.and.bubble.right"
        )
        AppShortcut(
            intent: CaptureJarvisSnapshotIntent(),
            phrases: ["Capture a snapshot with \(.applicationName)"],
            shortTitle: "Capture snapshot",
            systemImageName: "camera"
        )
        AppShortcut(
            intent: GetLatestJarvisSnapshotIntent(),
            phrases: ["Get my latest \(.applicationName) snapshot"],
            shortTitle: "Latest snapshot",
            systemImageName: "photo"
        )
        AppShortcut(
            intent: GetJarvisInstructionsIntent(),
            phrases: ["Get \(.applicationName) instructions"],
            shortTitle: "Instructions",
            systemImageName: "text.bubble"
        )
        AppShortcut(
            intent: GetRecentJarvisIdeasIntent(),
            phrases: ["Get my recent \(.applicationName) ideas"],
            shortTitle: "Recent ideas",
            systemImageName: "tray"
        )
        AppShortcut(
            intent: SaveJarvisIdeaIntent(),
            phrases: ["Capture an idea with \(.applicationName)"],
            shortTitle: "Save an idea",
            systemImageName: "tray.and.arrow.down"
        )
    }
}
