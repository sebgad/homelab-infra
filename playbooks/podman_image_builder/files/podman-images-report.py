#!/usr/bin/env python3
"""Send the results of one image build run to InfluxDB.

Managed by Ansible - playbooks/podman_image_builder/podman-image-builder.yml.
Run by podman-images-report.service after podman-images-build.service, as the
builder user. See docs/podman-image-builder.md.

Reads the run directory create-podman-images.sh wrote (REPORT_DIR):

    <image>.status        build=ok|failed|skipped, push=..., check=...
    <image>.trivy.json    trivy's JSON report, when the check ran

and writes one point per image to the measurement podman_image_build:

    tags    image, host
    fields  ok                1 if no step failed and, when the check ran,
                              its report was readable; else 0
            build, push, check
                              ok, failed or skipped, as strings
            scan_ok           1 if the trivy report was there and readable
            critical, high, medium, low, unknown
                              vulnerabilities by severity
            critical_fixable, high_fixable
                              of those, the ones with a fixed version
            fixable_ids       the fixable CRITICAL/HIGH IDs, comma-separated
            secrets           secrets trivy found in the image
            digest            the scanned image's digest

A vulnerability counts once per (ID, package, installed version), even when
trivy lists it under several targets. The severity fields are only written
when the scan succeeded, so a failed scan does not show up as zero findings.

The point's timestamp is the status file's mtime, when that image finished.

InfluxDB comes from INFLUXDB_URL, INFLUXDB_ORG, INFLUXDB_BUCKET and
INFLUXDB_TOKEN (podman-images-report.service reads them from an
EnvironmentFile). --dry-run prints the line protocol instead of sending it.
"""

import argparse
import json
import os
import socket
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MEASUREMENT = "podman_image_build"
SEVERITIES = ("CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN")
FIXABLE_SEVERITIES = ("CRITICAL", "HIGH")
STEP_RESULTS = ("ok", "failed", "skipped")
# Enough for a Grafana table cell; the full list is in the JSON report.
MAX_FIXABLE_IDS = 40


def escape_tag(value):
    return value.replace("\\", "\\\\").replace(",", "\\,").replace("=", "\\=").replace(" ", "\\ ")


def field_value(value):
    if isinstance(value, bool):
        raise TypeError("bool field")
    if isinstance(value, int):
        return f"{value}i"
    text = str(value).replace("\\", "\\\\").replace('"', '\\"')
    return f'"{text}"'


def line(tags, fields, timestamp):
    tag_part = ",".join(f"{escape_tag(k)}={escape_tag(v)}" for k, v in sorted(tags.items()))
    field_part = ",".join(f"{escape_tag(k)}={field_value(v)}" for k, v in fields.items())
    return f"{escape_tag(MEASUREMENT)},{tag_part} {field_part} {timestamp}"


def read_status(path):
    steps = {}
    for raw in path.read_text().splitlines():
        key, sep, value = raw.strip().partition("=")
        if sep and key:
            steps[key] = value if value in STEP_RESULTS else "failed"
    return steps


def scan_fields(report_path):
    """Fields from one trivy JSON report, or None if it is missing or unreadable."""
    try:
        report = json.loads(report_path.read_text())
    except (OSError, ValueError) as err:
        print(f"{report_path.name}: {err}", file=sys.stderr)
        return None

    seen = set()
    counts = dict.fromkeys(SEVERITIES, 0)
    fixable = dict.fromkeys(FIXABLE_SEVERITIES, 0)
    fixable_ids = set()
    secrets = 0

    for result in report.get("Results") or []:
        secrets += len(result.get("Secrets") or [])
        for vuln in result.get("Vulnerabilities") or []:
            key = (vuln.get("VulnerabilityID"), vuln.get("PkgName"), vuln.get("InstalledVersion"))
            if key in seen:
                continue
            seen.add(key)
            severity = vuln.get("Severity", "UNKNOWN").upper()
            if severity not in counts:
                severity = "UNKNOWN"
            counts[severity] += 1
            if severity in fixable and vuln.get("FixedVersion"):
                fixable[severity] += 1
                fixable_ids.add(vuln.get("VulnerabilityID") or "?")

    ids = sorted(fixable_ids)
    if len(ids) > MAX_FIXABLE_IDS:
        ids = ids[:MAX_FIXABLE_IDS] + [f"+{len(fixable_ids) - MAX_FIXABLE_IDS} more"]

    digests = (report.get("Metadata") or {}).get("RepoDigests") or []
    fields = {severity.lower(): count for severity, count in counts.items()}
    fields.update({f"{severity.lower()}_fixable": count for severity, count in fixable.items()})
    fields["fixable_ids"] = ",".join(ids)
    fields["secrets"] = secrets
    fields["digest"] = digests[0].rpartition("@")[2] if digests else ""
    return fields


def collect(run_dir, host):
    lines = []
    for status_path in sorted(run_dir.glob("*.status")):
        image = status_path.name[: -len(".status")]
        steps = read_status(status_path)
        scan = None
        if steps.get("check") == "ok":
            scan = scan_fields(run_dir / f"{image}.trivy.json")

        failed = "failed" in steps.values() or (steps.get("check") == "ok" and scan is None)
        fields = {"ok": 0 if failed else 1}
        for step in ("build", "push", "check"):
            fields[step] = steps.get(step, "skipped")
        fields["scan_ok"] = 1 if scan is not None else 0
        if scan is not None:
            fields.update(scan)

        timestamp = int(status_path.stat().st_mtime)
        lines.append(line({"image": image, "host": host}, fields, timestamp))
    return lines


def send(lines):
    env = os.environ
    missing = [k for k in ("INFLUXDB_URL", "INFLUXDB_ORG", "INFLUXDB_BUCKET", "INFLUXDB_TOKEN") if not env.get(k)]
    if missing:
        sys.exit(f"not set: {', '.join(missing)}")

    query = urllib.parse.urlencode({"org": env["INFLUXDB_ORG"], "bucket": env["INFLUXDB_BUCKET"], "precision": "s"})
    request = urllib.request.Request(
        f"{env['INFLUXDB_URL'].rstrip('/')}/api/v2/write?{query}",
        data=("\n".join(lines) + "\n").encode(),
        headers={"Authorization": f"Token {env['INFLUXDB_TOKEN']}", "Content-Type": "text/plain; charset=utf-8"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=30):
            pass
    except urllib.error.HTTPError as err:
        sys.exit(f"InfluxDB refused the write: HTTP {err.code} {err.read().decode(errors='replace')[:500]}")
    except urllib.error.URLError as err:
        sys.exit(f"InfluxDB unreachable: {err.reason}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--run-dir", type=Path, required=True, help="REPORT_DIR of the run to send")
    parser.add_argument("--host", default=socket.gethostname(), help="host tag (default: this host)")
    parser.add_argument("--dry-run", action="store_true", help="print the line protocol, send nothing")
    args = parser.parse_args()

    run_dir = args.run_dir.resolve()
    lines = collect(run_dir, args.host) if run_dir.is_dir() else []
    if not lines:
        # The build did not get as far as any image. Nothing is sent, so the
        # Grafana staleness alert is what reports it.
        sys.exit(f"no <image>.status files in {run_dir}")

    if args.dry_run:
        print("\n".join(lines))
        return
    send(lines)
    print(f"sent {len(lines)} image(s) from {run_dir}")


if __name__ == "__main__":
    main()
