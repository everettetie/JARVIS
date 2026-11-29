import Foundation
import SwiftUI
import UIKit
import Observation
import MWDATCore
import MWDATCamera

@MainActor @Observable
final class GlassesModel {
    static let shared = GlassesModel()

    private(set) var status = "Ready"
    private(set) var cameraStatus: String?
    private(set) var frame: UIImage?
    private(set) var connecting = false
    private(set) var previewing = false
    private(set) var busy = false
    private(set) var configured = false
    private(set) var registrationState: RegistrationState?
    private(set) var sessionState: DeviceSessionState?
    private(set) var canUpdateGlassesApp = false
    private(set) var deviceCount = 0
    private(set) var eligible = false
    private(set) var cameraPermission = "Not checked"
    private(set) var capturingSnapshot = false

    var connected: Bool { sessionState == .started }
    var registered: Bool { registrationState == .registered }
    var registration: String { registrationState.map { String(describing: $0) } ?? "Unknown" }

    private(set) var companionVisionID: UUID?

    private var selector: AutoDeviceSelector?
    private var session: DeviceSession?
    private var sessionError: DeviceSessionError?
    private var connectionTask: Task<Void, Never>?
    private var connectionTimeout: Task<Void, Never>?
    private var camera: Camera?
    private var cameraTokens: [any AnyListenerToken] = []
    private var previewTimeout: Task<Void, Never>?
    private var shareBegan: ContinuousClock.Instant?
    private var previewID: UUID?
    private var lastFrameTime: ContinuousClock.Instant?
    private var lastFrameCapturedAt: Date?
    private var streamHasStarted = false
    private var stopAfterSnapshot = false

    init() {
        do {
            try Wearables.configure()
            let wearables = Wearables.shared
            let selector = AutoDeviceSelector(wearables: wearables)
            self.selector = selector
            configured = true
            registrationState = wearables.registrationState
            deviceCount = wearables.devices.count
            eligible = selector.activeDevice != nil
        } catch {
            status = "SDK configuration: " + error.localizedDescription
        }
    }

    func observe() async {
        guard configured else { return }
        for await state in Wearables.shared.registrationStateStream() {
            registrationState = state
            if state != .registered { cameraPermission = "Not checked" }
        }
    }

    func observeDevices() async {
        guard configured else { return }
        for await devices in Wearables.shared.devicesStream() {
            deviceCount = devices.count
        }
    }

    func observeEligibility() async {
        guard let selector else { return }
        for await device in selector.activeDeviceStream() {
            eligible = device != nil
        }
    }

    func register() async {
        guard configured else { return }
        do {
            try await Wearables.shared.startRegistration()
            if !registered { status = "Complete registration in Meta AI." }
        } catch {
            status = "Registration: " + error.localizedDescription
        }
    }

    func unregister() async {
        guard configured else { return }
        stop()
        status = "Opening Meta AI to remove registration…"
        do {
            try await Wearables.shared.startUnregistration()
            status = "Complete unregistration in Meta AI, then register again."
        } catch {
            status = "Unregistration: " + error.localizedDescription
        }
    }

    func handle(_ url: URL) async {
        guard configured else { return }
        do {
            if try await Wearables.shared.handleUrl(url), session == nil, !connecting {
                status = Wearables.shared.registrationState == .registered ? "Registered with Meta AI." : "Meta AI callback received."
            }
        } catch {
            status = "Meta AI callback: " + error.localizedDescription
        }
    }

