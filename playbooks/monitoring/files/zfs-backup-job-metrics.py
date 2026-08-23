#!/usr/bin/env python3
"""
Emit zfs-autobackup *job outcome* metrics in InfluxDB line protocol.

zfs-snapshot-metrics.py next to this file answers "does this dataset have a
recent snapshot". This collector answers the three questions it cannot:

  * did the backup job actually succeed, or was it skipped / did it fail,
  * is the timer still firing at all,
  * did the offsite copy arrive on a host that is not in the Ansible inventory
    and is only reachable while the backup's WireGuard tunnel is up.

Sources
-------
<status-dir>/<job>.status
    key=value, written after every job by /root/zfs-autobackup.sh and
    /root/zfs-offsite-autobackup.sh (playbooks/nfs_servers/setup-storage.yml):
    job, kind, target, start, end, duration, exit, result.

<status-dir>/offsite-remote.tsv
    State of the offsite target captured over SSH at the end of the offsite
    run - the only view the monitoring gets of that host. A '# captured=...'
    header line, then one row per dataset:
    name, snapshot count, newest snapshot's creation, its short name.

<status-dir>/offsite-probe.status
    Outcome of that capture, written whether it succeeded or not, so a failing
    probe is distinguishable from an offsite run that never started.

systemctl show
    Unit result and timer schedule. A timer that stopped firing changes no
    status file at all, so this is the only place that failure shows up.

Measurements
------------
zfs_backup_job
    tags:   job, kind, target
    fields: result, exit_code, success, duration_seconds, last_start,
            last_end, age_seconds

zfs_backup_unit
    tags:   unit, unit_type
    fields: active_state, sub_state, result, success, exit_code, last_start,
            last_finish, age_seconds, next_elapse, seconds_until_next,
            restarts

zfs_backup_remote
    tags:   host, dataset
    fields: snapshot_count, latest_creation, latest_age_seconds,
            latest_snapshot, capture_age_seconds

zfs_backup_remote_probe
    tags:   host, target
    fields: ok, last_probe, probe_age_seconds, capture_age_seconds, datasets

zfs_backup_job_collector
    Always emitted - a run that produces no zfs_backup_job series means the
    status directory is empty or unreadable, not that the backups are fine.
    fields: jobs, units, remote_datasets, duration_ms

Ages are computed against the host clock at collection time, so `age_seconds`
exceeding a job's timer interval means the job stopped completing - which is
the condition to alert on, together with success == 0.

The line-protocol helpers are duplicated from zfs-snapshot-metrics.py on
purpose: both are deployed as standalone scripts to /usr/local/bin, and a
shared module would mean packaging for the sake of forty lines.
"""

import argparse
import os
import subprocess
import sys
import time
from typing import NoReturn

PROGRAM = "zfs-backup-job-metrics"

DEFAULT_STATUS_DIR = "/var/lib/zfs-backup-status"
DEFAULT_UNITS = (
    "zfs-autobackup.service",
    "zfs-autobackup.timer",
    "zfs-offsite-autobackup.service",
    "zfs-offsite-autobackup.timer",
)

REMOTE_STATE_FILE = "offsite-remote.tsv"
PROBE_STATUS_FILE = "offsite-probe.status"

_SERVICE_PROPS = (
    "ActiveState",
    "SubState",
    "Result",
    "ExecMainStatus",
    "ExecMainStartTimestamp",
    "ExecMainExitTimestamp",
    "NRestarts",
)
_TIMER_PROPS = (
    "ActiveState",
    "Result",
    "LastTriggerUSec",
    "NextElapseUSecRealtime",
)

_SYSTEMCTL_CANDIDATES = ("/usr/bin/systemctl", "/bin/systemctl")

_TAG_ESCAPES = str.maketrans({",": r"\,", "=": r"\=", " ": r"\ "})


# ── Line protocol ─────────────────────────────────────────────────────────────


def _escape_key(value: str) -> str:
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


# ── Parsing helpers ───────────────────────────────────────────────────────────


def _int(raw: str | None) -> int | None:
    try:
        return int(str(raw).strip())
    except (TypeError, ValueError):
        return None


def _timestamp(raw: str | None) -> int | None:
    """
    Read a systemd timestamp property as epoch seconds.

    `systemctl --timestamp=unix` prints '@1754000000'; older versions render
    some of these properties as raw microseconds. 'n/a' and 0 mean "never".
    """
    if raw is None:
        return None
    raw = raw.strip()
    if not raw or raw in ("n/a", "-", "0"):
        return None
    if raw.startswith("@"):
        raw = raw[1:]
    value = _int(raw)
    if not value:
        return None
    # Microseconds if the number is far larger than any plausible epoch second.
    if value > 10_000_000_000:
        value //= 1_000_000
    return value


