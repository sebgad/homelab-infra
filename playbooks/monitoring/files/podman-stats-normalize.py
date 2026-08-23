#!/usr/bin/env python3
"""
Normalize Podman pod stats JSON for Telegraf ingestion.

Transformations applied to every string value in each JSON object:
  - "1.23%"              → 1.23          (float, unit stripped)
  - "123.4MiB"           → 129.4         (float, converted to MB)
  - "1.5GiB"             → 1610.61       (float, GiB → MB)
  - "300MB"              → 300.0         (float, unit stripped)
  - "1.2kB / 3.4MB"      → two fields:  _rx_MB / _tx_MB
  - "123MiB / 1.5GiB"    → two fields:  _used_MB / _limit_MB
  - "0B / 0B"            → two fields:  _read_MB / _write_MB

Composite field naming uses well-known field names; all others fall back to
_a_MB / _b_MB.
"""

import json
import re
import sys

# Conversion factors: unit → MB
_TO_MB: dict[str, float] = {
    "B":   1 / 1_000_000,
    "kB":  1_000 / 1_000_000,
    "KB":  1_000 / 1_000_000,
    "KiB": 1_024 / 1_000_000,
    "MB":  1.0,
    "MiB": 1_048_576 / 1_000_000,
    "GB":  1_000.0,
    "GiB": 1_073_741_824 / 1_000_000,
    "TB":  1_000_000.0,
    "TiB": 1_099_511_627_776 / 1_000_000,
}

# Suffixes for composite (slash-separated) fields
_COMPOSITE_SUFFIXES: dict[str, tuple[str, str]] = {
    "MemUsage": ("_used_MB", "_limit_MB"),
    "NetIO":    ("_rx_MB",   "_tx_MB"),
    "BlockIO":  ("_read_MB", "_write_MB"),
}
_COMPOSITE_FALLBACK = ("_a_MB", "_b_MB")

_VALUE_UNIT_RE = re.compile(r"^([0-9]*\.?[0-9]+)\s*([A-Za-z]+)?$")
_PERCENT_RE    = re.compile(r"^([0-9]*\.?[0-9]+)%$")


def _to_mb(value: float, unit: str) -> float:
    factor = _TO_MB.get(unit, 1.0)
    return round(value * factor, 6)


def _parse_size(s: str) -> float | None:
    """Parse '1.23MiB', '300MB', '0B', … → float in MB, or None."""
    m = _VALUE_UNIT_RE.match(s.strip())
    if not m:
        return None
    value = float(m.group(1))
    unit  = m.group(2) or "MB"
    if unit not in _TO_MB:
        return None
    return _to_mb(value, unit)


def _process_entry(entry: dict) -> dict:
    result: dict = {}
    for key, raw in entry.items():
        if not isinstance(raw, str):
            result[key] = raw
            continue

        # Percentage
        m = _PERCENT_RE.match(raw.strip())
        if m:
            result[key] = float(m.group(1))
            continue

        # Composite: "val unit / val unit"
        if " / " in raw:
            parts = raw.split(" / ", 1)
            left  = _parse_size(parts[0])
            right = _parse_size(parts[1])
            suf_a, suf_b = _COMPOSITE_SUFFIXES.get(key, _COMPOSITE_FALLBACK)
            result[key + suf_a] = left  if left  is not None else parts[0]
            result[key + suf_b] = right if right is not None else parts[1]
            continue

        # Single size value
        parsed = _parse_size(raw)
        if parsed is not None:
            result[key] = parsed
            continue

        # Pass through unchanged
        result[key] = raw

    return result


def main() -> None:
    try:
        data = json.load(sys.stdin)
    except json.JSONDecodeError as exc:
        sys.stderr.write(f"podman-stats-normalize: invalid JSON: {exc}\n")
        sys.exit(1)

    result: object
    if isinstance(data, list):
        result = [_process_entry(e) for e in data]
    elif isinstance(data, dict):
        result = _process_entry(data)
    else:
        result = data

    print(json.dumps(result))


if __name__ == "__main__":
    main()
