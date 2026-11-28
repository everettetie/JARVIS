import Foundation
import SwiftUI
import UIKit
import Observation
import MWDATCore
import MWDATCamera

@MainActor @Observable
final class GlassesModel {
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

    var connected: Bool { sessionState == .started }
    var registered: Bool { registrationState == .registered }
    var registration: String { registrationState.map { String(describing: $0) } ?? "Unknown" }

    private var selector: AutoDeviceSelector?
    private var session: DeviceSession?
    private var sessionError: DeviceSessionError?
    private var connectionTask: Task<Void, Never>?
    private var connectionTimeout: Task<Void, Never>?
    private var camera: Camera?
    private var cameraTokens: [any AnyListenerToken] = []
    private var previewTimeout: Task<Void, Never>?
    private var previewID: UUID?
    private var lastFrameTime: ContinuousClock.Instant?
    private var streamHasStarted = false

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

    private func requestCameraAccess(for activeSession: DeviceSession? = nil) async throws -> Bool {
        cameraStatus = "Checking glasses camera permission…"
        let wearables = Wearables.shared
        let currentPermission = try? await wearables.checkPermissionStatus(.camera)
        guard registered, !Task.isCancelled, activeSession == nil || session === activeSession else { return false }
        let result: PermissionStatus
        if currentPermission == .granted {
            result = .granted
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

    func startPreview() async {
        guard let session, connected, !busy, !previewing else { return }
        busy = true
        defer { busy = false }
        do {
            guard try await requestCameraAccess(for: session), connected, self.session === session else { return }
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
                guard let self, let image = value.makeUIImage() else { return }
                Task { @MainActor in
                    guard self.previewID == id, self.connected else { return }
                    if self.frame == nil { self.cameraStatus = "Glasses camera live." }
                    self.frame = image
                    self.lastFrameTime = ContinuousClock().now
                    self.previewTimeout?.cancel()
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
            cameraStatus = "Glasses camera paused."
        case .stopping:
            frame = nil
            lastFrameTime = nil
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
        previewing = false
        cameraStatus = message
    }

    func stop(message: String = "Disconnected") {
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
    @State private var attachmentError: String?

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
                    Button("1. Register with Meta AI") { Task { await model.register() } }
                        .disabled(!model.configured || model.registered)
                    Button("Request camera access in Meta AI") { Task { await model.authorizeCamera() } }
                        .disabled(!model.registered || model.busy || model.connecting || model.previewing)
                    Button(model.connecting ? "2. Connecting…" : "2. Connect glasses") { model.connect() }
                        .disabled(!model.registered || model.busy || model.connecting || model.sessionState != nil)
                    if model.sessionState == .paused {
                        Button("Resume glasses session") { model.resume() }
                    }
                    if model.canUpdateGlassesApp {
                        Button("Update glasses in Meta AI") { Task { await model.updateGlassesApp() } }
                    }
                    Button("3. Allow camera and start preview") { Task { await model.startPreview() } }
                        .disabled(!model.connected || model.busy || model.previewing)
                    if let onAttachToConversation {
                        Button("Attach frame to conversation") {
                            guard let frame = model.latestCameraFrame() else {
                                attachmentError = "Wait for a fresh camera frame, then try again."
                                return
                            }
                            attachmentError = nil
                            onAttachToConversation(frame)
                        }
                        .disabled(!model.connected || model.frame == nil)
                        if let attachmentError, model.frame != nil {
                            Text(attachmentError).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Button("Stop camera") { model.stopPreview() }.disabled(!model.previewing)
                    Button(model.connecting ? "Cancel connection" : "Disconnect", role: .destructive) { model.stop() }
                        .disabled(!model.connecting && model.sessionState == nil)
                    Button("Reset Meta registration", role: .destructive) { Task { await model.unregister() } }
                        .disabled(!model.configured)
                    Text("Live preview stays on this iPhone.").font(.footnote).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderedProminent)
                .padding()
            }
            .navigationTitle("JARVIS Vision")
        }
        .task { await model.observe() }
        .task { await model.observeDevices() }
        .task { await model.observeEligibility() }
        .onDisappear {
            attachmentError = nil
            model.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && model.previewing { model.stop() }
        }
    }
}
