import SwiftUI
import UIKit
import Observation
import MWDATCore
import MWDATCamera

@MainActor @Observable
final class GlassesModel {
    var status = "Ready"
    var registration = "Unknown"
    var frame: UIImage?
    var connected = false
    var previewing = false
    var busy = false
    var configured = false
    private var session: DeviceSession?
    private var camera: Camera?
    private let tokens = ListenerTokenBag()
    private var sessionTask: Task<Void, Never>?
    init() {
        do { try Wearables.configure(); configured = true }
        catch { status = "SDK configuration: " + error.localizedDescription }
    }
    func observe() async {
        guard configured else { return }
        for await state in Wearables.shared.registrationStateStream() {
            registration = String(describing: state)
        }
    }
    func register() async {
        guard configured else { return }
        do { try await Wearables.shared.startRegistration(); status = "Registration requested" }
        catch { status = error.localizedDescription }
    }
    func handle(_ url: URL) async {
        guard configured else { return }
        do { _ = try await Wearables.shared.handleUrl(url); status = "Meta callback received" }
        catch { status = error.localizedDescription }
    }
    func connect() {
        guard configured, session == nil else { return }
        do {
            let s = try Wearables.shared.createSession(deviceSelector: AutoDeviceSelector(wearables: Wearables.shared))
            let states = s.stateStream()
            session = s
            try s.start()
            status = "Connecting to glasses"
            sessionTask = Task { [weak self] in
                for await state in states {
                    guard let self, !Task.isCancelled else { return }
                    self.connected = state == .started
                    self.status = "Session: " + String(describing: state)
                    if state == .stopped { self.stop(); return }
                }
            }
        } catch { session = nil; status = error.localizedDescription }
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
                    if let frame = model.frame {
                        Image(uiImage: frame).resizable().scaledToFit()
                    } else {
                        RoundedRectangle(cornerRadius: 18).fill(.black)
                            .aspectRatio(9/16, contentMode: .fit)
                            .overlay { Label("No live camera feed", systemImage: "camera").foregroundStyle(.white) }
                    }
                    Button("1. Register with Meta AI") { Task { await model.register() } }.disabled(!model.configured)
                    Button("2. Connect glasses") { model.connect() }.disabled(!model.configured || model.connected)
                    Button("3. Allow camera and start preview") { Task { await model.startPreview() } }.disabled(!model.connected || model.busy || model.previewing)
                    Button("Stop camera") { model.stopPreview() }.disabled(!model.previewing)
                    Button("Disconnect", role: .destructive) { model.stop() }
                    Text("Live preview only. Frames are not saved or sent to AI.").font(.footnote).foregroundStyle(.secondary)
                }.buttonStyle(.borderedProminent).padding()
            }.navigationTitle("JARVIS Vision")
        }
        .task { await model.observe() }
        .onDisappear { model.stop() }
        .onChange(of: scenePhase) { _, phase in if phase == .background && model.previewing { model.stop() } }
    }
}