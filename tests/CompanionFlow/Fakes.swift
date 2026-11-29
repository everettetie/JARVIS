// Linux-only framework boundary for the offline integration test.
import Foundation

enum AppState { case active, inactive, background }
final class UIWindow {}
typealias ASPresentationAnchor = UIWindow
enum SceneState { case foregroundActive }
final class UIWindowScene {
    let activationState = SceneState.foregroundActive
    let keyWindow: UIWindow? = UIWindow()
}
@MainActor final class UIApplication {
    static let shared = UIApplication()
    var applicationState = AppState.active
    var connectedScenes: [Any] = [UIWindowScene()]
}
@MainActor protocol ASWebAuthenticationPresentationContextProviding {}
@MainActor final class ASWebAuthenticationSession {
    static var page: URL?
    static var respond: ((URL?, Error?) -> Void)?
    weak var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding & AnyObject)?
    var prefersEphemeralWebBrowserSession = false
    let url: URL
    let callback: (URL?, Error?) -> Void
    init(url: URL, callbackURLScheme: String, completionHandler: @escaping (URL?, Error?) -> Void) {
        self.url = url
        callback = completionHandler
    }
    func start() -> Bool { Self.page = url; Self.respond = callback; return true }
    func cancel() {}
}
enum RegistrationState { case registered, unavailable }
enum Permission { case camera }
enum PermissionStatus { case granted, denied }
enum PermissionError: Error { case noDevice, noDeviceWithConnection, connectionError, requestInProgress, requestTimeout, internalError }
@MainActor final class Wearables {
    static let shared = Wearables()
    var registrationState = RegistrationState.registered
    var requests = 0
    var answer: CheckedContinuation<PermissionStatus, Error>?
    func requestPermission(_ permission: Permission) async throws -> PermissionStatus {
        requests += 1
        precondition(answer == nil)
        return try await withCheckedThrowingContinuation { answer = $0 }
    }
    func finish(_ result: Result<PermissionStatus,Error>) {
        answer?.resume(with: result)
        answer = nil
    }
}
typealias UIImage = Data
enum Source { case glasses }
struct JarvisAttachment {
    var image: UIImage
    var source: Source
    func jpegData(maxEdge: Int, maxBytes: Int) throws -> Data {
        precondition(image.count <= maxBytes)
        return image
    }
}
@MainActor final class GlassesModel {
    var configured = true, connecting = false, busy = false, capturingSnapshot = false
    var registrationState = RegistrationState.registered
    var registered: Bool { registrationState == .registered }
    var connected = false, previewing = false, stopAfterSnapshot = false
    var session: UUID?, companionVisionID: UUID?, previewID: UUID?
    var frame: UIImage?, lastFrameTime: ContinuousClock.Instant?, lastFrameCapturedAt: Date?
    var shareBegan: ContinuousClock.Instant?
    var status = "Ready", cameraStatus: String?, cameraPermission = "Not checked"
    var connections = 0, streamStarts = 0
    func connect() { connections += 1; connecting = true; session = UUID() }
    func startPreview(forCompanion id: UUID?) async { streamStarts += 1; previewing = true; previewID = UUID() }
    func startLocal(_ image: Data) {
        precondition(!previewing)
        connections += 1; streamStarts += 1
        session = UUID(); previewID = UUID(); connected = true; previewing = true; cameraPermission = "Granted"
        receive(image)
    }
    var previewTimeout: Task<Void, Never>?
    func receive(_ image: Data) {
        guard let id = previewID else { return }
        acceptFrame(image, from: id, received: .now, at: .now)
    }
    func queuedFrame(_ image: Data) -> () -> Void {
        let id = previewID!, received = ContinuousClock.now, date = Date.now
        return { self.acceptFrame(image, from: id, received: received, at: date) }
    }
    func stop(message: String = "Disconnected") {
        previewID = nil; session = nil; companionVisionID = nil; shareBegan = nil
        frame = nil; lastFrameTime = nil; lastFrameCapturedAt = nil
        connecting = false; connected = false; previewing = false; status = message
    }
    // The runner inserts the real reservation, permission, freshness and departure methods here.
    // INSERT_MODEL_METHODS
}
