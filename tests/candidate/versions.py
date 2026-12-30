"""No network or real release credentials are used here."""
import copy
import runpy
from pathlib import Path
import sys

policy = runpy.run_path(str(Path(sys.argv[1]) / "candidate" / "release.py"))
asset = policy["ASSET"]
sha = "sha256:" + "a" * 64
env = dict(LOVE_VERSION="4.2.1", LOVE_BUILD="abcdef0-20261230", LOVE_APK_VERSION="3.8.7")
data = dict(environment=env, download=dict(status=200, digest=sha, size=42),
            release=dict(tag_name="app-v3.8.7", draft=False, prerelease=False, assets=[
                dict(name=asset, digest=sha, size=42,
                     browser_download_url="https://github.com/GByyhbot/love-space/releases/download/app-v3.8.7/" + asset)]))
assert policy["overlay"](data, nas=True) == {"services": {"love-go": {"environment": env}}}
assert policy["overlay"](data) == {"services": {k: {"environment": env} for k in ("go", "py")}}
flags = policy["linker_args"](data)
assert flags[0] == "-ldflags" and all("=" + v in flags[1] for v in env.values())

for group, key, bad in [
        ("environment", "LOVE_VERSION", "dev"), ("environment", "LOVE_BUILD", "local"),
        ("environment", "LOVE_APK_VERSION", ""), ("environment", "LOVE_APK_VERSION", "0.0.0"),
        ("environment", "LOVE_VERSION", "1.2.3 -X other=bad"),
        ("environment", "RUN_WORKER", "true"), ("release", "tag_name", "app-v3.9.2"),
        ("release", "draft", True), ("release", "prerelease", True), ("release", "assets", []),
        ("download", "size", 1), ("download", "digest", "sha256:" + "0" * 64),
        ("download", "status", 404)]:
    broken = copy.deepcopy(data)
    broken[group][key] = bad
    try:
        policy["validated"](broken)
    except ValueError:
        continue
    raise AssertionError(f"accepted invalid {group}.{key}")
print("PASS release overlay, scoped keys, linker metadata and 13 negative cases")
