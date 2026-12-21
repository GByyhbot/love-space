"""双人旅行外部服务入口。共享记录仍由通用 records 路由负责。"""
from fastapi import APIRouter, Depends, Request

from . import journey_maps, trips
from .security import current_user, rate_limit

router = APIRouter(prefix='/api/trips')


@router.post('/road')
async def trip_road(query: journey_maps.Road, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-road', 60, 300)
    return await journey_maps.road(query)


@router.post('/weather')
async def trip_weather(query: journey_maps.Weather, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-weather', 30, 300)
    return await journey_maps.weather(query)


@router.post('/plan')
async def trip_plan(query: trips.TravelPrompt, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-plan', 6, 300)
    return await trips.suggest_trip(query)


@router.post('/places')
async def trip_places(query: trips.PlaceQuery, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-places', 60, 300)
    return await trips.places(query)
