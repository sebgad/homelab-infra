#!/usr/bin/env python3
"""
Emit ZFS snapshot metrics in InfluxDB line protocol for Telegraf's exec input.

Every filesystem and volume on the host is reported, including the ones that
have no snapshot at all - those show up with snapshot_count=0i, which is what
makes "this dataset stopped being snapshotted" alertable.

Measurements
------------
zfs_dataset_snapshots
    tags:   pool, dataset, dataset_type
    fields: snapshot_count, latest_creation, latest_age_seconds,
            latest_snapshot, oldest_creation, oldest_age_seconds,
            snapshot_used_bytes, written_since_latest_snapshot_bytes,
            used_bytes, referenced_bytes, available_bytes

zfs_snapshot_group
    One series per (dataset, prefix). zfs-autobackup names its snapshots
    "<backup-name>-<YYYYMMDDHHMMSS>" (see playbooks/nfs_servers/setup-storage.yml),
    so the prefix identifies the job that created them and lets a dataset
    covered by several jobs be watched per job.

    Only snapshot-*creating* jobs appear here. The offsite jobs run with
    --no-snapshot and re-send the existing snapshots under their original
    names, so they have no prefix of their own - their progress is reported
    by zfs-backup-job-metrics.py instead.
    tags:   pool, dataset, prefix
    fields: snapshot_count, latest_creation, latest_age_seconds,
            latest_snapshot, snapshot_used_bytes

zfs_snapshot_collector
    Always emitted, even when nothing else is - a run that produces no
    zfs_dataset_snapshots series is a broken filter, not a healthy host.
    fields: datasets, snapshots, duration_ms

Ages are computed against the host clock, so a dataset is "stale" as soon as
latest_age_seconds exceeds the interval of its backup timer.

This collector reports what the backups left behind. Whether the jobs
themselves succeeded is zfs-backup-job-metrics.py next to this file.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import time
from typing import NoReturn

PROGRAM = "zfs-snapshot-metrics"

# Looked up in this order when `zfs` is not on PATH (sudo's secure_path does
# contain /usr/sbin on Debian, but the unit may be started from anywhere).
_ZFS_CANDIDATES = ("/usr/sbin/zfs", "/sbin/zfs", "/usr/local/sbin/zfs")

# Pulled in a single `zfs list` call each - one fork per invocation, not one
# per dataset.
_DATASET_PROPS = (
    "name",
    "type",
    "used",
    "available",
    "referenced",
    "usedbysnapshots",
    "written",
)
_SNAPSHOT_PROPS = ("name", "creation", "used")

# Strip a trailing timestamp off a snapshot name to get the job that made it:
#   backup-kubernetes-20260731010000      -> backup-kubernetes  (zfs-autobackup)
#   autosnap_2026-07-31_01:00:00_daily    -> autosnap           (sanoid et al.)
_PREFIX_PATTERNS = (
    re.compile(r"^(?P<prefix>.+?)[-_]\d{8,14}$"),
    re.compile(r"^(?P<prefix>.+?)[-_]\d{4}-\d{2}-\d{2}(?:[-_T].*)?$"),
)

_TAG_ESCAPES = str.maketrans({",": r"\,", "=": r"\=", " ": r"\ "})


# ── ZFS access ────────────────────────────────────────────────────────────────


def _zfs_binary() -> str:
    found = shutil.which("zfs")
    if found:
        return found
    for candidate in _ZFS_CANDIDATES:
        if os.access(candidate, os.X_OK):
            return candidate
    _die("no zfs binary found on PATH")


def _zfs_list(zfs: str, types: str, props: tuple[str, ...]) -> list[list[str]]:
    """Run `zfs list` and return its tab-separated rows already split."""
    cmd = [zfs, "list", "-H", "-p", "-t", types, "-o", ",".join(props)]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        _die(f"{' '.join(cmd)} failed ({proc.returncode}): {proc.stderr.strip()}")
    rows = []
    for line in proc.stdout.splitlines():
        if not line:
            continue
        fields = line.split("\t")
        # Pad short rows so callers can index by position unconditionally.
        fields += ["-"] * (len(props) - len(fields))
        rows.append(fields)
    return rows


def _num(raw: str) -> int | None:
    """ZFS prints '-' for properties that do not apply to a dataset."""
    try:
        return int(raw)
    except (TypeError, ValueError):
        return None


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


# ── Collection ────────────────────────────────────────────────────────────────


def _snapshot_prefix(short_name: str) -> str:
    for pattern in _PREFIX_PATTERNS:
        match = pattern.match(short_name)
        if match:
            return match.group("prefix")
    return short_name


def _selected(name: str, includes: list[re.Pattern], excludes: list[re.Pattern]) -> bool:
    if includes and not any(p.search(name) for p in includes):
        return False
    return not any(p.search(name) for p in excludes)


def _collect(zfs: str, includes: list, excludes: list, with_groups: bool) -> list[str]:
    now = int(time.time())
    started = time.monotonic()

    datasets: dict[str, dict] = {}
    for name, dtype, used, available, referenced, usedbysnap, written in _zfs_list(
        zfs, "filesystem,volume", _DATASET_PROPS
    ):
        if not _selected(name, includes, excludes):
            continue
        datasets[name] = {
            "type": dtype,
            "used": _num(used),
            "available": _num(available),
            "referenced": _num(referenced),
            "usedbysnapshots": _num(usedbysnap),
            "written": _num(written),
            "count": 0,
            "latest": None,      # (creation, short name)
            "oldest": None,      # creation
            "snapshot_used": 0,
        }

    groups: dict[tuple[str, str], dict] = {}
    total_snapshots = 0

    for full_name, creation_raw, used_raw in _zfs_list(zfs, "snapshot", _SNAPSHOT_PROPS):
        dataset, _, short_name = full_name.partition("@")
        entry = datasets.get(dataset)
        if entry is None:
            continue  # filtered out, or a dataset that vanished mid-run
        creation = _num(creation_raw)
        if creation is None:
            continue
        snapshot_used = _num(used_raw) or 0
        total_snapshots += 1

        entry["count"] += 1
        entry["snapshot_used"] += snapshot_used
        if entry["latest"] is None or creation > entry["latest"][0]:
            entry["latest"] = (creation, short_name)
        if entry["oldest"] is None or creation < entry["oldest"]:
            entry["oldest"] = creation

        if with_groups:
            key = (dataset, _snapshot_prefix(short_name))
            group = groups.setdefault(
                key, {"count": 0, "latest": None, "snapshot_used": 0}
            )
            group["count"] += 1
            group["snapshot_used"] += snapshot_used
            if group["latest"] is None or creation > group["latest"][0]:
                group["latest"] = (creation, short_name)

    # _line() returns None for an all-empty field set; filtered out on return.
    lines: list[str | None] = []

    for name in sorted(datasets):
        entry = datasets[name]
        latest = entry["latest"]
        oldest = entry["oldest"]
        lines.append(
            _line(
                "zfs_dataset_snapshots",
                {
                    "pool": name.split("/", 1)[0],
                    "dataset": name,
                    "dataset_type": entry["type"],
                },
                {
                    "snapshot_count": entry["count"],
                    "latest_creation": latest[0] if latest else None,
                    "latest_age_seconds": now - latest[0] if latest else None,
                    "latest_snapshot": latest[1] if latest else None,
                    "oldest_creation": oldest,
                    "oldest_age_seconds": now - oldest if oldest else None,
                    "snapshot_used_bytes": entry["snapshot_used"],
                    "written_since_latest_snapshot_bytes": entry["written"],
                    "used_bytes": entry["used"],
                    "referenced_bytes": entry["referenced"],
                    "available_bytes": entry["available"],
                },
            )
        )

    for (dataset, prefix) in sorted(groups):
        group = groups[(dataset, prefix)]
        latest = group["latest"]
        lines.append(
            _line(
                "zfs_snapshot_group",
                {
                    "pool": dataset.split("/", 1)[0],
                    "dataset": dataset,
                    "prefix": prefix,
                },
                {
                    "snapshot_count": group["count"],
                    "latest_creation": latest[0] if latest else None,
                    "latest_age_seconds": now - latest[0] if latest else None,
                    "latest_snapshot": latest[1] if latest else None,
                    "snapshot_used_bytes": group["snapshot_used"],
                },
            )
        )

    lines.append(
        _line(
            "zfs_snapshot_collector",
            {},
            {
                "datasets": len(datasets),
                "snapshots": total_snapshots,
                "duration_ms": round((time.monotonic() - started) * 1000, 3),
            },
        )
    )

    return [line for line in lines if line]


# ── Entry point ───────────────────────────────────────────────────────────────


def _die(message: str) -> NoReturn:
    sys.stderr.write(f"{PROGRAM}: {message}\n")
    sys.exit(1)


def _compile(patterns: list[str]) -> list[re.Pattern]:
    compiled = []
    for pattern in patterns:
        try:
            compiled.append(re.compile(pattern))
        except re.error as exc:
            _die(f"invalid regex {pattern!r}: {exc}")
    return compiled


def main() -> None:
    parser = argparse.ArgumentParser(
        prog=PROGRAM,
        description="Emit ZFS snapshot metrics as InfluxDB line protocol.",
    )
    parser.add_argument(
        "--include",
        action="append",
        default=[],
        metavar="REGEX",
        help="only report datasets matching REGEX (repeatable; default: all)",
    )
    parser.add_argument(
        "--exclude",
        action="append",
        default=[],
        metavar="REGEX",
        help="skip datasets matching REGEX (repeatable, wins over --include)",
    )
    parser.add_argument(
        "--no-groups",
        action="store_true",
        help="skip the per-prefix zfs_snapshot_group series",
    )
    args = parser.parse_args()

    lines = _collect(
        _zfs_binary(),
        _compile(args.include),
        _compile(args.exclude),
        not args.no_groups,
    )
    print("\n".join(lines))


if __name__ == "__main__":
    main()
