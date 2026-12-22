"""记录正文校验及可见性、编辑权限判断。"""
import datetime as dt
import re

from fastapi import HTTPException

from . import auto_ledger, db, music_online, trips
from .db import now


def clean_body(c, kind, data, user_id, previous=None):
    if kind == 'trip':
        data = trips.clean_trip(data, previous, user_id)
    if kind not in db.KINDS:
        raise HTTPException(422, '未知记录类型')
    if kind == 'personal_wish':
        raise HTTPException(422, '个人心愿请使用专属加密接口保存')
    permitted = {'title', 'content', 'date', 'media', 'album', 'publish_at', 'annual', 'remind_days',
                 'category', 'done', 'emoji', 'target', 'completion_post', 'sticker', 'amount',
                 'start', 'cycle', 'length', 'flow', 'symptoms',
                 'color', 'pain', 'sex', 'mood', 'weight', 'discharge', 'temp',
                 'reply_to', 'pinned', 'location', 'song', 'watch_invite',
                 'album_only', 'dur', 'lock_mode',
                 'order_no', 'merchant', 'item_name', 'source_app', 'pay_mode', 'daifu_role',
                 'auto_captured', 'dedup_key', 'scope'}
    if kind == 'music':
        permitted.update({'lyrics'})
        if not isinstance(data.get('lyrics', ''), str) or len(data.get('lyrics', '')) > 30000:
            raise HTTPException(422, '歌词最多 30000 字')
    if kind == 'trip':
        permitted.update({'days', 'entries', 'budget', 'revision', 'plans', 'confirmed', 'journey'})
    body = {k: v for k, v in data.items() if k in permitted}
    if 'watch_invite' in body:
        invite = body['watch_invite']
        if not isinstance(invite, dict) or invite.get('v') != 1:
            raise HTTPException(422, '邀请卡片格式不正确')
        clean_inv = {'v': 1}
        inv_title = str(invite.get('title') or '').strip()[:120]
        inv_src = str(invite.get('source_label') or '').strip()[:40]
        if inv_title:
            clean_inv['title'] = inv_title
        if inv_src:
            clean_inv['source_label'] = inv_src
        body['watch_invite'] = clean_inv
    # 2.4.12 裁定1：顶层 dur（秒）= 投放文件夹入库的本地歌曲时长。
    # 非负数校验、非法直接丢弃（不报错——手造请求的脏值不该毁掉整条记录）。
    if 'dur' in body:
        dur_val = body['dur']
        try:
            dur_val = int(dur_val)
        except (TypeError, ValueError):
            dur_val = -1
        if dur_val < 0:
            body.pop('dur', None)
        else:
            body['dur'] = min(dur_val, 86400)
    if kind == 'album':
        if 'lock_mode' in body:
            raw_mode = str(body.get('lock_mode') or 'none').strip().lower()
            if raw_mode not in {'none', 'shared', 'personal'}:
                raise HTTPException(422, '加密相册类型不正确')
            if raw_mode == 'none':
                body.pop('lock_mode', None)
            else:
                body['lock_mode'] = raw_mode
        elif previous and previous.get('lock_mode') in {'shared', 'personal'}:
            body['lock_mode'] = previous['lock_mode']
    else:
        body.pop('lock_mode', None)
    if 'album_only' in body:
        # 传照片专属动态的显式标记（2.4.2）：只有 body 里带这个键的 post 才
        # 会被动态列表收口过滤（见 GET /api/records）；禁止按"正文为空"之类
        # 特征猜测——正常发动态（哪怕纯图无字）绝不带这个键。
        if not isinstance(body['album_only'], bool):
            raise HTTPException(422, '标记格式不正确')
    elif kind == 'post' and previous and previous.get('album_only') is True:
        # 编辑既有标记记录时客户端以原始 body 为底只盖改动键，可能不显式
        # 带这个键：保留原标记，防止半截 body 的 PUT 把标记洗掉，退化成
        # 普通动态重新出现在时光里。
        body['album_only'] = True
    if 'location' in body:
        # 聊天里的「位置」消息：只存经纬度，地名让客户端去地图里显示，
        # 免得把第三方逆地理编码服务写进数据层。
        loc = body['location']
        if not isinstance(loc, dict):
            raise HTTPException(422, '位置格式不正确')
        try:
            lat, lng = float(loc.get('lat')), float(loc.get('lng'))
        except (TypeError, ValueError):
            raise HTTPException(422, '位置坐标不正确')
        if not (-90 <= lat <= 90 and -180 <= lng <= 180):
            raise HTTPException(422, '位置坐标超出范围')
        body['location'] = {'lat': round(lat, 5), 'lng': round(lng, 5)}
    if 'song' in body:
        # 聊天里分享的歌：只存歌单条目的摘要 + 音频媒体 id，不复制音频文件本身。
        song = body['song']
        if not isinstance(song, dict):
            raise HTTPException(422, '歌曲格式不正确')
        title = song.get('title')
        artist = song.get('artist') or ''
        mid = song.get('mid') or ''
        if not isinstance(title, str) or not title.strip() or len(title) > 120:
            raise HTTPException(422, '歌名不能为空且不超过 120 字')
        if not isinstance(artist, str) or len(artist) > 200:
            raise HTTPException(422, '歌手信息过长')
        if not isinstance(mid, str) or not re.fullmatch(r'[0-9A-Za-z_-]{0,64}', mid):
            raise HTTPException(422, '音频编号不正确')
        # 在线搜来的歌可能只有网易云/开源接口的 song_id 或试听/外链地址；两个都没有就拦掉。
        src = music_online.music_url(song.get('src'))
        art = music_online.music_url(song.get('art'))
        provider = str(song.get('provider') or '').strip().lower()[:32]
        song_id = str(song.get('song_id') or song.get('id') or '').strip()[:64]
        if not mid and not src and not song_id:
            raise HTTPException(422, '这首歌没有可播放的音频')
        try:
            dur = int(song.get('dur') or 0)
        except (TypeError, ValueError):
            dur = 0
        song_clean = {'title': title.strip()[:120], 'artist': artist.strip()[:200], 'mid': mid,
                      'src': src, 'art': art, 'dur': max(0, min(3600, dur))}
        if provider:
            song_clean['provider'] = provider
        if song_id:
            song_clean['song_id'] = song_id
        if kind == 'music':
            if song.get('art') and not art and song.get('art') != ((previous or {}).get('song') or {}).get('art'):
                raise HTTPException(422, '请使用支持的音乐平台封面地址')
            prior = (previous or {}).get('song') or {}
            if mid and prior.get('mid') == mid:
                for key in ('sha256', 'source_key'):
                    if key in prior:
                        song_clean[key] = prior[key]
        body['song'] = song_clean
    if 'sticker' in body and (not isinstance(body['sticker'], str)
                              or not re.fullmatch(r'/static/stickers/[a-z0-9]+/\d+\.(webm|webp)', body['sticker'])):
        raise HTTPException(422, '表情格式不正确')
    for key in ('title', 'content', 'date', 'album', 'category', 'emoji', 'target', 'completion_post'):
        if key in body and (not isinstance(body[key], str) or len(body[key]) > (20000 if key == 'content' else 200)):
            raise HTTPException(422, '文字长度或格式不正确')
    for key in ('annual', 'done'):
        if key not in body:
            continue
        if not isinstance(body[key], (bool, str)):
            raise HTTPException(422, '状态格式不正确')
        if key == 'annual' and isinstance(body[key], str) and body[key] != 'lunar':
            raise HTTPException(422, '重复方式仅支持 每年公历 / 每年农历 / 一次')
    if 'remind_days' in body and (type(body['remind_days']) is not int or not 0 <= body['remind_days'] <= 365):
        raise HTTPException(422, '提前提醒天数需在 0–365 之间')
    if 'amount' in body:
        # 账本金额：只接受数字，落库前统一成两位小数；上限 1 亿，挡住误输的长串数字
        try:
            amount = round(float(body['amount']), 2)
        except (TypeError, ValueError):
            raise HTTPException(422, '金额格式不正确')
        if not 0 <= amount <= 100000000:
            raise HTTPException(422, '金额需在 0–1 亿之间')
        body['amount'] = amount
    if kind == 'ledger':
        for k, limit in (('order_no', 100), ('merchant', 120), ('item_name', 200),
                         ('source_app', 64), ('dedup_key', 128)):
            if k in body:
                v = str(body[k] or '').strip()
                if k == 'order_no':
                    v = auto_ledger.normalize_order_no(v)
                if v:
                    body[k] = v[:limit]
                else:
                    body.pop(k, None)
        if 'pay_mode' in body:
            pm = str(body['pay_mode'] or 'normal').strip().lower()
            if pm in auto_ledger.PAY_MODES and pm != 'normal':
                body['pay_mode'] = pm
            else:
                body.pop('pay_mode', None)
        if 'daifu_role' in body:
            dr = str(body['daifu_role'] or '').strip().lower()
            if dr in {'payer', 'requester'}:
                body['daifu_role'] = dr
            else:
                body.pop('daifu_role', None)
        if 'auto_captured' in body:
            if isinstance(body['auto_captured'], bool):
                if not body['auto_captured']:
                    body.pop('auto_captured', None)
            else:
                body.pop('auto_captured', None)
        if 'scope' in body:
            sc = str(body['scope'] or 'shared').strip().lower()
            if sc == 'personal':
                body['scope'] = 'personal'
            else:
                body.pop('scope', None)
    else:
        for k in ('order_no', 'merchant', 'item_name', 'source_app', 'pay_mode',
                  'daifu_role', 'auto_captured', 'dedup_key', 'scope'):
            body.pop(k, None)
    if kind == 'period':
        # 生理期只有一种 kind，靠字段分两类行：
        #   · 经期行：有 start，记这次从哪天来、来几天，参与周期推算
        #   · 日记录行：有 date、没有 start，记那一天的量/色/痛感/心情/体重/体温
        # cycle/length 允许用户手工改（默认由历史自动推算），但必须落在生理上说得通的区间，
        # 否则日历和预测会画出不可能的格子。
        for key in ('cycle', 'length'):
            if body.get(key) in (None, ''):
                body.pop(key, None)
                continue
            if type(body[key]) is not int or not (15 <= body[key] <= 60 if key == 'cycle' else 1 <= body[key] <= 15):
                raise HTTPException(422, '周期需在 15–60 天、经期需在 1–15 天之间')
        # flow 从「少/中/多」扩成 1–5 档，旧数据里的中文档位继续认，不至于打不开老记录
        flow = body.get('flow')
        if flow in (None, ''):
            body.pop('flow', None)
        elif not (flow in ('少', '中', '多') or (type(flow) is int and 1 <= flow <= 5)):
            raise HTTPException(422, '经量只能是 1–5 档')
        # 档位字段统一按 1..N 编号落库：文案和图标只活在前端，加选项不用改后端
        for key, top, name in (('color', 5, '颜色'), ('pain', 5, '痛感'),
                               ('discharge', 5, '白带'), ('mood', 20, '心情')):
            if key not in body:
                continue
            value = body[key]
            if value in (None, ''):
                body.pop(key)
                continue
            if type(value) is not int or not 1 <= value <= top:
                raise HTTPException(422, f'{name}的档位不正确')
        sex = body.get('sex')
        if sex is not None:
            # 一天可以有好几次，每次单独记措施（w）和时间（t）。两种形状都收：
            #   [2, 4]                      —— 早期版本只记了措施编号
            #   [{'t': '16:14', 'w': [2]}]  —— 现在的一次记录
            # 落库前统一成后者，前端只处理一种形状。
            if not isinstance(sex, list) or len(sex) > 8:
                raise HTTPException(422, '最多记八次')
            entries = []
            for item in sex:
                if type(item) is int:
                    if not 1 <= item <= 10:
                        raise HTTPException(422, '避孕方式的选项不正确')
                    entries.append({'t': '', 'w': [item]})
                    continue
                if not isinstance(item, dict):
                    raise HTTPException(422, '避孕方式的选项不正确')
                ways = item.get('w') or []
                if not isinstance(ways, list) or len(ways) > 10 \
                        or any(type(w) is not int or not 1 <= w <= 10 for w in ways):
                    raise HTTPException(422, '避孕方式的选项不正确')
                when = item.get('t') or ''
                if when:
                    if not isinstance(when, str) or not re.fullmatch(r'([01]\d|2[0-3]):[0-5]\d', when):
                        raise HTTPException(422, '时间格式不正确')
                entries.append({'t': when, 'w': list(dict.fromkeys(ways))})
            body['sex'] = entries
        for key, low, high, name in (('weight', 20.0, 300.0, '体重'), ('temp', 30.0, 45.0, '体温')):
            if key not in body:
                continue
            try:
                value = round(float(body[key]), 1)
            except (TypeError, ValueError):
                body.pop(key)
                continue
            if not low <= value <= high:
                raise HTTPException(422, f'{name}需在 {low:g}–{high:g} 之间')
            body[key] = value
        symptoms = body.get('symptoms')
        if symptoms is not None:
            if not isinstance(symptoms, list) or len(symptoms) > 20 \
                    or any(not isinstance(s, str) or not s.strip() or len(s) > 16 for s in symptoms):
                raise HTTPException(422, '症状最多二十项，每项不超过十六个字')
            body['symptoms'] = list(dict.fromkeys(s.strip() for s in symptoms if s.strip()))
    for key in ('date', 'target', 'start'):
        if body.get(key):
            try:
                dt.date.fromisoformat(body[key])
            except ValueError:
                raise HTTPException(422, '日期格式不正确')
    if kind != 'chat':
        # 引用/置顶只对聊天消息有意义，别的类型带进来一律丢掉，不留脏字段
        body.pop('reply_to', None)
        body.pop('pinned', None)
    if 'reply_to' in body:
        # 只存「引用了哪条 + 当时那句话的摘要」：原消息之后被撤回或改掉，引用条也还看得懂
        quote = body['reply_to']
        if quote in (None, '', {}):
            body.pop('reply_to')
        elif not isinstance(quote, dict):
            raise HTTPException(422, '引用的消息格式不正确')
        else:
            rid = str(quote.get('id') or '').strip()
            if not rid or len(rid) > 64:
                raise HTTPException(422, '引用的消息格式不正确')
            text = quote.get('text') or ''
            body['reply_to'] = {'id': rid, 'text': str(text)[:80]}
    if 'pinned' in body and not isinstance(body['pinned'], bool):
        raise HTTPException(422, '置顶状态不正确')
    if kind == 'anniversary' and not body.get('date'):
        raise HTTPException(422, '请选择纪念日日期')
    if kind == 'period' and not (body.get('start') or body.get('date')):
        raise HTTPException(422, '请选择这次经期开始的日期')
    mids = body.get('media', [])
    if not isinstance(mids, list) or len(mids) > 30 or any(not isinstance(m, str) for m in mids):
        raise HTTPException(422, '每条记录最多添加三十个附件')
    body['media'] = list(dict.fromkeys(mids))
    if kind in {'album', 'anniversary', 'wish', 'habit', 'question', 'music'} and not body.get('title', '').strip():
        raise HTTPException(422, '请填写标题')
    if kind in {'post', 'diary', 'surprise', 'note', 'chat'} and not (
            body.get('content', '').strip() or mids or body.get('sticker')
            or body.get('location') or body.get('song') or body.get('watch_invite')):
        raise HTTPException(422, '写点什么或添加一个附件吧')
    if kind == 'question' and mids:
        raise HTTPException(422, '问答暂不支持附件')
    for mid in mids:
        row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        # 上一行的 media_visible 已经涵盖"能被引用"的判断；原来后面还跟着一条
        # 完全等价的重复校验，等于每张图多付一次全表扫描的代价
        if not row or not db.media_visible(c, mid, user_id):
            raise HTTPException(403, '附件不可访问')
        if kind == 'trip' and not row['mime'].startswith('image/'):
            raise HTTPException(422, '旅记只支持图片附件')
    if mids:
        # 附件随记录保存，脱离"未使用"状态，不再被孤儿清理
        # （原来靠 AFTER UPDATE ON media 触发器顺带推进共享 revision，已改为显式调用）
        # 2.4.11：按记录 kind 首次定区（album 按 timeline 引用计——裁定1）
        db.mark_attached(c, mids, zone=db.zone_for_kind(kind, body))
    if body.get('album'):
        album = c.execute('SELECT * FROM records WHERE id=? AND kind=\'album\' AND deleted IS NULL', (body['album'],)).fetchone()
        if not album or not db.visible(album, user_id):
            raise HTTPException(422, '相册不存在')
    if kind == 'surprise':
        value = body.get('publish_at')
        if not isinstance(value, (int, float)) or not now() < value < now() + 50 * 366 * 86400:
            raise HTTPException(422, '请选择未来的公开时间')
    else:
        body.pop('publish_at', None)
    return body


def get_record(c, rid, user, editable=False, include_deleted=False):
    row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
    if not row or (not include_deleted and not db.visible_record(c, row, user['id'])):
        raise HTTPException(404, '记录不存在')
    if include_deleted and row['author'] != user['id']:
        raise HTTPException(404, '记录不存在')
    if editable and row['author'] != user['id'] and row['kind'] not in db.SHARED_EDIT:
        raise HTTPException(403, '只有作者可以修改这条记录')
    return row
