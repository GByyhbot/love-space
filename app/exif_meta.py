"""2.9.2 图片地图：EXIF 元数据提取（纯模块，无 DB / 无副作用）。

规格基线 §1.2：
· 拍摄时间优先 `DateTimeOriginal(36867)`，缺失**允许**回退 `DateTimeDigitized(36868)`；
  **严禁**回退 `DateTime(306)`、文件 mtime、`body.date`、`created`——那是「按时间」
  排序退化成「按上传」的根源。
· 偏移读 `OffsetTimeOriginal(36881)` → 回退 `OffsetTime(36880)`；带偏移按偏移转 UTC，
  无偏移按 `default_tz`（默认 Asia/Shanghai）。
· GPS 读 GPS IFD 的 Ref(1)/Lat(2)/Ref(3)/Lng(4)；DMS→十进制度，S/W 取负；
  合法性：纬 [-90,90]、经 [-180,180]、非 (0,0)；任一缺失或非法成对返回 (None, None)。
· 同文件提供 `wgs84_to_gcj02`，与 `app-flutter/lib/core/peer/gcj02.dart` 逐行对齐
  （常量、境外判定、三个变换式完全同源），双端误差 < 1e-7 度。
"""

from __future__ import annotations

import math
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

# ── GCJ-02 常量与境外判定（与 gcj02.dart 逐行对齐）────────────────────
_A = 6378245.0
_EE = 0.00669342162296594323


def _out_of_china(lat: float, lng: float) -> bool:
    return lng < 72.004 or lng > 137.8347 or lat < 0.8293 or lat > 55.8271


def _transform_lat(x: float, y: float) -> float:
    ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * math.sqrt(abs(x))
    ret += (20.0 * math.sin(6.0 * x * math.pi) + 20.0 * math.sin(2.0 * x * math.pi)) * 2.0 / 3.0
    ret += (20.0 * math.sin(y * math.pi) + 40.0 * math.sin(y / 3.0 * math.pi)) * 2.0 / 3.0
    ret += (160.0 * math.sin(y / 12.0 * math.pi) + 320.0 * math.sin(y * math.pi / 30.0)) * 2.0 / 3.0
    return ret


def _transform_lng(x: float, y: float) -> float:
    ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * math.sqrt(abs(x))
    ret += (20.0 * math.sin(6.0 * x * math.pi) + 20.0 * math.sin(2.0 * x * math.pi)) * 2.0 / 3.0
    ret += (20.0 * math.sin(x * math.pi) + 40.0 * math.sin(x / 3.0 * math.pi)) * 2.0 / 3.0
    ret += (150.0 * math.sin(x / 12.0 * math.pi) + 300.0 * math.sin(x / 30.0 * math.pi)) * 2.0 / 3.0
    return ret


def wgs84_to_gcj02(lat: float, lng: float) -> tuple[float, float]:
    """WGS-84 → GCJ-02。境外（模型无效域）原样返回。"""
    if _out_of_china(lat, lng):
        return lat, lng
    d_lat = _transform_lat(lng - 105.0, lat - 35.0)
    d_lng = _transform_lng(lng - 105.0, lat - 35.0)
    rad_lat = lat / 180.0 * math.pi
    magic = math.sin(rad_lat)
    magic = 1 - _EE * magic * magic
    sqrt_magic = math.sqrt(magic)
    d_lat = (d_lat * 180.0) / ((_A * (1 - _EE)) / (magic * sqrt_magic) * math.pi)
    d_lng = (d_lng * 180.0) / (_A / sqrt_magic * math.cos(rad_lat) * math.pi)
    return lat + d_lat, lng + d_lng


# ── EXIF 提取 ────────────────────────────────────────────────────────

_TAG_DATETIME_ORIGINAL = 36867
_TAG_DATETIME_DIGITIZED = 36868
_TAG_OFFSET_TIME_ORIGINAL = 36881
_TAG_OFFSET_TIME = 36880

# GPS IFD 标签
_GPS_LAT_REF = 1
_GPS_LAT = 2
_GPS_LNG_REF = 3
_GPS_LNG = 4

_EMPTY = {'taken_at': None, 'gps_lat': None, 'gps_lng': None}


def _parse_offset(raw) -> timezone | None:
    """'+08:00' / '-0500' / '+08' → tzinfo；解析失败返回 None。"""
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s:
        return None
    sign = -1 if s[0] == '-' else 1
    s = s[1:] if s[0] in '+-' else s
    s = s.replace(':', '')
    if len(s) < 2:
        return None
    try:
        hours = int(s[:2])
        minutes = int(s[2:4]) if len(s) >= 4 else 0
    except ValueError:
        return None
    if hours > 23 or minutes > 59:
        return None
    return timezone(sign * timedelta(hours=hours, minutes=minutes))


def _parse_exif_datetime(raw: str) -> datetime | None:
    """'YYYY:MM:DD HH:MM:SS' → naive datetime；非法（含全 0）返回 None。"""
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s or s.startswith('0000'):
        return None
    try:
        return datetime.strptime(s, '%Y:%m:%d %H:%M:%S')
    except ValueError:
        return None


