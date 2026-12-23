def test_read_only_selected_system_notice(client_a, client_b):
    from app.db import connect, now, uid

    a = client_a.get('/api/me').json()['user']['id']
    b = client_b.get('/api/me').json()['user']['id']
    ids = [uid() for _ in range(4)]
    with connect() as conn:
        conn.executemany(
            'INSERT INTO notices(id,user_id,event,title,created,seen) VALUES (?,?,?,?,?,0)',
            [(key, owner, kind, '提醒', now()) for key, (owner, kind) in zip(
                ids, [(a, 'period'), (a, 'period'), (a, 'chat'), (b, 'period')])],
        )

    for index, status in [(0, 200), (0, 200), (2, 404), (3, 404)]:
        result = client_a.post(f'/api/notices/{ids[index]}/read')
        assert result.status_code == status
    with connect() as conn:
        assert [conn.execute('SELECT seen FROM notices WHERE id=?', (key,)).fetchone()[0]
                for key in ids] == [1, 0, 0, 0]
