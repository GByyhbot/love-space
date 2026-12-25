"""回归测试（3.8.6）：Web 端 XSS 转义、CSP 去行内 onerror、Leaflet 按需加载、死代码清理与 api 超时。"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STATIC = ROOT / 'static'


def test_no_inline_onerror_in_static_js():
    for path in STATIC.glob('*.js'):
        src = path.read_text(encoding='utf-8')
        assert 'onerror="' not in src and "onerror='" not in src, f'{path.name} 存在违反 CSP 的行内 onerror'


def test_single_is_native_app_and_no_ws_cinema_dead_code():
    app_js = (STATIC / 'app.js').read_text(encoding='utf-8')
    defs = re.findall(r'function\s+isNativeApp\s*\(', app_js)
    assert len(defs) == 1, f'isNativeApp 重复定义: {len(defs)} 次'
    assert 'ws-cinema' not in app_js
    assert 'ws-back' not in app_js
    assert 'AbortController' in app_js


def test_leaflet_lazy_loaded_not_eager_in_index():
    html = (STATIC / 'index.html').read_text(encoding='utf-8')
    assert 'leaflet.js' not in html
    assert 'leaflet.css' not in html
    photo_map = (STATIC / 'photo-map.js').read_text(encoding='utf-8')
    assert 'ensureLeaflet' in photo_map
