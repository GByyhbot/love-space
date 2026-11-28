"""高德影子评估日志（amap-shadow-eval.jsonl）失败码分布分析。

用途：Muse 2026-11-29 00:15 裁定「先定根因」——按失败码分布判断是
Key/服务未开、弱网超时，还是调用上下文问题。

用法：
  python scripts/analyze_amap_shadow_failures.py <日志文件> [--top 3] [--json]

只读本地文件，不联网、不碰生产库。
"""
from __future__ import annotations

import argparse
import collections
import datetime as dt
import json
import sys

CODE_MEANING = {
    -3: '回调 null / 本地超时（8.5s 未返回）',
    -2: 'startLocation() 抛异常或未初始化',
    0: '成功',
    1: '定位服务未开启（系统定位总开关）',
    2: '请求参数错误',
    4: '网络异常/超时（弱网高发）',
    5: '解析失败',
    6: '定位结果为空',
    7: 'Key 错误或不匹配（包名/SHA1 未登记）',
    8: '未知错误',
    9: '初始化失败',
    10: '定位权限不足',
    11: '缺少定位权限（运行时未授予）',
    12: '缺少定位权限 / 定位总开关关闭',
    13: '定位区域错误（海外）',
    14: '无网络',
    15: '无数据（AGPS 未下载成功）',
    16: '定位超时（30s）',
    18: '服务端返回未知错误',
    20: '定位服务未开启',
    31: '签名校验失败（SHA1/包名不匹配）',
    32: 'Key 未通过鉴权 / 未开通定位服务',
    33: '请求被限流',
}


def load(path):
    rows, bad = [], 0
    with open(path, encoding='utf-8', errors='replace') as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except ValueError:
                bad += 1
    return rows, bad


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('path')
    ap.add_argument('--top', type=int, default=3)
    ap.add_argument('--json', action='store_true')
    a = ap.parse_args()

    rows, bad = load(a.path)
    if not rows:
        print(f'没有可解析的行（坏行 {bad}）')
        return 1

    ok = [r for r in rows if r.get('amap_ok') is True]
    fail = [r for r in rows if r.get('amap_ok') is not True]
    codes = collections.Counter(int(r.get('amap_err_code') or 0) for r in fail)
    infos = collections.Counter((r.get('amap_err_info') or '').strip() for r in fail)

    tss = [float(r.get('native_ts_ms') or r.get('amap_ts_ms') or 0) for r in rows
           if (r.get('native_ts_ms') or r.get('amap_ts_ms'))]
    span = ''
    if tss:
        lo = dt.datetime.fromtimestamp(min(tss) / 1000)
        hi = dt.datetime.fromtimestamp(max(tss) / 1000)
        span = f'{lo:%m-%d %H:%M} → {hi:%m-%d %H:%M}（{(max(tss) - min(tss)) / 3600000:.1f} 小时）'

    by_hour = collections.defaultdict(lambda: [0, 0])
    for r in rows:
        ts = float(r.get('native_ts_ms') or 0) / 1000
        if not ts:
            continue
        h = dt.datetime.fromtimestamp(ts).strftime('%m-%d %H')
        by_hour[h][0 if r.get('amap_ok') is True else 1] += 1

    out = {
        'total': len(rows), 'ok': len(ok), 'fail': len(fail),
        'ok_rate': round(len(ok) / len(rows) * 100, 2),
        'bad_lines': bad, 'span': span,
        'codes': [{'code': c, 'count': n,
                   'meaning': CODE_MEANING.get(c, '未收录（以 amap_err_info 为准）')}
                  for c, n in codes.most_common()],
        'infos': [{'info': i or '(空)', 'count': n} for i, n in infos.most_common(5)],
    }
    if a.json:
        print(json.dumps(out, ensure_ascii=False, indent=2))
        return 0

    print(f'总记录 {out["total"]}（坏行 {bad}）｜成功 {out["ok"]} ｜失败 {out["fail"]} '
          f'｜成功率 {out["ok_rate"]}%')
    if span:
        print(f'时间跨度：{span}')
    print('\n失败码分布：')
    for it in out['codes']:
        pct = it['count'] / max(1, len(fail)) * 100
        print(f'  {it["code"]:>4}  {it["count"]:>4} 条 ({pct:5.1f}%)  {it["meaning"]}')
    if out['infos']:
        print('\n错误原文 Top5：')
        for it in out['infos']:
            print(f'  {it["count"]:>4} × {it["info"]}')

    print(f'\n样本（每类最多 {a.top} 条）：')
    seen = collections.Counter()
    for r in fail:
        c = int(r.get('amap_err_code') or 0)
        if seen[c] >= a.top:
            continue
        seen[c] += 1
        print(f'  [{c}] trigger={r.get("trigger")} locType={r.get("amap_loc_type")} '
              f'acc={r.get("amap_acc")} err={r.get("amap_err_info")}')

    if by_hour:
        print('\n按小时（成功/总数）：')
        for h in sorted(by_hour):
            t, f = by_hour[h]
            print(f'  {h}h  {t}/{t + f}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
