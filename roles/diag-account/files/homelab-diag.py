#!/usr/bin/python3 -I
# Managed by Ansible (roles/diag-account).
"""Read-only look into a server, for the SSH key of the user diag.

sshd starts this as root through sudo, with everything the client sent as one
argument (roles/diag-account/templates/authorized_keys.j2). Whoever holds that
key controls the argument, so it is checked against a fixed list of commands and
never reaches a shell.

Before adding a command: it must not show secrets. The environment and arguments
of containers and units do, and so do URLs in web server logs. See
docs/diagnostics-account.md. Tested by tests/diag.py.
"""
import os
import pwd
import re
import selectors
import signal
import subprocess
import sys
import time
import unicodedata
from collections.abc import Callable
from typing import NamedTuple

HELP = """\
Read-only diagnostics. Commands:
  help                         this list
  services                     the services on this server
  system                       uptime, memory, disks
  mounts                       mounted file systems
  ports                        listening ports
  firewall                     UFW status and rules
  failed                       failed units, of the system and all services
  units [SERVICE]              services and timers
  unit [SERVICE/]UNIT          state of one unit
  journal [SERVICE/]UNIT       its journal
  pods SERVICE                 containers of a service
  images SERVICE               images of a service
  logs SERVICE CONTAINER       log of a container
  zfs                          pools and datasets (nfs-server)
  snapshots DATASET            snapshots of a dataset (nfs-server)
Options of journal and logs: --since 30m|2h|7d (24h), --lines 1-5000 (200)
"""

ENVIRONMENT = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C.UTF-8"}
MAX_OUTPUT = 1024 * 1024
UNIT = r"[A-Za-z0-9][A-Za-z0-9@_.:-]*\.(service|timer|socket|path|mount)"
DATASET = r"[A-Za-z0-9][A-Za-z0-9_./:-]*"
CONTAINER = r"[A-Za-z0-9][A-Za-z0-9_.-]*"
PROPERTIES = ("Id,Description,LoadState,UnitFileState,ActiveState,SubState,Result,NRestarts,"
              "ExecMainStatus,ActiveEnterTimestamp,InactiveEnterTimestamp,"
              "NextElapseUSecRealtime,LastTriggerUSec")
PODMAN = "/usr/bin/podman"
SYSTEMCTL = "/usr/bin/systemctl"
FAILED = ["list-units", "--failed", "--no-pager", "--plain"]
UNITS = ["list-units", "--all", "--type=service,timer", "--no-pager", "--plain"]


# What comes before the path of a URL in a log: a request method, a JSON key (any,
# authentik uses "event") or a host. The first segment of the path stays, the rest is replaced. The possessive
# quantifiers (?+, *+) keep the first segment from being given up again.
LOGIN_IN_URL = re.compile(r"""://[^\s/@"']+@""")
URL_REST = re.compile(r"""
    ( (?: \b(?:GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|CONNECT|COPY|MOVE|MKCOL|LOCK|UNLOCK
             |PROPFIND|PROPPATCH|REPORT|SEARCH)[ ]
        | "[ ]?:[ ]?"
        | ://[^\s/"'<>?\#\\]*+ )
      (?: \\?/[^\s/?\#"'<>\\]*+ )?+ )
    \\?[/?\#][^\s"'<>]*""", re.VERBOSE)

# For every other format: at least nothing that looks like a query string.
QUERY = re.compile(r"""\?[\w.%\[\]-]{1,64}=[^\s"'<>]*""")


class Refused(Exception):
    """The request is not one of the allowed commands."""


class Failed(Exception):
    """The request is fine, but the service did not answer."""


class Service(NamedTuple):
    name: str
    uid: int
    home: str


class Outcome(NamedTuple):
    ok: bool
    output: bytes
    errors: bytes
    cut: bool
    timed_out: bool


