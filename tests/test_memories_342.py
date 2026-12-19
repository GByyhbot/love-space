import datetime as dt

import pytest

from app import db

PATH = '/api/memories'
DAY = '2024-02-29'


def add(c, kind='post', date=DAY, user='lover1', **body):
    author = c.execute('SELECT id FROM users WHERE username=?', (user,)).fetchone()[0]
    rid = db.uid()
    c.execute('INSERT INTO records(id,kind,author,body,created,updated) VALUES (?,?,?,?,?,?)',
              (rid, kind, author, db.body_encode(kind, rid, dict(body, date=date)), 1709226000, 1709226000))
    return rid


def test_two_authors_photos_places_and_originals(client_a, client_b, backup_space):
    with db.connect() as c:
        c.execute("""INSERT INTO media(id,owner,name,mime,size,ext,created)
                     SELECT 'pic',id,'x','image/jpeg',20,'jpg',1 FROM users LIMIT 1""")
        add(c, content='一同看海', media=['pic'])
        add(c, album_only=True, media=['pic'])
        add(c, 'anniversary', title='相识')
        add(c, 'mood', user='lover2', emoji='🥰')
        add(c, 'trip', title='海边', entries=[
            dict(type='stop', done=True, name='沙滩'), dict(type='stop', name='未来行程')])
        add(c, 'trip', title='尚未出发', entries=[])
        add(c, date='2999-01-01', content='未来')
    response = client_a.get(PATH)
    assert 'no-store' in response.headers['cache-control']
    data = response.json()
    assert data == client_b.get(PATH).json()
    assert data['total'] == 1 and data['places'] == ['沙滩']
    card = data['days'][0]
    assert card['title'] == '相识' and card['count'] == 5 and card['moods'] == ['🥰']
    assert card['covers'] == ['pic'] and '1 张照片' in card['summary']
    assert client_a.get(PATH, params={'place': '沙滩'}).json()['days'] == [card]
    assert not client_a.get(PATH, params={'place': '未来行程'}).json()['days']
    assert len(client_b.get(PATH, params={'day': DAY}).json()['items']) == 5


def test_locks_deletion_and_privacy(client_a, client_b, backup_space):
    with db.connect() as c:
        for kind in ('diary', 'draft', 'surprise', 'personal_wish', 'chat', 'period'):
            add(c, kind, content='私密')
        locked = add(c, 'album', lock_mode='personal')
        add(c, album=locked, content='私密')
        album = add(c, 'album')
        add(c, album=album, content='公开')
        post = add(c, content='删除前')
    assert client_a.get(PATH).json()['days'][0]['count'] == 2
    assert client_b.get(PATH).json()['days'][0]['count'] == 2
    with db.connect() as c:
        c.execute('UPDATE records SET body=? WHERE id=?', (db.dumps({'lock_mode': 'shared'}), album))
        c.execute('UPDATE records SET deleted=1 WHERE id=?', (post,))
    for client in (client_a, client_b):
        assert client.get(PATH).json()['total'] == 0
        assert client.get(PATH, params={'day': DAY}).json()['items'] == []


def test_day_cursor_and_month(client_a, backup_space):
    with db.connect() as c:
        for i in range(19):
            add(c, date=(dt.date(2024, 3, 2) - dt.timedelta(days=i)).isoformat())
    first = client_a.get(PATH).json()
    second = client_a.get(PATH, params={'before': first['next']}).json()
    dates = [x['date'] for x in first['days'] + second['days']]
    assert len(set(dates)) == len(dates) == 19 and dates == sorted(dates, reverse=True)
    assert second['next'] is None
    assert client_a.get(PATH, params={'month': '2024-03'}).json()['total'] == 2


def test_originals_paginate_and_fallback_to_space_day(client_a, backup_space):
    with db.connect() as c:
        for _ in range(31):
            add(c, date='')
    date = client_a.get(PATH).json()['days'][0]['date']
    assert date == '2024-03-01'
    first = client_a.get(PATH, params={'day': date}).json()
    second = client_a.get(PATH, params={'day': date, 'offset': first['next']}).json()
    assert first['next'] == 30 and second['next'] is None
    assert len({r['id'] for r in first['items'] + second['items']}) == 31


@pytest.mark.parametrize('params', [{'day': '2023-02-29'}, {'month': '2026-13'},
                                    {'offset': -1}, {'before': 'oops'}, {'offset': 3}])
def test_invalid_params(client_a, params):
    assert client_a.get(PATH, params=params).status_code == 422


ANNUAL = PATH + '/annual'


