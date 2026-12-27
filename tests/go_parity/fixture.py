"""Synthetic data preparation for the isolated parity environment.

The baseline server is the only writer.  Two deterministic phases are seeded
through the real HTTP API; between them the server is stopped and the data
directory is snapshotted with the SQLite online backup API.  Only the cookie
sessions and the small test configuration file (``secret.key``) are kept
as-is; side files (``-wal``/``-shm``) are never copied so both servers start
from consistent, identical copies.
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import shutil
import sqlite3
import struct
import time
import zlib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

from .http_client import Session
from .runner import Instance, free_port, start_python_instance, stop_instance

PASSWORD = "parity-secret-123"
ADMIN = {"username": "parity_lover1", "name": "小兔"}
PARTNER = {"username": "parity_lover2", "name": "小熊"}
USERS = {"a": ADMIN["username"], "b": PARTNER["username"]}

# Two disjoint timestamp ranges: phase 1 rows are backdated into RANGE_1,
# phase 2 rows into RANGE_2, so both phases can be identified unambiguously.
RANGE_1 = (1704000000.0, 1741000000.0)  # 2023-12-31 .. 2025-03
RANGE_2 = (1762000000.0, 1798000000.0)  # 2025-11 .. 2026-12


class FixtureError(RuntimeError):
    """Raised when the baseline refuses or breaks while seeding."""


class PrepareError(RuntimeError):
    """Raised when a data directory snapshot cannot be produced."""


# ---------------------------------------------------------------------------
# Media content
# ---------------------------------------------------------------------------

def _chunk(kind: bytes, payload: bytes) -> bytes:
    crc = zlib.crc32(kind + payload) & 0xFFFFFFFF
    return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", crc)


def make_png(width: int = 8, height: int = 8, rgb: tuple[int, int, int] = (200, 80, 120)) -> bytes:
    """Return a small valid RGB PNG."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            raw.extend(((rgb[0] + x) & 0xFF, (rgb[1] + y) & 0xFF, rgb[2]))
    data = b"\x89PNG\r\n\x1a\n"
    data += _chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    data += _chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    data += _chunk(b"IEND", b"")
    return data


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# ---------------------------------------------------------------------------
# Baseline HTTP writer
# ---------------------------------------------------------------------------

