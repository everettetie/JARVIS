import Foundation
import Observation
import Security
import SwiftUI

struct JarvisBackendConfiguration: Codable, Equatable {
    let endpoint: URL
    let ownerToken: String

    static func endpoint(from value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/" else {
            return nil
        }
        components.path = ""
        return components.url
    }

    func url(for path: String) -> URL {
        path.split(separator: "/").reduce(endpoint) { url, component in
            url.appendingPathComponent(String(component))
        }
    }
}

struct JarvisUsage: Decodable {
    struct Counts: Decodable {
        let chat: Int
        let webSearch: Int
        let realtime: Int
    }

    let date: String
    let used: Counts
    let limits: Counts
    let realtimeMaxSeconds: Int
}

struct JarvisChatRequest: Encodable {
    struct Turn: Codable {
        let role: String
        let content: String
    }

    let message: String
    let context: String?
    let imageDataURL: String?
    let history: [Turn]
    let webSearch: Bool
}

struct JarvisChatReply: Decodable {
    struct Usage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let totalTokens: Int?
    }

    struct Source: Decodable {
        let url: URL
        let title: String
    }

    let text: String
    let usage: Usage?
    let sources: [Source]?
}

private final class JarvisNoRedirect: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@MainActor @Observable
final class JarvisBackend {
    private(set) var configuration: JarvisBackendConfiguration?
    private(set) var usage: JarvisUsage?
    private(set) var returnedTokens = UserDefaults.standard.integer(forKey: "jarvis.returnedTokens")
    private(set) var settingsError: String?

    private let session: URLSession
    private let keychainQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.everettetie.jarvisapp.backend",
        kSecAttrAccount as String: "owner"
    ]

    init() {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpShouldSetCookies = false
        settings.waitsForConnectivity = false
        settings.timeoutIntervalForRequest = 65
        settings.timeoutIntervalForResource = 90
        session = URLSession(configuration: settings, delegate: JarvisNoRedirect(), delegateQueue: nil)
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecSuccess, let data = item as? Data {
            configuration = try? JSONDecoder().decode(JarvisBackendConfiguration.self, from: data)
        } else if result != errSecItemNotFound {
            settingsError = "The saved connection could not be read from Keychain."
        }
    }

    @discardableResult
    func save(endpoint: String, token: String) -> Bool {
        guard let endpoint = JarvisBackendConfiguration.endpoint(from: endpoint) else {
            settingsError = "Enter the HTTPS origin of your JARVIS backend."
            return false
        }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            settingsError = "Enter the 64-character JARVIS backend owner token."
            return false
        }
        let value = JarvisBackendConfiguration(endpoint: endpoint, ownerToken: token)
        do {
            let data = try JSONEncoder().encode(value)
            var item = keychainQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            let result = added == errSecDuplicateItem
                ? SecItemUpdate(keychainQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                : added
            guard result == errSecSuccess else { throw JarvisBackendError.storage }
            configuration = value
            settingsError = nil
            usage = nil
            return true
        } catch {
            settingsError = "The connection could not be saved to Keychain."
            return false
        }
    }

    func clear() {
        let result = SecItemDelete(keychainQuery as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            settingsError = "The connection could not be removed from Keychain."
            return
        }
        configuration = nil
        usage = nil
        settingsError = nil
    }

    func chat(_ prompt: JarvisChatRequest) async throws -> JarvisChatReply {
        let result: JarvisChatReply = try await request(
            path: "v1/chat",
            body: try JSONEncoder().encode(prompt)
        )
        if let tokens = result.usage?.totalTokens, (0...1_000_000).contains(tokens),
           returnedTokens <= Int.max - tokens {
            returnedTokens += tokens
            UserDefaults.standard.set(returnedTokens, forKey: "jarvis.returnedTokens")
        }
        return result
    }

    func refreshUsage() async {
        guard let current = configuration else { return }
        do {
            let result: JarvisUsage = try await request(path: "v1/usage")
            guard configuration == current else { return }
            usage = result
            settingsError = nil
        } catch {
            guard configuration == current else { return }
            settingsError = "Usage could not be loaded. " + error.localizedDescription
        }
    }

    private func request<Result: Decodable>(path: String, body: Data? = nil) async throws -> Result {
        guard let configuration else { throw JarvisBackendError.unconfigured }
        var request = URLRequest(url: configuration.url(for: path))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("Bearer " + configuration.ownerToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw JarvisBackendError.response }
            guard (200..<300).contains(http.statusCode) else { throw JarvisBackendError.http(http.statusCode) }
            do { return try JSONDecoder().decode(Result.self, from: data) }
            catch { throw JarvisBackendError.response }
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw JarvisBackendError.network
        }
    }
}

private enum JarvisBackendError: LocalizedError {
    case unconfigured, storage, response, network
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .unconfigured:
            "Add your JARVIS backend in Settings."
        case .storage:
            "Keychain is unavailable."
        case .response:
            "The backend returned an unreadable response."
        case .network:
            "Couldn’t reach the backend. Check your Wi-Fi or cellular connection and try again."
        case .http(401), .http(403):
            "The backend did not accept this owner token."
        case .http(413):
            "This request was too large. Try a shorter request or a smaller image."
        case .http(429):
            "The request or daily usage limit was reached."
        case .http(503):
            "OpenAI requests are disabled or the backend is temporarily unavailable."
        case .http(let status):
            "The backend returned HTTP \(status)."
        }
    }
}

struct JarvisSettingsView: View {
    let backend: JarvisBackend
    @State private var endpoint = ""
    @State private var token = ""
    @State private var refreshing = false
    @State private var confirmDisconnect = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Backend") {
                    TextField("https://your-backend.example", text: $endpoint)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("JARVIS owner token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save connection") {
                        if backend.save(endpoint: endpoint, token: token) { token = "" }
                    }
                    .disabled(endpoint.isEmpty || token.isEmpty)
                    if backend.configuration != nil {
                        Button("Remove connection", role: .destructive) { confirmDisconnect = true }
                    }
                    if let error = backend.settingsError {
                        Text(error).foregroundStyle(.secondary)
                    }
                }

                Section("Usage") {
                    if let usage = backend.usage {
                        LabeledContent("UTC date", value: usage.date)
                        LabeledContent("AI turns", value: "\(usage.used.chat) / \(usage.limits.chat)")
                        LabeledContent("Web searches", value: "\(usage.used.webSearch) / \(usage.limits.webSearch)")
                        LabeledContent("Live voice sessions", value: "\(usage.used.realtime) / \(usage.limits.realtime)")
                        LabeledContent("Voice session limit", value: "\(usage.realtimeMaxSeconds)s")
                    }
                    LabeledContent("AI tokens returned to this device", value: backend.returnedTokens.formatted())
                    Button(refreshing ? "Refreshing…" : "Refresh backend usage") {
                        refreshing = true
                        Task {
                            await backend.refreshUsage()
                            refreshing = false
                        }
                    }
                    .disabled(refreshing || backend.configuration == nil)
                    if let usageURL = URL(string: "https://platform.openai.com/usage") {
                        Link("OpenAI spending dashboard", destination: usageURL)
                    }
                }
            }
            .navigationTitle("Settings")
            .onAppear { endpoint = backend.configuration?.endpoint.absoluteString ?? "" }
            .confirmationDialog("Remove the saved backend connection?", isPresented: $confirmDisconnect) {
                Button("Remove connection", role: .destructive) {
                    backend.clear()
                    endpoint = ""
                    token = ""
                }
            }
        }
    }
}