def _taken_at(exif, default_tz: str) -> float | None:
    """拍摄时间 → Unix 秒（UTC）。只认 DateTimeOriginal / DateTimeDigitized。"""
    ifd = exif.get_ifd(0x8769) if hasattr(exif, 'get_ifd') else {}
    raw = ifd.get(_TAG_DATETIME_ORIGINAL) or exif.get(_TAG_DATETIME_ORIGINAL)
    if not raw:
        raw = ifd.get(_TAG_DATETIME_DIGITIZED) or exif.get(_TAG_DATETIME_DIGITIZED)
    dt = _parse_exif_datetime(raw)
    if dt is None:
        return None
    offset_raw = ifd.get(_TAG_OFFSET_TIME_ORIGINAL) or exif.get(_TAG_OFFSET_TIME_ORIGINAL) \
        or ifd.get(_TAG_OFFSET_TIME) or exif.get(_TAG_OFFSET_TIME)
    tz = _parse_offset(offset_raw)
    if tz is None:
        try:
            tz = ZoneInfo(default_tz)
        except Exception:
            tz = timezone.utc
    try:
        return dt.replace(tzinfo=tz).timestamp()
    except (OverflowError, OSError, ValueError):
        return None


def _to_float(v) -> float | None:
    """IFDRational / (num, den) / float → float；分母 0、NaN、Inf 一律 None。"""
    if v is None:
        return None
    try:
        if isinstance(v, tuple) and len(v) == 2:
            num, den = v
            if not den:
                return None
            v = num / den
        f = float(v)
    except (TypeError, ValueError, ZeroDivisionError):
        return None
    if math.isnan(f) or math.isinf(f):
        return None
    return f


def _dms_to_deg(dms) -> float | None:
    """(deg, min, sec) → 十进制度；任一段非法返回 None。"""
    if not isinstance(dms, (tuple, list)) or len(dms) < 3:
        return None
    parts = [_to_float(x) for x in dms[:3]]
    if any(p is None for p in parts):
        return None
    deg, minute, sec = parts  # type: ignore[misc]
    return deg + minute / 60.0 + sec / 3600.0


def validate_wgs84(lat: float | None, lng: float | None) -> tuple[float | None, float | None]:
    """WGS-84 成对校验：有限数、纬 [-90,90]、经 [-180,180]、非 (0,0)。"""
    if lat is None or lng is None or isinstance(lat, bool) or isinstance(lng, bool):
        return None, None
    try:
        flat, flng = float(lat), float(lng)
    except (TypeError, ValueError):
        return None, None
    if math.isnan(flat) or math.isinf(flat) or math.isnan(flng) or math.isinf(flng):
        return None, None
    if not (-90.0 <= flat <= 90.0) or not (-180.0 <= flng <= 180.0):
        return None, None
    if abs(flat) < 1e-6 and abs(flng) < 1e-6:  # (0,0) 是「无定位」的哨兵值
        return None, None
    return flat, flng


def parse_client_gps(raw_lat, raw_lng) -> tuple[float | None, float | None]:
    """解析并校验端侧附带的 WGS-84 坐标；任一缺失/非法返回 (None, None)。"""
    if raw_lat is None or raw_lng is None:
        return None, None
    if isinstance(raw_lat, bool) or isinstance(raw_lng, bool):
        return None, None
    if isinstance(raw_lat, str) and not raw_lat.strip():
        return None, None
    if isinstance(raw_lng, str) and not raw_lng.strip():
        return None, None
    try:
        return validate_wgs84(float(raw_lat), float(raw_lng))
    except (TypeError, ValueError):
        return None, None


def parse_gps_ifd(gps) -> tuple[float | None, float | None]:
    """GPS IFD（dict）→ (lat, lng)；成对校验，任一非法返回 (None, None)。

    抽成纯函数便于单测（不受 PIL 序列化精度影响）。
    """
    if not gps:
        return None, None
    lat = _dms_to_deg(gps.get(_GPS_LAT))
    lng = _dms_to_deg(gps.get(_GPS_LNG))
    if lat is None or lng is None:
        return None, None
    lat_ref = gps.get(_GPS_LAT_REF)
    lng_ref = gps.get(_GPS_LNG_REF)
    if isinstance(lat_ref, bytes):
        lat_ref = lat_ref.decode('ascii', 'ignore')
    if isinstance(lng_ref, bytes):
        lng_ref = lng_ref.decode('ascii', 'ignore')
    if isinstance(lat_ref, str) and lat_ref.strip().upper() == 'S':
        lat = -lat
    if isinstance(lng_ref, str) and lng_ref.strip().upper() == 'W':
        lng = -lng
    return validate_wgs84(lat, lng)


def _gps(exif) -> tuple[float | None, float | None]:
    try:
        return parse_gps_ifd(exif.get_ifd(0x8825) if hasattr(exif, 'get_ifd') else {})
    except Exception:
        return None, None


def extract_image_exif(path: str | Path, default_tz: str = 'Asia/Shanghai') -> dict:
    """提取一张图片的 EXIF 派生字段。

    返回 `{'taken_at': float|None, 'gps_lat': float|None, 'gps_lng': float|None}`。
    永不抛异常：任何解析失败都返回全 None（调用方据此写 exif_scanned=2）。
    """
    try:
        from PIL import Image

        try:  # HEIC 支持（复用 worker.py 的注册写法）
            import pillow_heif

            pillow_heif.register_heif_opener()
        except Exception:
            pass

        with Image.open(path) as im:
            exif = im.getexif()
            if not exif:
                return dict(_EMPTY)
            lat, lng = _gps(exif)
            return {
                'taken_at': _taken_at(exif, default_tz),
                'gps_lat': lat,
                'gps_lng': lng,
            }
    except Exception:
        return dict(_EMPTY)