class Writer:
    """Cookie session bound to the baseline seeding server."""

    def __init__(self, base_url: str, session: Session | None, tag: str):
        self.base_url = base_url
        self.session = session or Session(base_url, timeout=60.0)
        self.tag = tag

    def request(
        self,
        method: str,
        path: str,
        *,
        json_body: Any = None,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
        expected: set[int] | None = None,
        label: str = "",
    ) -> tuple[int, dict[str, str], bytes]:
        hdrs = {"X-Love-Space": "1"}
        if headers:
            hdrs.update(headers)
        if json_body is not None:
            body = json.dumps(json_body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        response = self.session.request(method, path, headers=hdrs, body=body)
        ok = expected or {200}
        if response.status not in ok:
            raise FixtureError(
                f"[{self.tag}] {label or path}: {method} {path} -> {response.status} {response.text()[:300]}"
            )
        return response.status, response.headers_dict(), response.body

    def json(self, method: str, path: str, json_body: Any = None, *, expected: set[int] | None = None,
             label: str = "", headers: dict[str, str] | None = None) -> Any:
        _, _, raw = self.request(method, path, json_body=json_body, expected=expected, label=label, headers=headers)
        return json.loads(raw.decode("utf-8"))

    def upload(self, filename: str, content: bytes, mime: str, *, extra: dict[str, str] | None = None) -> dict[str, Any]:
        boundary = "----parity" + sha256_hex(filename.encode() + content)[:16]
        parts: list[bytes] = []
        for name, value in (extra or {}).items():
            parts.append(
                f"--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n".encode("utf-8")
            )
        parts.append(
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\n"
            f"Content-Type: {mime}\r\n\r\n".encode("utf-8") + content + b"\r\n"
        )
        parts.append(f"--{boundary}--\r\n".encode("utf-8"))
        _, _, raw = self.request(
            "POST",
            "/api/media",
            body=b"".join(parts),
            headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
            expected={200},
            label=f"upload {filename}",
        )
        result = json.loads(raw.decode("utf-8"))
        if not result.get("id"):
            raise FixtureError(f"[{self.tag}] upload returned no id: {result}")
        return result


# ---------------------------------------------------------------------------
# Data directory digest and snapshot
# ---------------------------------------------------------------------------

@dataclass
class DirDigest:
    files: dict[str, str] = field(default_factory=dict)

    def as_dict(self) -> dict[str, str]:
        return dict(sorted(self.files.items()))

    def diff(self, other: "DirDigest") -> list[str]:
        changes: list[str] = []
        for rel, digest in self.files.items():
            if rel not in other.files:
                changes.append(f"removed:{rel}")
            elif other.files[rel] != digest:
                changes.append(f"modified:{rel}")
        for rel in other.files:
            if rel not in self.files:
                changes.append(f"added:{rel}")
        return changes

    def __len__(self) -> int:
        return len(self.files)

    def __bool__(self) -> bool:
        return bool(self.files)


def _is_sqlite_side_file(name: str) -> bool:
    return name.endswith(("-wal", "-shm", "-journal"))


def _is_sqlite_db(path: Path) -> bool:
    name = path.name.lower()
    if _is_sqlite_side_file(name):
        return False
    if name.endswith(".db") or name.endswith(".sqlite") or name.endswith(".sqlite3"):
        return True
    # detect by magic for extension-less files
    try:
        with path.open("rb") as handle:
            return handle.read(16) == b"SQLite format 3\x00"
    except OSError:
        return False


def digest_data_dir(data_dir: str | Path, *, ignore: Iterable[str] = ()) -> DirDigest:
    """SHA-256 of every regular file under ``data_dir`` (relative POSIX path)."""
    root = Path(data_dir)
    digest = DirDigest()
    if not root.exists():
        return digest
    ignored = tuple(ignore)
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(root).as_posix()
        if any(rel == item or rel.startswith(item.rstrip("/") + "/") for item in ignored):
            continue
        digest.files[rel] = hashlib.sha256(path.read_bytes()).hexdigest()
    return digest


@dataclass
class PreparedData:
    """Snapshot of the baseline data directory captured between the phases."""

    source_dir: Path
    target_dir: Path
    sqlite_files: list[str]
    files: dict[str, str]

    def summary(self) -> str:
        return f"{len(self.files)} files, sqlite={self.sqlite_files}"


def _sqlite_backup(src_path: Path, dst_path: Path) -> None:
    dst_path.parent.mkdir(parents=True, exist_ok=True)
    if dst_path.exists():
        dst_path.unlink()
    src = sqlite3.connect(str(src_path), timeout=30)
    try:
        dst = sqlite3.connect(str(dst_path))
        try:
            src.backup(dst)
            dst.execute("PRAGMA journal_mode=DELETE")
            dst.commit()
        finally:
            dst.close()
    finally:
        src.close()


def prepare_data(
    source_dir: str | Path,
    target_dir: str | Path,
    keep_extra: tuple[str, ...] = ("secret.key",),
) -> PreparedData:
    """Create a consistent, isolated copy of a stopped baseline data directory.

    SQLite databases go through the online backup API (never ``shutil.copy``),
    WAL/SHM side files are left behind, and only ``keep_extra`` files are
    copied literally (a tiny test configuration file only).  If the source
    contains nothing re-creatable besides kept files the snapshot is rejected.
    """
    source = Path(source_dir)
    target = Path(target_dir)
    if not source.is_dir():
        raise PrepareError(f"source data dir does not exist: {source}")
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True, exist_ok=True)

    sqlite_files: list[str] = []
    kept: dict[str, str] = {}
    recreated = 0
    for path in sorted(source.rglob("*")):
        rel = path.relative_to(source).as_posix()
        if path.is_dir():
            (target / rel).mkdir(parents=True, exist_ok=True)
            continue
        if not path.is_file():
            continue
        if _is_sqlite_db(path):
            _sqlite_backup(path, target / rel)
            sqlite_files.append(rel)
            kept[rel] = hashlib.sha256((target / rel).read_bytes()).hexdigest()
            recreated += 1
            continue
        if rel in keep_extra:
            (target / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, target / rel)
            kept[rel] = hashlib.sha256((target / rel).read_bytes()).hexdigest()
            continue
        # regenerated/non-portable runtime data (logs, tmp, media copies) is not copied
    missing = [name for name in keep_extra if not (target / name).is_file()]
    if missing:
        raise PrepareError(f"expected file(s) missing from source data dir: {missing}")
    if recreated == 0:
        raise PrepareError(f"no SQLite database copied from {source} (files={sorted(p.name for p in source.iterdir())})")
    return PreparedData(source_dir=source, target_dir=target, sqlite_files=sqlite_files, files=kept)


def copy_snapshot(prepared: PreparedData, target_dir: str | Path) -> PreparedData:
    """Clone a prepared snapshot into a fresh directory."""
    target = Path(target_dir)
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(prepared.target_dir, target)
    files = digest_data_dir(target).as_dict()
    return PreparedData(source_dir=prepared.source_dir, target_dir=target, sqlite_files=list(prepared.sqlite_files), files=files)


# ---------------------------------------------------------------------------
# Local database helpers (used only while the seeding server is stopped or
# on validation copies; never against a server that is serving traffic)
# ---------------------------------------------------------------------------

def _love_db(data_dir: Path) -> sqlite3.Connection:
    path = data_dir / "love.db"
    conn = sqlite3.connect(str(path), timeout=30)
    conn.row_factory = sqlite3.Row
    return conn


def _media_dir_for(row: sqlite3.Row, data_dir: Path) -> Path:
    zone = row["zone"] if row["zone"] else "inbox"
    mime = row["mime"]
    month = dt.datetime.fromtimestamp(row["created"], dt.timezone.utc).strftime("%Y-%m")
    folder = data_dir / "media" / zone
    if zone in ("chat", "timeline", "album", "private"):
        kind = "image" if mime.startswith("image/") else ("video" if mime.startswith("video/") else "voice")
        return folder / kind / month
    return folder / month


