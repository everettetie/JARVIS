import SwiftUI
import UIKit
import Observation
import MWDATCore
import MWDATCamera

@MainActor @Observable
final class GlassesModel {
    var status = "Ready"
    var registration = "Unknown"
    var deviceCount = 0
    var eligible = false
    var permission = "Not checked"
    var frame: UIImage?
    var connected = false
    var connecting = false
    private var connectionTimeout: Task<Void, Never>?
    private var selector: AutoDeviceSelector?
    var previewing = false
    var busy = false
    var configured = false
    private var session: DeviceSession?
    private var camera: Camera?
    private let tokens = ListenerTokenBag()
    private var sessionTask: Task<Void, Never>?
    init() {
        do { try Wearables.configure(); selector = AutoDeviceSelector(wearables: Wearables.shared); configured = true }
        catch { status = "SDK configuration: " + error.localizedDescription }
    }
    func observe() async {
        guard configured else { return }
        for await state in Wearables.shared.registrationStateStream() {
            registration = String(describing: state)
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
    func authorizeCamera() async {
        guard configured, !busy else { return }
        busy = true
        defer { busy = false }
        status = "Checking camera access…"
        do {
            if let current = try? await Wearables.shared.checkPermissionStatus(.camera), current == .granted {
                permission = "Granted"; status = "Camera access granted"; return
            }
            let result = try await Wearables.shared.requestPermission(.camera)
            permission = result == .granted ? "Granted" : "Denied"
            status = "Camera access: " + permission
        } catch {
            permission = "Error: " + error.localizedDescription
            status = permission
        }
    }
    func register() async {
        guard configured else { return }
        do { try await Wearables.shared.startRegistration(); status = "Registration requested" }
        catch { status = error.localizedDescription }
    }
    func unregister() async {
        guard configured else { status = "SDK not configured"; return }
        stop()
        status = "Opening Meta AI to remove registration…"
        do {
            try await Wearables.shared.startUnregistration()
            status = "Unregistration requested. Complete it in Meta AI, then register again."
        } catch {
            status = "Unregistration: " + error.localizedDescription
        }
    }
    func handle(_ url: URL) async {
        guard configured else { return }
        do { _ = try await Wearables.shared.handleUrl(url); status = "Meta callback received" }
        catch { status = error.localizedDescription }
    }
    func connect() {
        guard configured else { status = "SDK not configured"; return }
        if session != nil { stop() }
        status = "Searching for glasses…"
        connecting = true
        do {
            guard let selected = selector, eligible else {
                connecting = false
                status = "No eligible glasses yet. Request camera access and check discovery below."
                return
            }
            let s = try Wearables.shared.createSession(deviceSelector: selected)
            let states = s.stateStream()
            session = s
            status = "Connecting to glasses"
            sessionTask = Task { [weak self] in
                for await state in states {
                    guard let self, !Task.isCancelled else { return }
                    self.connected = state == .started
                    self.status = "Session: " + String(describing: state)
                    if self.connected { self.connecting = false; self.connectionTimeout?.cancel() }
                    if state == .stopped && !self.connecting { self.stop(); return }
                }
            }
            try s.start()
            connectionTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, !self.connected else { return }
                self.stop()
                self.status = "No glasses session after 25 seconds. Check Meta AI connection and retry."
            }
        } catch { stop(); status = "Connection error: " + error.localizedDescription }
    }
    func startPreview() async {
        guard let session, connected, !busy, !previewing else { return }
        busy = true
        defer { busy = false }
        do {
            if try await Wearables.shared.checkPermissionStatus(.camera) != .granted {
                guard try await Wearables.shared.requestPermission(.camera) == .granted else {
                    status = "Camera permission denied"; return
                }
            }
            guard connected, self.session != nil else { return }
            guard let c = try session.addCamera(config: StreamConfiguration(videoCodec: .raw, resolution: .low, frameRate: 24)) else {
                status = "Camera unavailable"; return
            }
            camera = c
            c.stream.videoFramePublisher.listen { [weak self] value in
                guard let image = value.makeUIImage() else { return }
                Task { @MainActor in
                    guard let self, self.previewing else { return }
                    self.frame = image
                }
            }.store(in: tokens)
            c.stream.statePublisher.listen { [weak self] state in
                Task { @MainActor in self?.status = "Camera: " + String(describing: state) }
            }.store(in: tokens)
            c.stream.errorPublisher.listen { [weak self] error in
                Task { @MainActor in self?.status = error.localizedDescription }
            }.store(in: tokens)
            previewing = true
            c.stream.start()
        } catch { status = error.localizedDescription }
    }
    func stopPreview() {
        previewing = false
        tokens.clear()
        camera?.stop()
        camera = nil
        frame = nil
    }
    func stop() {
        connectionTimeout?.cancel()
        connectionTimeout = nil
        connecting = false
        stopPreview()
        sessionTask?.cancel()
        sessionTask = nil
        session?.stop()
        session = nil
        connected = false
        status = "Disconnected"
    }
}

struct GlassesView: View {
    let model: GlassesModel
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label(model.status, systemImage: "waveform.path.ecg")
                    Text("Registration: " + model.registration).font(.caption)
                    Text(model.connected ? "Device session connected" : "Device session not connected").font(.caption)
                    Text("Discovered devices: " + String(model.deviceCount) + " | Eligible: " + (model.eligible ? "Yes" : "No")).font(.caption)
                    Text("Camera permission: " + model.permission).font(.caption)
                    if let frame = model.frame {
                        Image(uiImage: frame).resizable().scaledToFit().frame(maxHeight: 300)
                    } else {
                        RoundedRectangle(cornerRadius: 18).fill(.black)
                            .frame(height: 180)
                            .overlay { Label("No live camera feed", systemImage: "camera").foregroundStyle(.white) }
                    }
                    Button("1. Register with Meta AI") { Task { await model.register() } }.disabled(!model.configured)
                    Button("Request camera access in Meta AI") { Task { await model.authorizeCamera() } }.disabled(!model.configured || model.busy)
                    Button(model.connecting ? "2. Connecting… (tap to retry)" : "2. Connect glasses") { model.connect() }.disabled(!model.configured || model.connected)
                    Button("3. Allow camera and start preview") { Task { await model.startPreview() } }.disabled(!model.connected || model.busy || model.previewing)
                    Button("Stop camera") { model.stopPreview() }.disabled(!model.previewing)
                    Button("Disconnect", role: .destructive) { model.stop() }
                    Button("Reset Meta registration", role: .destructive) { Task { await model.unregister() } }.disabled(!model.configured)
                    Text("Live preview only. Frames are not saved or sent to AI.").font(.footnote).foregroundStyle(.secondary)
                }.buttonStyle(.borderedProminent).padding()
            }.navigationTitle("JARVIS Vision")
        }
        .task { await model.observe() }
        .task { await model.observeDevices() }
        .task { await model.observeEligibility() }
        .onDisappear { model.stop() }
        .onChange(of: scenePhase) { _, phase in if phase == .background && model.previewing { model.stop() } }
    }
}