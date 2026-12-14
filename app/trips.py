"""双人旅记共用 records 的鉴权、附件、回收站与同步机制。金额单位为分。"""
from datetime import date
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
