"""Validate a pinned release and emit version-only Compose overlays. No deployment I/O."""
import argparse
import json
from pathlib import Path
import re

FIELDS = ("LOVE_VERSION", "LOVE_BUILD", "LOVE_APK_VERSION")
PKG = "github.com/GByyhbot/love-space/backend-go/internal/service"
ASSET = "app-arm64-v8a-release.apk"


def validated(profile):
    env = profile["environment"]
    if set(env) != set(FIELDS):
        raise ValueError("expected just the three version keys")
    for key in ("LOVE_VERSION", "LOVE_APK_VERSION"):
        if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", env[key]) or env[key] == "0.0.0":
            raise ValueError("missing or invalid " + key)
    if not re.fullmatch(r"[0-9a-f]{7,40}-[0-9]{8}", env["LOVE_BUILD"]):
        raise ValueError("invalid build identity")
    tag = "app-v" + env["LOVE_APK_VERSION"]
    release = profile["release"]
    if release["tag_name"] != tag or release["draft"] is not False or release["prerelease"] is not False:
        raise ValueError("expected a published stable APK tag matching LOVE_APK_VERSION")
    assets = [item for item in release["assets"] if item["name"] == ASSET]
    url = f"https://github.com/GByyhbot/love-space/releases/download/{tag}/{ASSET}"
    if len(assets) != 1 or assets[0]["browser_download_url"] != url:
        raise ValueError("missing or ambiguous arm64 APK")
    asset = assets[0]
    proof = profile["download"]
    if (proof["status"] != 200 or not isinstance(asset["size"], int) or asset["size"] <= 0
            or proof["size"] != asset["size"] or proof["digest"] != asset["digest"]
            or not re.fullmatch(r"sha256:[0-9a-f]{64}", asset["digest"])):
        raise ValueError("download size or digest mismatch")
    return dict(env)


def overlay(profile, *, nas=False):
    env = validated(profile)
    services = ("love-go",) if nas else ("go", "py")
    return {"services": {name: {"environment": dict(env)} for name in services}}


def linker_args(profile):
    env = validated(profile)
    values = zip(("releaseWeb", "releaseBuild", "releaseAPK"), FIELDS)
    return ["-ldflags", " ".join(f"-X {PKG}.{var}={env[key]}" for var, key in values)]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", type=Path)
    parser.add_argument("--nas", action="store_true", help="target love-go only")
    args = parser.parse_args()
    print(json.dumps(overlay(json.loads(args.profile.read_text(encoding="utf-8")), nas=args.nas),
                     indent=2))
