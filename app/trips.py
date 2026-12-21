"""双人旅记共用 records 的鉴权、附件、回收站与同步机制。金额单位为分。"""
import asyncio
import json
import os
import re
from datetime import date, timedelta
from typing import Annotated, Literal
from urllib.parse import urlsplit

import httpx
from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field, ValidationError


from .journey import Details, Journey, Leg, Visit, encode_entry, validate_journey


class TripEntry(Details):
    model_config = ConfigDict(extra='forbid', strict=True, str_strip_whitespace=True)
    type: Literal['stop', 'pack', 'cost']
    name: str = Field(min_length=1, max_length=80)
    day: int = Field(default=1, ge=1, le=366)
    time: str = Field(default='', pattern=r'^(?:|(?:[01]\d|2[0-3]):[0-5]\d)$')
    note: str = Field(default='', max_length=1000)
    done: bool = False
    photo: str = Field(default='', max_length=100)
    lat: float | None = Field(default=None, ge=-90, le=90)
    lng: float | None = Field(default=None, ge=-180, le=180)
    cents: int = Field(default=0, ge=0, le=10_000_000_000)


class TripPlan(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True, str_strip_whitespace=True)
    title: str = Field(min_length=1, max_length=60)
    date: str = Field(pattern=r'^\d{4}-\d{2}-\d{2}$')
    days: int = Field(ge=1, le=366)
    budget: int = Field(default=0, ge=0, le=10_000_000_000)
    revision: int = Field(default=0, ge=0)
    journey: Journey | None = None
    entries: list[TripEntry] = Field(default_factory=list, max_length=2500)
    media: list[str] = Field(default_factory=list, max_length=30)


class Availability(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True, str_strip_whitespace=True)
    start: str = Field(pattern=r'^\d{4}-\d{2}-\d{2}$')
    end: str = Field(pattern=r'^\d{4}-\d{2}-\d{2}$')
    likes: str = Field(default='', max_length=160)
    places: str = Field(default='', max_length=160)
    avoid: str = Field(default='', max_length=160)
    pace: Literal['轻松', '适中', '紧凑'] = '适中'
    share_ai: bool = False


def _planning_update(data, previous, user_id):
    # 单人表单只提交自己的增量。另一人同时保存时，比较自己的旧值后合入最新版本。
    if not previous or not user_id:
        raise HTTPException(422, '请先创建旅记')
    plans = dict(previous.get('plans', {}))
    confirmed = list(previous.get('confirmed', []))
    if set(data) == {'my_plan', 'base_plan'}:
        if data['base_plan'] != plans.get(user_id):
            raise HTTPException(409, '你的出行偏好已在另一设备修改，请刷新后再试')
        try:
            plan = Availability.model_validate(data['my_plan'])
            if date.fromisoformat(plan.start).year < 2000 or date.fromisoformat(plan.end).year > 2100:
                raise ValueError
            if plan.end < plan.start:
                raise ValueError
        except ValueError:
            raise HTTPException(422, '请检查可出行日期、节奏和偏好长度') from None
        if plans.get(user_id) != plan.model_dump():
            plans[user_id] = plan.model_dump()
            confirmed = []
    elif set(data) == {'confirm', 'revision'} and type(data['confirm']) is bool:
        if data['revision'] != previous['revision']:
            raise HTTPException(409, '行程有更新，请刷新核对后再确认')
        if data['confirm']:
            if not any(e['type'] == 'stop' for e in previous['entries']):
                raise HTTPException(422, '请先添加行程地点再确认')
            end = date.fromisoformat(previous['date']) + timedelta(days=previous['days'] - 1)
            if any(p['start'] > previous['date'] or p['end'] < end.isoformat() for p in plans.values()):
                raise HTTPException(422, '行程超出已填写的可出行时间，请先协商日期')
            if user_id not in confirmed:
                confirmed.append(user_id)
        elif user_id in confirmed:
            confirmed.remove(user_id)
    else:
        raise HTTPException(422, '请单独保存偏好或确认行程')
    return {**previous, 'plans': plans, 'confirmed': confirmed, 'revision': previous['revision'] + 1}


def _itinerary(body):
    # 打卡、照片、行李、实际花费不改变约定好的路线。
    return (body['title'], body['date'], body['days'], body.get('budget', 0), body.get('journey'),
            [{k: entry.get(k) for k in ('day', 'time', 'name', 'note', 'lat', 'lng', 'visit', 'leg', 'rank')}
             for entry in body['entries'] if entry['type'] == 'stop'])


