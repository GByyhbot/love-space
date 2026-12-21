"""固定高德服务地址。只有用户主动查询才请求，不持久化第三方路线或天气。"""
import asyncio
import json
import os
from typing import Literal

import httpx
from fastapi import HTTPException
from pydantic import Field

from .journey import Strict


class Point(Strict):
    lng: float = Field(ge=-180, le=180)
    lat: float = Field(ge=-90, le=90)

    def pair(self):
        return f'{self.lng:.6f},{self.lat:.6f}'


class Road(Strict):
    origin: Point
    destination: Point
    mode: Literal['步行', '骑行', '自驾', '打车']


class Weather(Strict):
    city: str = Field(pattern=r'^[0-9]{6}$')


async def _get(path, **params):
    key = os.getenv('AMAP_WEB_KEY', '').strip()
    if not key:
        raise HTTPException(503, '尚未配置高德 Web 服务')
    try:
        req = httpx.Request('GET', 'https://restapi.amap.com/' + path,
                            params=dict(key=key, **params), extensions={'timeout': httpx.Timeout(12).as_dict()})
        async with asyncio.timeout(15), httpx.AsyncHTTPTransport() as transport:
            res = await transport.handle_async_request(req)
            try:
                if res.status_code != 200:
                    raise ValueError
                raw = bytearray()
                async for chunk in res.aiter_bytes():
                    raw.extend(chunk)
                    if len(raw) > 4_000_000:
                        raise ValueError
                data = json.loads(raw)
            finally:
                await res.aclose()
        if str(data.get('status')) != '1':
            raise ValueError
        return data
    except (TimeoutError, ValueError, AttributeError, RecursionError, httpx.HTTPError):
        raise HTTPException(502, '高德服务暂时不可用，请检查权限或稍后重试') from None


async def road(query):
    mode = {'步行': 'walking', '骑行': 'bicycling'}.get(query.mode, 'driving')
    data = await _get('v5/direction/' + mode, origin=query.origin.pair(),
                      destination=query.destination.pair(), show_fields='cost,polyline')
    try:
        path = data['route']['paths'][0]
        meters, seconds = int(path['distance']), int(path['cost']['duration'])
        if not 0 < meters <= 50_000_000 or not 0 < seconds <= 604800:
            raise ValueError
        points = []
        for step in path['steps']:
            for pair in step['polyline'].rstrip(';').split(';'):
                lng, lat = map(float, pair.split(','))
                point = Point(lng=lng, lat=lat).model_dump()
                if not points or points[-1] != point:
                    points.append(point)
                if len(points) > 50000:
                    raise ValueError
        if len(points) < 2:
            raise ValueError
        return dict(meters=meters, seconds=seconds, points=points)
    except (ValueError, AttributeError, IndexError, KeyError, TypeError, OverflowError):
        raise HTTPException(502, '该路段没有完整的道路结果，请调整坐标或出行方式') from None


async def weather(query):
    data = await _get('v3/weather/weatherInfo', city=query.city, extensions='all')
    try:
        area = data['forecasts'][0]
        days = [{k: str(day[k])[:30] for k in ('date', 'dayweather', 'nightweather', 'daytemp', 'nighttemp')}
                for day in area['casts'][:4]]
        if not days:
            raise ValueError
        return dict(city=str(area['city'])[:60], days=days)
    except (IndexError, KeyError, TypeError, ValueError):
        raise HTTPException(502, '暂无该地区天气预报') from None
