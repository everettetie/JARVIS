import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@main
struct CompanionPublisherFixture {
    static func emit(_ object: [String:Any]) throws {
        try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }

    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 6, let viewer = URL(string: args[1]), let endpoint = URL(string: args[2]),
              endpoint.scheme == "https", endpoint.host == "127.0.0.1",
              let rawKey = CompanionPairingAttempt.decode(args[3]) else { fatalError("Private loopback fixture required") }
        let trust = try P256.Signing.PublicKey(x963Representation: rawKey)
        // Loopback TLS is available exclusively in this standalone fixture target.
        let media: CompanionMedia = ProcessInfo.processInfo.environment["FIXTURE_DEVICE_TRIAL"] == "1" ? .glasses : .synthetic
        let site = CompanionSiteConfiguration(viewer: viewer, approval: viewer, verificationKey: trust,
            callbackScheme: ProcessInfo.processInfo.environment["FIXTURE_CALLBACK_SCHEME"] ?? "fixture", relay: endpoint, media: media)
        precondition(CompanionSiteConfiguration.validated(viewer: viewer.absoluteString,
            approval: viewer.absoluteString, verificationKey: args[3], callbackScheme: "fixture",
            relay: viewer.absoluteString, media: .glasses) == nil)
        let phone = CompanionPairingAttempt(site: site)
        try emit(["page": try phone.page().absoluteString, "code": phone.matchCode])
        guard let line = readLine(), let callback = URL(string: line) else { fatalError("Missing approval") }
        try phone.verify(callback)
        let device = CompanionPublisher(phone: phone)!
        var frame = try Data(contentsOf: URL(fileURLWithPath: args[4]))
        try emit(["verified":true])
        while let command = readLine() {
            do {
                switch command {
                case "ping": try await emit(["requested": device.ping()])
                case "start": _ = try await device.start(); try emit(["started":true])
                case "poll-empty":
                    var pending = false
                    try await device.poll { pending = true; return nil }
                    try emit(["awaitingFrame": pending])
                case "poll": try await device.poll { .init(jpeg: frame, capturedAt: .now) }; try emit(["polled":true])
                case "move": frame = try Data(contentsOf: URL(fileURLWithPath: args[5])); try emit(["moved":true])
                case "unlisted":
                    // A valid synthetic JPEG with a harmless JPEG comment and a different digest.
                    frame.insert(contentsOf: [0xff,0xfe,0,4,65,66], at: 2)
                    try emit(["changed":true])
                case "stop": await device.stop(); try emit(["stopped":true]); return
                default: fatalError("Unknown test operation")
                }
            } catch { try emit(["rejected":true, "errorType":String(describing: type(of:error)), "errorCode":(error as NSError).code]) }
        }
        await device.stop()
    }
}