def execute(argv: list[str], timeout: float, limit: int, merge: bool = True) -> Outcome:
    """Runs one program and keeps the last `limit` bytes of what it says.

    Services influence how much that is, and this runs as root, outside their
    memory limits. So it is never collected as a whole. Raises OSError if the
    program does not exist.
    """
    process = subprocess.Popen(argv, cwd="/", env=ENVIRONMENT, stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, start_new_session=True,
                               stderr=subprocess.STDOUT if merge else subprocess.PIPE)
    deadline = time.monotonic() + timeout
    kept = {pipe: bytearray() for pipe in (process.stdout, process.stderr) if pipe}
    was_cut = timed_out = False
    with selectors.DefaultSelector() as selector:
        for pipe in kept:
            selector.register(pipe, selectors.EVENT_READ)
        while selector.get_map() and not timed_out:
            for key, _ in selector.select(max(0, deadline - time.monotonic())):
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    selector.unregister(key.fileobj)
                kept[key.fileobj] += chunk
                if len(kept[key.fileobj]) > 2 * limit:
                    del kept[key.fileobj][:-limit]
                    was_cut = True
            timed_out = time.monotonic() >= deadline
    if not timed_out:
        try:
            process.wait(max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            timed_out = True
    if timed_out:
        try:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(2)
        except (ProcessLookupError, subprocess.TimeoutExpired):
            pass  # already gone, or stuck in the kernel on a dead NFS mount
    for pipe in kept:
        pipe.close()
    output, errors = (bytes(kept[pipe][-limit:]) if pipe else b"" for pipe in (process.stdout, process.stderr))
    was_cut = was_cut or len(kept[process.stdout]) > limit
    return Outcome(process.returncode == 0 and not timed_out, output, errors, was_cut, timed_out)


def load_services(linger: str = "/var/lib/systemd/linger") -> dict[str, Service]:
    """The users whose units start at boot. The directory belongs to root."""
    services = {}
    for name in sorted(os.listdir(linger)) if os.path.isdir(linger) else []:
        try:
            account = pwd.getpwnam(name)
        except KeyError:
            continue
        if account.pw_uid != 0:
            services[name] = Service(name, account.pw_uid, account.pw_dir)
    return services


def as_user(service: Service, *argv: str) -> list[str]:
    return ["/usr/sbin/runuser", "-u", service.name, "--", "/usr/bin/env", "-i",
            f"HOME={service.home}", f"XDG_RUNTIME_DIR=/run/user/{service.uid}",
            "PATH=/usr/bin:/bin", *argv]


def list_containers(service: Service) -> list[str]:
    argv = as_user(service, PODMAN, "ps", "-a", "--format", "{{.Names}}")
    try:
        result = execute(argv, timeout=30, limit=65536, merge=False)
    except OSError as error:
        raise Failed("podman is not available on this server") from error
    if not result.ok:
        reason = "timed out" if result.timed_out else result.errors.decode("utf-8", errors="replace")
        raise Failed(f"cannot list the containers of {service.name}: {reason.strip()[-2000:]}")
    # A service can make podman print anything, so only real names count.
    names = result.output.decode("utf-8", errors="replace").splitlines()
    return [name for name in names if re.fullmatch(CONTAINER, name)]


def parse_options(words: list[str]) -> tuple[int, int]:
    """Returns --since in seconds and --lines."""
    since, lines = 86400, 200
    if len(words) % 2:
        raise Refused("an option needs a value")
    for option, value in zip(words[::2], words[1::2]):
        if option == "--since" and re.fullmatch(r"[1-9][0-9]{0,3}[mhd]", value):
            since = int(value[:-1]) * {"m": 60, "h": 3600, "d": 86400}[value[-1]]
        elif option == "--lines" and re.fullmatch(r"[1-9][0-9]{0,3}", value) and int(value) <= 5000:
            lines = int(value)
        else:
            raise Refused("options are --since 30m|2h|7d and --lines 1-5000")
    return since, lines


def commands(request: str, services: dict[str, Service],
             containers: Callable[[Service], list[str]]) -> list[list[str]]:
    """Turns a request into the programs to run, or raises Refused."""
    if len(request) > 300 or not re.fullmatch(r"[A-Za-z0-9 ._:@/=-]*", request):
        raise Refused("too long or with characters that are not allowed")
    name, *args = request.split() or ["help"]

    def service(wanted: str) -> Service:
        if wanted not in services:
            raise Refused(f"no such service, there are: {', '.join(services) or 'none'}")
        return services[wanted]

    def unit(wanted: str) -> tuple[Service | None, str]:
        owner, slash, unit_name = wanted.rpartition("/")
        if not re.fullmatch(UNIT, unit_name):
            raise Refused("a unit ends in .service, .timer, .socket, .path or .mount")
        return (service(owner) if slash else None), unit_name

    match name, args:
        case ("help" | "services"), []:
            return []
        case "system", []:
            return [["/usr/bin/uptime"], ["/usr/bin/free", "-h"],
                    ["/usr/bin/df", "-hT", "-x", "tmpfs", "-x", "devtmpfs", "-x", "overlay"]]
        case "mounts", []:
            return [["/usr/bin/findmnt", "-t", "nfs,nfs4,zfs,ext4,xfs,vfat"]]
        case "ports", []:
            return [["/usr/bin/ss", "-tulnp"]]
        case "firewall", []:
            return [["/usr/sbin/ufw", "status", "verbose"]]
        case "failed", []:
            return [[SYSTEMCTL, *FAILED],
                    *(as_user(s, SYSTEMCTL, "--user", *FAILED) for s in services.values())]
        case "units", []:
            return [[SYSTEMCTL, *UNITS]]
        case "units", [owner]:
            return [as_user(service(owner), SYSTEMCTL, "--user", *UNITS)]
        case "unit", [wanted]:
            owner, unit_name = unit(wanted)
            show = ["show", "--no-pager", f"--property={PROPERTIES}", unit_name]
            return [as_user(owner, SYSTEMCTL, "--user", *show) if owner else [SYSTEMCTL, *show]]
        case "journal", [wanted, *options]:
            owner, unit_name = unit(wanted)
            since, lines = parse_options(options)
            journal = ["/usr/bin/journalctl", "--quiet", "--no-pager", "--output=short-iso",
                       f"--lines={lines}", f"--since=-{since}s"]
            if not owner:
                return [[*journal, f"--unit={unit_name}"]]
            # --user-unit would look for units of root. The second half finds
            # what the service's systemd says about the unit.
            return [[*journal, f"_UID={owner.uid}", f"_SYSTEMD_USER_UNIT={unit_name}",
                     "+", f"_UID={owner.uid}", f"USER_UNIT={unit_name}"]]
        case "pods", [owner]:
            return [as_user(service(owner), PODMAN, "ps", "-a", "--format",
                            "table {{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Ports}}")]
        case "images", [owner]:
            return [as_user(service(owner), PODMAN, "images")]
        case "logs", [owner, container, *options]:
            since, lines = parse_options(options)
            existing = containers(service(owner))
            if container not in existing:
                raise Refused(f"no such container, there are: {', '.join(existing) or 'none'}")
            return [as_user(service(owner), PODMAN, "logs", "--since", f"{since}s",
                            "--tail", str(lines), container)]
        case "zfs", []:
            return [["/usr/sbin/zpool", "status"],
                    ["/usr/sbin/zfs", "list", "-o", "name,used,avail,refer,mountpoint"]]
        case "snapshots", [dataset] if re.fullmatch(DATASET, dataset):
            return [["/usr/sbin/zfs", "list", "-t", "snapshot", "-d", "1",
                     "-o", "name,used,creation", "-s", "creation", dataset]]
    raise Refused("unknown command or wrong arguments")


def clean(text: str) -> str:
    """Drops control characters: logs could otherwise steer the terminal."""
    return "".join(c for c in text if c in "\n\t" or unicodedata.category(c) not in ("Cc", "Cf"))


def hide(text: str) -> str:
    """Shortens URLs: they can carry share links, login codes and passwords."""
    return QUERY.sub("?…", URL_REST.sub(r"\1…", LOGIN_IN_URL.sub("://…@", text)))


def run(argv: list[str], timeout: float = 30) -> int:
    """Runs one program and prints what it says. Returns 0 or 1."""
    try:
        result = execute(argv, timeout, MAX_OUTPUT)
    except OSError:
        print(f"{argv[0]} is not available on this server")
        return 1
    output = result.output
    if result.cut:
        print(f"(cut to the last {MAX_OUTPUT} bytes)")
        # Half a line could be the end of a URL that hide() no longer recognises.
        output = output.partition(b"\n")[2] or output
    print(hide(clean(output.decode("utf-8", errors="replace"))), end="")
    if result.timed_out:
        print(f"{argv[0]} timed out after {timeout} seconds")
    return 0 if result.ok else 1


def main(argv: list[str]) -> int:
    try:
        if len(argv) != 2:
            raise Refused("expected the request as one argument")
        services = load_services()
        todo = commands(argv[1], services, list_containers)
    except Refused as reason:
        print(f"Refused: {clean(str(reason))[:2000]}. Try: help", file=sys.stderr)
        return 2
    except Failed as reason:
        print(hide(clean(str(reason))), file=sys.stderr)
        return 1
    if not todo:
        print("\n".join(services) if argv[1].split() == ["services"] else HELP.rstrip("\n"))
        return 0
    status = 0
    for command in todo:
        if len(todo) > 1:
            print(f"== {command[2] if 'runuser' in command[0] else ' '.join(command[:2])}", flush=True)
        status = max(status, run(command))
    return status


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.exit(main(sys.argv))
