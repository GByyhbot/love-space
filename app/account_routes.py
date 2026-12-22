"""初始化、邀请绑定、会话及当前成员信息。"""
import os
import secrets

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel, Field

from . import db
from .channel_routes import ntfy_enabled
from .db import connect, now, uid
from .http_policy import ntfy_server_url
from .request_context import access
from .security import current_user, digest_token, login_session, password_hash, password_ok, rate_limit

router = APIRouter()


class Credentials(BaseModel):
    username: str = Field(min_length=3, max_length=40, pattern=r'^[a-zA-Z0-9_.@-]+$')
    password: str = Field(min_length=10, max_length=128)
    name: str = Field(default='亲爱的', min_length=1, max_length=30)
    token: str = Field(default='', max_length=200)


def public_user(row):
    # 2.4.6 气泡各发各的：按人三键随成员载荷下发（与头像/昵称同一份）。
    # bubble_skin/bubble_fg：''=未设置；bubble_swap：NULL=未设置（老库 ALTER 后
    # 恒有列，row 取键不会 KeyError），0/1 归一成 false/true。
    out = {k: row[k] for k in ('id', 'username', 'name', 'admin', 'avatar',
                               'bubble_skin', 'bubble_fg')}
    out['bubble_swap'] = None if row['bubble_swap'] is None else bool(row['bubble_swap'])
    return out


@router.post('/api/setup')
def setup(body: Credentials, request: Request, response: Response):
    rate_limit(request, 'setup')
    required = os.getenv('SETUP_TOKEN', '')
    if required and not secrets.compare_digest(required, body.token):
        raise HTTPException(403, '初始化口令不正确')
    if not required and (access(request).proxied or access(request).peer not in {'127.0.0.1', '::1'}):
        raise HTTPException(403, '请在服务器设置 SETUP_TOKEN 后初始化')
    hashed = password_hash(body.password)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        if c.execute('SELECT count(*) FROM users').fetchone()[0]:
            raise HTTPException(409, '空间已经初始化')
        user_id = uid()
        c.execute('INSERT INTO users(id,username,name,password,admin,created) VALUES (?,?,?,?,1,?)',
                  (user_id, body.username.lower(), body.name.strip(), hashed, now()))
        login_session(c, user_id, response, request)
    return {'ok': True}


@router.post('/api/login')
def login(body: Credentials, request: Request, response: Response):
    rate_limit(request, 'login')
    with connect() as c:
        row = c.execute('SELECT * FROM users WHERE username=?', (body.username.lower(),)).fetchone()
        if not row or not password_ok(body.password, row['password']):
            raise HTTPException(401, '账号或密码不正确')
        login_session(c, row['id'], response, request)
    return {'ok': True}


@router.post('/api/logout')
def logout(request: Request, response: Response, user=Depends(current_user)):
    with connect() as c:
        c.execute('DELETE FROM sessions WHERE token=?', (digest_token(request.cookies.get('love_session', '')),))
    response.delete_cookie('love_session')
    return {'ok': True}


@router.post('/api/invite')
def invite(user=Depends(current_user)):
    with connect() as c:
        if c.execute('SELECT count(*) FROM users').fetchone()[0] >= 2:
            raise HTTPException(409, '你们已经绑定了')
        token = secrets.token_urlsafe(24)
        c.execute('DELETE FROM invites')
        c.execute('INSERT INTO invites VALUES (?,?,0)', (digest_token(token), now() + 86400))
    return {'token': token, 'expires_in': 86400}


@router.post('/api/join')
def join(body: Credentials, request: Request, response: Response):
    rate_limit(request, 'join')
    hashed = password_hash(body.password)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        invitation = c.execute('SELECT * FROM invites WHERE token=? AND used=0 AND expires>?',
                               (digest_token(body.token), now())).fetchone()
        if not invitation or c.execute('SELECT count(*) FROM users').fetchone()[0] != 1:
            raise HTTPException(403, '邀请已失效或空间已满')
        if c.execute('SELECT 1 FROM users WHERE username=?', (body.username.lower(),)).fetchone():
            raise HTTPException(409, '这个账号已经存在')
        user_id = uid()
        c.execute('INSERT INTO users(id,username,name,password,created) VALUES (?,?,?,?,?)',
                  (user_id, body.username.lower(), body.name.strip(), hashed, now()))
        c.execute('UPDATE invites SET used=1')
        login_session(c, user_id, response, request)
        db.notice(c, 'system', '你们的双人空间已开启', actor=user_id)
    return {'ok': True}


@router.get('/api/me')
def me(user=Depends(current_user)):
    with connect() as c:
        # 每个账号使用独立且不可预测的推送 topic，避免通知发给错误账号。
        # NTFY_ENABLED=0（默认）时不下发 topic：前端不连 WS、原生不启动前台服务。
        topic = db.ensure_push_topic(c, user['id']) if ntfy_enabled() else None
        return {'user': public_user(user), 'users': [public_user(u) for u in c.execute('SELECT * FROM users')],
                'space': db.setting(c, 'space'), 'unread': c.execute('SELECT count(*) FROM notices WHERE user_id=? AND seen=0', (user['id'],)).fetchone()[0],
                'chat_unread': c.execute("SELECT count(*) FROM notices WHERE user_id=? AND seen=0 AND event='chat'", (user['id'],)).fetchone()[0],
                'ntfy_topic': topic, 'ntfy_server': ntfy_server_url() if topic else None}
