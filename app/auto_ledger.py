"""自动记账后端逻辑：订单号/商品内容识别、美团/淘宝/抖音代付支持、三层防重与补全。

本模块不 import app.main（遵守 test_import_graph 无环守卫）。
"""
import datetime as dt
import hashlib
import json
import re
from zoneinfo import ZoneInfo

from . import db
from .db import connect, now

LEDGER_CATEGORIES = ('餐饮', '交通', '旅行', '礼物', '生活', '娱乐', '其他')
PAY_MODES = ('normal', 'meituan_daifu', 'taobao_daifu', 'douyin_daifu', 'other_daifu')
DAIFU_ROLES = ('', 'payer', 'requester')
PAY_MODE_LABELS = {
    'normal': '',
    'meituan_daifu': '美团代付',
    'taobao_daifu': '淘宝帮付',
    'douyin_daifu': '抖音帮付',
    'other_daifu': '好友代付',
}

_CATEGORY_KEYWORDS = (
    ('餐饮', ('外卖', '美团外卖', '饿了么', '奶茶', '咖啡', '瑞幸', '星巴克', '霸王茶姬', '喜茶',
              '蜜雪', '麦当劳', '肯德基', '汉堡', '火锅', '烧烤', '烤肉', '餐厅', '饭店', '食堂',
              '面馆', '小吃', '水果', '生鲜', '盒马', '叮咚', '零食', '蛋糕', '甜品', '早餐', '午餐', '晚餐', '夜宵')),
    ('交通', ('滴滴', '高德打车', '打车', '出租车', '地铁', '公交', '高铁', '火车', '12306', '机票',
              '航空', '加油', '充电桩', '停车', '高速', '过路费', '单车', '哈啰', '青桔')),
    ('旅行', ('酒店', '民宿', '携程', '去哪儿', '飞猪', '同程', '景区', '门票', '旅游', '度假')),
    ('礼物', ('鲜花', '花店', '口红', '香水', '首饰', '项链', '手链', '戒指', '礼物', '礼品', '盲盒', '玩偶', '纪念')),
    ('娱乐', ('电影', '猫眼', '淘票票', '演出', '演唱会', 'KTV', '密室', '剧本杀', '游乐', 'Steam', '游戏', '会员', 'VIP', '视频')),
    ('生活', ('超市', '便利店', '全家', '7-11', '罗森', '屈臣氏', '水费', '电费', '燃气', '物业', '话费',
              '宽带', '房租', '日用', '纸巾', '洗衣', '药房', '药店', '医院', '淘宝', '天猫', '京东', '拼多多', '抖音商城', '服饰', '鞋')),
)

_ORDER_NO_PATTERNS = (
    re.compile(r'(?:订单编号|订单号|交易单号|商户单号|支付单号|流水号|单号)\s*[:：#]?\s*([A-Za-z0-9_-]{6,48})'),
    re.compile(r'\b((?:420000|20\d{2})\d{12,26})\b'),  # 微信 420000... / 支付宝 202... 常见长单号
)

_AMOUNT_PATTERNS = (
    re.compile(r'(?:实付|实付款|合计|总计|支付金额|付款金额|代付金额|帮付金额|消费|支出|金额)\s*[:：]?\s*[¥￥]?\s*(\d{1,8}(?:\.\d{1,2})?)'),
    re.compile(r'[¥￥]\s*(\d{1,8}(?:\.\d{1,2})?)'),
    re.compile(r'(\d{1,8}(?:\.\d{1,2})?)\s*元'),
)

_ITEM_PATTERNS = (
    re.compile(r'(?:商品名称|商品信息|商品|购买内容|购买商品|订单内容|菜品|宝贝)\s*[:：]\s*([^\n\r]{2,120})'),
)

_MERCHANT_PATTERNS = (
    re.compile(r'(?:收款方|商户全称|商户名称|商户|店铺名称|店铺|门店|付款给|向)\s*[:：]?\s*([^\n\r,，。；;]{2,60})'),
)


def normalize_order_no(raw: str | None) -> str:
    """归一化订单号：去空白与常见前缀符号，仅保留字母数字与连字符。"""
    if not raw or not isinstance(raw, str):
        return ''
    s = re.sub(r'[^0-9A-Za-z_-]+', '', raw.strip())
    return s[:80] if len(s) >= 6 else ''


def infer_category(text: str, pay_mode: str = 'normal') -> str:
    """按关键词自动推断共同账本 7 分类。"""
    hay = (text or '').strip()
    for cat, kws in _CATEGORY_KEYWORDS:
        if any(kw in hay for kw in kws):
            return cat
    if pay_mode == 'meituan_daifu':
        return '餐饮'
    if pay_mode in ('taobao_daifu', 'douyin_daifu'):
        return '生活'
    return '其他'


