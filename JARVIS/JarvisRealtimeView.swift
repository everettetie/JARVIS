import AVFoundation
import Combine
import Foundation
import SwiftUI
import WebKit

struct JarvisRealtimeView: View {
    let endpoint: URL
    let ownerToken: String

    @Environment(\.scenePhase) private var scenePhase
    @State private var loadingFailed = false
    @State private var reloadID = UUID()
    @State private var route = "Waiting for audio"

    var body: some View {
        VStack(spacing: 0) {
            if isSecureEndpoint {
                RealtimeWebView(
                    endpoint: endpoint,
                    ownerToken: ownerToken,
                    active: scenePhase != .background,
                    loadingFailed: $loadingFailed
                )
                .id(reloadID)
                .overlay {
                    if loadingFailed {
                        ContentUnavailableView {
                            Label("Live Voice unavailable", systemImage: "waveform.slash")
                        } description: {
                            Text("The configured server could not load the voice interface.")
                        } actions: {
                            Button("Retry") {
                                loadingFailed = false
                                reloadID = UUID()
                            }
                        }
                        .background(.background)
                    }
                }
                Text(route)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            } else {
                ContentUnavailableView(
                    "Backend required",
                    systemImage: "lock.shield",
                    description: Text("Add an HTTPS backend and owner token in Settings.")
                )
            }
        }
        .navigationTitle("Live Voice")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: updateRoute)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            updateRoute()
        }
    }

    private var isSecureEndpoint: Bool {
        endpoint.scheme?.lowercased() == "https"
            && endpoint.host() != nil
            && endpoint.user() == nil
            && endpoint.password() == nil
            && endpoint.query() == nil
            && endpoint.fragment() == nil
            && !ownerToken.isEmpty
    }

    private func updateRoute() {
        let activeRoute = AVAudioSession.sharedInstance().currentRoute
        let input = activeRoute.inputs.map(\.portName).joined(separator: ", ")
        let output = activeRoute.outputs.map(\.portName).joined(separator: ", ")
        let microphone = input.isEmpty ? "No active input" : input
        let speaker = output.isEmpty ? "No active output" : output
        route = "\(microphone) → \(speaker)"
    }
}

