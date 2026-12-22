"""个人资料、双人空间设置及聊天气泡资源。"""
import datetime as dt
import re
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

from . import db
from .db import connect
from .security import current_user, password_hash, password_ok

router = APIRouter()


class Profile(BaseModel):
    name: str = Field(min_length=1, max_length=30)
    avatar: str = ''
    old_password: str = ''
    new_password: str = ''
    # 2.4.6 气泡各发各的：按人三键。None=本次不改；bubble_skin/bubble_fg 用 ''
    # 表示清空（bubble_skin='' 时连同 fg/swap 一起清空=恢复未设置整体）；
    # bubble_swap 只能设置 true/false（独立清空无入口，随 skin='' 整体清空，
    # 摘要注明取舍）。Profile 没有 user id 字段，pydantic 对额外字段默认忽略
    # ——请求里带别人的 id 一律被丢弃，永远只改当前登录用户自己。
    bubble_skin: str | None = Field(default=None, max_length=80)
    bubble_fg: str | None = Field(default=None, max_length=8)
    bubble_swap: bool | None = None


def validate_bubble_skin(skin):
    """按人皮肤 id 必须在 /api/bubbles 目录内（与清单同一套正则与排除规则），
    不存在 → 422 透传文案。镜像图 <名>-r.png 不是可选皮肤，一并拒绝。"""
    m = re.fullmatch(r'([A-Za-z0-9_-]{1,24})/([A-Za-z0-9_-]{1,40})\.png', skin or '')
    if not m or (m.group(2) + '.png').endswith('-r.png'):
        raise HTTPException(422, '没有这张气泡')
    path = _bubble_dir() / m.group(1) / (m.group(2) + '.png')
    if not path.is_file():
        raise HTTPException(422, '没有这张气泡')


@router.put('/api/profile')
def profile(body: Profile, user=Depends(current_user)):
    with connect() as c:
        validate_owned_image(c, body.avatar, user['id'])
        # 按人三键：先全部校验通过再落库（一次 UPDATE，半途不写脏数据）。
        # bubble_skin=''：清空=三键整体回未设置（不走 COALESCE，直接置空）。
        # 其余情况三参数恒绑定，None=保留现值（COALESCE），值=设置。
        sets = {'name': body.name, 'avatar': body.avatar}
        if body.bubble_skin is not None and body.bubble_skin != '':
            validate_bubble_skin(body.bubble_skin)
        if body.bubble_fg is not None and body.bubble_fg not in ('', 'dark', 'light'):
            raise HTTPException(422, '字色只能是深色或浅色')
        if body.bubble_skin == '':
            c.execute("UPDATE users SET name=:name, avatar=:avatar,"
                      " bubble_skin='', bubble_fg='', bubble_swap=NULL WHERE id=:id",
                      {**sets, 'id': user['id']})
        else:
            sets['bubble_skin'] = body.bubble_skin
            sets['bubble_fg'] = body.bubble_fg
            sets['bubble_swap'] = None if body.bubble_swap is None else (1 if body.bubble_swap else 0)
            c.execute('UPDATE users SET name=:name, avatar=:avatar,'
                      ' bubble_skin=COALESCE(:bubble_skin, bubble_skin),'
                      ' bubble_fg=COALESCE(:bubble_fg, bubble_fg),'
                      ' bubble_swap=COALESCE(:bubble_swap, bubble_swap) WHERE id=:id',
                      {**sets, 'id': user['id']})
        if body.new_password:
            if not password_ok(body.old_password, user['password']):
                raise HTTPException(403, '原密码不正确')
            c.execute('UPDATE users SET password=? WHERE id=?', (password_hash(body.new_password), user['id']))
            c.execute('DELETE FROM sessions WHERE user_id=?', (user['id'],))
    return {'ok': True, 'login_required': bool(body.new_password)}