def detect_pay_mode(text: str, source_app: str = '') -> tuple[str, str]:
    """识别是否为美团代付/淘宝帮付/抖音帮付/其他代付及角色。"""
    hay = (text or '')
    app = (source_app or '').lower()
    is_daifu = any(k in hay for k in ('代付', '帮付', '帮我付', '帮TA付', '帮ta付', '找人付', '请好友付'))
    if not is_daifu:
        return ('normal', '')

    role = 'requester' if any(k in hay for k in ('请好友', '帮我付', '找人付', '等待好友付款', '已发送代付')) else 'payer'
    if '美团' in hay or 'meituan' in app:
        return ('meituan_daifu', role)
    if any(k in hay for k in ('淘宝', '天猫', '淘特')) or 'taobao' in app or 'tmall' in app:
        return ('taobao_daifu', role)
    if any(k in hay for k in ('抖音', '抖店')) or 'douyin' in app or 'aweme' in app:
        return ('douyin_daifu', role)
    return ('other_daifu', role)


def parse_bill_text(raw_text: str, source_app: str = '', today: str = '', tz=None) -> dict:
    """从粘贴文本或屏幕文本集合解析消费金额、订单号、购买内容、商户、代付类型与分类。"""
    text = (raw_text or '').strip()
    if not today:
        today = dt.datetime.now(tz or db.space_timezone(None)).date().isoformat()
    if not text:
        return {'matched': False}

    amount = None
    for pat in _AMOUNT_PATTERNS:
        m = pat.search(text)
        if m:
            try:
                v = round(float(m.group(1)), 2)
                if 0 < v <= 100000000:
                    amount = v
                    break
            except ValueError:
                pass
    if amount is None:
        return {'matched': False}

    order_no = ''
    for pat in _ORDER_NO_PATTERNS:
        m = pat.search(text)
        if m:
            order_no = normalize_order_no(m.group(1))
            if order_no:
                break

    item_name = ''
    for pat in _ITEM_PATTERNS:
        m = pat.search(text)
        if m:
            item_name = m.group(1).strip()[:200]
            break

    merchant = ''
    for pat in _MERCHANT_PATTERNS:
        m = pat.search(text)
        if m:
            cand = m.group(1).strip()[:120]
            if cand and cand != order_no:
                merchant = cand
                break

    pay_mode, daifu_role = detect_pay_mode(text, source_app=source_app)
    app_norm = (source_app or '').strip().lower()[:64]
    if not app_norm:
        if '美团' in text:
            app_norm = 'meituan'
        elif '淘宝' in text or '天猫' in text:
            app_norm = 'taobao'
        elif '抖音' in text:
            app_norm = 'douyin'
        elif '支付宝' in text:
            app_norm = 'alipay'
        elif '微信' in text:
            app_norm = 'wechat'
        else:
            app_norm = 'text'

    category = infer_category(f'{merchant} {item_name} {text}', pay_mode=pay_mode)
    content = build_ledger_content(
        merchant=merchant, item_name=item_name, pay_mode=pay_mode,
        daifu_role=daifu_role, order_no=order_no, fallback_content='',
    )
    return {
        'matched': True,
        'amount': amount,
        'category': category,
        'date': today,
        'order_no': order_no,
        'merchant': merchant,
        'item_name': item_name,
        'source_app': app_norm,
        'pay_mode': pay_mode,
        'daifu_role': daifu_role,
        'content': content,
    }


def build_ledger_content(
    *,
    merchant: str = '',
    item_name: str = '',
    pay_mode: str = 'normal',
    daifu_role: str = '',
    order_no: str = '',
    fallback_content: str = '',
) -> str:
    """拼装易读备注：代付标签 + 商户/商品内容（不把原始长单号强塞主文案，单号单独存 order_no 字段）。"""
    if fallback_content.strip():
        return fallback_content.strip()[:20000]
    parts = []
    label = PAY_MODE_LABELS.get(pay_mode, '')
    if label:
        if daifu_role == 'payer':
            parts.append(f'[{label}·帮TA付]')
        elif daifu_role == 'requester':
            parts.append(f'[{label}·请TA付]')
        else:
            parts.append(f'[{label}]')
    if merchant and item_name and item_name not in merchant:
        parts.append(f'{merchant} · {item_name}')
    elif item_name:
        parts.append(item_name)
    elif merchant:
        parts.append(merchant)
    if not parts and order_no:
        parts.append(f'订单 {order_no[-8:]}')
    return ' '.join(parts)[:20000]


def make_dedup_key(
    *,
    date_str: str,
    amount: float,
    order_no: str = '',
    merchant: str = '',
    item_name: str = '',
    pay_mode: str = 'normal',
) -> str:
    cents = int(round(amount * 100))
    norm_order = normalize_order_no(order_no)
    if norm_order:
        raw = f'ord:{norm_order}'
    else:
        sig = re.sub(r'\s+', '', f'{merchant}|{item_name}|{pay_mode}'.lower())[:120]
        raw = f'fp:{date_str}|{cents}|{sig}'
    return hashlib.sha1(raw.encode('utf-8')).hexdigest()[:32]