private struct RealtimeWebView: UIViewRepresentable {
    let endpoint: URL
    let ownerToken: String
    let active: Bool
    @Binding var loadingFailed: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(endpoint: endpoint, ownerToken: ownerToken, active: active) {
            loadingFailed = true
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.addScriptMessageHandler(
            context.coordinator,
            contentWorld: .page,
            name: Coordinator.handlerName
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: context.coordinator.pageURL, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.setActive(active, in: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.setActive(false, in: webView)
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: Coordinator.handlerName,
            contentWorld: .page
        )
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
        static let handlerName = "jarvisRealtime"

        let pageURL: URL
        private let callURL: URL
        private let ownerToken: String
        private let loadingFailed: () -> Void
        private var active: Bool
        private var starting = false
        private var revision = 0
        private var callID: String?

        private lazy var transport: URLSession = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 25
            configuration.timeoutIntervalForResource = 30
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            return URLSession(configuration: configuration, delegate: RealtimeNoRedirect(), delegateQueue: nil)
        }()

        init(endpoint: URL, ownerToken: String, active: Bool, loadingFailed: @escaping () -> Void) {
            pageURL = endpoint.appendingPathComponent("voice")
            callURL = endpoint.appendingPathComponent("v1").appendingPathComponent("realtime").appendingPathComponent("call")
            self.ownerToken = ownerToken
            self.active = active
            self.loadingFailed = loadingFailed
        }

        func setActive(_ newValue: Bool, in webView: WKWebView) {
            guard active != newValue else { return }
            active = newValue
            guard !active else { return }
            let id = detachCall()
            webView.setMicrophoneCaptureState(.none, completionHandler: nil)
            webView.evaluateJavaScript("window.jarvisStopVoice?.()", completionHandler: nil)
            if let id {
                Task { await closeCall(id) }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.targetFrame?.isMainFrame == true else { return .cancel }
            guard action.request.url == pageURL else {
                if webView.url == nil { loadingFailed() }
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard navigationResponse.isForMainFrame,
                  let response = navigationResponse.response as? HTTPURLResponse,
                  response.url == pageURL,
                  response.statusCode == 200,
                  response.mimeType == "text/html" else {
                loadingFailed()
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            loadingFailed()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            loadingFailed()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            setActive(false, in: webView)
            loadingFailed()
        }

        func webView(
            _ webView: WKWebView,
            decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
            initiatedBy frame: WKFrameInfo,
            type: WKMediaCaptureType
        ) async -> WKPermissionDecision {
            guard active, type == .microphone, webView.url == pageURL, isTrusted(frame) else { return .deny }
            return .prompt
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
        ) {
            guard message.name == Self.handlerName,
                  isTrusted(message.frameInfo),
                  message.webView?.url == pageURL,
                  let payload = message.body as? [String: Any],
                  let action = payload["action"] as? String else {
                replyHandler(nil, "JARVIS: Invalid voice request.")
                return
            }

            switch action {
            case "start":
                guard active, !starting, callID == nil,
                      let sdp = payload["sdp"] as? String,
                      sdp.utf8.count <= 64 * 1024, sdp.hasPrefix("v=0") else {
                    replyHandler(nil, "JARVIS: End the current voice setup and try again.")
                    return
                }
                starting = true
                let attempt = revision
                Task {
                    defer { starting = false }
                    do {
                        let result = try await startCall(sdp: sdp, revision: attempt)
                        replyHandler(result, nil)
                    } catch let error as VoiceError {
                        replyHandler(nil, "JARVIS: " + error.message)
                    } catch {
                        replyHandler(nil, "JARVIS: Could not reach the voice backend. Microphone off.")
                    }
                }
            case "stop":
                let id = detachCall()
                Task {
                    guard let id else {
                        replyHandler(true, nil)
                        return
                    }
                    let closed = await closeCall(id)
                    replyHandler(closed ? true : nil, closed ? nil : "JARVIS: The server will end the call automatically.")
                }
            default:
                replyHandler(nil, "JARVIS: Invalid voice request.")
            }
        }

        private func isTrusted(_ frame: WKFrameInfo) -> Bool {
            let origin = frame.securityOrigin
            let configuredPort = pageURL.port ?? 443
            let framePort = origin.port == 0 ? 443 : origin.port
            return frame.isMainFrame
                && frame.request.url == pageURL
                && origin.protocol == "https"
                && origin.host.lowercased() == pageURL.host()?.lowercased()
                && framePort == configuredPort
        }

        private func detachCall() -> String? {
            revision += 1
            let id = callID
            callID = nil
            return id
        }

        private func startCall(sdp: String, revision attempt: Int) async throws -> [String: Any] {
            var request = authorizedRequest(callURL, method: "POST")
            request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(sdp.utf8)
            let (data, response) = try await transport.data(for: request)

            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw VoiceError.response((response as? HTTPURLResponse)?.statusCode)
            }
            guard let id = http.value(forHTTPHeaderField: "X-Jarvis-Call-ID"),
                  id.range(of: #"^[A-Za-z0-9_-]{1,160}$"#, options: .regularExpression) != nil else {
                throw VoiceError.invalidAnswer
            }
            guard attempt == revision, active else {
                await closeCall(id)
                throw VoiceError.stopped
            }
            guard data.count <= 128 * 1024,
                  let answer = String(data: data, encoding: .utf8),
                  answer.hasPrefix("v=0") else {
                await closeCall(id)
                throw VoiceError.invalidAnswer
            }

            callID = id
            let maxSeconds = Int(http.value(forHTTPHeaderField: "X-Jarvis-Call-Max-Seconds") ?? "") ?? 300
            return ["sdp": answer, "maxSeconds": maxSeconds]
        }

        @discardableResult
        private func closeCall(_ id: String) async -> Bool {
            let request = authorizedRequest(callURL.appendingPathComponent(id), method: "DELETE")
            do {
                let (_, response) = try await transport.data(for: request)
                return (response as? HTTPURLResponse)?.statusCode == 204
            } catch {
                return false
            }
        }

        private func authorizedRequest(_ url: URL, method: String) -> URLRequest {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = method
            request.setValue("Bearer \(ownerToken)", forHTTPHeaderField: "Authorization")
            return request
        }
    }
}

private final class RealtimeNoRedirect: NSObject, URLSessionTaskDelegate {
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

private enum VoiceError: Error {
    case response(Int?)
    case stopped
    case invalidAnswer

    var message: String {
        switch self {
        case .response(401), .response(403):
            "The backend rejected the owner token. Check Settings."
        case .response(409):
            "Another voice call is active. End it and retry."
        case .response(429):
            "The backend’s voice allowance was reached. Microphone off."
        case .response(503):
            "Live Voice is unavailable on the backend. Microphone off."
        case .response:
            "The voice backend could not start a call. Microphone off."
        case .stopped:
            "Conversation ended. Microphone off."
        case .invalidAnswer:
            "The voice backend returned an invalid response. Microphone off."
        }
    }
}
