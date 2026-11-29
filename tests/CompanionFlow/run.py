"""Build the Linux-only fixture. Supply Swift, swift-crypto and the two private Worker checkouts."""
import os
import subprocess
import tempfile
from pathlib import Path

test = Path(__file__).resolve().parent
repo = test.parents[1]
swift = os.environ.get("SWIFTC", "swiftc")
crypto = Path(os.environ["SWIFT_CRYPTO"])
build = crypto / ".build/debug"

def member(source, marker):
    lines = source.splitlines(keepends=True)
    start = next(i for i, line in enumerate(lines) if line.startswith("    " + marker))
    end = next(i for i in range(start + 1, len(lines)) if lines[i].startswith("    }"))
    return "".join(lines[start:end + 1])

with tempfile.TemporaryDirectory() as raw:
    tmp = Path(raw)
    def generated(name, source):
        p = tmp / name
        p.write_text(source)
        return str(p)

    model = (repo / "JARVIS/GlassesView.swift").read_text()
    methods = ["private func acceptFrame(", "var availablePreviewID:", "func companionPairingProblem(", "func requestCompanionPermission(",
               "func reserveCompanionVision(", "func releaseCompanionVision(", "func latestCameraFrame(",
               "func companionFrame(", "func stopForViewDeparture("]
    fakes = (test / "Fakes.swift").read_text().replace("// INSERT_MODEL_METHODS", "\n".join(member(model, m) for m in methods))
    auth = (repo / "JARVIS/CompanionAuthorization.swift").read_text()
    # UIKit and Safari are substituted only in this executable. All coordinator logic executes.
    auth = auth.replace("import AuthenticationServices\n", "").replace("import UIKit\n", "")
    pub = (repo / "JARVIS/CompanionPublisher.swift").read_text()
    # The host's Linux FoundationNetworking doesn't trust per-process test CAs.
    # Use the same URLRequest and HTTPURLResponse with curl pinned to the disposable loopback CA.
    old = "Self.transport.data(for: request)"
    assert pub.count(old) == 1
    pub = pub.replace(old, "Loopback.send(request)")
    objects = [str(p) for lib in ["Crypto", "CryptoBoringWrapper", "CCryptoBoringSSL", "CCryptoBoringSSLShims"]
               for p in (build / (lib + ".build")).rglob("*.o")]
    cmd = [swift, "-I", str(build / "Modules"), "-I", str(crypto / "Sources/CCryptoBoringSSL/include"),
           "-I", str(crypto / "Sources/CCryptoBoringSSLShims/include"), generated("Fakes.swift", fakes),
           generated("Coordinator.swift", auth), generated("Publisher.swift", pub),
           str(repo / "JARVIS/CompanionPairingContract.swift"), str(test / "Loopback.swift"), str(test / "Driver.swift"),
           *objects, "-lstdc++", "-o", str(tmp / "driver")]
    subprocess.run(cmd, check=True)
    cert = tmp / "ca.pem"
    key = tmp / "key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-nodes", "-days", "1", "-subj", "/CN=JARVIS loopback fixture",
                    "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", str(key), "-out", str(cert)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(["node", str(test / "workers.mjs")], check=True, env=dict(os.environ,
                   FIXTURE_BINARY=str(tmp / "driver"), FIXTURE_CERT=str(cert), FIXTURE_KEY=str(key)))