def test_annual_counts_all_pages_and_trips(client_a, client_b, backup_space):
    with db.connect() as c:
        c.execute("""INSERT INTO media(id,owner,name,mime,size,ext,created)
                     SELECT 'pic',id,'x','image/jpeg',20,'jpg',1 FROM users LIMIT 1""")
        for i in range(20):
            add(c, date=f'2024-01-{i+1:02}', media=['pic'])
        add(c, 'mood', user='lover2', emoji='🥰')
        add(c, 'anniversary', title='一起')
        add(c, album_only=True, media=['pic'])
        add(c, 'trip', title='海边', media=['pic'], entries=[
            dict(type='stop', name='沙滩', done=True),
            dict(type='stop', name='沙滩', done=True),
            dict(type='stop', name='仅照片', photo='pic'),
            dict(type='stop', name='计划')])
        add(c, 'trip', date='2024-12-31', title='跨年', entries=[
            dict(type='stop', name='山顶', day=2, done=True)])
        add(c, 'trip', title='未出发', entries=[])
        add(c, date='2023-01-01')
        add(c, date='2999-01-01')
    response = client_a.get(ANNUAL)
    assert 'no-store' in response.headers['cache-control']
    data = response.json()
    assert data == client_b.get(ANNUAL).json()
    assert data['years'] == [2024, 2023] and data['year'] == 2024
    assert data['months'] == [20, 1] + [0] * 9 + [1]
    assert data['days'] == 22 and data['both_days'] == 1
    assert data['photos'] == 1 and data['posts'] == 20
    assert data['moods'] == data['anniversaries'] == 1
    assert data['top_moods'] == [{'emoji': '🥰', 'count': 1}]
    assert data['highlight']['date'] == DAY
    assert data['visits'] == 3 and len(data['journeys']) == 2
    assert data['top_places'][0] == {'name': '沙滩', 'count': 2}
    assert data['journeys'][1]['photos'] == 1
    assert client_a.get(ANNUAL, params={'year': 2023}).json()['days'] == 1


def test_annual_private_records_and_cache(client_a, client_b, backup_space):
    with db.connect() as c:
        for kind in ('chat', 'diary', 'draft', 'personal_wish'):
            add(c, kind, content='不可见')
        album = add(c, 'album')
        add(c, album=album, content='不可见')
        trip = add(c, 'trip', entries=[dict(type='stop', done=True, name='不可见')])
    assert client_a.get(ANNUAL).json()['days'] == 1
    with db.connect() as c:
        c.execute('UPDATE records SET body=? WHERE id=?', (db.dumps({'lock_mode': 'shared'}), album))
        c.execute('UPDATE records SET deleted=1 WHERE id=?', (trip,))
    for client in (client_a, client_b):
        result = client.get(ANNUAL).json()
        assert result['years'] == [] and result['days'] == 0
        assert result['journeys'] == [] and result['highlight'] is None
        assert '不可见' not in str(result)


@pytest.mark.parametrize('value', [-1, 10000, 'bad'])
def test_annual_year_validation(client_a, value):
    assert client_a.get(ANNUAL, params={'year': value}).status_code == 422


STORIES = PATH + '/stories'


def test_stories_month_order_place_and_trip_photos(client_a, client_b, backup_space):
    with db.connect() as c:
        for i in range(6):
            c.execute("""INSERT INTO media(id,owner,name,mime,size,ext,created)
                         SELECT ?,id,'private-name','image/png',20,'png',1 FROM users LIMIT 1""",
                      (f'p{i}',))
        add(c, date='2023-12-31', content='上一年')
        for i in range(1, 19):
            add(c, date=f'2024-02-{i:02}', content='日常', media=['p0'])
        add(c, 'mood', date='2024-02-19', emoji='🥰')
        add(c, media=['p0', 'p1', 'p2', 'p3', 'p4'])
        trip = add(c, 'trip', title='旅行', media=['p4', 'p5'],
                   entries=[dict(type='stop', done=True, name='湖边')])
    response = client_a.get(STORIES)
    assert 'no-store' in response.headers['cache-control']
    data = response.json()
    assert data == client_b.get(STORIES).json()
    assert data['month'] == '2024-02' and data['months'] == ['2024-02', '2023-12']
    chapters = data['chapters']
    assert len(chapters) == 20 and chapters[0]['date'] == '2024-02-01'
    assert chapters[-2]['pictures'] == [] and chapters[-2]['moods'] == ['🥰']
    assert len(chapters[-1]['covers']) == 3 and len(chapters[-1]['pictures']) == 6
    assert len(data['images']) == 6 and data['images'][0] == {'id': 'p0', 'mime': 'image/png'}
    assert data['trips'] == [dict(id=trip, date=DAY, title='旅行', pictures=['p4', 'p5'])]
    assert 'private-name' not in response.text
    assert client_a.get(STORIES, params={'place': '湖边'}).json()['chapters'] == chapters[-1:]
    older = client_a.get(STORIES, params={'month': '2023-12'}).json()
    assert older['images'] == [] and older['chapters'][0]['quote'] == '上一年'
    assert client_a.get(STORIES, params={'month': '2024-13'}).status_code == 422


def test_stories_disappear_on_lock_and_deletion(client_a, client_b, backup_space):
    with db.connect() as c:
        c.execute("""INSERT INTO media(id,owner,name,mime,size,ext,created)
                     SELECT 'secret',id,'x','image/jpeg',20,'jpg',1 FROM users LIMIT 1""")
        album = add(c, 'album')
        add(c, album=album, media=['secret'], album_only=True)
        trip = add(c, 'trip', title='secret', media=['secret'], entries=[])
        add(c, 'diary', content='secret')
        add(c, date='2999-01-01', media=['secret'])
    assert len(client_a.get(STORIES).json()['images']) == 1
    with db.connect() as c:
        c.execute('UPDATE records SET body=? WHERE id=?', (db.dumps({'lock_mode': 'personal'}), album))
        c.execute('UPDATE records SET deleted=1 WHERE id=?', (trip,))
    for client in (client_a, client_b):
        assert client.get(STORIES).json() == {
            'month': '', 'months': [], 'chapters': [], 'trips': [], 'images': []}
