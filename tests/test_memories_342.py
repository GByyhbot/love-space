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