def validate_owned_image(c, mid, user_id):
    if mid:
        row = c.execute('SELECT * FROM media WHERE id=? AND owner=?', (mid, user_id)).fetchone()
        if not row or not row['mime'].startswith('image/'):
            raise HTTPException(422, '请选择自己上传的照片')
        # 头像 / 封面 / 背景 / pose_ai 同族：首次绑定定区 space；
        # 拿已有媒体当封面是引用，zone 已有值时 classify_media 直接跳过。
        db.mark_attached(c, [mid], zone='space')


# 首页封面（hero 卡）的显示区域：x/y 是 object-position 的百分比，z 是放大倍数。
# 存在 space 里而不是把图裁好再存：原图不损失、随时可反悔，两个人在不同尺寸的屏幕上看到的是同一套构图。
COVER_POS_DEFAULT = {'x': 50.0, 'y': 50.0, 'z': 1.0}


def clean_cover_pos(raw):
    """把裁剪参数规范成 {x, y, z}。非法值一律回落到默认值——
    一个坏字段不该把首页打成空白，所以这里只夹紧不报错。"""
    if not isinstance(raw, dict):
        return dict(COVER_POS_DEFAULT)
    out = {}
    for key, lo, hi, dflt in (('x', 0.0, 100.0, 50.0), ('y', 0.0, 100.0, 50.0), ('z', 1.0, 3.0, 1.0)):
        try:
            val = float(raw.get(key, dflt))
        except (TypeError, ValueError):
            val = dflt
        if val != val or val in (float('inf'), float('-inf')):   # NaN / inf
            val = dflt
        out[key] = round(min(hi, max(lo, val)), 2)
    return out


class Space(BaseModel):
    name: str = Field(min_length=1, max_length=60)
    since: str = ''
    cover: str = ''
    # 封面在 hero 卡里的构图。None = 客户端没带这个字段（旧前端/旧 APK），沿用库里的原值
    cover_pos: dict | None = None
    theme: str = 'rose'
    custom_color: str = Field(default='', max_length=7)
    motion: bool = True
    timezone: str = 'Asia/Shanghai'
    # 聊天壁纸。None 表示"客户端没带这个字段"（旧版前端/旧 APK 保存空间设置时），
    # 此时沿用库里的原值——否则旧客户端一保存就把壁纸清空了。
    # 空间级那三个字段是「没单独设置的人」用的共同默认值。
    chat_bg: str | None = Field(default=None, max_length=20)
    chat_bg_media: str | None = Field(default=None, max_length=64)
    chat_bg_dim: int | None = None
    # 每人一份的聊天背景：{用户 id: {bg, media, dim}}。谁都能替对方设（这是两个人的空间）。
    chat_bg_users: dict[str, dict] | None = None
    # 这次要改谁的背景；留空表示改共同默认值（旧客户端的行为）
    chat_bg_target: str | None = Field(default=None, max_length=64)
    # 聊天气泡皮肤，形如 "p1/1000.png"；空串表示用回默认的圆角气泡。
    # None = 旧客户端没带这个字段，沿用原值（否则旧版一保存就把皮肤清掉）。
    chat_bubble: str | None = Field(default=None, max_length=80)
    # 皮肤上的字色：气泡图的底色深浅不一，白字/深字只能由人选一次。
    chat_bubble_fg: str | None = Field(default=None, max_length=8)
    # 气泡皮肤的左右镜像要不要对调。素材是网上收的整图，"装饰/尾巴"画在左边还是
    # 右边全看作者，而且三个包并不统一（p1 多朝右、p2 多朝左），没法靠一张图判断。
    # 于是留一个开关：默认对调（原图给"我"那侧），不合适一键换回来。
    chat_bubble_swap: bool | None = None


# 内置壁纸预设（前端 CSS 里同名实现）；'photo' 表示用自己上传的照片，'' 表示默认无壁纸
CHAT_BG_PRESETS = {'sakura', 'night', 'cream', 'mint', 'stars'}
CHAT_BG_DEFAULT_DIM = 35
# 七套内置主题 + 'custom'。必须跟 static/app.js 的 THEME_IDS 对齐——
# 少一个就会在保存时报 422，而这条文案把日期/时区/主题/背景全归成一句，
# 用户根本看不出是主题的问题（1.7.13 海盐汽水保存失败就是这么来的）。
SPACE_THEMES = {'rose', 'peach', 'lemon', 'mint', 'sky', 'lavender', 'cocoa'}


