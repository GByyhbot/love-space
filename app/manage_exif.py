"""2.9.2 图片地图：存量媒体 EXIF 回填命令。

用法：
    python -m app.manage backfill-exif [--batch 200] [--retry-failed] [--dry-run] [--report <path>]

规格基线 §1.4：
· 断点续跑：查 `mime LIKE 'image/%' AND exif_scanned = 0`（--retry-failed 含 =2），按 created ASC；
· 每批（默认 50）提交一次事务，幂等可重跑；
· 原图路径 `db.media_dir(zone, mime, created) / (id + ext)`，缺失兜底 `db.legacy_media_paths`；
  **绝不读 .preview.jpg**；
· 对账报告 JSON：total_images / already_scanned / processed / missing_file / parse_failed /
  before/after_with_taken_at / before/after_with_gps / failed_items[{id, zone, mime, reason}]。
"""

from __future__ import annotations

import json
import time
from pathlib import Path


def _resolve_original(row):
    """原图落点：现行 media_dir 优先，缺失走 legacy 兜底；绝不返回 preview。"""
    from . import db

    name = row['id'] + row['ext']
    primary = db.media_dir(row['zone'], row['mime'], row['created']) / name
    if primary.is_file():
        return primary
    for alt in db.legacy_media_paths(row, name):
        if alt.is_file():
            return alt
    return None


def run_backfill_exif(batch: int = 50, retry_failed: bool = False,
                      dry_run: bool = False, report_path: str = '') -> dict:
    """执行回填，返回对账报告 dict（同时按需落盘 JSON）。"""
    from . import db, exif_meta

    db.init()  # 幂等：确保 media 的 EXIF 四列/索引已就位（管理命令可独立运行）
    batch = max(1, min(500, int(batch or 50)))
    scanned_filter = 'exif_scanned IN (0,2)' if retry_failed else 'exif_scanned = 0'
    report = {
        'started_at': time.strftime('%Y-%m-%d %H:%M:%S'),
        'batch': batch,
        'retry_failed': retry_failed,
        'dry_run': dry_run,
        'total_images': 0,
        'already_scanned': 0,
        'processed': 0,
        'missing_file': 0,
        'parse_failed': 0,
        'before_with_taken_at': 0,
        'before_with_gps': 0,
        'after_with_taken_at': 0,
        'after_with_gps': 0,
        'failed_items': [],
    }
    with db.connect() as c:
        report['total_images'] = c.execute(
            "SELECT count(*) FROM media WHERE mime LIKE 'image/%'").fetchone()[0]
        report['already_scanned'] = c.execute(
            "SELECT count(*) FROM media WHERE mime LIKE 'image/%' AND exif_scanned=1").fetchone()[0]
        report['before_with_taken_at'] = c.execute(
            "SELECT count(*) FROM media WHERE mime LIKE 'image/%' AND taken_at IS NOT NULL").fetchone()[0]
        report['before_with_gps'] = c.execute(
            "SELECT count(*) FROM media WHERE mime LIKE 'image/%' "
            "AND gps_lat IS NOT NULL AND gps_lng IS NOT NULL").fetchone()[0]
        pending_total = c.execute(
            f"SELECT count(*) FROM media WHERE mime LIKE 'image/%' AND {scanned_filter}").fetchone()[0]

    processed = 0
    while processed < pending_total:
        with db.connect() as c:
            rows = c.execute(
                f"SELECT id,zone,mime,ext,created FROM media "
                f"WHERE mime LIKE 'image/%' AND {scanned_filter} "
                f"ORDER BY created ASC LIMIT ?", (batch,)).fetchall()
            rows = [dict(r) for r in rows]
        if not rows:
            break
        updates = []
        for row in rows:
            original = _resolve_original(row)
            if original is None:
                report['missing_file'] += 1
                report['failed_items'].append({
                    'id': row['id'], 'zone': row['zone'], 'mime': row['mime'],
                    'reason': 'missing_file',
                })
                # 缺原图也标 2，避免每次重跑都刷同一条（--retry-failed 可再试）
                # 2.9.4：若已有 mediastore 坐标则保留坐标与来源，不抹空
                updates.append((None, None, None, row['id']))
                continue
            meta = exif_meta.extract_image_exif(original)
            taken_at = meta.get('taken_at')
            ex_lat = meta.get('gps_lat')
            ex_lng = meta.get('gps_lng')
            got_any = taken_at is not None or ex_lat is not None
            if not got_any:
                report['parse_failed'] += 1
                report['failed_items'].append({
                    'id': row['id'], 'zone': row['zone'], 'mime': row['mime'],
                    'reason': 'no_exif',
                })
            updates.append((taken_at, ex_lat, ex_lng, row['id']))
        if not dry_run:
            with db.connect() as c:
                for taken_at, ex_lat, ex_lng, mid in updates:
                    c.execute(
                        "UPDATE media SET "
                        "taken_at=?, "
                        "gps_lat=CASE WHEN ? IS NOT NULL THEN ? WHEN gps_source='mediastore' THEN gps_lat ELSE NULL END, "
                        "gps_lng=CASE WHEN ? IS NOT NULL THEN ? WHEN gps_source='mediastore' THEN gps_lng ELSE NULL END, "
                        "gps_source=CASE WHEN ? IS NOT NULL THEN 'exif' WHEN gps_source='mediastore' THEN 'mediastore' ELSE NULL END, "
                        "exif_scanned=CASE WHEN ? IS NOT NULL OR ? IS NOT NULL OR gps_source='mediastore' THEN 1 ELSE 2 END "
                        "WHERE id=?",
                        (taken_at, ex_lat, ex_lat, ex_lng, ex_lng, ex_lat, taken_at, ex_lat, mid))
        processed += len(rows)
        report['processed'] += len(rows)
        if dry_run:
            break  # 演练只跑一批，避免把整库读一遍

    with db.connect() as c:
        report['after_with_taken_at'] = c.execute(
            "SELECT count(*) FROM media WHERE mime LIKE 'image/%' AND taken_at IS NOT NULL").fetchone()[0]
        report['after_with_gps'] = c.execute(
            "SELECT count(*) FROM media WHERE mime LIKE 'image/%' "
            "AND gps_lat IS NOT NULL AND gps_lng IS NOT NULL").fetchone()[0]
    report['finished_at'] = time.strftime('%Y-%m-%d %H:%M:%S')

    if report_path:
        Path(report_path).write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
    return report