def _original_path(row: sqlite3.Row, data_dir: Path) -> Path:
    folder = _media_dir_for(row, data_dir)
    name = row["id"] + row["ext"]
    if row["zone"] == "music" and row["mime"].startswith("audio/"):
        music_file = row["music_file"] if "music_file" in row.keys() else None
        if music_file:
            return folder / music_file
    return folder / name


def _backdate_rows(data_dir: Path, updates: list[tuple[str, float, dict[str, Any]]]) -> None:
    """Apply timestamp overrides (and optional flags) to seeded rows.

    ``updates`` entries are ``(table, timestamp, where_dict, set_dict)`` where
    ``where_dict`` identifies the row and ``set_dict`` holds extra columns.
    """
    if not updates:
        return
    by_table: dict[str, list[Any]] = {}
    for item in updates:
        by_table.setdefault(item[0], []).append(item)
    for table, items in by_table.items():
        if table == "period":
            db_path = data_dir / "period.db"
        else:
            db_path = data_dir / "love.db"
        if not db_path.is_file():
            raise FixtureError(f"missing database {db_path} for table {table}")
        conn = sqlite3.connect(str(db_path), timeout=30)
        conn.row_factory = sqlite3.Row
        try:
            for item in items:
                _table, timestamp, where, extra = _unpack_update(item)
                assignments = ["created=?"]
                params: list[Any] = [timestamp]
                if table != "media":
                    assignments.append("updated=?")
                    params.append(timestamp)
                for key, value in (extra or {}).items():
                    assignments.append(f"{key}=?")
                    params.append(value)
                params.extend(where.values())
                sql = (
                    f"UPDATE {table} SET {', '.join(assignments)} WHERE "
                    + " AND ".join(f"{key}=?" for key in where)
                )
                conn.execute(sql, params)
            conn.commit()
        finally:
            conn.close()


def _unpack_update(item: tuple[Any, ...]) -> tuple[str, float, dict[str, Any], dict[str, Any]]:
    if len(item) == 4:
        return item  # type: ignore[return-value]
    table, timestamp, where = item
    return table, timestamp, where, {}


# ---------------------------------------------------------------------------
# Seeding phases
# ---------------------------------------------------------------------------

class Phase:
    """Collects created rows and applies their backdated timestamps."""

    def __init__(self, phase: int, range_ts: tuple[float, float]):
        self.phase = phase
        self.range_ts = range_ts
        self.index = 0
        self.pending: list[tuple[str, float, dict[str, Any]]] = []
        self.state: dict[str, Any] = {}

    def next_ts(self) -> float:
        lo, hi = self.range_ts
        value = lo + self.index * 600.0 + self.phase * 120.0
        self.index += 1
        if value >= hi:
            raise FixtureError("timestamp range exhausted")
        return value

    def queue_ts(self, table: str, row_id: str, extra: dict[str, Any] | None = None) -> float:
        ts = self.next_ts()
        where: dict[str, Any] = {"id": row_id}
        if extra:
            where.update(extra)
        self.pending.append((table, ts, where))
        return ts

    def flush(self, data_dir: Path) -> None:
        _backdate_rows(data_dir, self.pending)
        self.pending.clear()


class Seeder:
    def __init__(self, base_url: str, phase: Phase, admin: Writer, partner: Writer, data_dir: Path):
        self.base_url = base_url
        self.phase = phase
        self.admin = admin
        self.partner = partner
        self.data_dir = data_dir
        self.state = phase.state

    def who(self, actor: str) -> Writer:
        return self.admin if actor == "a" else self.partner

    def record(self, actor: str, kind: str, body: dict[str, Any], label: str = "", *, ts: float | None = None,
               table: str = "records", extra: dict[str, Any] | None = None, queue: bool = True) -> dict[str, Any]:
        created = self.who(actor).json("POST", "/api/records", {"kind": kind, "body": body}, label=label or f"record {kind}")
        rid = created["id"]
        if queue:
            if ts is None:
                ts = self.phase.next_ts()
            where = extra or {}
            self.phase.pending.append((table, ts, {"id": rid, **where}))
        return created

    def upload(self, actor: str, key: str, filename: str, content: bytes, mime: str, *,
               gps: tuple[str, str] | None = None, ts: float | None = None) -> dict[str, Any]:
        extra = {}
        if gps:
            extra = {"gps_lat": gps[0], "gps_lng": gps[1]}
        result = self.who(actor).upload(filename, content, mime, extra=extra)
        if ts is None:
            ts = self.phase.next_ts()
        self.phase.pending.append(("media", ts, {"id": result["id"]}))
        self.state.setdefault("media", {})[key] = result["id"]
        self.state.setdefault("media_bytes", {})[key] = sha256_hex(content)
        return result


