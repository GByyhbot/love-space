"""双人旅记共用 records 的鉴权、附件、回收站与同步机制。金额单位为分。"""
import asyncio
import json
import os
import re
from datetime import date
from typing import Literal
from urllib.parse import urlsplit

import httpx
from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field, ValidationError


class TripEntry(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True, str_strip_whitespace=True)
    type: Literal['stop', 'pack', 'cost']
    name: str = Field(min_length=1, max_length=80)
    day: int = Field(default=1, ge=1, le=90)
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
    days: int = Field(ge=1, le=90)
    budget: int = Field(default=0, ge=0, le=10_000_000_000)
    revision: int = Field(default=0, ge=0)
    entries: list[TripEntry] = Field(default_factory=list, max_length=500)
    media: list[str] = Field(default_factory=list, max_length=30)


def clean_trip(data, previous):
    try:
        trip = TripPlan.model_validate(data)
        start = date.fromisoformat(trip.date)
        if not 2000 <= start.year <= 2100:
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
    trip.revision += 1
    trip.media = list(dict.fromkeys(e.photo for e in trip.entries if e.photo))
    if len(trip.media) > 30:
        raise HTTPException(422, '每趟旅记最多 30 张照片')
    return trip.model_dump()

class PlaceQuery(BaseModel):
    keyword: str = Field(min_length=1, max_length=80)


class TravelPrompt(BaseModel):
    destination: str = Field(min_length=1, max_length=80)
    days: int = Field(ge=1, le=7)
    preference: str = Field(default='', max_length=300)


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
                options.append(dict(name=poi['name'], address=''.join(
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


def _parse_stops(raw, days):
    # 兼容思考区块和单个 Markdown 代码块，拒绝拼接多份或截断的行程。
    raw = re.sub(r'(?is)^<think>.*?</think>', '', raw.lstrip('\ufeff \r\n\t')).strip()
    if not raw.startswith(('{', '[')) and raw.count('```') == 2:
        block = re.search(r'```(?:json)?\s*(.*?)```', raw, re.I | re.S)
        if block:
            raw = block.group(1)
    try:
        payload = json.loads(raw)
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
            stops.append(TripEntry(type='stop', day=day, time=time, name=row['name'],
                                   note='' if note is None else note))
        if any(not stop.time or stop.day > days for stop in stops):
            raise ValueError
    except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
        raise HTTPException(502, 'AI 行程格式有误，请重试或减少规划天数') from None
    missing = sorted(set(range(1, days + 1)) - {stop.day for stop in stops})
    if missing:
        absent = '、'.join(map(str, missing))
        raise HTTPException(502, f'AI 未安排第 {absent} 天，请减少天数分段生成')
    return {'stops': [s.model_dump() for s in sorted(stops, key=lambda s: (s.day, s.time))]}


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
                   '只返回 JSON 对象，格式 {"stops":[{"day":1,"time":"09:00","name":"地名","note":"建议"}]}。'
                   'day 是从1开始的整数，覆盖每一天，时间为24小时制 HH:mm，名称最多80字，备注最多200字。')
    try:
        # App 等待 55 秒，为回传错误保留余量。一次点击只发一次计费请求。
        async with asyncio.timeout(48), httpx.AsyncClient(timeout=45, follow_redirects=False, trust_env=False) as client:
            response = await client.post(url, headers={'Authorization': 'Bearer ' + key},
                                         json={'model': model, 'messages': [
                                             {'role': 'system', 'content': instruction},
                                             {'role': 'user', 'content': query.model_dump_json()}]})
    except (TimeoutError, httpx.TimeoutException):
        raise HTTPException(504, '等待 AI 服务超时，请减少规划天数后再试') from None
    except (httpx.InvalidURL, httpx.UnsupportedProtocol):
        raise HTTPException(503, '请检查旅记 AI 接口地址') from None
    except httpx.HTTPError:
        raise HTTPException(502, '服务器无法连接 AI 服务，请检查网络、域名和 HTTPS 证书') from None
    return _parse_stops(_model_content(response), query.days)