def clean_trip(data, previous, user_id=None):
    if 'my_plan' in data or 'confirm' in data:
        return _planning_update(data, previous, user_id)
    data = dict(data)
    for field, default in [('plans', {}), ('confirmed', [])]:
        saved = (previous or {}).get(field, default)
        if data.pop(field, saved) != saved:
            raise HTTPException(409, '双方的规划已更新，请刷新后再编辑')
    try:
        trip = TripPlan.model_validate(data)
        start = date.fromisoformat(trip.date)
        if start.year < 2000 or (start + timedelta(days=trip.days - 1)).year > 2100:
            raise ValueError
    except (ValidationError, ValueError):
        raise HTTPException(422, '请检查旅记名称、日期、天数、时间和金额')
    # 调用方在 BEGIN IMMEDIATE 中读旧版本并写回，拒绝覆盖另一端的新修改。
    if trip.revision != (previous or {}).get('revision', 0):
        raise HTTPException(409, '另一端已修改旅记，请刷新后再编辑')
    for entry in trip.entries:
        if (entry.lat is None) != (entry.lng is None) or (entry.lat is not None and entry.type != 'stop'):
            raise HTTPException(422, '行程地点需要完整坐标')
        if entry.day > trip.days:
            raise HTTPException(422, '缩短行程前请先移动或删除超出日期的安排和花费')
        if (entry.type == 'cost') != (entry.cents > 0):
            raise HTTPException(422, '花费必须大于零，仅花费可填写金额')
        if entry.type != 'stop' and (entry.photo or entry.time):
            raise HTTPException(422, '照片和时间只能添加到行程地点')
    validate_journey(trip)
    trip.revision += 1
    trip.media = list(dict.fromkeys(mid for e in trip.entries for mid in (e.photo, e.receipt) if mid))
    if len(trip.media) > 30:
        raise HTTPException(422, '每趟旅记最多 30 张照片')
    result = trip.model_dump(exclude={'entries'} if trip.journey else {'entries', 'journey'})
    result['entries'] = [encode_entry(e) for e in trip.entries]
    if previous:
        result['plans'] = previous.get('plans', {})
        result['confirmed'] = previous.get('confirmed', []) if _itinerary(result) == _itinerary(previous) else []
    return result


class PlaceQuery(BaseModel):
    keyword: str = Field(min_length=1, max_length=80)


class TravelPrompt(BaseModel):
    destination: str = Field(min_length=1, max_length=80)
    days: int = Field(ge=1, le=7)
    preference: str = Field(default='', max_length=1600)
    stage: Literal['outline', 'segment'] | None = None
    total_days: int = Field(default=1, ge=1, le=366)
    offset: int = Field(default=0, ge=0, le=365)
    route: str = Field(default='', max_length=6000)
    previous_stop: str = Field(default='', max_length=80)
    visited: list[Annotated[str, Field(max_length=80)]] = Field(default_factory=list, max_length=100)
    departure: str = Field(default='', max_length=10)


async def places(query):
    key = os.getenv('AMAP_WEB_KEY', '').strip()
    if not key:
        raise HTTPException(503, '尚未配置高德 Web 服务，可手动输入经纬度')
    try:
        # 高德 GET 的 key 在查询串中，直接走 transport，避免 httpx 的请求日志记下完整 URL。
        req = httpx.Request('GET', 'https://restapi.amap.com/v3/place/text',
                            params=dict(key=key, keywords=query.keyword, offset=8, page=1),
                            extensions={'timeout': httpx.Timeout(12).as_dict()})
        async with httpx.AsyncHTTPTransport() as transport:
            response = await transport.handle_async_request(req)
            try:
                if response.status_code != 200:
                    raise ValueError
                data = json.loads(await response.aread())
            finally:
                await response.aclose()
        if str(data['status']) != '1':
            raise ValueError
        options = []
        for poi in data['pois'][:8]:
            if not poi.get('location'):
                continue
            lng, lat = map(float, poi['location'].split(','))
            if -90 <= lat <= 90 and -180 <= lng <= 180:
                options.append(dict(name=poi['name'], adcode=str(poi.get('adcode') or ''), address=''.join(
                    str(poi.get(k) or '') for k in ('cityname', 'adname', 'address')), lat=lat, lng=lng))
        return {'places': options}
    except (httpx.HTTPError, ValueError, KeyError, TypeError, AttributeError):
        raise HTTPException(502, '地点搜索暂时不可用，请检查高德服务或手动输入坐标')


def _trip_endpoint(url):
    try:
        parts = urlsplit(url)
        if (parts.scheme != 'https' or not parts.hostname or parts.username is not None
                or parts.fragment or parts.port == 0 or any(c.isspace() for c in url)):
            raise ValueError
    except ValueError:
        raise HTTPException(503, '请检查 TRIP_AI_URL，需填写有效的 HTTPS 接口地址') from None
    path = parts.path.rstrip('/')
    # 只补全根地址和常用 /v1 基地址。自定义网关路径及查询参数保持原样。
    if not path or path.endswith('/v1'):
        return parts._replace(path=(path or '/v1') + '/chat/completions').geturl()
    if path.endswith(('/responses', '/messages')):
        raise HTTPException(503, '旅记 AI 需要 Chat Completions 接口，请检查 TRIP_AI_URL')
    return url


