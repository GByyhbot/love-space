"""Run against an empty test instance with a locally generated, silent MP4 fixture."""

import os
from pathlib import Path

import httpx
from parity_392 import HEADERS, ORIGIN, PASSWORD, session_cookie, wait_ready
from playwright.sync_api import sync_playwright


def main():
    assert wait_ready()
    clip = Path(os.environ.get("WATCH_TEST_CLIP", ".tmp/qa-video/clip.mp4"))
    with (
        httpx.Client(base_url=ORIGIN, headers=HEADERS) as a,
        httpx.Client(base_url=ORIGIN, headers=HEADERS) as b,
    ):
        ra = a.post("/api/setup", json={"username": "play_a", "name": "小兔", "password": PASSWORD})
        rb = b.post(
            "/api/join",
            json={
                "username": "play_b",
                "name": "小熊",
                "password": PASSWORD,
                "token": a.post("/api/invite").json()["token"],
            },
        )
        cookies = [session_cookie(a, ra), session_cookie(b, rb)]
        mid = (
            a.post("/api/media", files={"file": ("test.mp4", clip.read_bytes(), "video/mp4")})
            .raise_for_status()
            .json()["id"]
        )
        a.post(
            "/api/records",
            json={
                "kind": "post",
                "body": {"content": "测试视频", "media": [mid]},
                "client_id": "playback-1",
            },
        ).raise_for_status()

        def room():
            return a.get("/api/watch").raise_for_status().json()

        with sync_playwright() as pw:
            browsers, pages, errors = [], [], []
            for channel, cookie in zip(["chrome", "msedge"], cookies):
                browser = pw.chromium.launch(channel=channel)
                browsers.append(browser)
                ctx = browser.new_context(
                    viewport={"width": 1366, "height": 900}, service_workers="block"
                )
                ctx.add_cookies([cookie])
                p = ctx.new_page()
                p.set_default_timeout(9000)
                p.on("pageerror", lambda e: errors.append(str(e)))
                p.goto(ORIGIN + "/#watch/room")
                p.wait_for_selector(".watch-stage")
                pages.append(p)
                print(channel, browser.version, flush=True)

            left, right = pages
            out = Path("test-results/watch-desktop")
            out.mkdir(parents=True, exist_ok=True)
            left.click("[data-action=watch-nav][data-id=browse]")
            left.click("[data-action=watch-pick-media]")
            left.wait_for_function('()=>document.querySelector("#watch-video")?.readyState>=1')
            right.reload()
            right.wait_for_function('()=>document.querySelector("#watch-video")?.readyState>=1')
            for page in pages:
                assert page.eval_on_selector("#watch-video", "v=>v.duration>=17")
            left.eval_on_selector("#watch-video", "v=>{v.currentTime=6;v.playbackRate=1.5}")
            left.wait_for_function('()=>!document.querySelector("#watch-video").seeking')
            left.click("[data-action=watch-sync-push]")
            left.wait_for_timeout(350)
            print("room position", room().get("position"), flush=True)
            right.click("[data-action=watch-sync-pull]")
            right.wait_for_timeout(450)
            actual = right.eval_on_selector("#watch-video", "v=>[v.currentTime,v.playbackRate]")
            print("pull", actual, flush=True)
            assert abs(actual[0] - 6) < 0.3 and actual[1] == 1.5, actual
            left.eval_on_selector(
                "#watch-video",
                "async v=>{await v.play();await new Promise(r=>setTimeout(r,170));v.pause()}",
            )
            left.wait_for_timeout(1000)
            assert room()["playing"] is False, "short pause dropped"
            left.eval_on_selector("#watch-video", "v=>v.play()")
            left.wait_for_timeout(350)
            assert room()["playing"]
            right.click("[data-action=watch-sync-pull]")
            right.wait_for_function('()=>!document.querySelector("#watch-video").paused')
            right.wait_for_timeout(1100)
            times = [
                p.eval_on_selector(
                    "#watch-video", "v=>[v.currentTime,v.getVideoPlaybackQuality().totalVideoFrames]"
                )
                for p in pages
            ]
            print("playback", times, flush=True)
            assert all(t > 6.5 and f > 1 for t, f in times) and abs(times[0][0] - times[1][0]) < 1.8
            left.eval_on_selector("#watch-video", "v=>v.pause()")
            left.wait_for_timeout(500)
            right.click("[data-action=watch-sync-pull]")
            right.wait_for_function('()=>document.querySelector("#watch-video").paused')
            left.click("[data-action=watch-nav][data-id=browse]")
            left.click("[data-action=watch-capy-browse][data-pid=demo]")
            left.click("[data-action=watch-capy-detail][data-id=test1]")
            left.wait_for_function('()=>document.querySelector("#watch-video")?.readyState>=1')
            assert room()["source_type"] == "capy"
            right.reload()
            for page in pages:
                page.wait_for_function('()=>document.querySelector("#watch-video")?.readyState>=1')
                assert page.eval_on_selector(
                    "#watch-video", 'v=>v.src.includes("/stream/1") && v.duration>=17'
                )
            left.eval_on_selector("#watch-video", "async v=>{v.currentTime=9;await v.play()}")
            left.wait_for_timeout(500)
            right.click("[data-action=watch-sync-pull]")
            right.wait_for_function(
                '()=>document.querySelector("#watch-video")?.currentTime>9.3 && !document.querySelector("#watch-video").paused'
            )
            left.screenshot(path=out / "chrome.png")
            right.screenshot(path=out / "edge.png")
            print("PASS fixture catalog, selection, authenticated video stream and seek", flush=True)
            # A failed stream should offer recovery without resetting the room.
            right.route("**/stream/1", lambda route: route.fulfill(status=503, body="offline"), times=1)
            right.eval_on_selector("#watch-video", "v=>v.load()")
            right.locator(".watch-error").wait_for()
            right.screenshot(path=out / "offline.png")
            right.locator(".watch-error").get_by_text("重试", exact=True).click()
            right.wait_for_function('()=>document.querySelector("#watch-video")?.readyState>=1')
            assert not right.locator(".watch-error").count()
            print("PASS stream error and retry", flush=True)
            assert not errors, errors
            for browser in browsers:
                browser.close()
    print("PASS Chrome + Edge playback")


if __name__ == "__main__":
    main()
