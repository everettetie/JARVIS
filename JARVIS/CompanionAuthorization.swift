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
    @ObservationIgnored private var heartbeatTimeout: Task<Void, Never>?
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
        heartbeatTimeout?.cancel()
        heartbeatTimeout = nil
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

    func prepare(site: CompanionSiteConfiguration, glasses: GlassesModel) {
        guard startup == nil else { return }
        guard site.media == .glasses, site.closesAt.map({ $0 > Date.now }) ?? true else {
            beginPairing(site: site)
            return
        }
        status = "Checking glasses camera permission before pairing…"
        timer = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            cancel("Meta did not confirm camera permission within 10 seconds. Camera off.")
        }
        startup = Task {
            let problem = await glasses.companionPairingProblem()
            guard !Task.isCancelled else { return }
            timer?.cancel()
            timer = nil
            startup = nil
            guard foreground else { cancel("Return to JARVIS to pair. Camera off."); return }
            if let problem { status = problem; return }
            beginPairing(site: site)
        }
    }

    private func beginPairing(site: CompanionSiteConfiguration) {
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

    func leaveForeground(background: Bool) {
        if starting || running {
            cancel("Session ended when JARVIS left the foreground.")
        } else if background, attempt != nil || startup != nil {
            cancel("Pairing ended when JARVIS left the foreground. Camera off.")
        }
    }

    func moveTarget() {
        if running, attempt?.site.media == .synthetic { blueTarget.toggle() }
    }

    private func expectHeartbeat(for client: CompanionPublisher, since request: ContinuousClock.Instant) {
        heartbeatTimeout?.cancel()
        heartbeatTimeout = Task {
            do { try await ContinuousClock().sleep(until: request.advanced(by: .seconds(7))) } catch { return }
            if publisher === client { cancel("Private relay heartbeat expired. Camera off.") }
        }
    }

    private func observeRequests(_ client: CompanionPublisher) {
        polling = Task {
            do {
                while self.publisher === client {
                    if running {
                        if let id = cameraID, !starting {
                            guard glasses?.companionVisionID == id, glasses?.previewing == true,
                                  glasses?.connected == true else {
                                let detail = glasses?.connected == true ? glasses?.cameraStatus : glasses?.status
                                cancel(detail ?? "The glasses stream ended. Camera off.")
                                return
                            }
                        }
                        let request = ContinuousClock.now
                        let checkedAt = Date.now
                        let cameraWasReady = cameraID != nil && !starting
                        try await client.poll(onHeartbeat: {
                            guard self.publisher === client, self.foreground else { return }
                            self.expectHeartbeat(for: client, since: request)
                            if cameraWasReady && !self.starting {
                                guard self.glasses?.latestCameraFrame() != nil else {
                                    self.cancel("Fresh frames stopped arriving from the glasses. Camera off.")
                                    return
                                }
                                self.status = "Glasses frame received on iPhone. Relay last confirmed at "
                                    + checkedAt.formatted(date: .omitted, time: .standard) + "."
                            }
                        }) { try await self.freshFrame() }
                    } else if !starting, try await client.ping(), publisher === client, !starting, !running {
                        status = "Dot requested a session. Tap Start to confirm."
                    }
                    try await Task.sleep(for: .milliseconds(350))
                }
            } catch CompanionPublisher.Failure.rejected(let code) {
                if publisher === client { cancel("The private relay rejected the session check (HTTP \(code)). Camera off.") }
            } catch is URLError {
                if publisher === client { cancel("Lost contact with the private relay. Camera off.") }
            } catch {
                if publisher === client { cancel("The private relay session ended or its response could not be verified. Camera off.") }
            }
        }
    }

    func start(_ model: GlassesModel) {
        guard let client = publisher, let mode = attempt?.site.media, confirmed,
              foreground, !starting, !running else { return }
        starting = true
        status = "Contacting the private relay…"
        startup = Task {
            var failure = "The private relay did not confirm the phone connection. Camera off."
            do {
                _ = try await client.ping()
                guard publisher === client, foreground else { throw CompanionPublisher.Failure.stopped }
                status = "Requesting a private sharing session…"
                failure = "The private relay did not grant a sharing session. Camera off."
                let leaseRequest = ContinuousClock.now
                let lease = try await client.start()
                guard publisher === client, foreground else { throw CompanionPublisher.Failure.stopped }
                expiry = Task {
                    do { try await Task.sleep(for: lease) } catch { return }
                    if publisher === client {
                        let message = starting ? "Session expired during startup. " + status : "Session expired."
                        cancel(message + " Camera off.")
                    }
                }
                expectHeartbeat(for: client, since: leaseRequest)
                running = true
                if mode == .glasses {
                    let id = UUID()
                    guard model.reserveCompanionVision(id) else {
                        if !model.configured { failure = model.status }
                        else if !model.registered { failure = "Register JARVIS with Meta AI in the Glasses tab." }
                        else { failure = "The glasses are busy. Stop any other glasses session before pairing." }
                        throw CompanionPublisher.Failure.stopped
                    }
                    glasses = model
                    cameraID = id
                    while model.connecting && !model.connected {
                        status = "Meta connection: " + model.status
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard publisher === client, foreground else { throw CompanionPublisher.Failure.stopped }
                    guard model.connected else {
                        failure = model.status
                        throw CompanionPublisher.Failure.stopped
                    }
                    status = "Checking glasses camera permission…"
                    await model.startPreview(forCompanion: id)
                    guard publisher === client, foreground else { throw CompanionPublisher.Failure.stopped }
                    status = "Waiting for the first glasses frame…"
                    while model.companionVisionID == id, model.connected, model.previewing,
                          model.latestCameraFrame() == nil {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard publisher === client, foreground else { throw CompanionPublisher.Failure.stopped }
                    guard model.companionVisionID == id, model.connected, model.previewing,
                          model.latestCameraFrame() != nil else {
                        failure = model.cameraStatus ?? model.status
                        throw CompanionPublisher.Failure.stopped
                    }
                }
                starting = false
                status = mode == .synthetic ? "Synthetic target active. Camera off." : "Glasses frame received on iPhone. Checking the private relay…"
            } catch {
                guard publisher === client else { return }
                if !foreground {
                    cancel("Session ended when JARVIS left the foreground.")
                } else {
                    switch error {
                    case CompanionPublisher.Failure.rejected(let code):
                        cancel(failure + " HTTP " + String(code) + ".")
                    case CompanionPublisher.Failure.expiredLease:
                        cancel("The private sharing window expired. Camera off.")
                    case is URLError:
                        cancel(failure + " Network request failed.")
                    default:
                        cancel(failure)
                    }
                }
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
