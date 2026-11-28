"""Read-only samples of interface counters and business data volume capacity."""

import shutil
import socket
import sys
import time
from datetime import UTC, datetime
from pathlib import Path

from bb_auth_contract.admin import HomeMetrics, NetworkSample, StorageSample

SAMPLE_INTERVAL_SECONDS = 1
MAX_NETWORK_WINDOW_SECONDS = 5


def linux_network_counters():
    with Path("/proc/net/dev").open(
        encoding=sys.getfilesystemencoding(), errors="surrogateescape"
    ) as devices:
        next(devices, None)
        next(devices, None)
        lines = devices.readlines()
    indices = {name: index for index, name in socket.if_nameindex()}
    counters = {}
    for line in lines:
        name, fields = line.rsplit(":", 1)
        name = name.strip()
        values = fields.split()
        if len(values) != 16 or name not in indices:
            raise ValueError("Incomplete interface counters")
        receive, send = int(values[0]), int(values[8])
        if min(receive, send) < 0:
            raise ValueError("Invalid interface counters")
        counters[name, indices[name]] = receive, send
    if len(counters) != len(indices):
        raise ValueError("Interface set changed during sampling")
    return counters


def network_counters():
    if sys.platform == "linux":
        return linux_network_counters()
    if sys.platform == "win32":
        from bb_server.windows_network import interface_counters

        return interface_counters()
    return {}


class HomeMetricsSampler:
    def __init__(self, business_database_path: Path | None):
        self.volume_path = (
            business_database_path.parent
            if business_database_path is not None
            else None
        )
        self.previous_network = None

    def sample(self):
        return HomeMetrics(network=self._network(), storage=self._storage())

    def _network(self):
        try:
            counters = network_counters()
        except (OSError, ValueError):
            counters = {}
        measured = time.monotonic()
        sampled_at = datetime.now(UTC)
        previous_sample = self.previous_network
        self.previous_network = (measured, counters) if counters else None

        status = "warming_up" if counters else "unavailable"
        window = receive_rate = send_rate = None
        if counters and previous_sample is not None:
            previous_time, previous_counters = previous_sample
            elapsed = measured - previous_time
            if (
                0 < elapsed <= MAX_NETWORK_WINDOW_SECONDS
                and counters.keys() == previous_counters.keys()
            ):
                receive_delta = send_delta = 0
                for key, (receive, send) in counters.items():
                    old_receive, old_send = previous_counters[key]
                    if receive < old_receive or send < old_send:
                        break
                    receive_delta += receive - old_receive
                    send_delta += send - old_send
                else:
                    status = "available"
                    window = elapsed
                    receive_rate = receive_delta / elapsed
                    send_rate = send_delta / elapsed

        return NetworkSample(
            scope="host_network_interfaces",
            status=status,
            sampled_at=sampled_at,
            window_seconds=window,
            receive_bytes_per_second=receive_rate,
            send_bytes_per_second=send_rate,
        )

    def _storage(self):
        usage = None
        if self.volume_path is not None:
            try:
                usage = shutil.disk_usage(self.volume_path)
            except OSError:
                pass
        return StorageSample(
            scope="business_data_volume",
            status="available" if usage is not None else "unavailable",
            sampled_at=datetime.now(UTC),
            used_bytes=usage.used if usage is not None else None,
            available_bytes=usage.free if usage is not None else None,
        )
