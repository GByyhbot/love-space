"""原生推送、浏览器订阅、通知渠道和投递记录。"""
import json
import logging
import os

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from . import db, webpush as webpush_service
from .db import connect, dumps, now, uid
from .security import PURPOSE_CHANNEL_CONFIG, cipher, current_user

router = APIRouter()
log = logging.getLogger('love.space')


def nudge_worker():
    """唤醒后台投递循环。唤醒失败不影响请求本身，但要把原因留在日志里。"""
    try:
        from . import worker
        worker.nudge()
    except Exception:
        log.debug('唤醒后台投递循环失败', exc_info=True)


def ntfy_enabled():
    """内置 ntfy 系统推送总开关（默认关闭）。

    背景：手机端弹窗/锁屏推送已改由第三方渠道（企业微信等）+ 浏览器 Web Push 承担，
    db.notice() 不再写 push_outbox —— 也就是说服务端根本不往 ntfy 发消息，
    前端 WebSocket 与原生前台服务都成了空转（白占常驻通知与电量）。
    关闭后 /api/me 不再下发 topic，前端自然不连 WS、原生也不启动/立即停止服务。
    恢复：.env 里设 NTFY_ENABLED=1 并重建容器即可，代码与配置都在。
    """
    return os.getenv('NTFY_ENABLED', '0').strip().lower() in {'1', 'true', 'yes', 'on'}


class BrowserPushInput(BaseModel):
    endpoint: str = Field(min_length=1, max_length=4096)
    keys: dict[str, str]


class BrowserPushEndpoint(BaseModel):
    endpoint: str = Field(min_length=1, max_length=4096)


@router.post('/api/native-push/test')
def test_native_push(user=Depends(current_user)):
    if not ntfy_enabled():
        raise HTTPException(503, '内置 ntfy 系统推送已停用，通知由第三方渠道与浏览器 Web Push 承担')
    with connect() as c:
        topic = db.ensure_push_topic(c, user['id'])
        nid = uid()
        timestamp = now()
        c.execute('INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)',
                  (nid, user['id'], 'test', '后台推送测试', None, timestamp, None))
        c.execute('INSERT INTO push_outbox(id,notice_id,user_id,topic,title,next_at) VALUES (?,?,?,?,?,?)',
                  (uid(), nid, user['id'], topic, '后台推送测试', timestamp))
    nudge_worker()
    return {'ok': True}


