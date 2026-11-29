import Foundation
import Crypto

@main struct Driver {
    @MainActor static func main() async throws {
        let argv = CommandLine.arguments
        let pin = try P256.Signing.PublicKey(x963Representation: CompanionPairingAttempt.decode(argv[3])!)
        let page = URL(string: argv[1])!
        let scheme = URL(string: argv[6])!.scheme!
        let site = CompanionSiteConfiguration(viewer: page, approval: page, verificationKey: pin,
            callbackScheme: scheme, relay: URL(string: argv[2])!, media: .glasses,
            closesAt: Date.now.addingTimeInterval(600))
        let samples = try argv[4...5].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let auth = CompanionAuthorization(), model = GlassesModel()
        let sdk = Wearables.shared
        var feed: Task<Void,Never>?
        var queuedFrame: (() -> Void)?
        while let command = await Task.detached(operation: { readLine() }).value {
            switch command {
            case "preview": model.startLocal(samples[0])
            case "red", "blue":
                feed?.cancel()
                let sample = samples[command == "red" ? 0 : 1]
                feed = Task {
                    while !Task.isCancelled && model.previewing {
                        model.receive(sample)
                        do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                    }
                }
            case "freeze": feed?.cancel()
            case "queue-frame": queuedFrame = model.queuedFrame(samples[1])
            case "deliver-queued": queuedFrame?(); queuedFrame = nil
            case "lose-device": feed?.cancel(); model.stop(message: "DAT connection lost.")
            case "replace": feed?.cancel(); model.stop(); model.startLocal(samples[0])
            case "permission": auth.requestPermission(site: site, glasses: model)
            case "grant": sdk.finish(.success(.granted))
            case "deny": sdk.finish(.success(.denied))
            case "disconnected": sdk.finish(.failure(PermissionError.noDeviceWithConnection))
            case "in-progress": sdk.finish(.failure(PermissionError.requestInProgress))
            case "pair":
                auth.prepare(site: site, glasses: model, preview: model.availablePreviewID)
                auth.continueInBrowser()
            case "start": auth.start(model)
            case "stop": auth.cancel()
            case "background":
                UIApplication.shared.applicationState = .background
                auth.leaveForeground(background: true)
                if model.previewing { model.stop() }
            case "inactive":
                UIApplication.shared.applicationState = .inactive
                auth.leaveForeground(background: false)
            case "foreground": UIApplication.shared.applicationState = .active
            case "device-ready":
                precondition(model.connecting)
                model.connecting = false
                model.connected = true
            case "tab": auth.cancel(); model.stopForViewDeparture()
            case "status": break
            case "quit": return
            default:
                guard command.hasPrefix(scheme + "://") else { fatalError("Unknown fixture command") }
                ASWebAuthenticationSession.respond?(URL(string: command), nil)
            }
            await Task.yield()
            let report: [String:Any] = ["status": auth.status, "relay": auth.relayStatus,
                "consent": String(describing: auth.consent), "requests": sdk.requests,
                "pendingPermission": sdk.answer != nil, "busy": model.busy,
                "approved": auth.confirmed, "running": auth.running, "starting": auth.starting,
                "accepted": auth.frameAccepted,
                "owned": model.companionVisionID != nil, "preview": model.previewing,
                "localFrame": model.frame != nil,
                "connections": model.connections, "streams": model.streamStarts,
                "page": ASWebAuthenticationSession.page?.absoluteString ?? "", "code": auth.matchCode ?? ""]
            try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: report) + Data([10]))
        }
    }
}
