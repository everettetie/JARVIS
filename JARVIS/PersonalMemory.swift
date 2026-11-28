import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

private nonisolated struct MemoryEntry: Codable, Identifiable, Sendable {
    static let titleLimit = 120
    static let textLimit = 12_000

    var id = UUID()
    var title: String
    var text: String
    var modifiedAt = Date()
    var chatGPTIdentifier: String?
}

private nonisolated struct MemoryArchive: Codable, Sendable {
    var format = "JARVIS Personal Memory"
    var version = 1
    var entries: [MemoryEntry]
}

private nonisolated enum MemoryError: LocalizedError {
    case invalidEntry, full, fileTooLarge, unsupportedExport, noConversations, storageUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidEntry: "Enter a title up to 120 characters and text up to 12,000 characters."
        case .full: "Memory can hold up to 250 entries. Delete entries or select fewer conversations."
        case .fileTooLarge: "Memory JSON files can be up to 20 MB."
        case .unsupportedExport: "Choose a ChatGPT conversations.json file or a JARVIS Memory export."
        case .noConversations: "This file has no supported conversations or memory entries."
        case .storageUnavailable: "JARVIS could not open the local memory file."
        }
    }
}

@MainActor @Observable
final class PersonalMemoryStore {
    private nonisolated static let entryLimit = 250
    private static let contextPreference = "JARVIS.PersonalMemory.ShareRelevantContext"
    private static let commonWords: Set<String> = [
        "about", "and", "are", "can", "could", "did", "does", "for", "from", "have", "how",
        "into", "please", "should", "tell", "that", "the", "their", "them", "this", "was",
        "what", "when", "where", "which", "will", "with", "would", "you", "your"
    ]

    fileprivate private(set) var entries: [MemoryEntry] = []
    private(set) var loadFailed = false
    var usesMemoryInReplies = UserDefaults.standard.bool(forKey: PersonalMemoryStore.contextPreference) {
        didSet { UserDefaults.standard.set(usesMemoryInReplies, forKey: Self.contextPreference) }
    }

    private let directory = URL.applicationSupportDirectory
        .appending(path: "JARVIS", directoryHint: .isDirectory)
        .appending(path: "PersonalMemory", directoryHint: .isDirectory)
    private var file: URL { directory.appending(path: "memory.json") }

    init() { reload() }

    fileprivate func reload() {
        do {
            let archive = try JSONDecoder().decode(MemoryArchive.self, from: Data(contentsOf: file))
            entries = try MemoryImport.checkedArchive(archive)
            loadFailed = false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            entries = []
            loadFailed = false
        } catch {
            entries = []
            loadFailed = true
        }
    }

    func relevantContext(for query: String) -> String {
        guard usesMemoryInReplies, !loadFailed else { return "" }
        let words = Set(Self.words(in: String(query.prefix(1_000))).prefix(24))
        guard !words.isEmpty else { return "" }

        let matches = entries.compactMap { entry -> (entry: MemoryEntry, score: Int)? in
            let titleHits = words.intersection(Self.words(in: entry.title)).count
            let textHits = words.intersection(Self.words(in: entry.text)).count
            let score = titleHits * 2 + textHits
            return score > 0 ? (entry, score) : nil
        }.sorted { left, right in
            if left.score == right.score { return left.entry.modifiedAt > right.entry.modifiedAt }
            return left.score > right.score
        }

        let context = matches.prefix(3).map { match in
            let entry = match.entry
            return "\(entry.title)\n\(Self.excerpt(from: entry.text, matching: words))"
        }.joined(separator: "\n\n")
        guard context.utf16.count <= 4_000 else {
            return String(decoding: context.utf16.prefix(3_999), as: UTF16.self) + "…"
        }
        return context
    }

    fileprivate func save(_ draft: MemoryEntry) throws {
        var entry = draft
        entry.title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.modifiedAt = Date()
        guard Self.valid(entry) else { throw MemoryError.invalidEntry }

        var updated = entries
        if let index = updated.firstIndex(where: { $0.id == entry.id }) {
            updated[index] = entry
        } else {
            updated.append(entry)
        }
        try persist(updated)
    }

    fileprivate func delete(_ id: UUID) throws {
        try persist(entries.filter { $0.id != id })
    }

