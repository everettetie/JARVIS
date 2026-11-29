import CryptoKit
import Foundation
import Observation
import SwiftUI
import UIKit
import WebKit

struct JarvisDotCompanionView: View {
    let glasses: GlassesModel
    var inlinePreview = false
    @State private var companion = DotCameraBridge()
    @State private var viewerAddress = ""
    @Environment(\.scenePhase) private var phase

    @State private var authorization = CompanionAuthorization()
    @State private var useExistingCompanion = false
    private let site = CompanionSiteConfiguration.bundled

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if site != nil && !inlinePreview {
                Picker("Companion", selection: $useExistingCompanion) {
                    Text("Private pairing").tag(false)
                    Text("Original companion").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: useExistingCompanion) { _, _ in
                    authorization.cancel()
                    companion.disconnect()
                }
            }
            if let site, !useExistingCompanion {
                if site.media == .glasses {
                    if glasses.previewing {
                        Text(glasses.latestCameraFrame() == nil ? "Local preview waiting for frames." : "Local preview receiving frames.")
                    } else {
                        Text("Local preview stopped.")
                    }
                }
                Text(authorization.status).font(.headline)
                if site.media == .glasses { Text(authorization.relayStatus).font(.footnote) }
                if site.media == .glasses && authorization.running {
                    Text(authorization.frameAccepted ? "Relay accepted a fresh frame for a reader." : "No frame acknowledged by the relay yet.")
                        .font(.footnote)
                }
                if let code = authorization.matchCode {
                    Text(code).font(.title.monospacedDigit())
                    if !authorization.inBrowser && !authorization.confirmed {
                        Button("Continue in system browser") { authorization.continueInBrowser() }
                            .disabled(phase != .active)
                    }
                    if authorization.confirmed, site.media != .pairing {
                        if authorization.running || authorization.starting {
                            if site.media == .synthetic && authorization.running {
                                Button("Move synthetic target") { authorization.moveTarget() }
                            }
                            Button("Stop sharing", role: .destructive) { authorization.cancel() }
                        } else {
                            if site.media == .glasses {
                                Text(authorization.pairedPreview != nil ? "Start shares only new frames. Stop sharing also stops the camera." : "iOS may ask for Local Network access when Start connects to your glasses.")
                                    .font(.footnote)
                            }
                            let startTitle = authorization.pairedPreview == nil ? "Start glasses for up to 60 seconds" : "Start sharing this preview for up to 60 seconds"
                            Button(site.media == .synthetic ? "Start synthetic target" : startTitle) {
                                authorization.start(glasses)
                            }
                            .disabled(phase != .active)
                        }
                    }
                    if !authorization.running && !authorization.starting {
                        Button("End pairing") { authorization.cancel() }
                    }
                } else {
                    let preview = inlinePreview ? glasses.availablePreviewID : nil
                    if inlinePreview && glasses.previewing && preview == nil {
                        Text("Waiting for the local preview to be available for pairing.")
                    } else if site.media == .glasses && preview == nil && authorization.consent != .granted {
                        if authorization.consent == .requesting {
                            Button("Cancel permission request") { authorization.cancel("Permission unconfirmed. Sharing is off.") }
                        } else {
                            Button("Request camera access in Meta AI") {
                                authorization.requestPermission(site: site, glasses: glasses)
                            }
                            .disabled(phase != .active || glasses.busy)
                        }
                    } else {
                        Button(preview == nil ? "Pair this iPhone" : "Pair this preview with Dot") {
                            authorization.prepare(site: site, glasses: glasses, preview: preview)
                        }
                        .disabled(phase != .active || glasses.busy || authorization.consent == .requesting)
                    }
                    Link("Open private viewer", destination: site.viewer)
                }
            } else {
                existingCompanion
            }
        }
        .padding(.horizontal)
        .navigationTitle(inlinePreview ? "JARVIS Vision" : "Dot camera companion")
        .onDisappear {
            authorization.cancel()
            companion.disconnect()
        }
        .onChange(of: phase) { _, newPhase in
            if newPhase != .active {
                authorization.leaveForeground(background: newPhase == .background)
                companion.disconnect()
            }
        }
    }

    @ViewBuilder private var existingCompanion: some View {
        Text(companion.status).font(.headline)
        if companion.page == nil {
            TextField("Private Command Center URL", text: $viewerAddress)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Use my private viewer") { companion.configure(viewerAddress) }
        } else if companion.running {
            Button("Stop glasses camera", role: .destructive) { companion.stop() }
        } else if companion.paired {
            Button("Start sharing glasses for 60 seconds") { companion.start(glasses) }
            Button("Unpair") { companion.disconnect() }
        } else {
            Button("Pair this iPhone") { companion.pair() }
                .disabled(!companion.ready || companion.pairing || phase != .active)
        }
        Text("Keep JARVIS open while speaking to your Dot. Each observation shares a fresh photo with your private Command Center.")
            .font(.footnote)
        if companion.page != nil { CommandCenterWebView(bridge: companion) }
    }
}