    func connect() {
        guard registered, !busy, connectionTask == nil, let selector else { return }
        connecting = true
        canUpdateGlassesApp = false
        status = "Searching for eligible glasses…"
        connectionTask = Task { [weak self] in
            guard let self else { return }
            await self.connectAndObserve(using: selector)
        }
        connectionTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, let self, self.connecting else { return }
            let message = self.sessionError.map(self.connectionMessage) ?? (
                self.session == nil
                ? self.connectionMessage(.noEligibleDevice)
                : "Glasses did not start a session in 25 seconds. Confirm they are connected in Meta AI and try again."
            )
            self.stop(message: message)
        }
    }

    private func connectAndObserve(using selector: AutoDeviceSelector) async {
        do {
            if selector.activeDevice == nil {
                for await selectedDevice in selector.activeDeviceStream() {
                    if selectedDevice != nil || Task.isCancelled { break }
                }
            }
            guard !Task.isCancelled else { return }

            let newSession: DeviceSession
            do {
                newSession = try Wearables.shared.createSession(deviceSelector: selector)
            } catch DeviceSessionError.noEligibleDevice {
                // The link can change between device selection and session creation.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                newSession = try Wearables.shared.createSession(deviceSelector: selector)
            }
            session = newSession
            status = "Starting glasses session…"
            let states = newSession.stateStream()
            let errors = newSession.errorStream()
            try newSession.start()
            async let stateObservation: Void = observeSessionStates(states, for: newSession)
            for await error in errors {
                guard !Task.isCancelled, session === newSession else { return }
                showConnectionError(error)
                if companionVisionID != nil, error == .dwaUnavailable {
                    stop(message: connectionMessage(error))
                    return
                }
            }
            await stateObservation
            guard !Task.isCancelled, session === newSession else { return }
            let message = sessionError.map(connectionMessage) ?? "Glasses session ended. Reconnect when the glasses are ready."
            stop(message: message)
        } catch let error as DeviceSessionError {
            guard !Task.isCancelled else { return }
            showConnectionError(error)
            stop(message: connectionMessage(error))
        } catch {
            guard !Task.isCancelled else { return }
            stop(message: "Glasses connection: " + error.localizedDescription)
        }
    }

    private func observeSessionStates(_ states: AsyncStream<DeviceSessionState>, for activeSession: DeviceSession) async {
        for await state in states {
            guard !Task.isCancelled, session === activeSession else { return }
            sessionState = state
            switch state {
            case .started:
                connectionTimeout?.cancel()
                connecting = false
                if sessionError == nil { status = "Glasses connected." }
            case .paused:
                frame = nil
                lastFrameTime = nil
                lastFrameCapturedAt = nil
                status = "Glasses session paused."
            case .idle, .starting, .stopping, .stopped:
                break
            }
        }
    }

    private func showConnectionError(_ error: DeviceSessionError) {
        if error != .dwaOutOfStuRange { sessionError = error }
        canUpdateGlassesApp = error == .datAppOnTheGlassesUpdateRequired
        status = connectionMessage(error)
    }

    private func connectionMessage(_ error: DeviceSessionError) -> String {
        switch error {
        case .noEligibleDevice:
            if Wearables.shared.devices.isEmpty {
                return "No glasses found. Check pairing in Meta AI, turn on Bluetooth, and open the glasses."
            }
            return "Meta AI knows about your glasses, but none are ready. Confirm the glasses are connected and the glasses developer app is installed."
        case .dwaUnavailable:
            return "Meta could not reach the DAT Wearables App on the glasses. Check the glasses connection and DAT app in Meta AI."
        case .notRegistered:
            return "Register JARVIS with Meta AI before connecting."
        case .datAppOnTheGlassesUpdateRequired:
            return "The glasses need a Device Access Toolkit update. Open Meta AI to update, then reconnect."
        default:
            return "Glasses connection: " + error.localizedDescription
        }
    }

    func resume() {
        guard sessionState == .paused else { return }
        session?.resume()
    }

    func updateGlassesApp() async {
        do {
            try await Wearables.shared.openDATGlassesAppUpdate()
        } catch {
            status = "Glasses update: " + error.localizedDescription
        }
    }

    func authorizeCamera() async {
        guard registered, !connecting, !busy, !previewing else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await requestCameraAccess()
        } catch {
            if registered { reportCameraAccessError(error) }
        }
    }

    private func requestCameraAccess(for activeSession: DeviceSession? = nil, allowPrompt: Bool = true) async throws -> Bool {
        cameraStatus = "Checking glasses camera permission…"
        let wearables = Wearables.shared
        let currentPermission: PermissionStatus?
        if allowPrompt {
            currentPermission = try? await wearables.checkPermissionStatus(.camera)
        } else {
            currentPermission = try await wearables.checkPermissionStatus(.camera)
        }
        guard registered, !Task.isCancelled, activeSession == nil || session === activeSession else { return false }
        let result: PermissionStatus
        if currentPermission == .granted {
            result = .granted
        } else if !allowPrompt {
            cameraPermission = "Not granted"
            cameraStatus = "Tap Request camera access in Meta AI before pairing."
            return false
        } else {
            cameraStatus = "Allow camera access in Meta AI."
            result = try await wearables.requestPermission(.camera)
        }
        guard registered, !Task.isCancelled, activeSession == nil || session === activeSession else { return false }
        cameraPermission = result == .granted ? "Granted" : "Denied"
        cameraStatus = result == .granted ? "Glasses camera access granted." : "Glasses camera permission denied."
        return result == .granted
    }

    private func reportCameraAccessError(_ error: Error) {
        cameraPermission = "Unavailable"
        cameraStatus = "Glasses camera permission: " + error.localizedDescription
    }

    // A preview ID belongs to one stream that already passed the SDK camera check.
    var availablePreviewID: UUID? {
        guard configured, Wearables.shared.registrationState == .registered,
              connected, previewing, cameraPermission == "Granted", !busy, !capturingSnapshot,
              companionVisionID == nil, latestCameraFrame() != nil else { return nil }
        return previewID
    }

    func companionPairingProblem() -> String? {
        guard configured else { return status }
        registrationState = Wearables.shared.registrationState
        guard registered else { return "Register JARVIS with Meta AI in the Glasses tab before pairing." }
        guard !connecting, !busy, !capturingSnapshot, companionVisionID == nil else {
            return "Finish the current glasses operation before pairing."
        }
        guard session == nil, !previewing else {
            return "In Glasses, use Share with Dot below a live preview, or disconnect before pairing from JARVIS."
        }
        return nil
    }

    // Called only from the explicit permission button. Do not serialize behind a silent query.
    func requestCompanionPermission() async -> String? {
        guard UIApplication.shared.applicationState == .active else { return "Return to JARVIS to request permission." }
        if let problem = companionPairingProblem() { return problem }
        busy = true
        defer { busy = false }
        do {
            try Task.checkCancellation()
            let answer = try await Wearables.shared.requestPermission(.camera)
            guard !Task.isCancelled, Wearables.shared.registrationState == .registered else {
                return "Permission unconfirmed. Check the JARVIS registration in Meta AI."
            }
            return answer == .granted ? nil : "Meta AI did not grant camera access. Sharing is off."
        } catch let error as PermissionError {
            switch error {
            case .requestInProgress: return "A Meta permission request is already open. Finish or close it in Meta AI."
            case .noDevice, .noDeviceWithConnection, .connectionError:
                return "Meta could not reach the glasses. Check their connection in Meta AI before requesting permission."
            case .requestTimeout: return "Meta AI timed out. Camera permission is unconfirmed."
            default: return "Camera permission unconfirmed. " + error.localizedDescription
            }
        } catch {
            return "Camera permission unconfirmed."
        }
    }

    func reserveCompanionVision(_ id: UUID, reusing preview: UUID? = nil) -> Bool {
        if let preview {
            guard availablePreviewID == preview else { return false }
        } else {
            guard companionPairingProblem() == nil else { return false }
            connect()
            guard connecting else { return false }
        }
        shareBegan = .now
        frame = nil
        lastFrameTime = nil
        lastFrameCapturedAt = nil
        companionVisionID = id
        return true
    }

    func releaseCompanionVision(_ id: UUID) {
        guard id == companionVisionID else { return }
        stop()
    }

    func startPreview(forCompanion id: UUID? = nil) async {
        guard id == companionVisionID, let session, connected, !busy, !previewing else { return }
        busy = true
        defer { busy = false }
        do {
            guard try await requestCameraAccess(for: session, allowPrompt: id == nil), connected, self.session === session else { return }
        } catch {
            if self.session === session { reportCameraAccessError(error) }
            return
        }
        do {
            let configuration = StreamConfiguration(videoCodec: .raw, resolution: .low, frameRate: 24)
            guard let camera = try session.addCamera(config: configuration) else {
                cameraStatus = "Glasses camera unavailable. Reconnect to try again."
                return
            }
            beginPreview(camera)
        } catch {
            if self.session === session { cameraStatus = "Glasses camera: " + error.localizedDescription }
        }
    }

    private func beginPreview(_ newCamera: Camera) {
        let id = UUID()
        previewID = id
        camera = newCamera
        previewing = true
        cameraStatus = "Starting glasses camera…"
        let stream = newCamera.stream
        cameraTokens = [
            stream.videoFramePublisher.listen { [weak self] value in
                let received = ContinuousClock().now
                let receivedAt = Date.now
                guard let self, let image = value.makeUIImage() else { return }
                Task { @MainActor in
                    self.acceptFrame(image, from: id, received: received, at: receivedAt)
                }
            },
            stream.statePublisher.listen { [weak self] state in
                guard let self else { return }
                Task { @MainActor in
                    guard self.previewID == id else { return }
                    self.handleStreamState(state)
                }
            },
            stream.errorPublisher.listen { [weak self] error in
                guard let self else { return }
                Task { @MainActor in
                    guard self.previewID == id else { return }
                    let message: String
                    switch error {
                    case .deviceNotConnected:
                        message = "Camera could not connect. Check Local Network access and accept the glasses Wi-Fi join prompt."
                    default:
                        message = "Glasses camera: " + error.localizedDescription
                    }
                    self.endPreview(message: message)
                }
            }
        ]
        previewTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, self.previewID == id else { return }
            self.endPreview(message: "No camera frames after 30 seconds. Check Local Network access and accept the glasses Wi-Fi join prompt.")
        }
        stream.start()
    }

    private func acceptFrame(_ image: UIImage, from id: UUID, received: ContinuousClock.Instant, at date: Date) {
        guard previewID == id, connected,
              shareBegan.map({ received > $0 }) ?? true,
              lastFrameTime.map({ received > $0 }) ?? true else { return }
        if frame == nil { cameraStatus = "Glasses camera live." }
        frame = image
        lastFrameTime = received
        lastFrameCapturedAt = date
        previewTimeout?.cancel()
    }

    private func handleStreamState(_ state: StreamState) {
        switch state {
        case .waitingForDevice:
            streamHasStarted = true
            cameraStatus = "Waiting for the glasses camera connection…"
        case .starting, .streaming:
            streamHasStarted = true
            if frame == nil { cameraStatus = "Waiting for the first camera frame…" }
        case .paused:
            frame = nil
            lastFrameTime = nil
            lastFrameCapturedAt = nil
            cameraStatus = "Glasses camera paused."
        case .stopping:
            frame = nil
            lastFrameTime = nil
            lastFrameCapturedAt = nil
        case .stopped:
            if streamHasStarted {
                endPreview(message: "Glasses camera stopped. Start preview to try again.")
            }
        }
    }

    func latestCameraFrame() -> UIImage? {
        guard connected, let lastFrameTime,
              lastFrameTime.duration(to: ContinuousClock().now) <= .seconds(2) else { return nil }
        return frame
    }

    func companionFrame(for id: UUID) -> (image: UIImage, received: ContinuousClock.Instant, at: Date)? {
        guard id == companionVisionID, let image = latestCameraFrame(),
              let received = lastFrameTime, let shareBegan, received > shareBegan, let at = lastFrameCapturedAt else { return nil }
        return (image, received, at)
    }

    /// Captures a new frame while JARVIS is in the foreground. This does not use the microphone.
    /// A connection or preview started only for this capture is stopped before the method returns.
    func captureSnapshot(timeout: Duration = .seconds(40)) async throws -> JarvisSnapshot {
        guard companionVisionID == nil, !capturingSnapshot, !busy else { throw SnapshotCaptureError.busy }
        guard configured else { throw SnapshotCaptureError.connection(status) }
        guard timeout >= .seconds(1), timeout <= .seconds(60) else {
            throw SnapshotCaptureError.timeout("Choose a capture timeout between 1 and 60 seconds.")
        }

        capturingSnapshot = true
        stopAfterSnapshot = false
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let foregroundDeadline = min(deadline, clock.now.advanced(by: .seconds(5)))
        var startedConnection = false
        var startedPreview = false
        var previewStartTask: Task<Void, Never>?
        var previewAttemptFinished = false
        var savedSnapshot = false
        defer {
            previewStartTask?.cancel()
            if startedConnection || stopAfterSnapshot {
                stop(message: savedSnapshot ? "Snapshot saved. Glasses disconnected." : "Snapshot capture stopped.")
            } else if startedPreview {
                stopPreview()
            }
            stopAfterSnapshot = false
            capturingSnapshot = false
        }

        // App Intents may execute during the transition into the foreground.
        while UIApplication.shared.applicationState != .active {
            try Task.checkCancellation()
            guard clock.now < foregroundDeadline else { throw SnapshotCaptureError.foregroundRequired }
            try await Task.sleep(for: .milliseconds(100))
        }
        let requestedAt = clock.now
        registrationState = Wearables.shared.registrationState
        guard registered else { throw SnapshotCaptureError.registrationRequired }

        if !connected {
            if sessionState == .paused {
                resume()
            } else if session == nil, !connecting {
                startedConnection = true
                connect()
            }
            while !connected {
                try checkCaptureCanContinue(until: deadline, waitingFor: "the glasses connection")
                if !connecting, session == nil || sessionState == .stopped {
                    throw SnapshotCaptureError.connection(status)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        if !previewing {
            startedPreview = true
            // Keep permission requests cancellable without making capture wait indefinitely.
            // requestCameraAccess checks cancellation before starting the camera.
            previewStartTask = Task { @MainActor in
                await self.startPreview()
                previewAttemptFinished = true
            }
        }

        while true {
            try checkCaptureCanContinue(until: deadline, waitingFor: "a fresh camera frame")
            guard connected else { throw SnapshotCaptureError.connection(status) }
            if let frameTime = lastFrameTime, frameTime >= requestedAt,
               let image = latestCameraFrame() {
                let snapshot = try JarvisSnapshotStore.save(image, capturedAt: lastFrameCapturedAt ?? .now)
                savedSnapshot = true
                return snapshot
            }
            if !previewing, previewAttemptFinished || !startedPreview {
                throw SnapshotCaptureError.camera(cameraStatus ?? "The glasses camera stopped before a fresh frame arrived.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func checkCaptureCanContinue(until deadline: ContinuousClock.Instant, waitingFor stage: String) throws {
        try Task.checkCancellation()
        guard UIApplication.shared.applicationState != .background else {
            throw SnapshotCaptureError.foregroundRequired
        }
        guard ContinuousClock().now < deadline else {
            throw SnapshotCaptureError.timeout(
                "Timed out waiting for \(stage). Check the glasses connection in Meta AI, Local Network access, and any glasses Wi-Fi join prompt."
            )
        }
    }

    private enum SnapshotCaptureError: LocalizedError {
        case busy, foregroundRequired, registrationRequired
        case connection(String), camera(String), timeout(String)

        var errorDescription: String? {
            switch self {
            case .busy:
                return "JARVIS is already preparing the glasses. Wait for that operation to finish before capturing a snapshot."
            case .foregroundRequired:
                return "Keep JARVIS open to capture a snapshot. If Meta AI asks for camera permission, finish that step, return to JARVIS, then capture again."
            case .registrationRequired:
                return "Open the Glasses tab and register JARVIS with Meta AI before capturing a snapshot."
            case .connection(let detail), .camera(let detail), .timeout(let detail):
                return detail
            }
        }
    }

    /// A foreground capture started by Home or Shortcuts can finish when this tab disappears.
    /// Its cleanup then ends the old preview instead of leaving the camera running off screen.
    func stopForViewDeparture() {
        guard companionVisionID == nil else { return }
        if capturingSnapshot {
            stopAfterSnapshot = true
        } else {
            stop()
        }
    }

    func stopPreview() {
        endPreview(message: nil)
    }

    private func endPreview(message: String?) {
        previewID = nil
        previewTimeout?.cancel()
        previewTimeout = nil
        let tokens = cameraTokens
        cameraTokens.removeAll()
        if !tokens.isEmpty {
            Task {
                for token in tokens { await token.cancel() }
            }
        }
        camera?.stop()
        camera = nil
        streamHasStarted = false
        frame = nil
        lastFrameTime = nil
        lastFrameCapturedAt = nil
        previewing = false
        cameraStatus = message
    }

    func stop(message: String = "Disconnected") {
        companionVisionID = nil
        shareBegan = nil
        connectionTimeout?.cancel()
        connectionTimeout = nil
        connectionTask?.cancel()
        connectionTask = nil
        connecting = false
        stopPreview()
        session?.stop()
        session = nil
        sessionError = nil
        sessionState = nil
        status = message
    }
}

struct GlassesView: View {
    let model: GlassesModel
    var onAttachToConversation: ((UIImage) -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var showDotSharing = false
    @State private var attachmentError: String?
    @State private var snapshotError: String?
    @State private var sharedSnapshot: JarvisSnapshot?
    @State private var snapshotTask: Task<Void, Never>?

    init(model: GlassesModel, onAttachToConversation: ((UIImage) -> Void)? = nil) {
        self.model = model
        self.onAttachToConversation = onAttachToConversation
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label(model.status, systemImage: "waveform.path.ecg")
                    Text("Registration: " + model.registration).font(.caption)
                    Text("Discovered devices: \(model.deviceCount) · Eligible: \(model.eligible ? "Yes" : "No")").font(.caption)
                    Text("Camera permission: " + model.cameraPermission).font(.caption)
                    if let cameraStatus = model.cameraStatus {
                        Text(cameraStatus).font(.caption)
                    }
                    if let frame = model.frame {
                        Image(uiImage: frame).resizable().scaledToFit().frame(maxHeight: 300)
                    } else {
                        RoundedRectangle(cornerRadius: 18).fill(.black)
                            .frame(height: 180)
                            .overlay { Label("No live camera feed", systemImage: "camera").foregroundStyle(.white) }
                    }
                    if CompanionSiteConfiguration.bundled?.media == .glasses {
                        DisclosureGroup("Share with Dot", isExpanded: $showDotSharing) {
                            if showDotSharing {
                                JarvisDotCompanionView(glasses: model, inlinePreview: true)
                            }
                        }
                    }
                    Button("1. Register with Meta AI") { Task { await model.register() } }
                        .disabled(!model.configured || model.registered || model.capturingSnapshot)
                    Button("Request camera access in Meta AI") { Task { await model.authorizeCamera() } }
                        .disabled(!model.registered || model.busy || model.connecting || model.previewing || model.capturingSnapshot)
                    Button(model.connecting ? "2. Connecting…" : "2. Connect glasses") { model.connect() }
                        .disabled(!model.registered || model.busy || model.connecting || model.sessionState != nil || model.capturingSnapshot)
                    if model.sessionState == .paused {
                        Button("Resume glasses session") { model.resume() }
                            .disabled(model.capturingSnapshot)
                    }
                    if model.canUpdateGlassesApp {
                        Button("Update glasses in Meta AI") { Task { await model.updateGlassesApp() } }
                            .disabled(model.capturingSnapshot)
                    }
                    Button("3. Allow camera and start preview") { Task { await model.startPreview() } }
                        .disabled(!model.connected || model.busy || model.previewing || model.capturingSnapshot)
                    Button(model.capturingSnapshot ? "Capturing snapshot…" : "Share snapshot", systemImage: "square.and.arrow.up") {
                        snapshotError = nil
                        snapshotTask = Task { @MainActor in
                            defer { snapshotTask = nil }
                            do {
                                sharedSnapshot = try await model.captureSnapshot()
                            } catch is CancellationError {
                                // Leaving this screen cancels an unfinished explicit capture.
                            } catch {
                                snapshotError = error.localizedDescription
                            }
                        }
                    }
                    .disabled(!model.configured || !model.registered || model.capturingSnapshot || model.busy)
                    if let snapshotError {
                        Text(snapshotError).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Capture a photo, then choose ChatGPT in the share sheet. You review where it goes.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let onAttachToConversation {
                        Button("Attach frame to conversation") {
                            guard let frame = model.latestCameraFrame() else {
                                attachmentError = "Wait for a fresh camera frame, then try again."
                                return
                            }
                            attachmentError = nil
                            onAttachToConversation(frame)
                        }
                        .disabled(!model.connected || model.frame == nil || model.capturingSnapshot)
                        if let attachmentError, model.frame != nil {
                            Text(attachmentError).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Button("Stop camera") { model.stopPreview() }.disabled(!model.previewing)
                    Button(model.connecting ? "Cancel connection" : "Disconnect", role: .destructive) { model.stop() }
                        .disabled(!model.connecting && model.sessionState == nil)
                    Button("Reset Meta registration", role: .destructive) { Task { await model.unregister() } }
                        .disabled(!model.configured || model.capturingSnapshot)
                    Text("The live preview stops when you leave this screen or lock your iPhone. Dot sharing requires owner pairing and a separate Start.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderedProminent)
                .padding()
            }
            .navigationTitle("JARVIS Vision")
            .sheet(item: $sharedSnapshot) { snapshot in
                JarvisSnapshotShareSheet(snapshot: snapshot, onComplete: { sharedSnapshot = nil })
            }
        }
        .task { await model.observe() }
        .task { await model.observeDevices() }
        .task { await model.observeEligibility() }
        .onDisappear {
            snapshotTask?.cancel()
            snapshotTask = nil
            attachmentError = nil
            showDotSharing = false
            model.stopForViewDeparture()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && model.previewing { model.stop() }
        }
    }
}
