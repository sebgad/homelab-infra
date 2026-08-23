#!/usr/bin/env python3
"""
Emit per-pod network counters in InfluxDB line protocol for Telegraf's exec input.

Every container of a pod shares the infra container's network namespace, so
network traffic is a property of the pod - of the service - and not of the
individual container. `podman pod stats` reflects that by repeating the same
NET IO value on every container row, which makes the field in
podman_container_stats impossible to aggregate: summing it over a pod
multiplies the traffic by the number of containers. This collector reads the
counters once per pod instead, straight out of the namespace:

    /proc/<infra container pid>/net/dev

Reading them there also skips podman's pretty-printing ("49.84kB"), which
rounds the counters to four significant digits before Telegraf ever sees them,
and it needs no privileges: the infra container process belongs to the same
rootless Podman user the agent runs as.

Measurements
------------
podman_pod_network
    One series per (pod, interface). Loopback is left out - it only carries
    traffic between containers of the same pod, never in or out of the
    service.
    tags:   pod, pod_id, interface
    fields: rx_bits_per_second, tx_bits_per_second, interval_seconds,
            rx_bytes, rx_packets, rx_errors, rx_dropped,
            tx_bytes, tx_packets, tx_errors, tx_dropped

    The *_bits_per_second fields are the throughput since the previous run,
    which is what a dashboard actually wants to plot: they need no derivative
    and they survive a downsampled retention policy, where a derivative taken
    after the fact would be averaged into meaninglessness.

    Everything else is a counter since the network namespace was created, kept
    for totals over a window (`increase()`) and as the raw material the rate is
    derived from. Counters drop back to zero when the pod restarts.

    Rates need a previous sample, so they are absent on the first run after the
    agent starts, after the pod restarted (the counter went backwards), and
    when the gap to the previous sample exceeds --max-gap. Absent, not zero: a
    gap in the data is not the same claim as "no traffic".

podman_pod_network_collector
    Always emitted, even when no pod could be read - an agent that silently
    stops reporting pods looks exactly like a host with no pods otherwise.
    fields: pods, pods_reported, interfaces, rates, duration_ms

Pods that are not running have no network namespace to read and are counted in
`pods` but not in `pods_reported`.

State
-----
Computing a rate means remembering the last sample, so the counters are cached
between runs in --state-file, by default under $XDG_RUNTIME_DIR - a tmpfs the
per-user Telegraf agent already owns, wiped on reboot along with the container
counters it describes. Timestamps are CLOCK_MONOTONIC, so an NTP step cannot
turn into a bogus rate.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from typing import NoReturn

PROGRAM = "podman-pod-network-metrics"

# Column layout of /proc/<pid>/net/dev, after the "iface:" prefix.
_RECEIVE_COLUMNS = ("rx_bytes", "rx_packets", "rx_errors", "rx_dropped")
_TRANSMIT_COLUMNS = ("tx_bytes", "tx_packets", "tx_errors", "tx_dropped")
_TRANSMIT_OFFSET = 8

# Counters the rate is computed from, and the field each one turns into.
_RATE_FIELDS = {"rx_bytes": "rx_bits_per_second", "tx_bytes": "tx_bits_per_second"}

# Bumped when the cache layout changes, so an old file is discarded instead of
# misread.
_STATE_VERSION = 1

# A rate averaged over a long outage describes neither end of it. 15 minutes
# tolerates a few missed runs at the default 60s interval and rejects the
# "agent was down all night" case.
_DEFAULT_MAX_GAP_SECONDS = 900.0

_TAG_ESCAPES = str.maketrans({",": r"\,", "=": r"\=", " ": r"\ "})


# ── Podman access ─────────────────────────────────────────────────────────────


def _podman(binary: str, *args: str) -> str:
    cmd = [binary, *args]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        _die(f"{' '.join(cmd)} failed ({proc.returncode}): {proc.stderr.strip()}")
    return proc.stdout


def _pods(binary: str) -> list[dict]:
    """`podman pod ps` already carries the infra id and per-container status."""
    raw = _podman(binary, "pod", "ps", "--format", "json").strip()
    if not raw:
        return []
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        _die(f"podman pod ps returned invalid JSON: {exc}")
    return data or []


def _netns_container(pod: dict) -> str | None:
    """Id of a running container whose namespace stands in for the pod's.

    Normally the infra container, which outlives the workload containers. A
    pod created with --infra=false has none, and then any running container of
    the pod carries the same namespace.
    """
    containers = pod.get("Containers") or []
    running = {
        c.get("Id"): c
        for c in containers
        if str(c.get("Status", "")).lower() == "running"
    }
    infra_id = pod.get("InfraId")
    if infra_id in running:
        return infra_id
    return next(iter(running), None)


def _pids(binary: str, container_ids: list[str]) -> dict[str, int]:
    """Map container id → main pid, in a single inspect call."""
    if not container_ids:
        return {}
    out = _podman(
        binary, "container", "inspect", "--format", "{{.Id}} {{.State.Pid}}", *container_ids
    )
    pids: dict[str, int] = {}
    for line in out.splitlines():
        container_id, _, pid = line.partition(" ")
        try:
            parsed = int(pid)
        except ValueError:
            continue
        if parsed > 0:  # 0 means the container is not running (any more)
            pids[container_id] = parsed
    return pids


# ── Namespace counters ────────────────────────────────────────────────────────


def _read_net_dev(pid: int) -> dict[str, dict[str, int]] | None:
    """Per-interface counters from a process' network namespace.

    None when the process is gone - a pod that restarted between listing and
    reading is not an error, the next run picks it up again.
    """
    try:
        with open(f"/proc/{pid}/net/dev", encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (FileNotFoundError, ProcessLookupError, PermissionError):
        return None

    interfaces: dict[str, dict[str, int]] = {}
    for line in lines[2:]:  # two header lines
        name, sep, rest = line.partition(":")
        if not sep:
            continue
        name = name.strip()
        if not name or name == "lo":
            continue
        columns = rest.split()
        if len(columns) < _TRANSMIT_OFFSET + len(_TRANSMIT_COLUMNS):
            continue
        try:
            values = [int(c) for c in columns]
        except ValueError:
            continue
        fields = {
            field: values[index] for index, field in enumerate(_RECEIVE_COLUMNS)
        }
        fields.update(
            {
                field: values[_TRANSMIT_OFFSET + index]
                for index, field in enumerate(_TRANSMIT_COLUMNS)
            }
        )
        interfaces[name] = fields
    return interfaces


# ── Rate state ────────────────────────────────────────────────────────────────


def _default_state_path() -> str:
    """Per-user cache location, preferring the tmpfs wiped on reboot."""
    base = (
        os.environ.get("XDG_RUNTIME_DIR")
        or os.environ.get("XDG_CACHE_HOME")
        or os.path.expanduser("~/.cache")
    )
    return os.path.join(base, f"{PROGRAM}.json")


def _load_state(path: str) -> dict[str, dict]:
    """Previous samples keyed by series, or empty when there is nothing usable.

    A missing, unreadable or malformed cache is not an error: it costs exactly
    one interval of rates, and refusing to run would cost the counters too.
    """
    try:
        with open(path, encoding="utf-8") as handle:
            state = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return {}
    if not isinstance(state, dict) or state.get("version") != _STATE_VERSION:
        return {}
    series = state.get("series")
    return series if isinstance(series, dict) else {}


def _save_state(path: str, series: dict[str, dict]) -> None:
    """Write the cache atomically - a half-written file would be discarded."""
    payload = json.dumps({"version": _STATE_VERSION, "series": series})
    directory = os.path.dirname(path) or "."
    try:
        os.makedirs(directory, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(dir=directory, prefix=f".{PROGRAM}.")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(payload)
            os.replace(tmp_path, path)
        except OSError:
            os.unlink(tmp_path)
            raise
    except OSError as exc:
        # The counters in this run are still worth emitting; only the next
        # run's rates are lost, and that shows up as a gap rather than a lie.
        sys.stderr.write(f"{PROGRAM}: cannot write state file {path}: {exc}\n")


def _rates(
    previous: dict | None, current: dict[str, int], now: float, max_gap: float
) -> dict[str, float]:
    """Throughput in bits/s since the previous sample, {} when not derivable."""
    if not previous:
        return {}
    then = previous.get("t")
    if not isinstance(then, (int, float)):
        return {}
    elapsed = now - then
    # then > now means CLOCK_MONOTONIC restarted, i.e. the host rebooted and
    # the cache outlived the counters it describes.
    if elapsed <= 0 or elapsed > max_gap:
        return {}

    rates: dict[str, float] = {}
    for counter, field in _RATE_FIELDS.items():
        before = previous.get(counter)
        after = current.get(counter)
        if not isinstance(before, int) or not isinstance(after, int):
            return {}
        # Backwards means the namespace was recreated: the pod restarted and
        # this sample covers an unknown fraction of the interval.
        if after < before:
            return {}
        rates[field] = round((after - before) * 8 / elapsed, 3)
    rates["interval_seconds"] = round(elapsed, 3)
    return rates


# ── Line protocol ─────────────────────────────────────────────────────────────


def _escape_key(value: object) -> str:
    return str(value).translate(_TAG_ESCAPES)


def _format_field(value: object) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return f"{value}i"
    if isinstance(value, float):
        return repr(value)
    escaped = str(value).replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def _line(measurement: str, tags: dict, fields: dict) -> str | None:
    """Build one line protocol record; None when every field is absent."""
    fields = {k: v for k, v in fields.items() if v is not None}
    if not fields:
        return None
    tag_part = "".join(
        f",{_escape_key(k)}={_escape_key(v)}"
        for k, v in tags.items()
        if v not in (None, "")
    )
    field_part = ",".join(f"{_escape_key(k)}={_format_field(v)}" for k, v in fields.items())
    return f"{_escape_key(measurement)}{tag_part} {field_part}"


# ── Collection ────────────────────────────────────────────────────────────────


def _collect(binary: str, state_path: str, max_gap: float) -> list[str]:
    started = time.monotonic()
    previous = _load_state(state_path)
    pods = _pods(binary)

    # One inspect call for every pod's namespace container, not one per pod.
    netns_containers = {}
    for pod in pods:
        container_id = _netns_container(pod)
        if container_id:
            netns_containers[pod.get("Id")] = container_id
    pids = _pids(binary, sorted(set(netns_containers.values())))

    lines: list[str | None] = []
    current: dict[str, dict] = {}
    pods_reported = 0
    interface_count = 0
    rate_count = 0

    for pod in sorted(pods, key=lambda p: str(p.get("Name", ""))):
        pod_id = pod.get("Id")
        pid = pids.get(netns_containers.get(pod_id, ""))
        if pid is None:
            continue
        interfaces = _read_net_dev(pid)
        if not interfaces:
            continue

        pods_reported += 1
        for name in sorted(interfaces):
            interface_count += 1
            counters = interfaces[name]

            # Keyed by pod id, not pod name: a pod recreated under the same
            # name is a new namespace whose counters restart from zero.
            key = f"{pod_id}/{name}"
            now = time.monotonic()
            rates = _rates(previous.get(key), counters, now, max_gap)
            rate_count += 1 if rates else 0
            current[key] = {"t": now, **{c: counters[c] for c in _RATE_FIELDS}}

            lines.append(
                _line(
                    "podman_pod_network",
                    {
                        "pod": pod.get("Name"),
                        # Full ids; `podman pod stats` reports the short form.
                        "pod_id": pod_id,
                        "interface": name,
                    },
                    {**rates, **counters},
                )
            )

    _save_state(state_path, current)

    lines.append(
        _line(
            "podman_pod_network_collector",
            {},
            {
                "pods": len(pods),
                "pods_reported": pods_reported,
                "interfaces": interface_count,
                "rates": rate_count,
                "duration_ms": round((time.monotonic() - started) * 1000, 3),
            },
        )
    )

    return [line for line in lines if line]


# ── Entry point ───────────────────────────────────────────────────────────────


def _die(message: str) -> NoReturn:
    sys.stderr.write(f"{PROGRAM}: {message}\n")
    sys.exit(1)


def main() -> None:
    parser = argparse.ArgumentParser(
        prog=PROGRAM,
        description="Emit per-pod network throughput and counters as InfluxDB line protocol.",
    )
    parser.add_argument(
        "--podman",
        default="/usr/bin/podman",
        metavar="PATH",
        help="podman binary to query (default: %(default)s)",
    )
    parser.add_argument(
        "--state-file",
        default=None,
        metavar="PATH",
        help="where the previous sample is cached, which is what makes the "
             "bits/s fields possible (default: $XDG_RUNTIME_DIR/%(prog)s.json)",
    )
    parser.add_argument(
        "--max-gap",
        type=float,
        default=_DEFAULT_MAX_GAP_SECONDS,
        metavar="SECONDS",
        help="skip the rate when the previous sample is older than this, "
             "rather than averaging an outage (default: %(default)s)",
    )
    args = parser.parse_args()

    state_path = args.state_file or _default_state_path()
    print("\n".join(_collect(args.podman, state_path, args.max_gap)))


if __name__ == "__main__":
    main()
