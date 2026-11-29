import AuthenticationServices
import Foundation
import Observation
import UIKit

@MainActor @Observable
final class CompanionAuthorization: NSObject, ASWebAuthenticationPresentationContextProviding {
    private(set) var status = "Camera off. Check pairing with your owner-private Command Center."
    private(set) var matchCode: String?
    private(set) var inBrowser = false
    private(set) var confirmed = false
    private(set) var running = false
    private(set) var starting = false
    private(set) var blueTarget = false
    @ObservationIgnored private var publisher: CompanionPublisher?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var glasses: GlassesModel?
    @ObservationIgnored private var cameraID: UUID?
    @ObservationIgnored private var attempt: CompanionPairingAttempt?
    @ObservationIgnored private var browser: ASWebAuthenticationSession?
    @ObservationIgnored private weak var anchor: UIWindow?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var deadline: ContinuousClock.Instant?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    func cancel(_ message: String = "Pairing ended. Camera off.") {
        expiry?.cancel()
        polling?.cancel()
        startup?.cancel()
        expiry = nil
        polling = nil
        startup = nil
        if let id = cameraID { glasses?.releaseCompanionVision(id) }
        cameraID = nil
        glasses = nil
        publisher?.invalidate()
        if let publisher { Task { await publisher.stop() } }
        publisher = nil
        starting = false
        running = false
        blueTarget = false
        attempt = nil
        deadline = nil
        matchCode = nil
        inBrowser = false
        confirmed = false
        timer?.cancel()
        timer = nil
        browser?.cancel()
        browser = nil
        anchor = nil
        status = message
    }

    func prepare(site: CompanionSiteConfiguration) {
        cancel()
        if let closesAt = site.closesAt, Date.now >= closesAt {
            status = "The owner-approved device trial has ended. Camera off."
            return
        }
        let pairing = CompanionPairingAttempt(site: site)
        attempt = pairing
        matchCode = pairing.matchCode
        status = "Remember this code. Approve only if the system browser shows the same code."
        let remaining = min(120, site.closesAt?.timeIntervalSinceNow ?? 120)
        let lifetime = Duration.milliseconds(Int64(max(0, remaining) * 1000))
        deadline = ContinuousClock().now.advanced(by: lifetime)
        timer = Task {
            do { try await Task.sleep(for: lifetime) } catch { return }
            if attempt?.id == pairing.id { cancel("Pairing expired. Camera off.") }
        }
    }

    func continueInBrowser() {
        guard !inBrowser, !confirmed, let pairing = attempt, let deadline, ContinuousClock().now < deadline,
              let page = try? pairing.page(),
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow else { return }
        anchor = window
        let id = pairing.id
        let session = ASWebAuthenticationSession(url: page, callbackURLScheme: pairing.callbackScheme) { [weak self] url, _ in
            Task { @MainActor in
                guard let self, self.attempt?.id == id, self.inBrowser else { return }
                self.inBrowser = false
                self.browser = nil
                self.anchor = nil
                guard let url, ContinuousClock().now < deadline,
                      (try? pairing.verify(url)) != nil else {
                    self.cancel("Pairing was canceled, expired, or could not be verified. Camera off.")
                    return
                }
                self.confirmed = true
                if let client = CompanionPublisher(phone: pairing) {
                    self.publisher = client
                    self.observeRequests(client)
                }
                self.status = "Owner approval verified for this iPhone. Camera off."
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        inBrowser = true
        browser = session
        if !session.start() { cancel("The system browser could not open. Camera off.") }
    }
    private var foreground: Bool { UIApplication.shared.applicationState == .active }

    func leaveForeground() {
        if starting || running { cancel("Session ended when JARVIS left the foreground.") }
    }

    func moveTarget() {
        if running, attempt?.site.media == .synthetic { blueTarget.toggle() }
    }

    private func observeRequests(_ client: CompanionPublisher) {
        polling = Task {
            do {
                while self.publisher === client {
                    if running {
                        if let id = cameraID, !starting {
                            guard glasses?.companionVisionID == id, glasses?.previewing == true,
                                  glasses?.connected == true else { throw CompanionPublisher.Failure.stopped }
                        }
                        try await client.poll { try await self.freshFrame() }
                    } else if !starting, try await client.ping(), publisher === client, !starting, !running {
                        status = "Dot requested a session. Tap Start to confirm."
                    }
                    try await Task.sleep(for: .milliseconds(350))
                }
            } catch {
                if publisher === client { cancel("Publisher disconnected or session ended. Camera off.") }
            }
        }
    }

    func start(_ model: GlassesModel) {
        guard let client = publisher, let mode = attempt?.site.media, confirmed,
              foreground, !starting, !running else { return }
        starting = true
        status = mode == .synthetic ? "Starting synthetic target. Camera off." : "Starting glasses session…"
        startup = Task {
            do {
                _ = try await client.ping()
                let lease = try await client.start()
                guard publisher === client, foreground else { throw CompanionPublisher.Failure.stopped }
                expiry = Task {
                    do { try await Task.sleep(for: lease) } catch { return }
                    if publisher === client { cancel("Session expired. Camera off.") }
                }
                running = true
                if mode == .glasses {
                    let id = UUID()
                    guard model.reserveCompanionVision(id) else { throw CompanionPublisher.Failure.stopped }
                    glasses = model
                    cameraID = id
                    while model.connecting && !model.connected {
                        try Task.checkCancellation()
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard publisher === client, foreground, model.connected else { throw CompanionPublisher.Failure.stopped }
                    await model.startPreview(forCompanion: id)
                    guard publisher === client, foreground, model.companionVisionID == id,
                          model.previewing else { throw CompanionPublisher.Failure.stopped }
                }
                starting = false
                status = mode == .synthetic ? "Synthetic target active. Camera off." : "Glasses sharing is active."
            } catch {
                if publisher === client { cancel("Session could not start. Camera off.") }
            }
        }
    }

    private func freshFrame() async throws -> CompanionPublisher.Frame? {
        guard foreground, running, !starting, let mode = attempt?.site.media else { return nil }
        #if DEBUG
        if mode == .synthetic {
            let name = blueTarget ? "synthetic-blue-right" : "synthetic-red-left"
            guard let file = Bundle.main.url(forResource: name, withExtension: "jpg") else {
                throw CompanionPublisher.Failure.protocolError
            }
            return .init(jpeg: try Data(contentsOf: file), capturedAt: .now)
        }
        #endif
        guard mode == .glasses, let id = cameraID else { return nil }
        let requested = ContinuousClock.now
        while requested.duration(to: .now) < .seconds(1) {
            try Task.checkCancellation()
            guard foreground, running, cameraID == id else { return nil }
            if let image = glasses?.companionFrame(for: id), image.received >= requested {
                let bytes = try JarvisAttachment(image: image.image, source: .glasses)
                    .jpegData(maxEdge: 384, maxBytes: 32_000)
                return .init(jpeg: bytes, capturedAt: image.at)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

}