@MainActor @Observable
private final class DotCameraBridge: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    // Pin the intended owner-private Site without publishing the owner's viewer address.
    private static func privatePage(_ input: String) -> URL? {
        guard var parts = URLComponents(string: input.trimmingCharacters(in:.whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              parts.port == nil, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              ["", "/", "/vision", "/vision/"].contains(parts.percentEncodedPath) else { return nil }
        let digest = SHA256.hash(data:Data(host.utf8)).map { String(format:"%02x",$0) }.joined()
        guard digest == "2366c0e93643550570954536a66aabf3e958929086b6e82496b1dcf49829f31a" else { return nil }
        parts.scheme = "https"
        parts.host = host
        parts.path = "/vision"
        return parts.url
    }

    private(set) var page: URL?
    override init() {
        page = Self.privatePage(UserDefaults.standard.string(forKey:"jarvis.companionViewer") ?? "")
        super.init()
    }

    func configure(_ input: String) {
        guard let selected = Self.privatePage(input) else {
            status = "Paste the HTTPS link for your JARVIS Command Center"
            return
        }
        page = selected
        UserDefaults.standard.set(selected.absoluteString, forKey:"jarvis.companionViewer")
        status = "Sign in to your private viewer below"
    }
    static let handler = "jarvisCompanion"
    @ObservationIgnored weak var webView: WKWebView?
    private(set) var ready = false
    private(set) var pairing = false
    private(set) var paired = false
    private(set) var running = false
    private(set) var status = "Open the owner-private Command Center below"
    private var pairID: UUID?
    private var runID: UUID?
    private var camera: GlassesModel?
    private var setup: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var pairTimeout: Task<Void, Never>?
    private var deadline = ContinuousClock().now
    private var heartbeat = ContinuousClock().now
    private var previewStarted = false
    private var foreground: Bool { UIApplication.shared.applicationState == .active }

    private func invoke(_ body: String, id: UUID) async throws -> Any? {
        guard let webView, webView.url == page else { throw URLError(.badURL) }
        return try await webView.callAsyncJavaScript(body, arguments:["id":id.uuidString],
                                                    in:nil, contentWorld:.page)
    }

    func pair() {
        guard ready, foreground, !pairing, pairID == nil else { return }
        let id = UUID()
        pairID = id
        pairing = true
        status = "Pairing with your signed-in Command Center…"
        Task {
            let result = try? await invoke("return await window.jarvisCompanionPage.pair(id)", id:id)
            guard pairID == id else {
                _ = try? await invoke("await window.jarvisCompanionPage.unpair(id)", id:id)
                return
            }
            pairing = false
            guard result as? Bool == true, foreground else {
                disconnect()
                status = "Pairing failed. Check the signed-in viewer and try again."
                return
            }
            paired = true
            status = "Paired for two minutes · Camera off"
            pairTimeout = Task {
                try? await Task.sleep(for:.seconds(120))
                guard !Task.isCancelled, pairID == id, !running else { return }
                disconnect()
            }
        }
    }

    // A page or MCP tool may request this control. Only the native button executes it.
    func start(_ glasses: GlassesModel) {
        guard paired, pairID != nil, !running, foreground, ready else { return }
        let id = UUID()
        runID = id
        running = true
        camera = glasses
        deadline = ContinuousClock().now.advanced(by:.seconds(60))
        heartbeat = ContinuousClock().now
        status = "Starting one-minute glasses session…"
        watchdog = Task {
            while runID == id && foreground && ContinuousClock().now < deadline &&
                    heartbeat.duration(to:ContinuousClock().now) < .seconds(7) {
                try? await Task.sleep(for:.milliseconds(300))
                if Task.isCancelled { return }
            }
            if runID == id { stop("Camera off · Session expired or publisher disconnected") }
        }
        setup = Task {
            let ok = try? await invoke("return await window.jarvisCompanionPage.start(id)", id:id)
            guard runID == id else {
                _ = try? await invoke("await window.jarvisCompanionPage.stop(id)", id:id)
                return
            }
            guard ok as? Bool == true, foreground, glasses.reserveCompanionVision(id) else {
                stop("Camera off · Check pairing, Meta registration and any existing session")
                return
            }
            while glasses.connecting && !glasses.connected && runID == id {
                try? await Task.sleep(for:.milliseconds(100))
            }
            guard runID == id else { return }
            guard glasses.connected else { stop("Camera off · " + glasses.status); return }
            await glasses.startPreview(forCompanion:id)
            guard runID == id else { return }
            guard glasses.previewing else {
                stop("Camera off · " + (glasses.cameraStatus ?? glasses.status))
                return
            }
            previewStarted = true
            status = "Glasses camera on · Private viewer and Dot can request frames"
        }
    }

    func stop(_ message: String = "Glasses camera off") {
        guard let id = runID else { return }
        runID = nil
        previewStarted = false
        running = false
        setup?.cancel()
        setup = nil
        watchdog?.cancel()
        watchdog = nil
        camera?.releaseCompanionVision(id)
        camera = nil
        status = message
        Task { _ = try? await invoke("await window.jarvisCompanionPage.stop(id)", id:id) }
        clearPair()
    }

    private func clearPair() {
        let old = pairID
        pairID = nil
        paired = false
        pairing = false
        pairTimeout?.cancel()
        pairTimeout = nil
        if let old { Task { _ = try? await invoke("await window.jarvisCompanionPage.unpair(id)", id:old) } }
    }

    func disconnect() {
        stop()
        clearPair()
        status = "Unpaired · Camera off"
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true, let url = action.request.url,
              url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return .cancel }
        // Dispatch owns the top-level ChatGPT sign-in redirects. The native image
        // handler below is available only to the exact private viewer document.
        guard host == page?.host || host == "chatgpt.com" || host.hasSuffix(".chatgpt.com")
                || host == "openai.com" || host.hasSuffix(".openai.com") else { return .cancel }
        disconnect()
        ready = false
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url == page else { return }
        Task {
            let version = try? await webView.evaluateJavaScript("window.jarvisCompanionPage?.protocol")
            ready = webView.url == page && version as? Int == 1
            status = ready ? "Command Center ready · Camera off" : "Sign in to your private viewer below"
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        disconnect()
        ready = false
        webView.reload()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard message.name == Self.handler, message.webView === webView, webView?.url == page,
              frame.isMainFrame, frame.request.url == page,
              origin.protocol == "https", origin.host == page?.host,
              origin.port == 0 || origin.port == 443, foreground,
              let body = message.body as? [String:String], let action = body["action"] else {
            replyHandler(nil,"Private foreground companion required."); return
        }
        if let pairID, body["pair"] == pairID.uuidString {
            if action == "requested", paired, !running { status = "Dot requested the camera · Tap Start to share" }
            if action == "unpaired", !running { disconnect() }
            replyHandler(true,nil); return
        }
        guard let id = runID, body["session"] == id.uuidString, ContinuousClock().now < deadline else {
            replyHandler(nil,"Camera session inactive."); return
        }
        switch action {
        case "stopped":
            stop(); replyHandler(true,nil)
        case "heartbeat":
            heartbeat = ContinuousClock().now
            if previewStarted, let camera, !camera.previewing || !camera.connected || camera.companionVisionID != id {
                stop("Camera off · Glasses disconnected")
            }
            replyHandler(true,nil)
        case "frame":
            let requested = ContinuousClock().now
            Task {
                while requested.duration(to:ContinuousClock().now) < .seconds(1),
                      runID == id, foreground, webView?.url == page, ContinuousClock().now < deadline {
                    if let frame = camera?.companionFrame(for:id), frame.received >= requested {
                        let data = try? JarvisAttachment(image:frame.image,source:.glasses)
                            .dataURL(maxEdge:384,maxBytes:32_000)
                        if let data {
                            replyHandler(["captured":Int64(frame.at.timeIntervalSince1970 * 1000),
                                          "data":String(data.dropFirst("data:image/jpeg;base64,".count))],nil)
                            return
                        }
                    }
                    try? await Task.sleep(for:.milliseconds(60))
                }
                replyHandler(nil,nil)
            }
        default: replyHandler(nil,"Unknown companion operation.")
        }
    }
}

private struct CommandCenterWebView: UIViewRepresentable {
    let bridge: DotCameraBridge
    func makeCoordinator() -> DotCameraBridge { bridge }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.addScriptMessageHandler(bridge,contentWorld:.page,name:DotCameraBridge.handler)
        let view = WKWebView(frame:.zero,configuration:config)
        view.navigationDelegate = bridge
        bridge.webView = view
        if let page = bridge.page { view.load(URLRequest(url:page,cachePolicy:.reloadIgnoringLocalCacheData)) }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: DotCameraBridge) {
        coordinator.disconnect()
        view.configuration.userContentController.removeScriptMessageHandler(forName:DotCameraBridge.handler,contentWorld:.page)
        view.stopLoading()
    }
}
