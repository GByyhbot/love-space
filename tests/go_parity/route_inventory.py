"""Compare registered Python endpoints with the Go inventory verified by chi.Walk."""
import argparse
import difflib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from .isolation import REPO, ROUTES

REPORT = REPO / "docs/go-route-inventory.md"


def probe():
    from app.main import app
    from app.security import current_user
    from starlette.routing import Mount

    def flatten(routes):
        for route in routes:
            if hasattr(route, "original_router"):
                yield from flatten(route.original_router.routes)
            else:
                yield route

    entries = {}
    for r in flatten(app.routes):
        if isinstance(r, Mount):
            entries["MOUNT " + r.path] = ("mount", "静态挂载")
            continue
        guarded = any(dep.call is current_user for dep in r.dependant.dependencies)
        for method in r.methods:
            key = f"{method} {r.path}"
            if key in entries:
                raise ValueError(f"duplicate route {key}")
            entries[key] = (r.endpoint.__module__.removeprefix("app."),
                            "登录" if guarded else "无会话依赖")
    schema = {f"{m.upper()} {p}" for p, methods in app.openapi()["paths"].items() for m in methods}
    actual = {key for key in entries if not key.startswith("MOUNT ")}
    if actual != schema:
        raise ValueError(f"registration and OpenAPI differ: {schema ^ actual}")
    print(json.dumps(entries))


def collect(expanded):
    with tempfile.TemporaryDirectory(prefix="love-route-scan-") as tmp:
        env = dict(os.environ, DATA_DIR=tmp, RUN_WORKER="false", WATCH_SERVER_HPP=str(int(expanded)),
                   POSE_GALLERY_DIR=tmp if expanded else str(Path(tmp) / "absent"))
        return json.loads(subprocess.check_output(
            [sys.executable, "-m", "tests.go_parity.route_inventory", "--probe"], env=env, cwd=REPO,
        ))


def inventory(core):
    base, full = collect(False), collect(True)
    if not base.items() <= full.items():
        raise ValueError("default routes changed when optional modules were enabled")
    registered = (core / "backend-go/internal/httpapi/testdata/routes.txt").read_text().splitlines()
    go = set(registered)
    go.remove("GET /healthz")
    tested = {("GET " if body is None else "POST ") + path.replace("/a-private", "/{rid}")
              for path, body in ROUTES.items()}
    if not tested <= base.keys() or any(base[key][1] != "登录" for key in tested):
        raise ValueError("original dual-account isolation routes lost authentication")
    expected = set()
    for key in full:
        if key.startswith("MOUNT "):
            expected.add("GET " + key.split(" ", 1)[1] + "/*")
            if key == "MOUNT /pose-gallery":
                expected.add("GET /pose-gallery")
        else:
            expected.add(key)
    if len(registered) != len(go) + 1 or go != expected:
        raise ValueError(f"duplicate, missing or unexpected Go routes: {go ^ expected}")
    public = {key for key, (_, auth) in full.items() if auth == "无会话依赖"}
    if public != {"GET /", "GET /manifest.webmanifest", "GET /apk/download",
                  "GET /api/status", "GET /health", "GET /api/routes",
                  "POST /api/setup", "POST /api/login", "POST /api/join"}:
        raise ValueError(f"review authentication changes: {public}")
    hpp = sorted(k for k in full.keys() - base.keys() if not k.startswith("MOUNT "))
    toggled = (core / "backend-go/internal/httpapi/testdata/hpp.txt").read_text().splitlines()
    if toggled != hpp:
        raise ValueError(f"WATCH_SERVER_HPP route delta differs: {set(toggled) ^ set(hpp)}")
    mounts = sum(key.startswith("MOUNT ") for key in full)
    stats = (f"默认 {len(base)} 项。启用 HPP 和图库后共 {len(full)} 项，含 "
             f"{len(full)-mounts} 个方法与路径组合及 {mounts} 个挂载点。"
             f"Go 默认注册 {len(registered) - len(hpp)} 项，启用 WATCH_SERVER_HPP 后注册 "
             f"{len(registered)} 项，含图库根路径和独立就绪探针。")
    lines = [
        "# Batch 5F 路由核对", "", stats, "",
        "按 HTTP 方法和路径精确匹配。Go 另有公开的 `GET /healthz` 就绪探针，"
        "不替代 Python 的 `GET /health`。Go 未注册的方法或路径返回 405 或 404，不代理到 Python。",
        "", "“登录”表示声明 current_user 依赖。无会话依赖的接口仍可能要求初始化令牌、"
        "密码、邀请码或来源校验。注册覆盖不代表生产分流或业务等价。",
        "", "在 contracts 分支运行 `python -m tests.go_parity.route_inventory --core ../love-go-core`。"
        "Go 测试通过 chi.Walk 分别核对开关两态。变更清单需逐条复核后用 --write 更新。",
        "", "| 方法和路径 | 注册模块 | 启用条件 | 会话 | 注册核对 |",
        "|---|---|---|---|---|",
    ]
    for key, (module, auth) in sorted(full.items(), key=lambda row: (row[1][0], row[0])):
        condition = "默认" if key in base else ("图库目录存在" if module == "mount" else "HPP 开启")
        decision = ("Go 双账号隔离覆盖" if key in tested else
                    "Go 静态路由" if module == "mount" else "Go 已注册")
        lines.append(f"| `{key}` | {module} | {condition} | {auth} | {decision} |")
    print(stats)
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--probe", action="store_true")
    parser.add_argument("--core", type=Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    if args.probe:
        probe()
    elif args.core:
        actual = inventory(args.core)
        if args.write:
            REPORT.write_text(actual, encoding="utf-8")
        else:
            expected = REPORT.read_text(encoding="utf-8")
            if expected != actual:
                print("".join(difflib.unified_diff(expected.splitlines(True), actual.splitlines(True))))
                raise SystemExit("Review unclassified routes or changed access policy")
    else:
        parser.error("--core is required")