def find_duplicate_ledger(
    c,
    *,
    amount: float,
    date_str: str,
    order_no: str = '',
    dedup_key: str = '',
    merchant: str = '',
    item_name: str = '',
    pay_mode: str = 'normal',
    occurred_at: float | None = None,
    window_sec: float = 180.0,
    author_id: str = '',
    scope: str = 'shared',
) -> tuple[dict | None, str]:
    """三层防重查找（支持个人账单与共同账单：个人账单按本人+同单号共同账单去重，共同账单跨双方去重）。

    返回 (row, reason)；未命中返回 (None, '')。
    """
    norm_order = normalize_order_no(order_no)
    cents = int(round(amount * 100))
    ts = occurred_at if occurred_at is not None else now()
    rows = c.execute(
        "SELECT * FROM records WHERE kind='ledger' AND deleted IS NULL ORDER BY created DESC LIMIT 300"
    ).fetchall()

    for row in rows:
        try:
            body = json.loads(row['body'])
        except (TypeError, ValueError):
            continue
        row_scope = str(body.get('scope') or 'shared')
        # 两个人的个人账单互相隔离，不互相防重；共同账单跨双方防重
        if row_scope == 'personal' and author_id and row['author'] != author_id:
            continue
        existing_order = normalize_order_no(body.get('order_no'))
        # 1. 订单号精确匹配（最可靠：跨渠道/跨时间/跨代付双方绝不重复）
        if norm_order and existing_order and norm_order == existing_order:
            return (row, 'order_no')
        # 2. dedup_key 精确匹配
        if dedup_key and body.get('dedup_key') == dedup_key:
            return (row, 'dedup_key')

        # 个人账单与共同账单之间若无明确订单号，仅在同作者时走短时间窗防重
        if scope != row_scope and author_id and row['author'] != author_id:
            continue

        # 3. 同金额 + 短时间窗口（±3 分钟）模糊去重（防通知先到无单号、屏幕后抓有单号，或代付双端触发）
        try:
            existing_cents = int(round(float(body.get('amount') or 0) * 100))
        except (TypeError, ValueError):
            continue
        if existing_cents != cents:
            continue
        if abs(float(row['created']) - ts) > window_sec:
            continue
        if (body.get('date') or '') and date_str and body.get('date') != date_str:
            continue
        existing_auto = bool(body.get('auto_captured'))
        existing_mode = str(body.get('pay_mode') or 'normal')
        existing_merchant = str(body.get('merchant') or '').strip().lower()
        existing_item = str(body.get('item_name') or '').strip().lower()
        cur_merchant = (merchant or '').strip().lower()
        cur_item = (item_name or '').strip().lower()

        same_daifu = (pay_mode != 'normal' and existing_mode == pay_mode) or (
            pay_mode != 'normal' and existing_auto
        ) or (existing_mode != 'normal' and bool(order_no or merchant or item_name))
        same_subject = (
            (cur_merchant and existing_merchant and (cur_merchant in existing_merchant or existing_merchant in cur_merchant))
            or (cur_item and existing_item and (cur_item in existing_item or existing_item in cur_item))
            or (not existing_order and bool(norm_order) and existing_auto)
            or (bool(existing_order) and not norm_order and existing_auto)
        )
        if same_daifu or same_subject:
            return (row, 'time_window')

    return (None, '')


def enrich_existing_ledger(
    c,
    row,
    *,
    order_no: str = '',
    merchant: str = '',
    item_name: str = '',
    pay_mode: str = 'normal',
    daifu_role: str = '',
    dedup_key: str = '',
) -> bool:
    """重复命中时，若新捕获到更完整的订单号/商品内容/代付信息，自动回填补全原记录而不新建重复项。"""
    try:
        body = json.loads(row['body'])
    except (TypeError, ValueError):
        return False
    changed = False
    norm_order = normalize_order_no(order_no)
    if norm_order and not normalize_order_no(body.get('order_no')):
        body['order_no'] = norm_order
        body['dedup_key'] = make_dedup_key(
            date_str=str(body.get('date') or ''),
            amount=float(body.get('amount') or 0),
            order_no=norm_order,
        )
        changed = True
    if merchant and not str(body.get('merchant') or '').strip():
        body['merchant'] = merchant[:120]
        changed = True
    if item_name and not str(body.get('item_name') or '').strip():
        body['item_name'] = item_name[:200]
        changed = True
    if pay_mode != 'normal' and str(body.get('pay_mode') or 'normal') == 'normal':
        body['pay_mode'] = pay_mode
        if daifu_role:
            body['daifu_role'] = daifu_role
        changed = True
    if changed:
        # 若原备注较简短，用更丰富的商品/商户信息补全备注
        new_content = build_ledger_content(
            merchant=str(body.get('merchant') or ''),
            item_name=str(body.get('item_name') or ''),
            pay_mode=str(body.get('pay_mode') or 'normal'),
            daifu_role=str(body.get('daifu_role') or ''),
            order_no=str(body.get('order_no') or ''),
        )
        old_content = str(body.get('content') or '').strip()
        if new_content and len(new_content) > len(old_content):
            body['content'] = new_content
        c.execute(
            'UPDATE records SET body=?, updated=? WHERE id=?',
            (db.dumps(body), now(), row['id']),
        )
        db.bump_shared(c)
    return changed