    fileprivate func importEntries(_ incoming: [MemoryEntry]) throws -> Int {
        var updated = entries
        for entry in incoming {
            let exists = updated.contains { saved in
                saved.id == entry.id || (saved.title == entry.title && saved.text == entry.text)
                    || (entry.chatGPTIdentifier != nil && saved.chatGPTIdentifier == entry.chatGPTIdentifier)
            }
            if !exists { updated.append(entry) }
        }
        let added = updated.count - entries.count
        if added > 0 { try persist(updated) }
        return added
    }

    fileprivate func exportData() throws -> Data {
        guard !loadFailed else { throw MemoryError.storageUnavailable }
        return try Self.archiveData(entries)
    }

    private func persist(_ updated: [MemoryEntry]) throws {
        guard !loadFailed else { throw MemoryError.storageUnavailable }
        let checked = try MemoryImport.checkedArchive(MemoryArchive(entries: updated))
        let data = try Self.archiveData(checked)
        try MemoryImport.checkFileSize(data.count)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var privateDirectory = directory
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(resources)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        entries = checked
    }

    private static func archiveData(_ entries: [MemoryEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(MemoryArchive(entries: entries))
    }

    fileprivate nonisolated static func valid(_ entry: MemoryEntry) -> Bool {
        !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && entry.title.count <= MemoryEntry.titleLimit
            && !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && entry.text.count <= MemoryEntry.textLimit
            && (entry.chatGPTIdentifier?.count ?? 0) <= 200
    }

    fileprivate nonisolated static func checkCapacity(_ count: Int) throws {
        guard count <= entryLimit else { throw MemoryError.full }
    }

    private static func words(in value: String) -> [String] {
        let parts: [Substring] = value.lowercased().split(whereSeparator: { (character: Character) in
            !character.isLetter && !character.isNumber
        })
        return parts
            .filter { $0.count >= 3 && $0.count <= 40 }
            .map { String($0) }
            .filter { !commonWords.contains($0) }
    }

    private static func excerpt(from value: String, matching words: Set<String>) -> String {
        let hit = words.compactMap { value.range(of: $0, options: [.caseInsensitive])?.lowerBound }.min()
        let start = hit.flatMap { value.index($0, offsetBy: -150, limitedBy: value.startIndex) } ?? value.startIndex
        let end = value.index(start, offsetBy: 850, limitedBy: value.endIndex) ?? value.endIndex
        let prefix = start == value.startIndex ? "" : "…"
        let suffix = end == value.endIndex ? "" : "…"
        return prefix + String(value[start..<end]) + suffix
    }
}

private nonisolated enum MemoryImport {
    private static let fileLimit = 20_000_000

    static func checkFileSize(_ bytes: Int) throws {
        guard bytes <= fileLimit else { throw MemoryError.fileTooLarge }
    }

    static func read(_ url: URL) throws -> [MemoryEntry] {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let chunk = try file.read(upToCount: min(256_000, fileLimit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            try checkFileSize(data.count)
        }

        let decoder = JSONDecoder()
        if let archive = try? decoder.decode(MemoryArchive.self, from: data) {
            let entries = try checkedArchive(archive)
            guard !entries.isEmpty else { throw MemoryError.noConversations }
            return entries
        }
        guard let conversations = try? decoder.decode([ChatGPTConversation].self, from: data) else {
            throw MemoryError.unsupportedExport
        }
        let entries = conversations.compactMap { $0.entry() }.sorted { $0.modifiedAt > $1.modifiedAt }
        guard !entries.isEmpty else { throw MemoryError.noConversations }
        return entries
    }

    static func checkedArchive(_ archive: MemoryArchive) throws -> [MemoryEntry] {
        guard archive.format == "JARVIS Personal Memory", archive.version == 1 else {
            throw MemoryError.unsupportedExport
        }
        try PersonalMemoryStore.checkCapacity(archive.entries.count)
        guard archive.entries.allSatisfy(PersonalMemoryStore.valid),
              Set(archive.entries.map(\.id)).count == archive.entries.count else {
            throw MemoryError.invalidEntry
        }
        return archive.entries.sorted { $0.modifiedAt > $1.modifiedAt }
    }
}

private nonisolated struct ChatGPTConversation: Decodable {
    struct Node: Decodable {
        let parent: String?
        let message: Message?
    }

    struct Message: Decodable {
        struct Author: Decodable { let role: String? }
        struct Metadata: Decodable { let is_visually_hidden_from_conversation: Bool? }
        struct Content: Decodable {
            struct Part: Decodable {
                let text: String?
                init(from decoder: any Decoder) throws {
                    text = try? decoder.singleValueContainer().decode(String.self)
                }
            }

            let content_type: String?
            let parts: [Part]?
        }

        let author: Author?
        let content: Content?
        let metadata: Metadata?
        let recipient: String?

        var transcript: String? {
            guard let role = author?.role, role == "user" || role == "assistant",
                  metadata?.is_visually_hidden_from_conversation != true,
                  recipient == nil || recipient == "all",
                  let content, content.content_type == "text" || content.content_type == "multimodal_text",
                  let parts = content.parts else { return nil }
            let text = parts.compactMap(\.text).joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let speaker = role == "user" ? "You" : "ChatGPT"
            return "\(speaker)\n\(text.prefix(MemoryEntry.textLimit))"
        }
    }

    let id: String?
    let conversation_id: String?
    let title: String?
    let create_time: Double?
    let update_time: Double?
    let current_node: String?
    let mapping: [String: Node]?

    func entry() -> MemoryEntry? {
        guard let mapping, let current_node else { return nil }
        var nodeID: String? = current_node
        var visited = Set<String>()
        var recentMessages: [String] = []
        var remaining = MemoryEntry.textLimit

        while let id = nodeID, visited.insert(id).inserted, let node = mapping[id], remaining > 0 {
            if let message = node.message?.transcript {
                let excerpt = String(message.prefix(remaining))
                recentMessages.append(excerpt)
                remaining -= excerpt.count + 2
            }
            nodeID = node.parent
        }
        guard !recentMessages.isEmpty else { return nil }
        let subject = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = recentMessages.reversed().joined(separator: "\n\n")
        let timestamp = update_time ?? create_time ?? 0
        return MemoryEntry(
            title: subject.isEmpty ? "ChatGPT conversation" : String(subject.prefix(MemoryEntry.titleLimit)),
            text: text,
            modifiedAt: Date(timeIntervalSince1970: timestamp),
            chatGPTIdentifier: (conversation_id ?? id).map { String($0.prefix(200)) }
        )
    }
}

struct PersonalMemoryView: View {
    let store: PersonalMemoryStore
    @State private var editor: MemoryEntry?
    @State private var importReview: MemoryReview?
    @State private var importingFile = false
    @State private var readingFile = false
    @State private var exportingFile = false
    @State private var exportDocument: MemoryDocument?
    @State private var pendingDelete: MemoryEntry?
    @State private var notice = ""
    @State private var showsNotice = false

    init(store: PersonalMemoryStore) { self.store = store }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Use memory in AI replies", isOn: Binding(
                        get: { store.usesMemoryInReplies },
                        set: { store.usesMemoryInReplies = $0 }
                    ))
                    .disabled(store.loadFailed)
                } footer: {
                    Text("JARVIS saves memory on this iPhone. When enabled, relevant excerpts go to your configured AI provider with your requests.")
                }

                Section {
                    Button("Import JSON", systemImage: "square.and.arrow.down") { importingFile = true }
                        .disabled(readingFile || store.loadFailed)
                    if readingFile { ProgressView("Reading JSON") }
                    Button("Export memory", systemImage: "square.and.arrow.up", action: prepareExport)
                        .disabled(readingFile || store.entries.isEmpty || store.loadFailed)
                } footer: {
                    Text("Choose a ChatGPT conversations.json file, a numbered conversation export, or a JARVIS Memory export up to 20 MB.")
                }

                Section("Saved memory") {
                    if store.loadFailed {
                        Text("JARVIS could not open its memory file.")
                        Button("Try Again") { store.reload() }
                    } else if store.entries.isEmpty {
                        Text("No memories saved").foregroundStyle(.secondary)
                    }
                    ForEach(store.entries) { entry in
                        Button { editor = entry } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.title).foregroundStyle(.primary)
                                Text(entry.text).lineLimit(2).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(readingFile)
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete", role: .destructive) { pendingDelete = entry }
                                .disabled(readingFile)
                        }
                    }
                }
            }
            .navigationTitle("Memory")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add memory", systemImage: "plus") {
                        editor = MemoryEntry(title: "", text: "")
                    }
                    .disabled(readingFile || store.loadFailed)
                }
            }
        }
        .sheet(item: $editor) { entry in
            MemoryEditor(entry: entry, onSave: store.save)
        }
        .sheet(item: $importReview) { review in
            MemoryImportReview(entries: review.entries, onImport: store.importEntries) { count in
                present(count == 1 ? "Imported 1 entry." : "Imported \(count) entries.")
            }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.json]) { result in
            Task { await readImport(result) }
        }
        .fileExporter(isPresented: $exportingFile, document: exportDocument, contentType: .json,
                      defaultFilename: "JARVIS Memory") { result in
            exportDocument = nil
            if case .failure(let error) = result { present(error.localizedDescription) }
        }
        .alert("Memory", isPresented: $showsNotice) {
            Button("OK", role: .cancel) {}
        } message: { Text(notice) }
        .confirmationDialog("Delete this memory?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible, presenting: pendingDelete) { entry in
            Button("Delete", role: .destructive) {
                do { try store.delete(entry.id) }
                catch { present(error.localizedDescription) }
            }
        } message: { entry in Text(entry.title) }
    }

    private func prepareExport() {
        do {
            exportDocument = try MemoryDocument(data: store.exportData())
            exportingFile = true
        } catch { present(error.localizedDescription) }
    }

    private func readImport(_ result: Result<URL, any Error>) async {
        readingFile = true
        defer { readingFile = false }
        do {
            let url = try result.get()
            let entries = try await Task.detached(priority: .userInitiated) { try MemoryImport.read(url) }.value
            importReview = MemoryReview(entries: entries)
        } catch { present(error.localizedDescription) }
    }

    private func present(_ message: String) {
        notice = message
        showsNotice = true
    }
}

