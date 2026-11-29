#!/bin/sh
set -eu
# The private workflow supplies public-to-the-app settings. Never echo them.
cd "${CI_PRIMARY_REPOSITORY_PATH:?}"
exec python3 - <<'PY'
import base64
import hashlib
import json
from datetime import datetime, timezone
import os
import plistlib
import re
import shutil
import sys
from pathlib import Path
from urllib.parse import urlsplit

# One redacted, release-workflow-scoped setting makes profile changes atomic.
settings = os.environ
if "JARVIS_SITE_PROFILE" in settings:
    try:
        profile = json.loads(settings["JARVIS_SITE_PROFILE"])
        required = {"JARVIS_SITE_VIEWER", "JARVIS_SITE_APPROVAL", "JARVIS_SITE_RELAY",
                    "JARVIS_SITE_PUBLIC_KEY", "JARVIS_SITE_CLOSES_UTC", "JARVIS_SITE_MEDIA"}
        if not isinstance(profile, dict) or set(profile) != required or not all(isinstance(v, str) for v in profile.values()):
            raise ValueError()
        settings = profile
    except (ValueError, TypeError):
        sys.exit("Invalid private release profile.")

def endpoint(name):
    value = settings.get(name, "")
    if not re.fullmatch(r"https://[a-z0-9.-]+\.chatgpt\.site(?:/[A-Za-z0-9._~/-]*)?", value):
        sys.exit(f"Invalid or missing private workflow setting {name}.")
    return value

viewer = endpoint("JARVIS_SITE_VIEWER")
approval = endpoint("JARVIS_SITE_APPROVAL")
pin = settings.get("JARVIS_SITE_PUBLIC_KEY", "")
if urlsplit(viewer).netloc != urlsplit(approval).netloc:
    sys.exit("Viewer and pairing approval must use the same HTTPS origin.")
if not re.fullmatch(r"[A-Za-z0-9_-]{87}", pin):
    sys.exit("The public verification key is missing or malformed.")
key = base64.urlsafe_b64decode(pin + "=")
x = int.from_bytes(key[1:33], "big")
y = int.from_bytes(key[33:], "big")
p = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff
b = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b
if (base64.urlsafe_b64encode(key).rstrip(b"=").decode() != pin or key[0] != 4 or
        x >= p or y >= p or (y*y - x*x*x + 3*x - b) % p != 0):
    sys.exit("Invalid P-256 public verification key.")
values = dict(viewer=viewer, approval=approval, verificationKey=pin)
media = settings.get("JARVIS_SITE_MEDIA", "pairing")
if os.environ.get("CI_XCODEBUILD_ACTION") == "archive" and media != "glasses":
    sys.exit("An internal glasses archive requires the reviewed real-device profile.")
if media in ("synthetic", "glasses"):
    values.update(media=media, relay=endpoint("JARVIS_SITE_RELAY"))
    if media == "glasses":
        closes = settings.get("JARVIS_SITE_CLOSES_UTC", "")
        try:
            cutoff = datetime.strptime(closes, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        except ValueError:
            sys.exit("Missing or invalid trial cutoff.")
        if cutoff <= datetime.now(timezone.utc):
            sys.exit("Device trial is closed.")
        values["closesUTC"] = closes
        scope = "\n".join([viewer, approval, values["relay"], pin, closes]).encode()
        approved = Path("JARVIS/ApprovedCompanionProfile.txt").read_text().strip()
        if hashlib.sha256(scope).hexdigest() != approved:
            sys.exit("The private workflow settings do not match the reviewed glasses profile.")
elif media != "pairing" or settings.get("JARVIS_SITE_RELAY"):
    sys.exit("Unknown media mode or relay supplied without a matching media mode.")
if media == "synthetic":
    for name in ("synthetic-red-left.jpg", "synthetic-blue-right.jpg"):
        shutil.copyfile(Path("tests/Fixtures") / name, Path("JARVIS") / name)
destination = Path("JARVIS/CompanionSite.plist")
with destination.open("xb") as stream:
    plistlib.dump(values, stream)
PY
