"""WorkBuddy 部署前在目标镜像内离线核对四条共享回源线路。"""
import os
import sys
from urllib.parse import urlsplit

from .config import SPACE_ROUTES
from .request_context import _ip, _proxies, proxy_rules


def check_routes():
    # 只读环境，不连接公网、不打开数据库、不输出规则原文。
    rules = proxy_rules()
    dedicated = _proxies(os.getenv('TRUSTED_PROXY_IPS', ''))
    result = []
    if _ip('127.0.0.1') in rules:
        result.append(('容器回环健康检查', False))
    for name, url in SPACE_ROUTES:
        route = urlsplit(url)
        if route.scheme != 'https':
            continue
        expected = (True, route.hostname, route.port or 443)
        result.append((name, any(expected in hosts for hosts in rules.values())))
    return result, bool(dedicated)


def main():
    try:
        checks, dedicated = check_routes()
    except ValueError:
        print('代理规则有误，请检查地址、端口、凭据长度和冲突。', file=sys.stderr)
        return 2
    for name, ok in checks:
        print(name, '已匹配' if ok else '未通过')
    if dedicated:
        print('存在独占 IP 配置，请单独核实来源隔离。本工具仅核对共享凭据规则。')
    print('仍需核对真实回源 IP、端口绑定、证书、内网直连和代理覆写行为。')
    return 0 if all(ok for _, ok in checks) else 1


if __name__ == '__main__':
    sys.exit(main())