def _read_keyvalues(path: str) -> dict[str, str]:
    """Read a `key=value` file; missing file yields an empty mapping."""
    values: dict[str, str] = {}
    try:
        with open(path, encoding="utf-8") as handle:
            for raw_line in handle:
                key, sep, value = raw_line.partition("=")
                if sep:
                    values[key.strip()] = value.strip()
    except FileNotFoundError:
        return {}
    except OSError as exc:
        _warn(f"cannot read {path}: {exc}")
        return {}
    return values


# ── Backup jobs ───────────────────────────────────────────────────────────────


def _collect_jobs(status_dir: str, now: int) -> tuple[list[str | None], int]:
    try:
        entries = sorted(
            name for name in os.listdir(status_dir)
            if name.endswith(".status") and name != PROBE_STATUS_FILE
        )
    except OSError as exc:
        _warn(f"cannot list {status_dir}: {exc}")
        return [], 0

    lines: list[str | None] = []
    for entry in entries:
        status = _read_keyvalues(os.path.join(status_dir, entry))
        if not status:
            continue

        job = status.get("job") or entry[: -len(".status")]
        result = status.get("result") or "unknown"
        end = _int(status.get("end"))

        lines.append(
            _line(
                "zfs_backup_job",
                {
                    "job": job,
                    "kind": status.get("kind"),
                    "target": status.get("target"),
                },
                {
                    "result": result,
                    # 'locked' is a skipped run, not a completed backup - it
                    # must not read as success anywhere.
                    "success": 1 if result == "success" else 0,
                    "exit_code": _int(status.get("exit")),
                    "duration_seconds": _int(status.get("duration")),
                    "last_start": _int(status.get("start")),
                    "last_end": end,
                    "age_seconds": now - end if end else None,
                },
            )
        )
    return lines, len(entries)


# ── systemd units ─────────────────────────────────────────────────────────────


def _systemctl_binary() -> str | None:
    for candidate in _SYSTEMCTL_CANDIDATES:
        if os.access(candidate, os.X_OK):
            return candidate
    return None


def _unit_properties(systemctl: str, unit: str, props: tuple[str, ...]) -> dict[str, str]:
    cmd = [systemctl, "show", "--timestamp=unix", "--property", ",".join(props), unit]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        _warn(f"{' '.join(cmd)} failed ({proc.returncode}): {proc.stderr.strip()}")
        return {}
    values: dict[str, str] = {}
    for raw_line in proc.stdout.splitlines():
        key, sep, value = raw_line.partition("=")
        if sep:
            values[key] = value
    return values


def _collect_units(units: list[str], now: int) -> list[str | None]:
    systemctl = _systemctl_binary()
    if systemctl is None:
        _warn("no systemctl binary found, skipping unit metrics")
        return []

    lines: list[str | None] = []
    for unit in units:
        is_timer = unit.endswith(".timer")
        props = _unit_properties(systemctl, unit, _TIMER_PROPS if is_timer else _SERVICE_PROPS)
        if not props:
            continue

        result = props.get("Result") or "unknown"
        active_state = props.get("ActiveState")

        if is_timer:
            last = _timestamp(props.get("LastTriggerUSec"))
            next_elapse = _timestamp(props.get("NextElapseUSecRealtime"))
            fields = {
                "active_state": active_state,
                "result": result,
                # A timer is healthy while it is loaded and waiting; anything
                # else means it will not fire again.
                "success": 1 if active_state in ("active", "waiting") else 0,
                "last_finish": last,
                "age_seconds": now - last if last else None,
                "next_elapse": next_elapse,
                "seconds_until_next": next_elapse - now if next_elapse else None,
            }
        else:
            start = _timestamp(props.get("ExecMainStartTimestamp"))
            finish = _timestamp(props.get("ExecMainExitTimestamp"))
            exit_code = _int(props.get("ExecMainStatus"))
            fields = {
                "active_state": active_state,
                "sub_state": props.get("SubState"),
                "result": result,
                "success": 1 if result == "success" else 0,
                "exit_code": exit_code,
                "last_start": start,
                "last_finish": finish,
                "age_seconds": now - finish if finish else None,
                "restarts": _int(props.get("NRestarts")),
            }

        lines.append(
            _line(
                "zfs_backup_unit",
                {"unit": unit, "unit_type": "timer" if is_timer else "service"},
                fields,
            )
        )
    return lines


