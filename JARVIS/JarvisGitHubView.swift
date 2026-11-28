import Foundation
import SwiftUI

struct JarvisGitHubView: View {
    @State private var slug = "everettetie/JARVIS"
    @State private var issues: [Issue] = []
    @State private var loadedSlug: String?
    @State private var loading = false
    @State private var message: String?

    private struct Issue: Decodable, Identifiable {
        struct PullRequest: Decodable {}
        let number: Int
        let title: String
        let htmlURL: URL
        let pullRequest: PullRequest?

        var id: Int { number }

        enum CodingKeys: String, CodingKey {
            case number, title
            case htmlURL = "html_url"
            case pullRequest = "pull_request"
        }
    }

    var body: some View {
        Form {
            Section {
                TextField("owner/repository", text: $slug)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .disabled(loading)
                Button("Load public issues", systemImage: "arrow.clockwise") {
                    Task { await load() }
                }
                .disabled(loading)
                if loading { ProgressView("Loading issues") }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            if let loadedSlug {
                Section(loadedSlug) {
                    if issues.isEmpty {
                        Text("No open issues in the latest results.").foregroundStyle(.secondary)
                    }
                    ForEach(issues) { issue in
                        if issue.htmlURL.scheme == "https", issue.htmlURL.host == "github.com" {
                            Link("#\(issue.number) \(issue.title)", destination: issue.htmlURL)
                        }
                    }
                }
            }
        }
        .navigationTitle("GitHub")
    }

    private func load() async {
        guard !loading else { return }
        let parts = slug.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            (1...100).contains(part.utf8.count) && part != "." && part != ".." &&
            part.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                byte == 45 || byte == 46 || byte == 95
            }
        }) else {
            message = "Enter a public repository in owner/repository form."
            return
        }

        let source = parts.joined(separator: "/")
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/" + source + "/issues"
        components.queryItems = [
            URLQueryItem(name: "state", value: "open"),
            URLQueryItem(name: "per_page", value: "20")
        ]
        guard let url = components.url else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")

        loading = true
        loadedSlug = nil
        issues = []
        message = nil
        defer { loading = false }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                message = "GitHub couldn’t load issues for this public repository."
                return
            }
            issues = try JSONDecoder().decode([Issue].self, from: data).filter { $0.pullRequest == nil }
            loadedSlug = source
        } catch {
            message = "Couldn’t reach GitHub or read its response."
        }
    }
}