@router.put('/api/space')
def space(body: Space, user=Depends(current_user)):
    try:
        ZoneInfo(body.timezone)
        if body.since:
            try:
                dt.date.fromisoformat(body.since)
            except ValueError:
                raise ValueError('相恋日期的格式不对')
        if body.theme not in SPACE_THEMES | {'custom'}:
            raise ValueError('未知的主题配色')
        if body.theme == 'custom' and not re.fullmatch(r'#[0-9a-fA-F]{6}', body.custom_color):
            raise ValueError('自定义颜色要是 #RRGGBB')
        if body.theme != 'custom':
            body.custom_color = ''
        if body.chat_bg is not None and body.chat_bg not in CHAT_BG_PRESETS | {'', 'photo'}:
            raise ValueError('聊天背景参数不正确')
        if body.chat_bg_dim is not None and not 0 <= body.chat_bg_dim <= 80:
            raise ValueError('聊天背景的对比度超出范围')
        if body.chat_bubble is not None and body.chat_bubble:
            if not re.fullmatch(r'[A-Za-z0-9_-]{1,24}/[A-Za-z0-9_-]{1,40}\.png', body.chat_bubble):
                raise ValueError('气泡皮肤的名字不对')
        if body.chat_bubble_fg not in (None, '', 'dark', 'light'):
            raise ValueError('气泡字色只能选深色或浅色')
    except ValueError as exc:
        # 逐项自带中文说明就透出去，比笼统一句好定位
        raise HTTPException(422, str(exc) or '请检查日期、时区、主题和聊天背景')
    except Exception:
        raise HTTPException(422, '请检查日期、时区、主题和聊天背景')
    with connect() as c:
        old = db.setting(c, 'space') or {}
        data = body.model_dump()
        # ── 聊天背景：每人一份，谁都能替对方设 ──
        # 带 chat_bg_target 表示"改某个人那份"，此时不动空间级那三个字段（它们是共同默认值）。
        target = data.pop('chat_bg_target', None)
        if target:
            members = [r['id'] for r in c.execute('SELECT id FROM users').fetchall()]
            if target not in members:
                raise HTTPException(422, '找不到要设置背景的人')
            bg = data['chat_bg'] or ''
            media = data['chat_bg_media'] or ''
            dim = data['chat_bg_dim'] if data['chat_bg_dim'] is not None else CHAT_BG_DEFAULT_DIM
            if bg not in CHAT_BG_PRESETS | {'', 'photo'} or not 0 <= dim <= 80:
                raise HTTPException(422, '聊天背景参数不正确')
            # 切回预设时清掉照片引用，否则这张图会一直被判定为"正在使用"而无法清理
            if bg != 'photo':
                media = ''
            elif not media:
                raise HTTPException(422, '请先选择一张照片作为聊天背景')
            elif media != (old.get('chat_bg_users') or {}).get(target, {}).get('media'):
                validate_owned_image(c, media, user['id'])
            bg_users = dict(old.get('chat_bg_users') or {})
            bg_users[target] = {'bg': bg, 'media': media, 'dim': dim}
            data['chat_bg_users'] = bg_users
            # 个人背景的改动不落到共同默认值上，否则两个人会互相顶掉对方的默认
            for key, default in (('chat_bg', ''), ('chat_bg_media', ''), ('chat_bg_dim', CHAT_BG_DEFAULT_DIM)):
                data[key] = old.get(key, default)
        else:
            # 旧客户端没带壁纸字段时保留原值，别把对方设好的背景抹掉
            fallback = {'chat_bg': '', 'chat_bg_media': '', 'chat_bg_dim': CHAT_BG_DEFAULT_DIM}
            for key in fallback:
                if data.get(key) is None:
                    data[key] = old.get(key, fallback[key])
            # 切回预设时清掉照片引用，否则这张图会一直被判定为"正在使用"而无法清理
            if data['chat_bg'] != 'photo':
                data['chat_bg_media'] = ''
            elif not data['chat_bg_media']:
                raise HTTPException(422, '请先选择一张照片作为聊天背景')
            elif data['chat_bg_media'] != old.get('chat_bg_media'):
                validate_owned_image(c, data['chat_bg_media'], user['id'])
        if data.get('chat_bg_users') is None:
            data['chat_bg_users'] = old.get('chat_bg_users') or {}
        # 气泡皮肤同理：旧客户端不带这个字段时保留现状，别一保存就退回默认气泡
        if data.get('chat_bubble') is None:
            data['chat_bubble'] = old.get('chat_bubble') or ''
        if data.get('chat_bubble_fg') is None:
            data['chat_bubble_fg'] = old.get('chat_bubble_fg') or 'dark'
        # 左右互换：库里还没有这个键的老空间按"对调"起步（素材多数画成了右侧样式，
        # 原图给"我"才顺眼），用户自己点过开关就以库里的为准
        if data.get('chat_bubble_swap') is None:
            data['chat_bubble_swap'] = bool(old.get('chat_bubble_swap', True))
        # 旧客户端保存空间设置时不会带 cover_pos，此时保留主人已经调好的构图
        data['cover_pos'] = clean_cover_pos(
            body.cover_pos if body.cover_pos is not None else old.get('cover_pos'))
        if body.cover != old.get('cover'):
            validate_owned_image(c, body.cover, user['id'])
        db.set_setting(c, 'space', data)
    return {'ok': True}


