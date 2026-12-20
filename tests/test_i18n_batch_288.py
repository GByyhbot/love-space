"""2.8.8 汉化清理修复批：后端侧护栏（第 1、2、3 组）。

覆盖：
1. 事件名全覆盖防呆——枚举全部 `db.notice(...)` 的事件字面量，断言 App 与 Web
   两张映射表都登记了（今后新增事件漏登记直接红灯）；
2. 422 校验错误中文化——中文文案、**响应体不含 input 回显**（密码原文绝不外泄）；
3. 异常类名去英文化——中文短语映射，且绝不把异常原文塞进文案。
"""

from __future__ import annotations

import pathlib
import re

import pytest
from fastapi.testclient import TestClient

from app import validation
from app.main import app

ROOT = pathlib.Path(__file__).resolve().parents[1]
HEADERS = {'X-Love-Space': '1'}


def _notice_events() -> set[str]:
    """扫描 app/*.py 里所有 db.notice(cursor, 'event', ...) 的字面量事件名。"""
    found: set[str] = set()
    for f in (ROOT / 'app').glob('*.py'):
        text = f.read_text(encoding='utf-8')
        for m in re.finditer(
            r"db\.notice\(\s*[A-Za-z_][\w]*\s*,\s*['\"]([a-z_]+)['\"]", text
        ):
            found.add(m.group(1))
    return found


def _dart_event_keys() -> set[str]:
    text = (ROOT / 'app-flutter/lib/features/notify/notify_models.dart').read_text(
        encoding='utf-8'
    )
    body = text.split('const Map<String, String> eventNames = <String, String>{', 1)[1]
    body = body.split('};', 1)[0]
    return set(re.findall(r"'([a-z_]+)':", body))


def _web_event_keys() -> set[str]:
    text = (ROOT / 'static/app.js').read_text(encoding='utf-8')
    body = text.split('const eventNames={', 1)[1].split('};', 1)[0]
    return set(re.findall(r"([a-z_]+):'", body))


def test_notice_events_all_registered_both_ends():
    events = _notice_events()
    assert events, '没扫到任何 db.notice 字面量，正则或代码结构变了'
    dart, web = _dart_event_keys(), _web_event_keys()
    missing_dart = sorted(events - dart)
    missing_web = sorted(events - web)
    assert not missing_dart, f'App 事件表缺登记：{missing_dart}'
    assert not missing_web, f'Web 事件表缺登记：{missing_web}'
    # 两端表必须完全同集合（同源事实）
    assert dart == web, f'两端事件表不一致：dart-web={sorted(dart - web)} web-dart={sorted(web - dart)}'


def test_event_fallback_is_chinese_not_english():
    dart = (ROOT / 'app-flutter/lib/features/notify/notify_models.dart').read_text(
        encoding='utf-8'
    )
    web = (ROOT / 'static/app.js').read_text(encoding='utf-8')
    assert "eventNames[id] ?? '其他提醒'" in dart
    assert "eventNames[id]||'其他提醒'" in web


@pytest.fixture()
def client():
    return TestClient(app, base_url='https://testserver')


def test_422_short_password_is_chinese_and_no_input_echo(client):
    resp = client.post(
        '/api/login',
        json={'username': 'yangyuhui', 'password': '12345'},
        headers=HEADERS,
    )
    assert resp.status_code == 422
    body = resp.text
    assert '密码至少 10 个字符' in body
    assert '12345' not in body, '响应体不许回显密码原文'
    assert '"input"' not in body, 'Pydantic 原始 input 字段必须剥掉'
    assert 'String should have' not in body, '英文原文不许上屏'


def test_422_bad_username_format_is_chinese(client):
    resp = client.post(
        '/api/login',
        json={'username': 'bad name!', 'password': '0123456789'},
        headers=HEADERS,
    )
    assert resp.status_code == 422
    assert '账号格式不正确' in resp.text


def test_422_missing_field_says_fill_it(client):
    resp = client.post('/api/login', json={'username': 'yangyuhui'}, headers=HEADERS)
    assert resp.status_code == 422
    assert '请填写密码' in resp.text


def test_exception_labels_are_chinese_and_hide_class_names():
    assert validation.zh_exception_label(PermissionError('x')) == '权限不足'
    assert validation.zh_exception_label(TimeoutError('x')) == '连接超时'
    assert validation.zh_exception_label(OSError('x')) == '存储读写异常'
    assert validation.zh_exception_label(RuntimeError('boom')) == '未知异常'
    # 组合句里既无类名也无原文
    msg = validation.zh_exception_message(TimeoutError('secret-token-in-url'), '发送失败')
    assert msg == '发送失败（连接超时）'
    assert 'TimeoutError' not in msg and 'secret-token' not in msg
