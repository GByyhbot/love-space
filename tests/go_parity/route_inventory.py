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
KEEP = {
    "account_routes": "账户、会话写入与限流",
    "album_routes": "相册密码、限流及媒体可见性",
    "backup_routes": "文件、导出与备份权限",
    "channel_routes": "推送凭据、订阅与外部投递",
    "event_routes": "通知写入或进程内 SSE",
    "import_routes": "导入库与消息访问控制",
    "interaction_routes": "互动写入与实时通知",
    "media_routes": "媒体权限、分片、文件和 Range",
    "music_login": "第三方音乐登录凭据",
    "music_routes": "音乐服务、文件或外部调用",
    "overview_routes": "聚合统计、历法与缓存",
    "peer_routes": "定位、设备数据与隐私策略",
    "record_routes": "记录写入、账本解析或私密解锁",
    "report_routes": "报备、确认与预设",
    "space_routes": "空间设置或气泡资源",
    "trip_routes": "地图与行程外部服务",
    "watch_server": "可选 HPP 插件和流媒体代理",
    "mount": "静态目录与前端资源",
}
MAIN = {
    "/api/status": "维护状态和构建信息",
    "/health": "原客户端健康响应，与 Go 探针分开",
    "/api/routes": "线路发现",
    "/api/admin/proxy-status": "额外要求管理员及 HTTPS",
    "/api/proxy": "外部代理与目标校验",
    "/api/asr": "语音识别模型与媒体",
    "/apk/download": "安装包及重定向",
    "/": "前端外壳",
    "/manifest.webmanifest": "Web 清单",
}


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


def reason(module, path):
    if module != "main":
        return KEEP[module]
    if path.startswith("/api/drama"):
        return "外部剧集源、代理及播放"
    if path.startswith("/api/watch"):
        return "一起看进程状态及图像代理"
    if path.startswith("/api/pose-ai/"):
        return "AI 配置、凭据或历史"
    return MAIN[path]


def inventory(core):
    base, full = collect(False), collect(True)
    if not base.items() <= full.items():
        raise ValueError("default routes changed when optional modules were enabled")
    registered = (core / "backend-go/internal/httpapi/testdata/routes.txt").read_text().splitlines()
    go = set(registered)
    go.remove("GET /healthz")
    tested = {("GET " if body is None else "POST ") + path.replace("/a-private", "/{rid}")
              for path, body in ROUTES.items()}
    if go != tested or not go <= base.keys() or any(base[key][1] != "登录" for key in go):
        raise ValueError(f"Go, auth checks or Python registrations differ: {go ^ tested}, {go - base.keys()}")
    mounts = sum(key.startswith("MOUNT ") for key in full)
    stats = (f"默认 {len(base)} 项。启用 HPP 和图库后共 {len(full)} 项，含 "
             f"{len(full)-mounts} 个方法与路径组合及 {mounts} 个挂载点。"
             f"Go 覆盖 {len(go)} 项，其余 {len(full)-len(go)} 项保留 Python。")
    lines = [
        "# 第三轮路由核对", "", stats, "",
        "按 HTTP 方法和路径精确匹配。Go 另有公开的 `GET /healthz` 就绪探针，"
        "不替代 Python 的 `GET /health`。Go 未注册的方法或路径返回 405 或 404，不代理到 Python。",
        "", "“登录”表示声明 current_user 依赖。无会话依赖的接口仍可能要求初始化令牌、"
        "密码、邀请码或来源校验。仅核对注册和迁移范围，未对保留在 Python 的写接口发起请求。",
        "", "在 contracts 分支运行 `python -m tests.go_parity.route_inventory --core ../love-go-core`。"
        "Go 测试通过 chi.Walk 核对实际路由。变更清单需逐条复核后用 --write 更新。",
        "", "| 方法和路径 | 注册模块 | 启用条件 | 会话 | 第三轮结论 |",
        "|---|---|---|---|---|",
    ]
    for key, (module, auth) in sorted(full.items(), key=lambda row: (row[1][0], row[0])):
        path = key.split(" ", 1)[1]
        condition = "默认" if key in base else ("图库目录存在" if module == "mount" else "HPP 开启")
        decision = "Go 已实现并双端验证" if key in go else "保留 Python，" + reason(module, path)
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
