"""Music account login. Provider session keys never leave this process."""
import base64
import io
import os
import re
import secrets
import time

import httpx
import qrcode
from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, Field

from . import music_lx, music_online
from .security import current_user, rate_limit

router = APIRouter(prefix='/api/music/login')
_sessions = {}


class Login(BaseModel):
    platform: str = Field(max_length=16)
    action: str = Field(max_length=12)
    ticket: str = Field(default='', max_length=64)
    phone: str = Field(default='', max_length=16)
    code: str = Field(default='', max_length=10)
    userid: str = Field(default='', max_length=24)


def _bases():
    # Never send verification codes to a URL supplied by the mobile client.
    ncm = os.getenv('MUSIC_API_BASE', '').strip().rstrip('/')
    if 'meting' in ncm.lower() or ncm != music_online.get_api_base():
        ncm = ''
    return ncm, music_lx.gateway(), os.getenv('MUSIC_KUGOU_API_BASE', '').strip().rstrip('/')


def methods():
    ncm, go, kg = _bases()
    return {'netease': ['qr', 'sms'] if ncm else [],
            'kugou': (['qr'] if go else []) + (['sms'] if go and kg else [])}


def _ticket(user, platform, mode, value):
    key = secrets.token_urlsafe(24)
    _sessions[key] = (user, platform, mode, value, time.monotonic() + 180)
    return key


def _qr(url):
    if not isinstance(url, str) or not url or len(url) > 1800:
        raise ValueError()
    buf = io.BytesIO()
    qrcode.make(url, box_size=6, border=4).save(buf, format='PNG')
    return base64.b64encode(buf.getvalue()).decode()


async def _call(client, url, body=None, params=None):
    if body is None:
        response = await client.get(url, params=params)
    else:
        response = await client.post(url, json=body, params=params)
    response.raise_for_status()
    return response.json()


def _save_ncm(data):
    cookie = data.get('cookie') or ''
    match = re.search(r'(?:^|;\s*)MUSIC_U=([^;\s]+)', cookie)
    if not match or len(match[1]) > 3850:
        raise HTTPException(502, '平台未返回有效登录态，请在官方客户端确认')
    music_online.save_config(netease_cookie='MUSIC_U=' + match[1])


async def _login(client, form, uid):
    ncm, go, kg = _bases()
    platform, action = form.platform, form.action
    mode = {'qr': 'qr', 'poll': 'qr', 'sms': 'sms', 'verify': 'sms'}.get(action)
    if not mode or mode not in methods().get(platform, []):
        raise HTTPException(422, '请先在服务器配置该平台登录服务')
    now = time.monotonic()
    for key in list(_sessions):
        if _sessions[key][-1] <= now:
            _sessions.pop(key)
    netease = platform == 'netease'
    endpoint = go + '/api/v1/system/qr_login/kugou'
    stamp = {'timestamp': int(time.time() * 1000)}
    if action == 'qr':
        if netease:
            data = (await _call(client, ncm + '/login/qr/key', {}, stamp))['data']
            key = data['unikey']
            qr = (await _call(client, ncm + '/login/qr/create', {'key': key}, stamp))['data']['qrurl']
        else:
            data = (await _call(client, endpoint, {}))['data']
            key, qr = data['key'], data['url']
        if not key:
            raise ValueError()
        return {'image': _qr(qr), 'ticket': _ticket(uid, platform, mode, key)}
    if action == 'sms':
        if not re.fullmatch(r'1[3-9][0-9]{9}', form.phone):
            raise HTTPException(422, '请输入中国大陆手机号')
        if netease:
            data = await _call(client, ncm + '/captcha/sent', {'phone': form.phone, 'ctcode': '86'})
            ok = data.get('code') == 200 and data.get('data') is not False
        else:
            data = await _call(client, kg + '/captcha/sent', {'mobile': form.phone})
            ok = data.get('status') == 1
        if not ok:
            raise HTTPException(422, '短信发送失败，请检查号码或在官方客户端完成验证')
        return {'ticket': _ticket(uid, platform, mode, form.phone)}
    session = _sessions.get(form.ticket)
    if not session or session[:3] != (uid, platform, mode):
        raise HTTPException(410, '登录会话已失效，请重新获取')
    value = session[3]
    if action == 'poll':
        if netease:
            data = await _call(client, ncm + '/login/qr/check', {'key': value}, stamp)
            status = {800: 'expired', 801: 'waiting', 802: 'scanned', 803: 'success'}.get(data.get('code'), 'failed')
        else:
            data = (await _call(client, endpoint, params={'key': value}))['data']
            status = data['status']
        if status in ('waiting', 'scanned'):
            return {'status': status}
        _sessions.pop(form.ticket, None)
        if status != 'success':
            raise HTTPException(410, '二维码已过期或登录取消，请重新扫码')
        if netease:
            _save_ncm(data)
        elif (data.get('extra') or {}).get('cookie_saved') != 'true':
            raise HTTPException(502, '扫码成功，但音乐服务未保存登录态')
    else:
        if not re.fullmatch('[0-9]{4,8}', form.code) or not re.fullmatch('[0-9]{0,22}', form.userid):
            raise HTTPException(422, '请检查验证码或账号编号')
        if netease:
            data = await _call(client, ncm + '/login/cellphone', {'phone': value, 'captcha': form.code})
            if data.get('code') != 200:
                raise HTTPException(422, '验证码无效或需要官方客户端确认')
            _save_ncm(data)
        else:
            payload = {'mobile': value, 'code': form.code}
            if form.userid:
                payload['userid'] = form.userid
            data = await _call(client, kg + '/login/cellphone', payload)
            result = data.get('data') or {}
            if data.get('status') != 1 or not isinstance(result, dict) or not all(
                    result.get(k) for k in ('token', 'userid')):
                raise HTTPException(422, '验证码无效，多账号请同时填写酷狗用户 ID')
            fields = [f'{k}={result[k]}' for k in ('userid', 'token', 'vip_token', 'vip_type', 't1')
                      if result.get(k) and re.fullmatch(r'[^;\s]+', str(result[k]))]
            if not any(f.startswith('token=') for f in fields) or not str(result['userid']).isdigit():
                raise ValueError()
            saved = await _call(client, go + '/api/v1/system/cookies', {'kugou': '; '.join(fields)})
            if saved.get('status') != 'ok':
                raise ValueError()
        _sessions.pop(form.ticket, None)
    return {'status': 'success'}


@router.post('')
async def login(form: Login, request: Request, user=Depends(current_user)):
    action = form.action
    if action not in ('qr', 'poll', 'sms', 'verify'):
        raise HTTPException(422, '不支持的登录方式')
    limit, window = {'sms': (1, 60), 'verify': (5, 300), 'qr': (6, 60), 'poll': (60, 60)}[action]
    rate_limit(request, 'music-login-' + action + '-' + user['id'], limit, window)
    try:
        async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
            return await _login(client, form, user['id'])
    except HTTPException:
        raise
    except Exception:
        raise HTTPException(502, '音乐登录服务不可用，请检查服务器配置或稍后重试') from None
