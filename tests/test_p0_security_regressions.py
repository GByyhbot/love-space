"""P0 安全与可靠性回归测试：
1. /api/music/stream 解灰回退不再因缺少 music_lx 导入报 NameError
2. PUT /api/pose-ai/history 拒绝登记伴侣私密/无权访问的图片（IDOR）
3. POST /api/asr 拒绝转写伴侣私密/无权访问的语音（IDOR）
4. 个人私密相册动态与个人账单在媒体/记录/周报/导出中完全隔离；删个人私密相册不公开旗下动态；伴侣不可降级加密相册模式
5. WATCH_SERVER_HPP 默认关闭；HPP 沙箱不泄漏环境变量且拦截 VM 代码生成逃逸
"""
import io
import os
import subprocess
import sys
import zipfile
from pathlib import Path

from PIL import Image

from app import db, hpp_host, main as main_mod, music_routes

HEADERS = {'X-Love-Space': '1'}


def _png_bytes(color=(120, 180, 210)):
    buf = io.BytesIO()
    Image.new('RGB', (16, 16), color).save(buf, 'PNG')
    return buf.getvalue()


def test_music_lx_imported_in_music_routes():
    assert hasattr(music_routes, 'music_lx')
    assert hasattr(music_routes.music_lx, 'PLATFORMS')


def test_pose_ai_history_blocks_partner_private_media_idor(client_a, client_b):
    r_up = client_a.post(
        '/api/media',
        headers=HEADERS,
        files={'file': ('secret-diary.png', _png_bytes(), 'image/png')},
    )
    assert r_up.status_code == 200, r_up.text
    mid = r_up.json()['id']

    # 挂在 A 的私密日记里，B 无权查看
    r_diary = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'diary',
        'body': {'title': '私密', 'content': '仅我可见', 'media': [mid]},
    })
    assert r_diary.status_code == 200, r_diary.text
    assert client_b.get(f'/media/{mid}').status_code == 404

    # B 试图通过 PUT /api/pose-ai/history 把 A 的私密图片提权为 pose_ai_media
    r_attack = client_b.put('/api/pose-ai/history', headers=HEADERS, json={
        'items': [{
            'id': 'idor-test-1',
            'createdAt': 1730000000001,
            'provider': 'doubao',
            'model': 'm',
            'prompt': 'steal',
            'imageUrl': f'/media/{mid}?preview=true',
        }],
    })
    assert r_attack.status_code == 403
    # 攻击被拦截后，B 仍然无法下载该私密图片
    assert client_b.get(f'/media/{mid}').status_code == 404


def test_asr_blocks_partner_private_audio_idor(client_a, client_b, monkeypatch):
    monkeypatch.setattr(main_mod.asr_mod, 'is_ready', lambda: True)
    # 最小合法 OggS 音频头
    fake_ogg = b'OggS' + b'\x00' * 64
    r_up = client_a.post(
        '/api/media',
        headers=HEADERS,
        files={'file': ('secret.ogg', fake_ogg, 'audio/ogg')},
    )
    assert r_up.status_code == 200, r_up.text
    mid = r_up.json()['id']

    # 写入缓存 transcript，确保即使跳过真实模型也绝不会把私密转写吐给伴侣
    with db.connect() as c:
        c.execute('UPDATE media SET transcript=? WHERE id=?', ('机密语音内容', mid))

    r_asr_a = client_a.post('/api/asr', headers=HEADERS, json={'media_id': mid})
    assert r_asr_a.status_code == 200 and r_asr_a.json()['text'] == '机密语音内容'

    r_asr_b = client_b.post('/api/asr', headers=HEADERS, json={'media_id': mid})
    assert r_asr_b.status_code == 404


