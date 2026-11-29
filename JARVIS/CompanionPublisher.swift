import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private final class CompanionNoRedirect: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor
final class CompanionPublisher {
    enum Failure: Error { case endpoint, protocolError, stopped, rejected(Int), expiredLease }
    struct Frame {
        let jpeg: Data
        let capturedAt: Date
    }

    private static let fixtures: Set<String> = [
        "4eb28b17fac8e84d912321dc8d559162f932596fa6fef5169fa9c790f8a26a26",
        "2616f3921636f5e39c30e7a2a256d92fa28812bff44bc2c832916f38b9b478fe"
    ]
    private let protocolName: String

    private let phone: CompanionPairingAttempt
    private let trust: P256.Signing.PublicKey
    private let endpoint: URL
    private let audience: String
    private static let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 6
        return URLSession(configuration: config, delegate: CompanionNoRedirect(), delegateQueue: nil)
    }()
    private var seen = Set<String>()
    private var ended = false
    private var stopSent = false
    private var deadline: ContinuousClock.Instant?

    init?(phone: CompanionPairingAttempt) {
        guard let endpoint = phone.site.relay, phone.site.media != .pairing else { return nil }
        protocolName = phone.site.media == .synthetic ? "jarvis-synthetic-v1" : "jarvis-device-trial-v1"
        self.phone = phone
        self.trust = phone.site.verificationKey
        self.endpoint = endpoint
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.path = ""
        audience = parts.url!.absoluteString
    }

    private func post(_ op: String, _ data: [String: Any] = [:]) async throws -> [String: Any] {
        if op != "stop" {
            guard !ended else { throw Failure.stopped }
            if let cutoff = phone.site.closesAt, Date.now >= cutoff { throw Failure.expiredLease }
        }
        let fields: [Any] = [protocolName, phone.origin, audience, "phone", phone.id, op,
                             Int(Date().timeIntervalSince1970 * 1000), UUID().uuidString.lowercased(), data]
        let bytes = try JSONSerialization.data(withJSONObject: fields)
        let proof = try phone.signPacket(bytes)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "msg": CompanionPairingAttempt.encode(bytes), "sig": CompanionPairingAttempt.encode(proof)])
        #if canImport(FoundationNetworking)
        let (response, metadata) = try await Self.transport.data(for: request)
        #else
        let (stream, metadata) = try await Self.transport.bytes(for: request)
        guard metadata.expectedContentLength <= 92000 else { throw Failure.protocolError }
        var response = Data()
        for try await byte in stream {
            guard response.count < 92000 else { throw Failure.protocolError }
            response.append(byte)
        }
        #endif
        guard let http = metadata as? HTTPURLResponse, http.url == endpoint else { throw Failure.protocolError }
        // A reader can time out while this phone prepares its response. The next
        // signed poll checks the session independently.
        if op == "reply" && http.statusCode == 410 { return ["accepted": false] }
        guard http.statusCode == 200 else { throw Failure.rejected(http.statusCode) }
        guard http.mimeType == "application/json", response.count <= 92000,
              let json = try JSONSerialization.jsonObject(with: response) as? [String: Any] else { throw Failure.protocolError }
        return json
    }

    func ping() async throws -> Bool { try await post("ping")["requested"] as? Bool == true }

    func start() async throws -> Duration {
        guard !ended, deadline == nil else { throw Failure.stopped }
        let reply = try await post("start")
        let now = Int(Date().timeIntervalSince1970 * 1000)
        guard !ended else { throw Failure.stopped }
        guard let expires = reply["expires"] as? Int else { throw Failure.protocolError }
        guard expires > now else { throw Failure.expiredLease }
        let cutoff = phone.site.closesAt.map { Int($0.timeIntervalSince1970 * 1000) } ?? expires
        guard cutoff > now else { throw Failure.expiredLease }
        let lease = Duration.milliseconds(min(60000, min(cutoff, expires) - now))
        deadline = ContinuousClock().now.advanced(by: lease)
        return lease
    }

    func invalidate() {
        ended = true
        deadline = nil
    }

    func stop() async {
        guard !stopSent else { return }
        stopSent = true
        invalidate()
        _ = try? await post("stop")
    }

    func poll(onHeartbeat: () -> Void = {}, onAcceptedFrame: () -> Void = {},
              frame: () async throws -> Frame?) async throws {
        guard let deadline, !ended, ContinuousClock().now < deadline else { throw Failure.stopped }
        try Task.checkCancellation()
        let pending = try await post("pending")
        try Task.checkCancellation()
        guard !ended, ContinuousClock.now < deadline else { throw Failure.stopped }
        guard let tickets = pending["tickets"] as? [[String: String]], tickets.count <= 2 else { throw Failure.protocolError }
        onHeartbeat()
        for ticket in tickets {
            guard !ended, ContinuousClock().now < deadline else { throw Failure.stopped }
            guard let raw = ticket["msg"], raw.count < 2048, let bytes = CompanionPairingAttempt.decode(raw),
                  let proof = ticket["sig"].flatMap(CompanionPairingAttempt.decode),
                  let sig = try? P256.Signing.ECDSASignature(rawRepresentation: proof),
                  trust.isValidSignature(sig, for: bytes),
                  let a = try JSONSerialization.jsonObject(with: bytes) as? [Any], a.count == 9,
                  a[0] as? String == protocolName, a[1] as? String == phone.origin,
                  a[2] as? String == audience, a[3] as? String == "site", a[4] as? String == phone.id,
                  a[5] as? String == "read", let at = a[6] as? Int, let id = a[7] as? String,
                  UUID(uuidString: id) != nil, let data = a[8] as? [String: Any],
                  let until = data["until"] as? Int, let lane = data["lane"] as? String,
                  ["dot","viewer"].contains(lane), let pub = data["pub"] as? String,
                  let publicBytes = Data(base64Encoded: pub) else { throw Failure.protocolError }
            let now = Int(Date().timeIntervalSince1970 * 1000)
            guard at <= now+500, until > now, until <= at+4000,
                  seen.count < 240, !seen.contains(id) else { continue }
            try Task.checkCancellation()
            guard let sample = try await frame() else { continue }
            let captured = Int(sample.capturedAt.timeIntervalSince1970 * 1000)
            let sendTime = Int(Date().timeIntervalSince1970 * 1000)
            guard captured >= now, captured <= sendTime + 500, sendTime < until else { continue }
            let jpeg = sample.jpeg
            if phone.site.media == .synthetic {
                let hash = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
                guard Self.fixtures.contains(hash) else { continue }
            }
            guard jpeg.count <= 48000, jpeg.starts(with: [255,216]), jpeg.suffix(2) == Data([255,217]) else { throw Failure.protocolError }
            let sender = P256.KeyAgreement.PrivateKey()
            let reader = try P256.KeyAgreement.PublicKey(x963Representation: publicBytes)
            let secret = try sender.sharedSecretFromKeyAgreement(with: reader)
            let key = secret.withUnsafeBytes { SymmetricKey(data: Data($0)) }
            let sealed = try AES.GCM.seal(jpeg, using: key, authenticating: Data(id.utf8))
            let envelope = ["iv": sealed.nonce.withUnsafeBytes { Data($0).base64EncodedString() },
                            "pub": sender.publicKey.x963Representation.base64EncodedString(),
                            "cipher": (sealed.ciphertext + sealed.tag).base64EncodedString()]
            guard !ended, ContinuousClock().now < deadline else { throw Failure.stopped }
            var reply: [String: Any] = ["id": id, "captured": captured, "envelope": envelope]
            if phone.site.media == .glasses { reply["source"] = "glasses" }
            // A poll can precede camera readiness. Retry that signed ticket until
            // a fresh sample is available or the original ticket expires.
            guard Date.now.timeIntervalSince1970 * 1000 < Double(until),
                  seen.insert(id).inserted else { continue }
            let response = try await post("reply", reply)
            try Task.checkCancellation()
            guard !ended, ContinuousClock.now < deadline else { throw Failure.stopped }
            guard let accepted = response["accepted"] as? Bool else { throw Failure.protocolError }
            if accepted { onAcceptedFrame() }
        }
    }
}
