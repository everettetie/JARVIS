#!/bin/sh
set -eu
[ "${CI_XCODEBUILD_ACTION:-}" = archive ] || exit 0
[ "${CI_XCODEBUILD_EXIT_CODE:-0}" = 0 ] || exit 0
cd "${CI_PRIMARY_REPOSITORY_PATH:?}"
exec python3 - <<'PY'
import hashlib
import os
import plistlib
import sys
from pathlib import Path

apps = list((Path(os.environ["CI_ARCHIVE_PATH"]) / "Products/Applications").glob("*.app"))
if len(apps) != 1:
    sys.exit("Could not identify the archived application.")
app = apps[0]
try:
    def plist(path):
        return plistlib.loads(path.read_bytes())
    packaged = plist(app / "CompanionSite.plist")
    approved = (app / "ApprovedCompanionProfile.txt").read_text().strip()
    data = "\n".join(packaged[k] for k in ("viewer", "approval", "relay", "verificationKey", "closesUTC")).encode()
    matches = (packaged.get("media") == "glasses" and not list(app.glob("synthetic-*.jpg")) and
               packaged == plist(Path("JARVIS/CompanionSite.plist")) and
               approved == Path("JARVIS/ApprovedCompanionProfile.txt").read_text().strip() and
               hashlib.sha256(data).hexdigest() == approved)
except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException):
    sys.exit("The archive is missing a usable glasses profile.")
if not matches:
    sys.exit("The archived glasses profile does not match this reviewed revision.")
print("Verified the real-device profile in the archived application.")
PY
