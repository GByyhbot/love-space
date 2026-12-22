"""固定 3.5.6 和 3.5.7 的公开路径、HTTP 方法及登录依赖，防止拆分时遗漏接口。"""
import pytest

from app import channel_routes, import_routes, overview_routes, peer_routes
from app import album_routes, backup_routes, media_routes, music_routes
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
    (media_routes.router, [
        'POST /api/media/chunk/status',
        'POST /api/storage/clear-partials',
        'POST /api/media/chunk',
        'POST /api/media',
        'GET /media/{mid}',
    ]),
    (album_routes.router, [
        'POST /api/photos/duplicates',
        'GET /api/photos',
        'GET /api/photos/map',
        'POST /api/photos/by-ids',
        'GET /api/album-lock/status',
        'POST /api/album-lock/password',
        'POST /api/album-lock/verify',
        'GET /api/media/images',
        'GET /api/media/videos',
    ]),
    (music_routes.router, [
        'GET /api/music/config',
        'PUT /api/music/config',
        'POST /api/music/test',
        'GET /api/music/search',
        'GET /api/music/lyrics',
        'GET /api/music/check',
        'GET /api/music/library/{rid}',
        'POST /api/music/audition',
        'POST /api/music/library/{rid}/replace',
        'POST /api/music/import',
        'GET /api/music/stream',
    ]),
    (backup_routes.router, [
        'GET /api/export',
        'GET /api/export/markdown',
        'GET /api/export/ics',
        'POST /api/backups',
        'POST /api/music-drop/scan',
        'GET /api/storage',
        'GET /api/backups',
        'GET /api/backups/{name}',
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
