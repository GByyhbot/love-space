"""双人旅记共用 records 的鉴权、附件、回收站与同步机制。金额单位为分。"""
from datetime import date
import json
import os

import httpx
from typing import Literal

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


async def suggest_trip(query):
    key = os.getenv('TRIP_AI_KEY', '').strip()
    url = os.getenv('TRIP_AI_URL', '').strip()
    model = os.getenv('TRIP_AI_MODEL', '').strip()
    if not (key and url.startswith('https://') and model):
        raise HTTPException(503, '请先在服务端配置旅记 AI 地址、模型和密钥')
    instruction = ('你是双人旅行规划师。仅按用户提供的目的地、天数和偏好设计顺路的日程，'
                   '每天2至4站，地点写城市和具体名称，备注给出实用建议，勿编造预订、票价。'
                   '只返回 JSON 对象，格式 {"stops":[{"day":1,"time":"09:00","name":"地名","note":"建议"}]}。'
                   'day 从1开始覆盖每一天，时间为24小时制，名称最多80字，备注最多200字。')
    try:
        async with httpx.AsyncClient(timeout=45, follow_redirects=False, trust_env=False) as client:
            response = await client.post(url, headers={'Authorization': 'Bearer ' + key},
                                         json={'model': model, 'messages': [
                                             {'role': 'system', 'content': instruction},
                                             {'role': 'user', 'content': query.model_dump_json()}]})
            response.raise_for_status()
            raw = response.json()['choices'][0]['message']['content'].strip()
        payload = json.loads(raw.removeprefix('```json').removeprefix('```').removesuffix('```'))
        rows = payload['stops']
        if not isinstance(rows, list) or not 1 <= len(rows) <= 6 * query.days:
            raise ValueError
        stops = [TripEntry(type='stop', day=r['day'], time=r['time'], name=r['name'],
                           note=r.get('note', '')) for r in rows]
        if {s.day for s in stops} != set(range(1, query.days + 1)) or any(not s.time for s in stops):
            raise ValueError
        return {'stops': [s.model_dump() for s in sorted(stops, key=lambda s: (s.day, s.time))]}
    except (httpx.HTTPError, ValueError, TypeError, KeyError, AttributeError, IndexError):
        raise HTTPException(502, 'AI 未返回完整有效的行程，请重试或检查模型配置')