@router.get('/api/webpush')
def webpush_status(user=Depends(current_user)):
    with connect() as c:
        count = c.execute('SELECT count(*) FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchone()[0]
    return {'public_key': webpush_service.public_key(), 'devices': count}


@router.put('/api/webpush/subscription')
def save_webpush_subscription(body: BrowserPushInput, user=Depends(current_user)):
    try:
        subscription = webpush_service.validate_subscription(body.model_dump())
    except ValueError as exc:
        raise HTTPException(422, str(exc)) from exc
    endpoint_digest = webpush_service.endpoint_hash(subscription['endpoint'])
    sealed = webpush_service.seal_subscription(subscription)
    with connect() as c:
        old = c.execute('SELECT id,user_id FROM webpush_subscriptions WHERE endpoint_hash=?', (endpoint_digest,)).fetchone()
        if old and old['user_id'] != user['id']:
            # A browser endpoint belongs to one signed-in account at a time.
            c.execute('DELETE FROM webpush_subscriptions WHERE id=?', (old['id'],))
            old = None
        if old:
            c.execute('UPDATE webpush_subscriptions SET payload=?,updated=? WHERE id=?',
                      (sealed, now(), old['id']))
        else:
            c.execute('INSERT INTO webpush_subscriptions(id,user_id,endpoint_hash,payload,created,updated) VALUES (?,?,?,?,?,?)',
                      (uid(), user['id'], endpoint_digest, sealed, now(), now()))
        count = c.execute('SELECT count(*) FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchone()[0]
    return {'ok': True, 'devices': count}


@router.post('/api/webpush/unsubscribe')
def remove_webpush_subscription(body: BrowserPushEndpoint, user=Depends(current_user)):
    endpoint_digest = webpush_service.endpoint_hash(body.endpoint)
    with connect() as c:
        c.execute('DELETE FROM webpush_subscriptions WHERE user_id=? AND endpoint_hash=?',
                  (user['id'], endpoint_digest))
        count = c.execute('SELECT count(*) FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchone()[0]
    return {'ok': True, 'devices': count}


@router.post('/api/webpush/test')
def test_webpush(user=Depends(current_user)):
    with connect() as c:
        subscriptions = c.execute('SELECT id FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchall()
        if not subscriptions:
            raise HTTPException(409, '请先在当前设备开启浏览器通知')
        nid = uid()
        c.execute('INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)',
                  (nid, user['id'], 'test', '恋爱空间测试通知', None, now(), None))
        for subscription in subscriptions:
            c.execute('INSERT INTO webpush_outbox(id,notice_id,subscription_id,user_id,next_at) VALUES (?,?,?,?,?)',
                      (uid(), nid, subscription['id'], user['id'], now()))
    nudge_worker()
    return {'ok': True}


CHANNEL_KINDS = {'smtp', 'bark', 'serverchan', 'pushplus', 'wecom', 'webhook', 'telegram', 'dingtalk', 'feishu', 'ntfy'}
EVENTS = {'chat', 'comment', 'note', 'activity', 'anniversary', 'wish', 'surprise', 'habit',
          'backup', 'storage', 'system', 'period', 'peer_alert'}


class ChannelInput(BaseModel):
    kind: str
    name: str = Field(min_length=1, max_length=60)
    config: dict = Field(default_factory=dict)
    events: list[str] = Field(default_factory=lambda: ['chat', 'comment', 'anniversary', 'surprise'])
    enabled: bool = True
    quiet_start: int = Field(default=22, ge=0, le=23)
    quiet_end: int = Field(default=8, ge=0, le=23)
    interval: int = Field(default=300, ge=0, le=86400)


@router.get('/api/channels')
def channels(user=Depends(current_user)):
    with connect() as c:
        result = []
        for row in c.execute('SELECT * FROM channels WHERE owner=?', (user['id'],)):
            item = dict(row)
            item.pop('config')
            item['events'] = json.loads(item['events'])
            result.append(item)
    return result


@router.post('/api/channels')
def add_channel(body: ChannelInput, user=Depends(current_user)):
    from .notifications import validate_config
    if body.kind not in CHANNEL_KINDS or not set(body.events).issubset(EVENTS):
        raise HTTPException(422, '通知类型不正确')
    try:
        validate_config(body.kind, body.config)
    except ValueError as e:
        raise HTTPException(422, str(e))
    with connect() as c:
        cid = uid()
        c.execute('INSERT INTO channels VALUES (?,?,?,?,?,?,?,?,?,?)',
                  (cid, user['id'], body.kind, body.name, cipher(PURPOSE_CHANNEL_CONFIG).encrypt(dumps(body.config).encode()).decode(),
                   dumps(body.events), body.enabled, body.quiet_start, body.quiet_end, body.interval))
    return {'id': cid}


@router.delete('/api/channels/{cid}')
def delete_channel(cid: str, user=Depends(current_user)):
    with connect() as c:
        c.execute('DELETE FROM channels WHERE id=? AND owner=?', (cid, user['id']))
    return {'ok': True}


@router.post('/api/channels/{cid}/test')
def test_channel(cid: str, user=Depends(current_user)):
    with connect() as c:
        channel = c.execute('SELECT * FROM channels WHERE id=? AND owner=?', (cid, user['id'])).fetchone()
        if not channel:
            raise HTTPException(404, '渠道不存在')
        nid = uid()
        c.execute('INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)', (nid, user['id'], 'test', '恋爱空间测试通知', None, now(), None))
        c.execute('INSERT INTO deliveries(id,notice_id,channel_id,next_at) VALUES (?,?,?,?)', (uid(), nid, cid, now()))
    nudge_worker()
    return {'ok': True}


@router.get('/api/deliveries')
def deliveries(user=Depends(current_user)):
    with connect() as c:
        return [dict(r) for r in c.execute('''SELECT d.id,d.status,d.attempts,d.error,d.sent_at,n.title,c.name
          FROM deliveries d JOIN channels c ON c.id=d.channel_id JOIN notices n ON n.id=d.notice_id
          WHERE c.owner=? ORDER BY n.created DESC LIMIT 100''', (user['id'],))]


@router.post('/api/deliveries/{did}/retry')
def retry_delivery(did: str, user=Depends(current_user)):
    with connect() as c:
        c.execute("UPDATE deliveries SET status='pending',attempts=0,next_at=?,error=NULL WHERE id=? AND status='failed' AND channel_id IN (SELECT id FROM channels WHERE owner=?)", (now(), did, user['id']))
    return {'ok': True}