# ── Offsite target ────────────────────────────────────────────────────────────


def _collect_remote(status_dir: str, now: int) -> tuple[list[str | None], int]:
    state_path = os.path.join(status_dir, REMOTE_STATE_FILE)
    probe = _read_keyvalues(os.path.join(status_dir, PROBE_STATUS_FILE))

    captured: int | None = None
    host = probe.get("host")
    target = probe.get("target")
    lines: list[str | None] = []
    datasets = 0

    try:
        with open(state_path, encoding="utf-8") as handle:
            rows = handle.read().splitlines()
    except FileNotFoundError:
        rows = []
    except OSError as exc:
        _warn(f"cannot read {state_path}: {exc}")
        rows = []

    for row in rows:
        if row.startswith("#"):
            # "# captured=<epoch> host=<host> target=<dataset>"
            for token in row.lstrip("#").split():
                key, sep, value = token.partition("=")
                if not sep:
                    continue
                if key == "captured":
                    captured = _int(value)
                elif key == "host":
                    host = host or value
                elif key == "target":
                    target = target or value
            continue

        fields_raw = row.split("\t")
        if len(fields_raw) < 2:
            continue
        dataset = fields_raw[0]
        count = _int(fields_raw[1]) or 0
        creation = _int(fields_raw[2]) if len(fields_raw) > 2 else None
        snapshot = fields_raw[3] if len(fields_raw) > 3 else None
        datasets += 1

        lines.append(
            _line(
                "zfs_backup_remote",
                {"host": host, "dataset": dataset},
                {
                    "snapshot_count": count,
                    "latest_creation": creation,
                    "latest_age_seconds": now - creation if creation else None,
                    "latest_snapshot": snapshot or None,
                    # How stale this whole picture is: the offsite host is only
                    # visible during the nightly window, so every row is at
                    # least a few hours old by construction.
                    "capture_age_seconds": now - captured if captured else None,
                },
            )
        )

    last_probe = _int(probe.get("at"))
    lines.append(
        _line(
            "zfs_backup_remote_probe",
            {"host": host, "target": target},
            {
                "ok": 1 if probe.get("result") == "ok" else 0,
                "last_probe": last_probe,
                "probe_age_seconds": now - last_probe if last_probe else None,
                "capture_age_seconds": now - captured if captured else None,
                "datasets": datasets,
            },
        )
    )
    return lines, datasets


# ── Entry point ───────────────────────────────────────────────────────────────


def _warn(message: str) -> None:
    sys.stderr.write(f"{PROGRAM}: {message}\n")


def _die(message: str) -> NoReturn:
    _warn(message)
    sys.exit(1)


def main() -> None:
    parser = argparse.ArgumentParser(
        prog=PROGRAM,
        description="Emit zfs-autobackup job outcome metrics as InfluxDB line protocol.",
    )
    parser.add_argument(
        "--status-dir",
        default=DEFAULT_STATUS_DIR,
        metavar="DIR",
        help=f"directory holding the job status files (default: {DEFAULT_STATUS_DIR})",
    )
    parser.add_argument(
        "--unit",
        action="append",
        default=[],
        metavar="UNIT",
        help="systemd unit to report (repeatable; default: the four backup units)",
    )
    parser.add_argument(
        "--no-remote",
        action="store_true",
        help="skip the offsite target series",
    )
    args = parser.parse_args()

    started = time.monotonic()
    now = int(time.time())

    if not os.path.isdir(args.status_dir):
        _die(f"status directory {args.status_dir} does not exist")

    job_lines, jobs = _collect_jobs(args.status_dir, now)
    units = args.unit or list(DEFAULT_UNITS)
    unit_lines = _collect_units(units, now)

    remote_lines: list[str | None] = []
    remote_datasets = 0
    if not args.no_remote:
        remote_lines, remote_datasets = _collect_remote(args.status_dir, now)

    lines = job_lines + unit_lines + remote_lines
    lines.append(
        _line(
            "zfs_backup_job_collector",
            {},
            {
                "jobs": jobs,
                "units": len(units),
                "remote_datasets": remote_datasets,
                "duration_ms": round((time.monotonic() - started) * 1000, 3),
            },
        )
    )

    print("\n".join(line for line in lines if line))


if __name__ == "__main__":
    main()
