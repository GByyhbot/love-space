import json

from deploy.guard.media.check import evaluate


def test_sparse_media_errors_and_stale_input():
    def record(route, status, at=950):
        return json.dumps(dict(at=at, route=route, status=status))
    sample = [record("watch_image", 502)] * 24 + [record("drama_part", 502)] * 16
    sample += [record("watch_image", 200)] * 80
    result = evaluate(sample, 1000)
    assert result["state"] == "ALERT"
    assert result["errors_5xx"] == {"watch_image": 24, "drama_part": 16}
    assert result["requests"]["watch_image"] == 104
    assert evaluate([record("api_other", 503)], 1000)["state"] == "ALERT"
    assert evaluate([record("media_other", 206)], 1000)["state"] == "OK"
    for lines in ([], ["{bad"], [record("unknown", 200)], [record("apk", 200, 50)]):
        assert evaluate(lines, 1000)["state"] == "UNKNOWN"


def test_bounded_tail_and_expired_malformed_lines():
    from io import BytesIO
    from deploy.guard.media.check import tail

    def row(at, status=200):
        return (json.dumps(dict(at=at, route="apk", status=status)) + "\n").encode()
    assert tail(BytesIO(b"bad\n" + row(100) + row(999)), 1000)["state"] == "OK"
    assert tail(BytesIO(row(999) + b"bad\n"), 1000)["state"] == "UNKNOWN"
    assert tail(BytesIO(row(999)*10), 1000, 128)["state"] == "UNKNOWN"
    assert tail(BytesIO(row(998)*10 + row(999, 502)), 1000, 128)["state"] == "ALERT"
    assert tail(BytesIO(row(999, 502) + row(100) + row(999)), 1000)["state"] == "ALERT"