def _upstream_error(status, code=''):
    # 模型原始报错可能带有令牌、请求内容或账户信息，不得直接返回。
    if code in ('insufficient_quota', 'insufficient_balance') or status == 402:
        message = 'AI 服务额度不足，请检查账户余额和配额'
    elif status in (401, 403) or code in ('invalid_api_key', 'authentication_error'):
        message = 'AI 服务拒绝授权，请检查密钥和模型访问权限'
    elif code in ('model_not_found', 'invalid_model'):
        message = 'AI 模型不可用，请检查 TRIP_AI_MODEL 和模型权限'
    elif status == 429:
        message = 'AI 服务请求受限，请稍后再试或检查配额'
    elif status in (408, 504):
        return HTTPException(504, 'AI 服务响应超时，请减少规划天数后再试')
    elif status in (404, 405) or 300 <= status < 400:
        message = 'AI 接口地址或模型不匹配，请检查 Chat Completions 路径和模型名'
    elif status in (400, 422):
        message = 'AI 服务拒绝请求，请检查模型名称和 Chat Completions 兼容性'
    else:
        message = 'AI 服务暂时不可用，请稍后再试'
    if status >= 300:
        message += f'（上游 {status}）'
    return HTTPException(502, message)


def _model_content(response):
    status = response.status_code
    try:
        data = response.json()
    except (ValueError, RecursionError):
        if not 200 <= status < 300:
            raise _upstream_error(status) from None
        raise HTTPException(502, 'AI 接口未返回 JSON，请检查是否填成了网页地址') from None
    error = data.get('error') if isinstance(data, dict) else None
    if error or not 200 <= status < 300:
        code = (error.get('code') or error.get('type')) if isinstance(error, dict) else ''
        raise _upstream_error(status, code)
    try:
        choice = data['choices'][0]
        reason = choice.get('finish_reason')
        if reason == 'length':
            raise HTTPException(502, 'AI 输出达到长度上限，请减少规划天数或缩短偏好')
        message = choice['message']
        if reason == 'content_filter' or message.get('refusal'):
            raise HTTPException(502, '模型未接受本次规划，请调整目的地或旅行偏好')
        raw = message['content']
        if isinstance(raw, list):
            raw = ''.join(part['text'] for part in raw if part.get('type') == 'text')
    except (KeyError, TypeError, IndexError, AttributeError):
        raise HTTPException(502, 'AI 返回结构不匹配，请确认接口支持 Chat Completions') from None
    if not isinstance(raw, str) or not raw.strip():
        raise HTTPException(502, '模型未返回行程正文，请检查模型输出设置')
    return raw


def _json_body(raw):
    # 兼容思考区块和单个 Markdown 代码块，拒绝拼接多份或截断的行程。
    raw = re.sub(r'(?is)^<think>.*?</think>', '', raw.lstrip('\ufeff \r\n\t')).strip()
    if not raw.startswith(('{', '[')) and raw.count('```') == 2:
        block = re.search(r'```(?:json)?\s*(.*?)```', raw, re.I | re.S)
        if block:
            raw = block.group(1)
    try:
        return json.loads(raw)
    except (ValueError, RecursionError):
        raise HTTPException(502, 'AI 行程格式有误，请重试或减少规划天数') from None


def _parse_outline(raw, total_days):
    payload = _json_body(raw)
    route = payload.get('route') if isinstance(payload, dict) else None
    if (not isinstance(route, list) or len(route) != (total_days + 6) // 7
            or any(not isinstance(s, str) or not 1 <= len(s.strip()) <= 100 for s in route)):
        raise HTTPException(502, 'AI 总路线不完整，请重试生成路线')
    return {'route': [s.strip() for s in route]}


