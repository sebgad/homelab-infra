#!/usr/bin/env python3
"""
Emit per-container health and CPU time in InfluxDB line protocol for Telegraf's
exec input.

A pod only reports `Degraded` while one of its containers is stopped. With
`restartPolicy: always` a crash-looping container spends almost all its time
`running` - podman restarts it at once - and a container that hangs or fails
its healthcheck never stops at all. Either way the pod stays `Running` and the
pod-level service alert never sees it. This collector reports what the pod
status hides: every container's restart counter and healthcheck result.

It also reads the CPU time each container has used, because the CPU column of
`podman pod stats --no-stream` cannot show the load: with a single sample
podman divides by the container's whole lifetime, so the value is an average
since the start that spikes at a restart and then fades. The counter comes from
the container's cgroup, which its rootless owner may read, and `podman ps`
already names the process to find it by - so it costs no further podman call.

Measurements
------------
podman_container_health
    One series per container of a pod. The pod's infra container and the
    `podman kube play` service container (which belongs to no pod) are left
    out - neither runs anything of the service.
    tags:   pod, container
    fields: state       podman's State ("running", "exited", ...)
            health      "healthy", "unhealthy", "starting", or "none" for a
                        container without a healthcheck
            health_ok   0 while the healthcheck says unhealthy or starting,
                        1 otherwise - including no healthcheck at all
            running     1 while State is running, 0 otherwise
            restarts    podman's restart counter. Starts at 0 for every new
                        container, so it drops back when the pod is recreated
                        (kube down/up); take non-negative differences.

podman_container_cpu
    One series per running container, left out like above.
    tags:   pod, container
    fields: usage_seconds   CPU time used since the container started. A
                            counter: its derivative per second is the number
                            of cores in use. Drops back when the container
                            restarts; take non-negative derivatives.

podman_container_health_collector
    Always emitted, even when podman could not be asked - an agent that
    silently stops reporting looks exactly like a host without containers.
    fields: containers, cpu (containers with a CPU reading), ok (1 when podman
            answered), duration_ms
"""

import argparse
import json
import re
import subprocess
import sys
import time

PROGRAM = "podman-container-health-metrics"

# `podman ps` has no health column; the healthcheck result is the suffix of the
# human Status, e.g. "Up 3 minutes (unhealthy)".
_HEALTH_SUFFIX = re.compile(r"\((healthy|unhealthy|starting)\)\s*$")
_HEALTH_NOT_OK = {"unhealthy", "starting"}


def _escape_tag(value: str) -> str:
    return value.replace("\\", "\\\\").replace(",", "\\,").replace("=", "\\=").replace(" ", "\\ ")


def _escape_string_field(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _podman_json(podman: str, *args: str) -> list:
    output = subprocess.check_output([podman, *args, "--format", "json"], stderr=subprocess.DEVNULL)
    return json.loads(output) or []


def _health(status: str) -> str:
    match = _HEALTH_SUFFIX.search(status or "")
    return match.group(1) if match else "none"


def _cpu_seconds(pid: int, container_id: str) -> float | None:
    """CPU time the container has used, or None when it cannot be read.

    The container's cgroup is libpod-<id>.scope. The process itself sits in a
    child of it (crun adds /container), and an exec'd process in a sibling of
    that, so only the scope counts everything.
    """
    if pid <= 0 or not container_id:
        return None
    try:
        with open(f"/proc/{pid}/cgroup", encoding="utf-8") as handle:
            path = next((line[3:].strip() for line in handle if line.startswith("0::")), "")
        head, scope, _ = path.partition(f"libpod-{container_id}.scope")
        if not scope:
            return None
        with open(f"/sys/fs/cgroup{head}{scope}/cpu.stat", encoding="utf-8") as handle:
            for line in handle:
                key, _, value = line.partition(" ")
                if key == "usage_usec":
                    return int(value) / 1_000_000
    except (OSError, ValueError):
        pass  # the container stopped between listing and reading
    return None


def collect(podman: str) -> tuple[list[str], list[str], bool]:
    """Return the health lines, the CPU lines, and whether podman answered."""
    try:
        pods = {pod["Id"]: pod["Name"] for pod in _podman_json(podman, "pod", "ps")}
        containers = _podman_json(podman, "ps", "--all")
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError) as error:
        print(f"{PROGRAM}: podman failed: {error}", file=sys.stderr)
        return [], [], False

    lines = []
    cpu_lines = []
    for container in containers:
        pod_id = container.get("Pod") or ""
        if not pod_id or container.get("IsInfra"):
            continue
        names = container.get("Names") or []
        if not names:
            continue
        pod_name = pods.get(pod_id, pod_id[:12])
        state = str(container.get("State") or "unknown")
        health = _health(str(container.get("Status") or ""))
        fields = {
            "state": _escape_string_field(state),
            "health": _escape_string_field(health),
            "health_ok": f"{0 if health in _HEALTH_NOT_OK else 1}i",
            "running": f"{1 if state == 'running' else 0}i",
            "restarts": f"{int(container.get('Restarts') or 0)}i",
        }
        tags = f"pod={_escape_tag(pod_name)},container={_escape_tag(names[0])}"
        lines.append(
            f"podman_container_health,{tags} " + ",".join(f"{key}={value}" for key, value in fields.items())
        )
        cpu_seconds = _cpu_seconds(int(container.get("Pid") or 0), str(container.get("Id") or ""))
        if cpu_seconds is not None:
            cpu_lines.append(f"podman_container_cpu,{tags} usage_seconds={cpu_seconds:.6f}")
    return lines, cpu_lines, True


def main() -> int:
    parser = argparse.ArgumentParser(prog=PROGRAM, description=__doc__.split("\n\n")[0])
    parser.add_argument("--podman", default="podman", help="podman binary (default: %(default)s)")
    args = parser.parse_args()

    started = time.monotonic()
    lines, cpu_lines, ok = collect(args.podman)
    duration_ms = int((time.monotonic() - started) * 1000)
    summary = (
        f"podman_container_health_collector containers={len(lines)}i,cpu={len(cpu_lines)}i,"
        f"ok={1 if ok else 0}i,duration_ms={duration_ms}i"
    )
    print("\n".join([*lines, *cpu_lines, summary]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
