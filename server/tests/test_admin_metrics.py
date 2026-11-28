from types import SimpleNamespace

from bb_server import admin_metrics
from bb_server.admin_metrics import HomeMetricsSampler


def test_rates_use_recent_monotonic_deltas_and_restart_invalid_windows(monkeypatch):
    other = ("other", 2)
    main = ("main", 1)
    readings = iter(
        [
            {main: (100, 200), other: (50, 60)},
            {main: (200, 220), other: (90, 120)},
            {main: (200, 220), other: (90, 120)},
            # Aggregate counters increase while a single interface resets.
            {main: (10, 20), other: (900, 1200)},
            {main: (10, 20), ("other", 3): (900, 1200)},
            {},
            {main: (100, 200)},
            {main: (200, 300)},
            {main: (300, 400)},
        ]
    )
    ticks = iter([0, 2, 3, 4, 5, 6, 7, 30, 32])
    monkeypatch.setattr(admin_metrics, "network_counters", lambda: next(readings))
    monkeypatch.setattr(
        admin_metrics, "time", SimpleNamespace(monotonic=lambda: next(ticks))
    )
    sampler = HomeMetricsSampler(None)
    samples = [sampler.sample().network for _ in range(9)]
    assert [sample.status for sample in samples] == [
        "warming_up",
        "available",
        "available",
        "warming_up",
        "warming_up",
        "unavailable",
        "warming_up",
        "warming_up",
        "available",
    ]
    assert samples[1].window_seconds == 2
    assert samples[1].receive_bytes_per_second == 70
    assert samples[1].send_bytes_per_second == 40
    assert samples[2].receive_bytes_per_second == samples[2].send_bytes_per_second == 0
    assert (
        samples[-1].receive_bytes_per_second == samples[-1].send_bytes_per_second == 50
    )
    for sample in samples:
        assert sample.sampled_at.utcoffset().total_seconds() == 0
        if sample.status != "available":
            assert sample.window_seconds is None
            assert sample.receive_bytes_per_second is None
            assert sample.send_bytes_per_second is None


def test_storage_uses_business_volume_and_recovers_from_missing_directory(
    tmp_path, monkeypatch
):
    def denied_counters():
        raise PermissionError("interface metrics denied")

    monkeypatch.setattr(admin_metrics, "network_counters", denied_counters)
    volume_path = tmp_path / "business"
    sampler = HomeMetricsSampler(volume_path / "db.sqlite3")
    before = sampler.sample()
    assert before.network.status == "unavailable"
    assert before.storage.status == "unavailable"
    assert before.storage.used_bytes is None
    assert before.storage.available_bytes is None
    volume_path.mkdir()
    after = sampler.sample()
    assert after.storage.status == "available"
    assert after.storage.used_bytes >= 0
    assert after.storage.available_bytes >= 0
    assert after.network.status == "unavailable"