def seed_phase1(seeder: Seeder) -> None:
    """Phase 1 content: everything needed to make the baseline DB rich."""
    s = seeder
    admin, partner = s.admin, s.partner
    st = s.state

    # -- space / profiles with owned images ---------------------------------
    cover = s.upload("a", "space_cover", "cover.png", make_png(16, 16, (10, 20, 30)), "image/png")
    bg = s.upload("a", "chat_bg", "bg.png", make_png(12, 12, (40, 50, 60)), "image/png")
    avatar_a = s.upload("a", "avatar_a", "avatar-a.png", make_png(10, 10, (70, 80, 90)), "image/png")
    avatar_b = s.upload("b", "avatar_b", "avatar-b.png", make_png(10, 10, (90, 80, 70)), "image/png")
    admin.request(
        "PUT",
        "/api/space",
        json_body={
            "name": "校验用恋爱空间",
            "since": "2023-05-20",
            "cover": cover["id"],
            "cover_pos": {"x": 50, "y": 40, "z": 1.5},
            "theme": "sky",
            "custom_color": "",
            "motion": True,
            "timezone": "Asia/Shanghai",
            "chat_bg": "photo",
            "chat_bg_media": bg["id"],
            "chat_bg_dim": 40,
            "chat_bubble": "",
            "chat_bubble_fg": "dark",
            "chat_bubble_swap": False,
        },
        expected={200},
        label="space",
    )
    admin.request("PUT", "/api/profile", json_body={"name": ADMIN["name"], "avatar": avatar_a["id"]}, expected={200})
    partner.request("PUT", "/api/profile", json_body={"name": PARTNER["name"], "avatar": avatar_b["id"]}, expected={200})

    # -- unreferenced media (visibility) --------------------------------------
    s.upload("a", "orphan_a", "orphan-a.png", make_png(8, 8, (1, 2, 3)), "image/png")

    # -- posts / albums ---------------------------------------------------------
    big_photo = s.upload("a", "big_photo", "big.png", make_png(20, 20, (120, 0, 0)), "image/png")
    deleted_photo = s.upload("a", "deleted_photo", "deleted.png", make_png(9, 9, (0, 120, 0)), "image/png")
    st["big_post"] = s.record("a", "post", {"content": "阶段一的公开动态", "media": [big_photo["id"]]}, "big post")["id"]
    del_post = s.record("a", "post", {"content": "将要被删的动态", "media": [deleted_photo["id"]]}, "del post")
    st["deleted_post"] = del_post["id"]
    admin.request("DELETE", f"/api/records/{del_post['id']}", expected={200})

    album_plain = s.record("a", "album", {"title": "普通相册", "content": "日常"}, "album plain")
    st["album_plain"] = album_plain["id"]
    album_shared = s.record("a", "album", {"title": "共享加密相册", "lock_mode": "shared"}, "album shared")
    st["album_shared"] = album_shared["id"]
    album_personal = s.record("a", "album", {"title": "A 的个人私密相册", "lock_mode": "personal"}, "album personal")
    st["album_personal"] = album_personal["id"]
    album_deleted = s.record("a", "album", {"title": "已删除的相册"}, "album deleted")
    st["album_deleted"] = album_deleted["id"]
    admin.request("DELETE", f"/api/records/{album_deleted['id']}", expected={200})

    p1 = s.upload("a", "album_photo1", "album1.png", make_png(18, 18, (200, 100, 10)), "image/png")
    p2 = s.upload("a", "album_photo2", "album2.png", make_png(19, 19, (10, 100, 200)), "image/png")
    p3 = s.upload("a", "album_photo3", "album3.png", make_png(17, 17, (30, 30, 30)), "image/png")
    p_shared_photo = s.upload("a", "shared_album_photo", "shared.png", make_png(14, 14, (77, 77, 77)), "image/png")
    st["album_photos"] = [p1["id"], p2["id"], p3["id"]]
    st["shared_album_photo"] = p_shared_photo["id"]

    st["album_posts_plain1"] = s.record("a", "post", {"content": "普通相册第一张", "album": album_plain["id"], "media": [p1["id"]], "date": "2024-03-01"}, "album post 1")["id"]
    st["album_posts_plain2"] = s.record("a", "post", {"content": "普通相册第二张", "album": album_plain["id"], "media": [p2["id"]], "date": "2024-03-02"}, "album post 2")["id"]
    st["album_posts_personal"] = s.record("a", "post", {"content": "个人私密相册照片", "album": album_personal["id"], "media": [p3["id"]], "date": "2024-03-03"}, "album post 3")["id"]
    st["album_posts_shared"] = s.record("a", "post", {"content": "共享加密相册照片", "album": album_shared["id"], "media": [p_shared_photo["id"]], "date": "2024-03-04"}, "album shared post")["id"]

    # -- public / private / album_only ---------------------------------------------
    st["public_post"] = s.record("b", "post", {"content": "小熊的公开动态", "date": "2024-02-14"}, "public post")["id"]
    st["album_only_post"] = s.record("a", "post", {"content": "只进相册的动态", "album_only": True, "date": "2024-02-15"}, "album_only post")["id"]
    st["diary_a"] = s.record("a", "diary", {"content": "A 的私密日记", "date": "2024-02-16"}, "diary a")["id"]
    st["diary_b"] = s.record("b", "diary", {"content": "B 的私密日记", "date": "2024-02-17"}, "diary b")["id"]
    st["draft_a"] = s.record("a", "draft", {"content": "草稿箱里的草稿"}, "draft a")["id"]
    st["surprise_a"] = s.record("a", "surprise", {"content": "惊喜", "publish_at": time.time() + 86400 * 30}, "surprise a")["id"]

    # -- ledger scope privacy ---------------------------------------------------------
    st["ledger_personal"] = s.record("a", "ledger", {"title": "个人账", "amount": 12.5, "scope": "personal", "date": "2024-02-18"}, "ledger personal")["id"]
    st["ledger_shared"] = s.record("a", "ledger", {"title": "共同账", "amount": 66, "date": "2024-02-19"}, "ledger shared")["id"]

    # -- interactions (likes = toggled, so call in this order) -------------------------
    admin.request("POST", f"/api/records/{st['public_post']}/like", expected={200}, label="like partner post")
    partner.request("POST", f"/api/records/{st['album_posts_plain1']}/like", expected={200}, label="like album post")
    admin.request("POST", f"/api/records/{st['public_post']}/like", expected={200}, label="unlike partner post")
    # a second like by partner stays -> 1 like; add admin like on album post -> 2 likes
    admin.request("POST", f"/api/records/{st['album_posts_plain1']}/like", expected={200}, label="like album post by admin")

    admin.json("POST", f"/api/records/{st['public_post']}/comments", {"content": "第一条评论"}, label="comment1")
    partner.json("POST", f"/api/records/{st['public_post']}/comments", {"content": "第二条评论"}, label="comment2")
    # keep comment ordering deterministic: timestamps are set below via the phase clock
    st["question"] = s.record("a", "question", {"title": "你最喜欢哪一天？"}, "question")["id"]
    admin.request("POST", f"/api/records/{st['question']}/answer", json_body={"content": "每天都喜欢"}, expected={200}, label="answer a")
    partner.request("POST", f"/api/records/{st['question']}/answer", json_body={"content": "第一次见面的那天"}, expected={200}, label="answer b")
    st["habit"] = s.record("a", "habit", {"title": "每天喝水"}, "habit")["id"]
    admin.request("POST", f"/api/records/{st['habit']}/check", expected={200}, label="check")

    # -- trips ----------------------------------------------------------------
    st["trip_a"] = s.record("a", "trip", {"title": "春天旅行", "date": "2024-04-01", "days": 2, "budget": 5000, "entries": [{"type": "stop", "name": "外滩", "day": 1}]}, "trip a")["id"]
    st["trip_b"] = s.record("b", "trip", {"title": "小熊的旅行", "date": "2024-04-02", "days": 1, "entries": [{"type": "pack", "name": "相机"}]}, "trip b")["id"]

    # -- chats ----------------------------------------------------------------
    chat1 = s.record("a", "chat", {"content": "阶段一聊天一"}, "chat1")["id"]
    st["chats"] = {"chat1": chat1}
    st["chats"]["chat2"] = s.record("b", "chat", {"content": "阶段一聊天二"}, "chat2")["id"]
    st["chats"]["reply"] = s.record("b", "chat", {"content": "回复那条", "reply_to": {"id": chat1, "text": "阶段一聊天一"}}, "chat reply")["id"]
    st["chats"]["pinned"] = s.record("a", "chat", {"content": "置顶消息", "pinned": True}, "chat pinned")["id"]
    # invalid sticker format would 422: production format is /static/stickers/<a-z0-9]+/<digits>.(webm|webp)
    st["chats"]["sticker"] = s.record("a", "chat", {"content": "", "sticker": "/static/stickers/a1/2.webp"}, "chat sticker")["id"]
    st["chats"]["location"] = s.record("a", "chat", {"content": "", "location": {"lat": 31.2304, "lng": 121.4737}}, "chat location")["id"]
    st["chats"]["image"] = s.record("a", "chat", {"content": "带图的聊天", "media": [p1["id"]]}, "chat media")["id"]
    recalled = s.record("a", "chat", {"content": "这条会被撤回"}, "chat recalled")["id"]
    admin.request("POST", f"/api/records/{recalled}/recall", expected={200}, label="recall")
    st["chats"]["recalled"] = recalled
    st["chats"]["media"] = st["chats"]["image"]

    # -- other kinds ----------------------------------------------------------------
    st["anniversary"] = s.record("a", "anniversary", {"title": "在一起纪念日", "date": "2023-05-20"}, "anniversary")["id"]
    st["anniversary_lunar"] = s.record("a", "anniversary", {"title": "农历纪念日", "date": "2024-01-01", "annual": "lunar", "remind_days": 3}, "anniv lunar")["id"]
    st["wish"] = s.record("a", "wish", {"title": "一起看海", "target": "2025-06-01", "done": True}, "wish")["id"]
    st["mood"] = s.record("b", "mood", {"emoji": "😊", "content": "开心的一天", "date": "2024-02-20"}, "mood")["id"]
    st["note"] = s.record("a", "note", {"content": "随手记"}, "note")["id"]
    st["music"] = s.record("a", "music", {"title": "一首歌", "content": "我们", "song": {"title": "歌名", "artist": "歌手", "mid": "song-001", "src": "https://example.com/a.mp3", "dur": 215}}, "music")["id"]

    # -- special media rows (owner = A) -------------------------------------------------
    poster = s.upload("a", "poster", "poster.png", make_png(24, 24, (90, 0, 90)), "image/png")
    preview_photo = s.upload("a", "preview_photo", "preview.png", make_png(22, 22, (0, 90, 90)), "image/png")
    st["poster"] = poster["id"]
    st["preview_photo"] = preview_photo["id"]
    st["poster_post"] = s.record("a", "post", {"content": "有个预览图的动态", "media": [poster["id"], preview_photo["id"]]}, "poster post")["id"]
    broken_photo = s.upload("a", "broken_photo", "broken.png", make_png(7, 7, (5, 5, 5)), "image/png")
    st["broken_photo"] = broken_photo["id"]
    st["broken_post"] = s.record("a", "post", {"content": "文件丢失的图", "media": [broken_photo["id"]]}, "broken post")["id"]

    # -- trash fixtures --------------------------------------------------------------
    trashed_post = s.record("a", "post", {"content": "A 回收站里的动态"}, "trash post")
    admin.request("DELETE", f"/api/records/{trashed_post['id']}", expected={200})
    st["trashed_post"] = trashed_post["id"]
    trashed_b = s.record("b", "post", {"content": "B 回收站里的动态"}, "trash post b")
    partner.request("DELETE", f"/api/records/{trashed_b['id']}", expected={200})
    st["trashed_b"] = trashed_b["id"]

    # -- personal wish ---------------------------------------------------------------
    wish = admin.json(
        "POST",
        "/api/personal-wishes",
        {"title": "私人心愿", "content": "只给彼此的心愿内容", "password": "wish-pass-1"},
        label="personal wish",
    )
    if not isinstance(wish, dict) or "id" not in wish:
        raise FixtureError(f"personal wish response unexpected: {wish}")
    st["personal_wish"] = wish["id"]
    s.phase.queue_ts("records", wish["id"])

    # -- period rows (period.db) ---------------------------------------------------------
    st["period_a"] = s.record("a", "period", {"start": "2024-01-01", "length": 5, "content": "经期记录一"}, "period a", table="period")["id"]
    st["period_b"] = s.record("b", "period", {"date": "2024-01-06", "content": "日记型生理期"}, "period b", table="period")["id"]
    st["period_hidden"] = s.record("b", "period", {"start": "2024-02-01", "length": 4, "shared": False, "content": "未共享的生理期"}, "period hidden", table="period")["id"]

    # -- notifications: read two to create seen=1 rows -----------------------------------
    notices = admin.json("GET", "/api/notices", label="notices after phase1")
    if not isinstance(notices, list) or len(notices) < 3:
        raise FixtureError(f"expected >=3 notices after phase 1, got {len(notices) if isinstance(notices, list) else type(notices)}")
    st["notices_seen_ids"] = [item["id"] for item in notices[:2]]
    for nid in st["notices_seen_ids"]:
        admin.request("POST", f"/api/notices/{nid}/read", expected={200}, label="mark notice read")
    # other user's notice (mark one of A's from B must fail 404) -> tested later; B never reads here.

    # -- comments: create one and delete it (deleted comment fixture) -----------------------
    pub_comments = admin.json("POST", f"/api/records/{st['public_post']}/comments", {"content": "将被删除的评论"}, label="comment del")
    admin.request("DELETE", f"/api/comments/{pub_comments['id']}", expected={200}, label="delete comment")


