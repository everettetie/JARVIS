import Foundation
import FoundationNetworking

enum Loopback {
    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, url.host == "127.0.0.1", url.scheme == "https",
              url.path == "/exchange", let body = request.httpBody,
              let certificate = ProcessInfo.processInfo.environment["FIXTURE_CERT"] else {
            throw URLError(.badURL)
        }

        let output = Pipe(), input = Pipe(), process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = [
            "--silent", "--noproxy", "*", "--cacert", certificate, "--max-time", "6",
            "-H", "Content-Type: application/json", "--data-binary", "@-",
            "--write-out", "\\n%{http_code}", url.absoluteString
        ]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: body)
        try input.fileHandleForWriting.close()
        let raw = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0, let newline = raw.lastIndex(of: 10),
              let code = Int(String(decoding: raw.suffix(from: newline + 1), as: UTF8.self)),
              let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            throw URLError(.cannotConnectToHost)
        }
        return (Data(raw.prefix(upTo: newline)), response)
    }
}