private struct MemoryEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var entry: MemoryEntry
    let onSave: @MainActor (MemoryEntry) throws -> Void
    @State private var errorMessage: String?

    init(entry: MemoryEntry, onSave: @escaping @MainActor (MemoryEntry) throws -> Void) {
        _entry = State(initialValue: entry)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $entry.title)
                Section("Memory") {
                    TextEditor(text: $entry.text).frame(minHeight: 220)
                }
                if entry.chatGPTIdentifier != nil {
                    Label("Imported from ChatGPT", systemImage: "square.and.arrow.down")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .navigationTitle("Edit memory")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try onSave(entry); dismiss() }
                        catch { errorMessage = error.localizedDescription }
                    }
                }
            }
        }
    }
}

private struct MemoryReview: Identifiable {
    let id = UUID()
    let entries: [MemoryEntry]
}

private struct MemoryImportReview: View {
    @Environment(\.dismiss) private var dismiss
    let entries: [MemoryEntry]
    let onImport: @MainActor ([MemoryEntry]) throws -> Int
    let onComplete: @MainActor (Int) -> Void
    @State private var selected = Set<UUID>()
    @State private var errorMessage: String?

    init(
        entries: [MemoryEntry],
        onImport: @escaping @MainActor ([MemoryEntry]) throws -> Int,
        onComplete: @escaping @MainActor (Int) -> Void
    ) {
        self.entries = entries
        self.onImport = onImport
        self.onComplete = onComplete
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(entries) { entry in
                        DisclosureGroup {
                            Text(entry.text).textSelection(.enabled)
                        } label: {
                            Toggle(entry.title, isOn: Binding(
                                get: { selected.contains(entry.id) },
                                set: { if $0 { selected.insert(entry.id) } else { selected.remove(entry.id) } }
                            ))
                        }
                    }
                } header: {
                    Text("Select entries to import")
                } footer: {
                    Text("ChatGPT imports contain up to 12,000 characters of recent visible text per conversation.")
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .navigationTitle("Review import")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import (\(selected.count))") {
                        do {
                            let count = try onImport(entries.filter { selected.contains($0.id) })
                            dismiss()
                            onComplete(count)
                        } catch { errorMessage = error.localizedDescription }
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }
}

private nonisolated struct MemoryDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw MemoryError.unsupportedExport }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