# 独立注册资源接口，保留设置与气泡在原应用中的路由顺序。
bubble_router = APIRouter()


# ── 聊天气泡皮肤 ────────────────────────────────────────────────────────
# 素材是用户自己整理的微信风格气泡图（128×112 的整图，四角带装饰），
# 前端用 CSS border-image 切九宫格拉伸，所以服务器只要把文件原样吐出来。
# 不放进 static/：两千多张图会把仓库和镜像一起撑大，而且这些是"用户内容"，
# 跟业务代码不该混在一块——它们在数据卷里，导出备份也自然带上。
BUBBLE_DIR_NAME = 'bubbles'
_BUBBLE_PACK_RE = re.compile(r'[A-Za-z0-9_-]{1,24}')
_BUBBLE_FILE_RE = re.compile(r'[A-Za-z0-9_-]{1,40}\.png')


def _bubble_dir():
    return db.DATA / BUBBLE_DIR_NAME


@bubble_router.get('/api/bubbles')
def bubble_list(user=Depends(current_user)):
    """气泡皮肤清单：按目录分组，每组只回文件名。

    两千多张图不可能一次全发给前端当预览（光缩略图就十几兆），
    所以只回名字、图片靠浏览器自己 lazyload——原图本来就是 128×112，当缩略图够用。
    """
    root = _bubble_dir()
    if not root.is_dir():
        return {'groups': []}
    groups = []
    for folder in sorted(p for p in root.iterdir() if p.is_dir()):
        if not _BUBBLE_PACK_RE.fullmatch(folder.name):
            continue
        names = sorted(f.name for f in folder.glob('*.png')
                       if _BUBBLE_FILE_RE.fullmatch(f.name) and not f.name.endswith('-r.png'))
        if names:
            groups.append({'id': folder.name, 'count': len(names), 'items': names})
    return {'groups': groups}


@bubble_router.get('/api/bubbles/{pack}/{name}')
def bubble_image(pack: str, name: str, user=Depends(current_user)):
    if not _BUBBLE_PACK_RE.fullmatch(pack) or not _BUBBLE_FILE_RE.fullmatch(name):
        raise HTTPException(404, '没有这张气泡')
    path = _bubble_dir() / pack / name
    if not path.is_file():
        raise HTTPException(404, '没有这张气泡')
    # 图不会改：一年强缓存，来回切皮肤不再重复打网络
    return FileResponse(path, media_type='image/png',
                        headers={'Cache-Control': 'private, max-age=31536000, immutable'})
