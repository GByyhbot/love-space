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


def test_watch_shared_public_api_and_aliases():
    import ast
    from app import watch_shared

    assert watch_shared.same_origin('https://a.example/x', 'https://a.example/y')
    assert not watch_shared.same_origin('https://a.example/x', 'https://b.example/x')
    tok = watch_shared.sign_token(b'test-387', {'k': 'v'}, 60)
    assert watch_shared.verify_token(b'test-387', tok)['k'] == 'v'
    assert watch_shared._same_origin is watch_shared.same_origin
    assert watch_shared._sign_token is watch_shared.sign_token
    assert watch_shared._verify_token is watch_shared.verify_token

    for rel in ('app/dramas.py', 'app/main.py'):
        src = (ROOT / rel).read_text(encoding='utf-8')
        assert 'watch_shared._same_origin' not in src, f'{rel} still calls watch_shared._same_origin'
        assert 'watch_shared._sign_token' not in src, f'{rel} still calls watch_shared._sign_token'
        assert 'watch_shared._verify_token' not in src, f'{rel} still calls watch_shared._verify_token'

    main_src = (ROOT / 'app' / 'main.py').read_text(encoding='utf-8')
    tree = ast.parse(main_src)
    for node in tree.body:
        if isinstance(node, ast.ImportFrom):
            assert not any(alias.name == 'hpp_host' for alias in node.names), \
                'hpp_host must not be imported at top level in app/main.py'
        elif isinstance(node, ast.Import):
            assert not any(alias.name in ('hpp_host', 'app.hpp_host') for alias in node.names), \
                'hpp_host must not be imported at top level in app/main.py'

