"""固定三轮路由拆分前的公开路径、HTTP 方法及登录依赖，防止拆分时遗漏接口。"""
import pytest

from app import channel_routes, import_routes, overview_routes, peer_routes
from app import album_routes, backup_routes, media_routes, music_routes
from app import account_routes, space_routes, record_routes, interaction_routes, event_routes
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
    (account_routes.router, [
        'POST /api/setup',
        'POST /api/login',
        'POST /api/logout',
        'POST /api/invite',
        'POST /api/join',
        'GET /api/me',
    ]),
    (space_routes.router, [
        'PUT /api/profile',
        'PUT /api/space',
    ]),
    (space_routes.bubble_router, [
        'GET /api/bubbles',
        'GET /api/bubbles/{pack}/{name}',
    ]),
    (record_routes.router, [
        'GET /api/records',
        'POST /api/records',
        'POST /api/ledger/parse',
        'POST /api/ledger/auto',
        'POST /api/personal-wishes',
        'POST /api/personal-wishes/{rid}/unlock',
        'GET /api/records/{rid}',
        'PUT /api/records/{rid}',
        'DELETE /api/trips/{rid}/revisions/{revision}',
        'DELETE /api/records/{rid}',
        'POST /api/records/{rid}/restore',
        'POST /api/records/{rid}/purge',
    ]),
    (interaction_routes.router, [
        'POST /api/records/{rid}/recall',
        'POST /api/records/{rid}/pin',
        'POST /api/typing',
        'POST /api/records/{rid}/like',
        'POST /api/records/{rid}/comments',
        'DELETE /api/comments/{cid}',
        'POST /api/records/{rid}/answer',
        'POST /api/records/{rid}/check',
    ]),
    (event_routes.router, [
        'GET /api/notices',
        'POST /api/notices/{notice_id}/read',
        'POST /api/notices/read',
        'DELETE /api/notices/read',
        'GET /api/events',
    ]),
])
def test_route_contract(router, expected):
    paths = app.openapi()['paths']
    actual = []
    for route in router.routes:
        if route.path in {'/api/setup', '/api/login', '/api/join'}:
            assert not route.dependant.dependencies, route.path
        else:
            assert any(dep.call is current_user for dep in route.dependant.dependencies), route.path
        for method in sorted(route.methods):
            actual.append(f'{method} {route.path}')
            assert paths[route.path][method.lower()]['operationId'] == route.unique_id
    assert actual == expected
