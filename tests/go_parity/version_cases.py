"""Check status and redirects without following any external links."""
import http.client
import json


def check_versions(sides, enabled):
    web, apk = ("4.2.1", "3.8.7") if enabled else ("3.8.7", "3.8.7")
    direct = f"https://github.com/GByyhbot/love-space/releases/download/app-v{apk}/app-arm64-v8a-release.apk"
    for side in sides:
        client = http.client.HTTPConnection("127.0.0.1", side.instance.port, timeout=10)
        try:
            client.request("GET", "/api/status")
            response = client.getresponse()
            assert response.status == 200
            data = json.load(response)
            assert (data["version"], data["build"], data["apk_version"]) == (
                web, "abcdef0-20261230", apk), side.name
            assert data["apk_url_direct"] == direct
            assert data["apk_url"] == "/apk/download"
            for suffix in ("", "?direct=1"):
                client.request("GET", "/apk/download" + suffix)
                response = client.getresponse()
                response.read()
                target = direct
                if not suffix:
                    if data["apk_has_local"]:
                        target = f"/static/lovespace.apk?v={apk}"
                    elif enabled:
                        target = "https://mirror.example/" + direct
                assert response.status == 302 and response.getheader("Location") == target, side.name
        finally:
            client.close()
    print(f"PASS status, normal and direct APK redirects on both servers, web={web} apk={apk}")