def seed_phase2(seeder: Seeder) -> None:
    """Phase 2 content, created online after both instances diverge from the snapshot."""
    s = seeder
    st = s.state

    s.record("a", "chat", {"content": "引用阶段一消息", "reply_to": {"id": st["chats"]["chat1"], "text": "阶段一聊天一"}}, "reply to phase1")
    s.record("a", "chat", {"content": "带图聊天二", "media": [st["album_photos"][0]]}, "chat media 2")
    s.record("b", "post", {"content": "阶段二公开动态", "date": "2026-01-05"}, "phase2 post")
    s.record("a", "post", {"content": "阶段二相册动态", "album_only": True, "date": "2026-01-06"}, "phase2 album_only")
    s.record("a", "ledger", {"title": "阶段二账目", "amount": 8, "date": "2026-01-07"}, "phase2 ledger")
    s.record("b", "period", {"start": "2026-01-10", "length": 3, "content": "阶段二经期"}, "phase2 period", table="period")
    s.record("a", "note", {"content": "阶段二的随手记"}, "phase2 note")

    # server-side truncation limits
    long_post = s.record("a", "post", {"content": "长" * 20000, "date": "2026-01-08"}, "long post")
    st["long_post"] = long_post["id"]
    s.record("a", "post", {"content": "中" * 10000, "date": "2099-01-01"}, "half-length post")

    # long comment (server truncates to 500 chars in notice title; full content kept)
    long_comment = s.admin.json("POST", f"/api/records/{st['public_post']}/comments", {"content": "评" * 5000}, label="long comment")
    st["long_comment"] = long_comment["id"]

    # question answer edit (upsert)
    partner = s.partner
    partner.request("POST", f"/api/records/{st['question']}/answer", json_body={"content": "修改后的答案"}, expected={200}, label="answer edit")

    # big content records to test response size handling (content limit is 20000 chars)
    for idx in range(3):
        s.record("a", "post", {"content": f"{idx}-" + "大" * 19990, "date": f"2026-02-0{idx + 1}"}, f"big body post {idx}")


