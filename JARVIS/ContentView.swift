import Foundation
import SwiftUI
import Combine
struct JarvisEntry: Codable, Identifiable {
    let id: String
    let kind: String
    let text: String
    let capturedAt: Date
}

@MainActor
final class JarvisInbox: ObservableObject {
    static let shared = JarvisInbox()
    @Published private(set) var entries: [JarvisEntry] = []
    @Published private(set) var loadError = false

    private let directory = URL.applicationSupportDirectory.appending(path: "JARVIS", directoryHint: .isDirectory)
    private var file: URL { directory.appending(path: "inbox.json") }

    private init() {
        do {
            let data = try Data(contentsOf: file)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            entries = try decoder.decode([JarvisEntry].self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch.
        } catch {
            loadError = true
        }
    }

    static var tools: [[String: Any]] {
        [
            tool("save_idea", "Save a note, idea or decision when the user asks.", "text"),
            tool("save_followup_draft", "Save follow-up text for the user to review. This does not deliver it.", "text"),
            tool("find_ideas", "Find saved inbox entries by keyword. Pass an empty query to list recent entries.", "query")
        ]
    }

    private static func tool(_ name: String, _ description: String, _ field: String) -> [String: Any] {
        [
            "type": "function",
            "name": name,
            "description": description,
            "parameters": [
                "type": "object",
                "properties": [field: ["type": "string"]],
                "required": [field],
                "additionalProperties": false
            ] as [String: Any]
        ]
    }

    func search(_ query: String) -> [JarvisEntry] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return entries.filter { entry in
            terms.allSatisfy { entry.text.localizedCaseInsensitiveContains(String($0)) }
        }
    }

    func runTool(name: String, callID: String, arguments: String) -> (status: String, output: String) {
        guard !loadError else { return ("Inbox unavailable", "The saved inbox could not be read.") }
        guard let fields = try? JSONDecoder().decode([String: String].self, from: Data(arguments.utf8)),
              let value = fields[name == "find_ideas" ? "query" : "text"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.count <= 4000 else {
            return ("Inbox request failed", "Supply valid text up to 4,000 characters.")
        }
        if name == "find_ideas" {
            let matches = Array(search(value).prefix(5))
            guard !matches.isEmpty else { return ("No matches", "No saved inbox entries matched.") }
            guard let json = try? Self.encode(matches) else { return ("Search failed", "Could not encode search results.") }
            return ("Inbox searched", String(decoding: json, as: UTF8.self))
        }
        guard !value.isEmpty else { return ("Nothing saved", "Supply non-empty text.") }
        let kind: String
        switch name {
        case "save_idea": kind = "Idea"
        case "save_followup_draft": kind = "Follow-up draft"
        default: return ("Unknown tool", "Unrecognized inbox tool.")
        }
        do {
            try save(kind: kind, text: value, id: callID)
            return ("\(kind) saved", "\(kind) saved to JARVIS Inbox.")
        } catch {
            return ("Save failed", "The inbox could not be written. The entry was not saved.")
        }
    }

    func save(kind: String, text: String, id: String) throws {
        guard !loadError else { throw CocoaError(.fileReadCorruptFile) }
        if let existing = entries.first(where: { $0.id == id }) {
            guard existing.kind == kind, existing.text == text else {
                throw CocoaError(.fileWriteFileExists)
            }
            return
        }
        try persist([JarvisEntry(id: id, kind: kind, text: text, capturedAt: Date())] + entries)
    }

    func delete(ids: Set<String>) throws {
        try persist(entries.filter { !ids.contains($0.id) })
    }

    func exportText() throws -> String {
        String(decoding: try Self.encode(entries), as: UTF8.self)
    }

    private func persist(_ updated: [JarvisEntry]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.encode(updated).write(to: file, options: .atomic)
        entries = updated
    }

    private static func encode(_ entries: [JarvisEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(entries)
    }
}

struct ContentView: View {
    @ObservedObject private var inbox = JarvisInbox.shared
    @State private var query = ""
    @State private var errorMessage: String?
    @State private var newText = ""
    @State private var newKind = "save_idea"

    var body: some View {
        NavigationStack {
            Group {
                if inbox.loadError {
                    ContentUnavailableView("Inbox unavailable", systemImage: "exclamationmark.triangle", description: Text("The saved inbox could not be read."))
                } else {
                    let results = inbox.search(query)
                    List {
                        Section("Capture") {
                            Picker("Type", selection: $newKind) {
                                Text("Idea").tag("save_idea")
                                Text("Follow-up draft").tag("save_followup_draft")
                            }
                            TextField("Write or dictate", text: $newText, axis: .vertical)
                                .lineLimit(2...5)
                            Button("Save") { saveEntry() }
                                .disabled(newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if results.isEmpty {
                            Text(query.isEmpty ? "Saved ideas and follow-up drafts appear here." : "No matching entries.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(results) { entry in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(entry.kind).font(.headline)
                                Text(entry.text).textSelection(.enabled)
                                Text(entry.capturedAt.formatted()).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { offsets in
                            do {
                                try inbox.delete(ids: Set(offsets.map { results[$0].id }))
                            } catch {
                                errorMessage = "Could not delete the entry."
                            }
                        }
                    }
                    .searchable(text: $query, prompt: "Search saved entries")
                }
            }
            .navigationTitle("JARVIS Inbox")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if !inbox.entries.isEmpty, let text = try? inbox.exportText() {
                        ShareLink(item: text) { Label("Share JSON", systemImage: "square.and.arrow.up") }
                    }
                }
            }
            .alert(errorMessage ?? "Inbox error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    private func saveEntry() {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 4000 else {
            errorMessage = "Enter between 1 and 4,000 characters."
            return
        }
        do {
            try inbox.save(kind: newKind == "save_idea" ? "Idea" : "Follow-up draft",
                           text: text, id: UUID().uuidString)
            newText = ""
        } catch {
            errorMessage = "Could not save the entry."
        }
    }
}
