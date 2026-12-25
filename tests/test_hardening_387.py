"""Regression tests for 3.8.7 hardening sweep."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def test_web_composer_preview_escapes_media_id():
    app_js = (ROOT / 'static' / 'app.js').read_text(encoding='utf-8')
    assert '/media/${m.id}?preview=true' not in app_js
    assert 'function previews()' in app_js
    m = re.search(r'function previews\(\)\{.*?\n', app_js)
    assert m, 'previews() not found in static/app.js'
    assert 'encodeURIComponent(m.id)' in m.group(0)


def test_web_upload_file_has_size_guard_and_timeout():
    app_js = (ROOT / 'static' / 'app.js').read_text(encoding='utf-8')
    assert '250 * 1024 * 1024' in app_js
    m = re.search(r'function uploadFile\(file.*?\n', app_js)
    assert m, 'uploadFile() not found in static/app.js'
    fn = m.group(0)
    assert 'file.size>MAX_UPLOAD_BYTES' in fn
    assert '单个文件不能超过 250 MB' in fn
    assert 'xhr.timeout=180000' in fn
    assert 'xhr.ontimeout=' in fn