# ---------------------------------------------------------------------------
# Special fixture mutations made while the seeding server is stopped
# ---------------------------------------------------------------------------

def apply_static_mutations(data_dir: Path, state: dict[str, Any]) -> None:
    """Post-process the data directory after phase 1 (and before snapshot/phase 2).

    Applies: preview filename, flat music zone, missing original file,
    owner accounts lookups, and a few deterministic flags that are hard to
    reach purely through the API.
    """
    conn = _love_db(data_dir)
    try:
        preview_id = state.get("preview_photo")
        if preview_id:
            row = conn.execute("SELECT * FROM media WHERE id=?", (preview_id,)).fetchone()
            if row is not None:
                folder = _media_dir_for(row, data_dir)
                source = folder / (preview_id + row["ext"])
                target = folder / f"{preview_id}.preview.jpg"
                if source.is_file():
                    source.rename(target)
                with conn:
                    conn.execute("UPDATE media SET preview=? WHERE id=?", (f"{preview_id}.preview.jpg", preview_id))
        music_id = state.get("music")
        if music_id:
            row = conn.execute("SELECT * FROM media WHERE id=?", (music_id,)).fetchone()
            if row is not None:
                prefix = music_id + "."
                targets: list[Path] = []
                for path in sorted((data_dir / "media").rglob("*")):
                    if path.is_file() and path.name.startswith(prefix):
                        targets.append(path)
                dest_dir = data_dir / "media" / "music"
                dest_dir.mkdir(parents=True, exist_ok=True)
                for path in targets:
                    dest = dest_dir / path.name
                    path.rename(dest)
                with conn:
                    conn.execute("UPDATE media SET zone='music' WHERE id=?", (music_id,))
        broken_id = state.get("broken_photo")
        if broken_id:
            row = conn.execute("SELECT * FROM media WHERE id=?", (broken_id,)).fetchone()
            if row is not None:
                folder = _media_dir_for(row, data_dir)
                for path in folder.glob(f"{broken_id}.*"):
                    path.unlink(missing_ok=True)
                # also flat scans in case the folder layout differs
                for path in (data_dir / "media").rglob(f"{broken_id}.*"):
                    path.unlink(missing_ok=True)
    finally:
        conn.close()


