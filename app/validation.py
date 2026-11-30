"""422 校验错误中文化（2.8.8 汉化批 · 第 1 组）。

口径（Muse 定）：
- 只回中文文案，**绝不回显 input 原值**——密码、令牌这类敏感值不允许出现在
  任何错误响应里（Pydantic 默认会把 `input` 塞进 errors，这里只在内部用，不外传）；
- 字段名也翻中文（账号 / 密码 / 昵称…），认不出的字段统一说「该字段」；
- 类型认不出 → 通用兜底「输入有误，请检查后重试」，不许把英文类型名抛给用户。
"""

from __future__ import annotations

# 请求体字段 → 中文名（只列真实出现过的；新增字段忘了登记也有兜底）
FIELD_NAMES = {
    'username': '账号',
    'password': '密码',
    'name': '昵称',
    'title': '标题',
    'content': '内容',
    'text': '内容',
    'note': '备注',
    'emoji': '表情',
    'kind': '渠道类型',
    'endpoint': '地址',
    'events': '提醒类型',
    'quiet_start': '免打扰开始时间',
    'quiet_end': '免打扰结束时间',
    'interval': '最短发送间隔',
    'start': '开始日期',
    'length': '持续天数',
    'cycle': '周期天数',
    'config': '渠道配置',
    'scene': '场景',
    'ts': '时间',
    'level': '共享精度',
    'expected': '采集期望态',
    'date': '日期',
    'limit': '数量上限',
    'anchor': '偏移',
    'password_hint': '密码提示',
    'amount': '金额',
    'lat': '纬度',
    'lng': '经度',
}

GENERIC = '输入有误，请检查后重试'


def _field_label(loc) -> str:
    """loc 形如 ('body', 'password') 或 ('body', 'items', 0, 'title')，取最后一段字符串。"""
    for part in reversed(list(loc or ())):
        if isinstance(part, str) and part != 'body':
            return FIELD_NAMES.get(part, '该字段')
    return '该字段'


def _one_message(err: dict) -> str:
    etype = str(err.get('type') or '')
    ctx = err.get('ctx') or {}
    field = _field_label(err.get('loc'))

    if etype == 'missing':
        return f'请填写{field}'
    if etype == 'string_too_short':
        n = ctx.get('min_length')
        return f'{field}至少 {n} 个字符' if n else f'{field}太短'
    if etype == 'string_too_long':
        n = ctx.get('max_length')
        return f'{field}最多 {n} 个字符' if n else f'{field}太长'
    if etype == 'string_pattern_mismatch':
        return f'{field}格式不正确'
    if etype in ('int_parsing', 'float_parsing', 'decimal_parsing'):
        return f'{field}必须是数字'
    if etype == 'bool_parsing':
        return f'{field}取值不正确'
    if etype in ('greater_than', 'greater_than_equal'):
        return f'{field}超出允许范围'
    if etype in ('less_than', 'less_than_equal'):
        return f'{field}超出允许范围'
    if etype == 'list_type' or etype == 'model_attributes_type':
        return f'{field}格式不正确'
    if etype == 'value_error':
        # ValueError 原文可能是中文业务校验，也可能是英文——只在纯中文时透传
        raw = str(ctx.get('error') or '')
        if raw and not any(ch.isascii() and ch.isalpha() for ch in raw):
            return raw
        return GENERIC
    if etype == 'json_invalid':
        return '提交的数据格式不正确'
    return GENERIC


def zh_detail(errors) -> str:
    """把 Pydantic 错误列表压成**一条**中文文案（多条时首条 + 「等 N 处」）。"""
    items = [e for e in (errors or []) if isinstance(e, dict)]
    if not items:
        return GENERIC
    first = _one_message(items[0])
    if len(items) == 1:
        return first
    return f'{first}（共 {len(items)} 处需要修正）'


def sanitized_errors(errors) -> list:
    """对外可见的错误列表：**剥掉 input / url / ctx 里的原文**，只留位置与类型。"""
    out = []
    for e in (errors or []):
        if not isinstance(e, dict):
            continue
        out.append({
            'loc': [str(p) for p in (e.get('loc') or ())],
            'type': str(e.get('type') or ''),
            'msg': _one_message(e),
        })
    return out


async def validation_exception_handler(request, exc):  # pragma: no cover - 由 main 注册
    from fastapi.responses import JSONResponse

    errors = getattr(exc, 'errors', lambda: [])()
    return JSONResponse(
        status_code=422,
        content={
            'detail': zh_detail(errors),
            'errors': sanitized_errors(errors),
        },
    )


# ── 异常类名去英文化（2.8.8 汉化批 · 第 3 组） ─────────────────────────────
# 🔴 红线（既定安全取舍）：只映射成中文，**绝不许改成存异常原文**——
# 原文可能带含凭据的 URL（渠道 webhook / SMTP 地址等），落库或通知会让密钥外泄。
_EXC_ZH = {
    'PermissionError': '权限不足',
    'FileNotFoundError': '文件不存在',
    'IsADirectoryError': '路径类型不对',
    'NotADirectoryError': '路径类型不对',
    'OSError': '存储读写异常',
    'IOError': '存储读写异常',
    'DiskFullError': '磁盘空间不足',
    'TimeoutError': '连接超时',
    'asyncio.TimeoutError': '连接超时',
    'SocketTimeoutException': '连接超时',
    'ConnectionError': '网络连接失败',
    'ConnectionResetError': '网络连接被中断',
    'ConnectionRefusedError': '对方拒绝连接',
    'SSLError': '安全连接失败',
    'CertificateError': '证书校验失败',
    'HTTPError': '对方服务返回异常',
    'URLError': '网络连接失败',
    'SMTPException': '邮件服务异常',
    'SMTPAuthenticationError': '邮件账号认证失败',
    'SMTPRecipientsRefused': '收件地址被拒',
    'ValueError': '数据格式异常',
    'KeyError': '数据缺失',
    'TypeError': '数据类型异常',
    'JSONDecodeError': '返回数据解析失败',
    'DecodeError': '返回数据解析失败',
    'UnicodeDecodeError': '文本编码异常',
    'TranscodeAborted': '转码被中止',
    'ClientError': '网络请求异常',
}


def zh_exception_label(exc) -> str:
    """异常 → 中文短语（认不出就说「未知异常」，**不吐类名**）。"""
    if exc is None:
        return '未知异常'
    for cls in type(exc).__mro__:
        hit = _EXC_ZH.get(cls.__name__)
        if hit:
            return hit
    return '未知异常'


def zh_exception_message(exc, prefix: str = '') -> str:
    """通知/记录用的一句话：`前缀（中文短语）`，不含类名也不含原文。"""
    label = zh_exception_label(exc)
    return f'{prefix}（{label}）' if prefix else label
