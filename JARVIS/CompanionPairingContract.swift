import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum CompanionMedia: String {
    case pairing, synthetic, glasses

    var pairingProtocol: String { self == .glasses ? "jarvis-device-trial-pair-v1" : "jarvis-pair-review-v1" }
    var callbackHost: String { self == .glasses ? "device-trial" : "companion-auth" }
    var approvalPurpose: String { self == .glasses ? "device-trial-approved" : "owner-approved" }

    var requestPurpose: String {
        switch self {
        case .pairing: return "request"
        case .synthetic: return "synthetic-request"
        case .glasses: return "device-trial-request"
        }
    }
}

// The private Site project supplies these values at archive time.
struct CompanionSiteConfiguration {
    let viewer: URL
    let approval: URL
    let verificationKey: P256.Signing.PublicKey
    let callbackScheme: String
    let relay: URL?
    let media: CompanionMedia
    var closesAt: Date? = nil

    // Generated settings and the reviewed profile must agree before camera use.
    private static var approvedCameraDigest: String? {
        guard let file = Bundle.main.url(forResource: "ApprovedCompanionProfile", withExtension: "txt"),
              let value = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validated(viewer: String, approval: String, verificationKey: String,
                          callbackScheme: String, relay: String? = nil,
                          media: CompanionMedia = .pairing, closesUTC: String? = nil) -> Self? {
        func endpoint(_ value: String) -> URLComponents? {
            guard let u = URLComponents(string: value), u.scheme == "https",
                  let host = u.host, host.hasSuffix(".chatgpt.site"),
                  u.user == nil, u.password == nil, u.port == nil,
                  u.query == nil, u.fragment == nil, u.url != nil else { return nil }
            return u
        }
        guard let view = endpoint(viewer), let pair = endpoint(approval),
              view.host == pair.host, let viewURL = view.url, let pairURL = pair.url,
              let raw = CompanionPairingAttempt.decode(verificationKey), raw.count == 65,
              let key = try? P256.Signing.PublicKey(x963Representation: raw),
              !callbackScheme.isEmpty else { return nil }
        let exchange = relay.flatMap(endpoint)?.url
        guard (media == .pairing && relay == nil) || (media != .pairing && exchange != nil) else { return nil }
        var closesAt: Date?
        #if !DEBUG && !os(Linux)
        guard media != .synthetic else { return nil }
        #endif
        if media == .glasses {
            guard let exchange, let closesUTC, let date = ISO8601DateFormatter().date(from: closesUTC) else { return nil }
            closesAt = date
            let scope = [viewer, approval, exchange.absoluteString, verificationKey, closesUTC].joined(separator: "\n")
            let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
            guard digest == approvedCameraDigest else { return nil }
        }
        return Self(viewer: viewURL, approval: pairURL, verificationKey: key, callbackScheme: callbackScheme, relay: exchange, media: media, closesAt: closesAt)
    }

    static let bundled: Self? = {
        guard let file = Bundle.main.url(forResource: "CompanionSite", withExtension: "plist"),
              let data = try? Data(contentsOf: file),
              let values = try? PropertyListDecoder().decode([String: String].self, from: data),
              let viewer = values["viewer"], let approval = values["approval"],
              let pin = values["verificationKey"],
              let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]],
              let schemes = types.first?["CFBundleURLSchemes"] as? [String], let scheme = schemes.first else { return nil }
        guard let media = CompanionMedia(rawValue: values["media"] ?? "pairing") else { return nil }
        return validated(viewer: viewer, approval: approval, verificationKey: pin, callbackScheme: scheme, relay: values["relay"], media: media, closesUTC: values["closesUTC"])
    }()
}

// Only signed public evidence travels through the system browser. This receipt
// has no media, read, upload or camera-start semantics.
struct CompanionPairingAttempt {
    let id: String
    let issued: Int
    let origin: String
    private let deviceKey: P256.Signing.PrivateKey
    private let publicKey: String

    enum Failure: Error { case viewer, receipt, expired }

    let site: CompanionSiteConfiguration
    var callbackScheme: String { site.callbackScheme }

    init(site: CompanionSiteConfiguration, now: Date = .now) {
        self.site = site
        // Configuration has already rejected non-HTTPS origins, userinfo and ports.
        origin = "https://" + site.approval.host!.lowercased()
        issued = Int(now.timeIntervalSince1970)
        id = UUID().uuidString.lowercased()
        deviceKey = P256.Signing.PrivateKey()
        publicKey = Self.encode(deviceKey.publicKey.x963Representation)
    }

    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({ byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
        }) else { return nil }
        let normalized = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: normalized + String(repeating: "=", count: (4 - normalized.count % 4) % 4)),
              encode(bytes) == text else { return nil }
        return bytes
    }

    private func message(_ kind: String) -> Data {
        Data([site.media.pairingProtocol, kind, origin, id, String(issued), publicKey].joined(separator: "\n").utf8)
    }

    var matchCode: String {
        SHA256.hash(data: message(site.media.requestPurpose)).prefix(3).map { String(format: "%02X", $0) }.joined()
    }

    func signPacket(_ bytes: Data) throws -> Data {
        try deviceKey.signature(for: bytes).rawRepresentation
    }

    func page() throws -> URL {
        let signature = try deviceKey.signature(for: message(site.media.requestPurpose))
        var parts = URLComponents(url: site.approval, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "id", value: id), URLQueryItem(name: "issued", value: String(issued)),
            URLQueryItem(name: "key", value: publicKey),
            URLQueryItem(name: "proof", value: Self.encode(signature.rawRepresentation))
        ]
        return parts.url!
    }

    func verify(_ callback: URL, now: Date = .now) throws {
        let age = Int(now.timeIntervalSince1970) - issued
        guard (0..<120).contains(age) else { throw Failure.expired }
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme == site.callbackScheme, parts.host == site.media.callbackHost,
              parts.percentEncodedPath == "/complete", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, let fragment = parts.percentEncodedFragment,
              fragment.utf8.count == 89, fragment.hasPrefix("v1."),
              let data = Self.decode(String(fragment.dropFirst(3))),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: data),
              site.verificationKey.isValidSignature(signature, for: message(site.media.approvalPurpose)) else { throw Failure.receipt }
    }
}
