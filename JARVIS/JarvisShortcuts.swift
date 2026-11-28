import AppIntents
import Foundation

struct SaveJarvisIdeaIntent: AppIntent {
    static var title: LocalizedStringResource = "Save a JARVIS idea"
    static var description = IntentDescription("Save an idea to the local JARVIS Inbox.")
    static var openAppWhenRun = false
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

struct JarvisShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveJarvisIdeaIntent(),
            phrases: ["Capture an idea with \(.applicationName)"],
            shortTitle: "Save an idea",
            systemImageName: "tray.and.arrow.down"
        )
    }
}
