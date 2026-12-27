"""Test-only offline Capy upstream for watch_playback.py, using the app's MockTransport seam."""

import os
import re
from pathlib import Path

import httpx

from app import dramas
from app.main import app

__all__ = ["app"]

clip = Path(os.environ.get("WATCH_TEST_CLIP", ".tmp/qa-video/clip.mp4")).read_bytes()


def respond(request):
    path = request.url.path
    if path.endswith("/providers"):
        return httpx.Response(
            200,
            json={
                "providers": [
                    {"id": "demo", "title": "测试源", "capabilities": ["browse", "detail", "playback"]}
                ]
            },
        )
    if path.endswith("/browse"):
        return httpx.Response(200, json={"items": [{"id": "test1", "title": "测试短片"}]})
    if path.endswith("/items/test1"):
        return httpx.Response(
            200,
            json={
                "id": "test1",
                "title": "测试短片",
                "episodes": [{"mediaUrl": "https://cdn.example/clip.mp4"}],
            },
        )
    if path == "/clip.mp4":
        headers = {"Content-Type": "video/mp4", "Accept-Ranges": "bytes"}
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", request.headers.get("range", ""))
        if match:
            start = int(match[1])
            end = min(int(match[2] or len(clip) - 1), len(clip) - 1)
            if start > end:
                return httpx.Response(416)
            headers["Content-Range"] = f"bytes {start}-{end}/{len(clip)}"
            return httpx.Response(206, content=clip[start : end + 1], headers=headers)
        return httpx.Response(200, content=clip, headers=headers)
    return httpx.Response(200, json={})


dramas._transport = httpx.MockTransport(respond)
