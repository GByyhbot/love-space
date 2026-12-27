"""Room position is projected at the sender's speed and capped at the end of the film."""

from app import main


def test_watch_position_follows_rate_and_pause(client_a, client_b, monkeypatch):
    stamp = 1000
    monkeypatch.setattr(main, "now", lambda: stamp)
    state = {"playing": True, "position": 6, "duration": 18, "rate": 1.5}
    client_a.put("/api/watch", json=state, headers={"X-Love-Space": "1"}).raise_for_status()
    stamp += 2
    assert client_b.get("/api/watch").json()["position"] == 9
    stamp += 10
    assert client_b.get("/api/watch").json()["position"] == 18
    client_a.put(
        "/api/watch", json={"playing": False, "position": 8}, headers={"X-Love-Space": "1"}
    ).raise_for_status()
    stamp += 3
    assert client_b.get("/api/watch").json()["position"] == 8
