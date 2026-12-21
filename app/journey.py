"""旅记可选扩展。旧记录只在第一次正常保存时分配稳定编号。"""
from datetime import datetime
from typing import Annotated, Literal
from uuid import uuid4

from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field

Money = Annotated[int, Field(ge=0, le=10_000_000_000)]
Mode = Literal['默认', '步行', '骑行', '自驾', '打车', '公交', '地铁', '高铁', '火车', '飞机', '轮船', '其他']
Clock = Annotated[str, Field(pattern=r'^(?:|(?:[01]\d|2[0-3]):[0-5]\d)$')]
Code = Annotated[str, Field(pattern=r'^[A-Za-z0-9_-]{1,64}$')]


class Strict(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True, str_strip_whitespace=True)


class Journey(Strict):
    mode: Mode = '默认'
    daily: dict[Annotated[str, Field(pattern=r'^[1-9][0-9]{0,2}$')], Mode] = Field(default_factory=dict, max_length=366)
    origin: str = Field(default='', max_length=80)
    returning: str = Field(default='', max_length=80)
    fuel: int = Field(default=0, ge=0, le=10000)  # 每百公里耗油，百分之一升
    price: Money = 0  # 每升分


class Leg(Strict):
    mode: Mode = '默认'
    minutes: int = Field(default=0, ge=0, le=10080)
    buffer: int = Field(default=0, ge=0, le=1440)
    estimate: Money | None = None
    km: int = Field(default=0, ge=0, le=50000)


class Visit(Strict):
    kind: Literal['地点', '出发', '景点', '餐饮', '住宿', '车站', '机场', '返程', '其他'] = '地点'
    stay: int = Field(default=0, ge=0, le=1440)
    estimate: Money | None = None
    per_person: bool = False
    locked: bool = False
    source: Literal['手动', '订单', 'AI'] = '手动'
    booking: Literal['无', '待订', '已订', '已取消'] = '无'
    nights: int = Field(default=0, ge=0, le=366)
    deadline: str = Field(default='', pattern=r'^(?:|\d{4}-\d{2}-\d{2} [0-2]\d:[0-5]\d)$')
    code: str = Field(default='', max_length=40)
    alternative: str = Field(default='', max_length=120)


class Details(Strict):
    uid: Code = Field(default_factory=lambda: uuid4().hex)
    visit: Visit | None = None
    leg: Leg | None = None  # 到达本站的交通，随本站移动
    rank: int | None = Field(default=None, ge=0, le=2500)
    arrived: Clock = ''
    left: Clock = ''
    diary: str = Field(default='', max_length=1000)
    target: Code | None = None
    transit: bool = False
    category: Literal['交通', '住宿', '餐饮', '门票', '购物', '其他'] = '其他'
    payer: str = Field(default='', max_length=60)
    refund: Money = 0
    settled: bool = True
    task: bool = False
    receipt: str = Field(default='', max_length=100)


def validate_journey(trip):
    stops = {e.uid for e in trip.entries if e.type == 'stop'}
    if len({e.uid for e in trip.entries}) != len(trip.entries):
        raise HTTPException(422, '旅记项目编号重复，请刷新重试')
    if trip.journey and any(int(d) > trip.days for d in trip.journey.daily):
        raise HTTPException(422, '每日交通超出旅程范围')
    for e in trip.entries:
        if e.type != 'stop' and (e.visit or e.leg or e.arrived or e.left or e.diary or e.rank is not None):
            raise HTTPException(422, '只有地点可填写行程详情')
        if e.type != 'pack' and e.task:
            raise HTTPException(422, '请将待办放入准备清单')
        if e.type != 'cost' and (e.target or e.transit or e.payer or e.refund or not e.settled
                                 or e.receipt or e.category != '其他'):
            raise HTTPException(422, '只有花费可填写支付详情')
        if e.refund > e.cents or (e.transit and not e.target) or (e.target and e.target not in stops):
            raise HTTPException(422, '请核对退款金额和关联地点')
        if e.visit:
            if e.visit.nights and (e.visit.kind != '住宿' or e.visit.nights + e.day > trip.days):
                raise HTTPException(422, '请检查住宿类型和退房日期')
            if e.visit.deadline:
                try:
                    datetime.strptime(e.visit.deadline, '%Y-%m-%d %H:%M')
                except ValueError:
                    raise HTTPException(422, '请检查取消截止时间') from None


# 不对旧字段做 exclude_defaults，旧版客户端直接读取 time/photo 等必填键。
def encode_entry(entry):
    return entry.model_dump(exclude=set(Details.model_fields) - entry.model_fields_set - {'uid'})