def user_ids(data_dir: Path) -> dict[str, str]:
    conn = _love_db(data_dir)
    try:
        rows = conn.execute("SELECT id, username FROM users ORDER BY created").fetchall()
        return {row["username"]: row["id"] for row in rows}
    finally:
        conn.close()


def _free_port() -> int:
    return free_port()


# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

@dataclass
class SeedOutcome:
    state: dict[str, Any]
    baseline_cookies: dict[str, dict[str, str]]
    expired_token: str
    phase1_ts: int
    phase2_ts: int


class SeedServer:
    """Starts the baseline for seeding and stops it before the snapshot is taken."""

    def __init__(
        self,
        repo_root: str | Path,
        data_dir: str | Path,
        *,
        extra_env: dict[str, str] | None = None,
        python_executable: str | None = None,
        timeout: float = 180.0,
    ):
        self.repo_root = Path(repo_root).resolve()
        self.data_dir = Path(data_dir)
        self.extra_env = extra_env or {}
        self.python_executable = python_executable
        self.timeout = timeout
        self.instance: Instance | None = None
        self.base_url = ""

    def __enter__(self) -> "SeedServer":
        self.data_dir.mkdir(parents=True, exist_ok=True)
        port = _free_port()
        self.instance = start_python_instance(
            repo_root=self.repo_root,
            data_dir=self.data_dir,
            port=port,
            extra_env=self.extra_env,
            python_executable=self.python_executable,
            timeout=self.timeout,
        )
        self.base_url = self.instance.base_url
        return self

    def __exit__(self, *exc: Any) -> None:
        stop_instance(self.instance)
        self.instance = None


def _make_expired_session(data_dir: Path) -> str:
    import secrets

    token = secrets.token_urlsafe(24)
    digest = hashlib.sha256(token.encode()).hexdigest()
    conn = _love_db(data_dir)
    try:
        row = conn.execute("SELECT id FROM users ORDER BY created LIMIT 1").fetchone()
        if row is None:
            raise FixtureError("no user for expired session")
        with conn:
            conn.execute("INSERT OR REPLACE INTO sessions(token,user_id,expires) VALUES (?,?,?)", (digest, row["id"], 1.0))
    finally:
        conn.close()
    return token


