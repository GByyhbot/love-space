"""固定 3.5.6 的公开路径、HTTP 方法及登录依赖，防止拆分时遗漏接口。"""
import pytest

from app import channel_routes, import_routes, overview_routes, peer_routes
from app.main import app
from app.security import current_user


@pytest.mark.parametrize(('router', 'expected'), [
    (peer_routes.router, [
        'GET /api/peer/places',
        'PUT /api/peer/places',
        'GET /api/peer/home',
        'PUT /api/peer/home',
        'POST /api/peer/location',
        'POST /api/peer/events',
        'POST /api/peer/sos',
        'GET /api/peer/status',
        'GET /api/peer/track',
        'GET /api/peer/state-daily',
        'GET /api/peer/usage-daily',
        'GET /api/peer/policy-audit',
        'GET /api/peer/events',
        'GET /api/peer/settings',
        'PUT /api/peer/settings',
        'GET /api/peer/collector-state',
        'PUT /api/peer/collector-state',
    ]),
    (overview_routes.router, [
        'GET /api/dashboard',
        'GET /api/weekly',
        'GET /api/yearbook',
        'GET /api/calendar',
        'GET /api/memories',
        'GET /api/memories/stories',
        'GET /api/memories/annual',
        'GET /api/on-this-day',
    ]),
    (channel_routes.router, [
        'POST /api/native-push/test',
        'GET /api/webpush',
        'PUT /api/webpush/subscription',
        'POST /api/webpush/unsubscribe',
        'POST /api/webpush/test',
        'GET /api/channels',
        'POST /api/channels',
        'DELETE /api/channels/{cid}',
        'POST /api/channels/{cid}/test',
        'GET /api/deliveries',
        'POST /api/deliveries/{did}/retry',
    ]),
    (import_routes.router, [
        'POST /api/imports/preview',
        'POST /api/imports',
        'GET /api/imports',
        'GET /api/imports/{iid}/messages',
        'DELETE /api/imports/{iid}',
    ]),
])
def test_route_contract(router, expected):
    paths = app.openapi()['paths']
    actual = []
    for route in router.routes:
        assert any(dep.call is current_user for dep in route.dependant.dependencies), route.path
        for method in sorted(route.methods):
            actual.append(f'{method} {route.path}')
            assert paths[route.path][method.lower()]['operationId'] == route.unique_id
    assert actual == expected