def _parse_stops(raw, days):
    try:
        payload = _json_body(raw)
        rows = payload['stops'] if isinstance(payload, dict) else payload
        if not isinstance(rows, list) or not 1 <= len(rows) <= 6 * days:
            raise ValueError
        stops = []
        for row in rows:
            day = row['day']
            if isinstance(day, str) and re.fullmatch(r'[0-9]{1,2}', day.strip()):
                day = int(day)
            time = row['time'].strip().replace('：', ':')
            if re.fullmatch(r'[0-9]:[0-9]{2}', time):
                time = '0' + time
            note = row.get('note')
            # 可选提示异常时仅忽略提示，不允许模型写入付款、凭证或预订状态。
            def bounded(key, upper, default=0):
                n = row.get(key)
                return n if type(n) is int and 0 <= n <= upper else default

            mode = row.get('mode')
            if mode not in ('步行', '骑行', '自驾', '打车', '公交', '地铁', '高铁', '火车', '飞机', '轮船'):
                mode = '默认'
            stops.append(TripEntry(type='stop', day=day, time=time, name=row['name'],
                                   visit=Visit(source='AI', stay=bounded('stay', 1440),
                                               estimate=bounded('estimate_cents', 10_000_000_000, None)),
                                   leg=Leg(mode=mode, minutes=bounded('minutes', 10080)),
                                   note='' if note is None else note))
        if any(not stop.time or stop.day > days for stop in stops):
            raise ValueError
    except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
        raise HTTPException(502, 'AI 行程格式有误，请重试或减少规划天数') from None
    missing = sorted(set(range(1, days + 1)) - {stop.day for stop in stops})
    if missing:
        absent = '、'.join(map(str, missing))
        raise HTTPException(502, f'AI 未安排第 {absent} 天，请减少天数分段生成')
    return {'stops': [encode_entry(s) for s in sorted(stops, key=lambda s: (s.day, s.time))]}


async def suggest_trip(query):
    key = os.getenv('TRIP_AI_KEY', '').strip()
    url = os.getenv('TRIP_AI_URL', '').strip()
    model = os.getenv('TRIP_AI_MODEL', '').strip()
    if not (key and url and model):
        raise HTTPException(503, '请先在服务端配置旅记 AI 地址、模型和密钥')
    url = _trip_endpoint(url)
    if key.lower().startswith('bearer '):
        key = key[7:].strip()
    if not key.isascii() or not key.isprintable() or ' ' in key:
        raise HTTPException(503, '请检查旅记 AI 密钥是否包含多余字符')
    instruction = ('你是双人旅行规划师。仅按用户提供的目的地、天数和偏好设计顺路的日程，'
                   '每天2至4站，地点写城市和具体名称，备注给出实用建议，勿编造预订、票价。'
                   '可选字段 mode 为到达该站交通方式，minutes 为路程分钟，stay 为停留分钟，'
                   'estimate_cents 仅在有可靠依据时给出地点双人总费用估值（人民币分整数），未知省略。'
                   '避开用户已固定的时段，不重复安排已有预订。'
                   '只返回 JSON 对象，格式 {"stops":[{"day":1,"time":"09:00","name":"地名","note":"建议"}]}。'
                   'day 是从1开始的整数，覆盖每一天，时间为24小时制 HH:mm，名称最多80字，备注最多200字。')
    if query.stage == 'outline':
        count = (query.total_days + 6) // 7
        instruction = ('为两个人设计连贯、不折返的整体路线，根据总天数 total_days 和双方偏好分配城市及区域。'
                       f'从出发日开始每7天一段，最后一段可不足7天，严格输出 {count} 段，每段用100字内概述起终点与沿途区域。'
                       '只返回 JSON，格式 {"route":["第一段路线","第二段路线"]}。')
    elif query.stage == 'segment':
        if (query.offset % 7 != 0 or query.days != min(7, query.total_days - query.offset)
                or not query.route.strip()):
            raise HTTPException(422, '规划范围超出旅行日期')
        instruction += (f'整趟旅行{query.total_days}天，按 route 中的顺序执行第{query.offset // 7 + 1}段，'
                        f'对应全程第{query.offset + 1}至{query.offset + query.days}天。'
                        f'输出 day 仍从 1 到 {query.days}。从 previous_stop 附近接续，避免重复 visited 中的地点。')
    if query.stage:
        prompt = query.model_dump(exclude_none=True)
        if query.stage == 'outline':
            prompt.pop('days')
    else:
        prompt = query.model_dump(include={'destination', 'days', 'preference'})
    try:
        # App 等待 55 秒，为回传错误保留余量。一次点击只发一次计费请求。
        async with asyncio.timeout(48), httpx.AsyncClient(timeout=45, follow_redirects=False, trust_env=False) as client:
            response = await client.post(url, headers={'Authorization': 'Bearer ' + key},
                                         json={'model': model, 'messages': [
                                             {'role': 'system', 'content': instruction},
                                             {'role': 'user', 'content': json.dumps(prompt, ensure_ascii=False)}]})
    except (TimeoutError, httpx.TimeoutException):
        raise HTTPException(504, '等待 AI 服务超时，请减少规划天数后再试') from None
    except (httpx.InvalidURL, httpx.UnsupportedProtocol):
        raise HTTPException(503, '请检查旅记 AI 接口地址') from None
    except httpx.HTTPError:
        raise HTTPException(502, '服务器无法连接 AI 服务，请检查网络、域名和 HTTPS 证书') from None
    raw = _model_content(response)
    if query.stage == 'outline':
        return _parse_outline(raw, query.total_days)
    return _parse_stops(raw, query.days)