def seed_data(
    repo_root: str | Path,
    data_dir: str | Path,
    *,
    phase1_only: bool = False,
    extra_env: dict[str, str] | None = None,
    python_executable: str | None = None,
    progress: Callable[[str], None] | None = None,
) -> SeedOutcome:
    """Run both deterministic seed phases against throw-away baseline servers.

    ``data_dir`` must be empty or absent.  When ``phase1_only`` is true the
    baseline is left stopped after phase 1 (used by tests that validate the
    snapshot itself).
    """
    say = progress or (lambda _msg: None)
    repo = Path(repo_root).resolve()
    data = Path(data_dir)
    if data.exists() and any(data.iterdir()):
        raise FixtureError(f"data dir must be empty or absent: {data}")
    data.mkdir(parents=True, exist_ok=True)
    state: dict[str, Any] = {"media": {}}

    # ---- phase 1 ------------------------------------------------------------
    with SeedServer(repo, data, extra_env=extra_env, python_executable=python_executable) as server:
        admin_http = Session(server.base_url, timeout=60.0)
        partner_http = Session(server.base_url, timeout=60.0)
        admin = Writer(server.base_url, admin_http, "admin")
        admin.request("POST", "/api/setup", json_body={"username": ADMIN["username"], "password": PASSWORD, "name": ADMIN["name"]}, label="setup")
        invite = admin.json("POST", "/api/invite", label="invite")
        partner = Writer(server.base_url, partner_http, "partner")
        partner.request(
            "POST",
            "/api/join",
            json_body={"username": PARTNER["username"], "password": PASSWORD, "name": PARTNER["name"], "token": invite["token"]},
            label="join",
        )
        cookies = {"a": admin_http.cookie_dict(), "b": partner_http.cookie_dict()}
        # users are only flushed to disk after commit; read ids from the server instead
        state["user_a"] = _find_user_id(server.base_url, admin_http)
        state["user_b"] = _find_user_id(server.base_url, partner_http)
        phase1 = Phase(1, RANGE_1)
        phase1.state = state
        seeder = Seeder(server.base_url, phase1, admin, partner, data)
        seed_phase1(seeder)
        # do not flush timestamps while the server is running: they are applied
        # after the server has stopped (below).
        admin_http.close()
        partner_http.close()
    # server stopped here (context exit)

    # ---- static mutations + timestamp backdating with nobody serving ---------
    apply_static_mutations(data, state)
    phase1.flush(data)
    # expired session created with the server stopped (documented test seam):
    # it is *not* in the snapshot; it is inserted after the snapshot copy into
    # every instance data dir (see cli.py), so the snapshot stays pure.
    if phase1_only:
        return SeedOutcome(state=state, baseline_cookies=cookies, expired_token="", phase1_ts=phase1.index, phase2_ts=0)

    # ---- snapshot (phase 1 only) ---------------------------------------------
    say("phase 1 seeded and closed; snapshot taken; starting phase 2")

    # ---- phase 2 -------------------------------------------------------------
    with SeedServer(repo, data, extra_env=extra_env, python_executable=python_executable) as server:
        admin_http = Session(server.base_url, timeout=60.0, cookies=cookies["a"])
        partner_http = Session(server.base_url, timeout=60.0, cookies=cookies["b"])
        admin = Writer(server.base_url, admin_http, "admin")
        partner = Writer(server.base_url, partner_http, "partner")
        phase2 = Phase(2, RANGE_2)
        phase2.state = state
        seeder2 = Seeder(server.base_url, phase2, admin, partner, data)
        seed_phase2(seeder2)
        admin_http.close()
        partner_http.close()
    phase2.flush(data)

    # verify the timestamps really landed in their range
    _assert_timestamp_ranges(data, state)
    return SeedOutcome(state=state, baseline_cookies=cookies, expired_token="", phase1_ts=phase1.index, phase2_ts=phase2.index)


def _assert_timestamp_ranges(data: Path, state: dict[str, Any]) -> None:
    conn = _love_db(data)
    try:
        row = conn.execute("SELECT MIN(created), MAX(created) FROM records").fetchone()
        lo, hi = row[0], row[1]
        if lo is None or hi is None:
            raise FixtureError("records table empty after seeding")
        # all records must be inside RANGE_1 ∪ RANGE_2 (deterministic ordering)
        if not ((RANGE_1[0] <= lo <= RANGE_1[1]) or (RANGE_2[0] <= lo <= RANGE_2[1])):
            raise FixtureError(f"record created outside seed ranges: {lo}")
        if not ((RANGE_1[0] <= hi <= RANGE_1[1]) or (RANGE_2[0] <= hi <= RANGE_2[1])):
            raise FixtureError(f"record created outside seed ranges: {hi}")
    finally:
        conn.close()


def _find_user_id(base_url: str, session: Session) -> str:
    response = session.get("/api/me")
    if response.status != 200:
        raise FixtureError(f"/api/me during seeding failed: {response.status} {response.text()[:200]}")
    return response.json()["user"]["id"]


def inject_expired_session(data_dir: str | Path) -> str:
    """Insert one already-expired session row into a data dir (used before start)."""
    return _make_expired_session(Path(data_dir))


def verify_untouched(before: DirDigest, data_dir: str | Path) -> list[str]:
    """Return changed/added/removed relative paths since ``before``."""
    after = digest_data_dir(data_dir)
    return before.diff(after)