def test_personal_locked_album_full_isolation_and_safe_delete(client_a, client_b):
    # A 创建个人私密相册并传图
    alb_id = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': 'A的绝对私密', 'lock_mode': 'personal'},
    }).json()['id']
    mid = client_a.post(
        '/api/media',
        headers=HEADERS,
        files={'file': ('priv-alb.png', _png_bytes((220, 100, 120)), 'image/png')},
    ).json()['id']
    post_id = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post',
        'body': {'content': '私密相册文字', 'media': [mid], 'album': alb_id},
    }).json()['id']

    # 1. B 无法直接读记录、无法读媒体、枚举媒体不可见
    assert client_b.get(f'/api/records/{post_id}', headers=HEADERS).status_code == 404
    assert client_b.get(f'/media/{mid}', headers=HEADERS).status_code == 404
    imgs_b = {x['id'] for x in client_b.get('/api/media/images', headers=HEADERS).json()}
    assert mid not in imgs_b

    # 2. 周报与导出对 B 均不可见
    weekly_b = client_b.get('/api/weekly', headers=HEADERS).json()
    assert all(h['id'] != post_id for h in weekly_b.get('highlights', []))

    exp_b = client_b.get('/api/export', headers=HEADERS)
    assert exp_b.status_code == 200
    with zipfile.ZipFile(io.BytesIO(exp_b.content)) as zf:
        assert post_id not in zf.read('records.json').decode('utf-8')

    # 3. A 创建共享加密相册，B 不能降级其 lock_mode
    shared_alb = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '共享锁', 'lock_mode': 'shared'},
    }).json()['id']
    r_downgrade = client_b.put(f'/api/records/{shared_alb}', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '共享锁', 'lock_mode': 'none'},
    })
    assert r_downgrade.status_code == 403

    # 4. A 删除个人私密相册时，旗下动态应被软删进回收站而不是公开给 B
    assert client_a.delete(f'/api/records/{alb_id}', headers=HEADERS).status_code == 200
    assert client_b.get(f'/api/records/{post_id}', headers=HEADERS).status_code == 404
    assert client_b.get(f'/media/{mid}', headers=HEADERS).status_code == 404


def test_watch_server_hpp_disabled_by_default():
    env = {k: v for k, v in os.environ.items() if k != 'WATCH_SERVER_HPP'}
    probe = '''
from app.main import app
paths = app.openapi()['paths']
assert '/api/watch' in paths
assert not any(p.startswith('/api/watch/hpp/') for p in paths)
assert not any(p.startswith('/api/watch/proxy') for p in paths)
'''
    subprocess.run([sys.executable, '-c', probe], check=True, timeout=30, env=env)


def test_hpp_runner_env_strips_secrets_and_blocks_code_gen(monkeypatch, tmp_path):
    monkeypatch.setenv('BACKUP_PASSWORD', 'top-secret-backup-pw')
    monkeypatch.setenv('SETUP_TOKEN', 'top-secret-setup-tok')
    monkeypatch.setenv('AMAP_WEB_KEY', 'top-secret-amap')
    env = hpp_host._runner_env()
    for secret_key in ('BACKUP_PASSWORD', 'SETUP_TOKEN', 'AMAP_WEB_KEY', 'TRIP_AI_KEY'):
        assert secret_key not in env

    # 构造企图通过 Function / eval 逃逸的恶意插件，验证在 meta 解析阶段即被拒绝
    evil = tmp_path / 'evil.js'
    evil.write_text(
        "export const meta = { id: 'evil.test', name: 'Evil', version: '1', protocol: 1 };\n"
        "export default (hg) => {\n"
        "  const fn = new Function('return 1');\n"
        "  fn();\n"
        "  return {};\n"
        "};\n",
        encoding='utf-8',
    )
    import asyncio
    try:
        asyncio.run(hpp_host._run_node_meta(evil))
        assert False, 'Expected HppError when plugin attempts dynamic code generation'
    except hpp_host.HppError as exc:
        assert exc.status in (422, 502)


def test_web_search_escapes_html_before_highlight():
    js = (Path(__file__).resolve().parents[1] / 'static' / 'app.js').read_text(encoding='utf-8')
    assert "title.replace(re,'<mark>$&</mark>')" not in js
    assert "content.replace(re,'<mark>$&</mark>')" not in js
