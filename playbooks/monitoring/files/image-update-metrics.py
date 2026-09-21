#!/usr/bin/env python3
"""
Emit container image update availability in InfluxDB line protocol.

`podman auto-update` is switched off across this homelab - the
io.containers.autoupdate annotations are out of every manifest - so no timer
walks the pods forward. That is the point, but it also means nothing notices
when upstream ships a new release. This collector is that notice.

Most manifests carry floating tags (:latest, :main, untagged). A floating tag
has no orderable version, so for those the tag comparison reports
current_is_release=false and the working signal is digest drift, which needs
`drift: true` in the policy. See docs/container-image-update-monitoring.md.

Sources
-------
<manifest-glob>  (repeatable)
    The *rendered* k8s manifests on the Podman server, by default
    /home/*/k8s/deployment/*.yml and /home/*/k8s/apps/*.yml - the apps do not
    agree on a subdirectory. Deliberately the rendered files and not the
    Ansible variables: they are what the host will actually run, so a pin that
    was committed but never deployed still reports the tag in production.

    The owning service user is taken from the path (/home/<user>/...), which
    is how the per-user Podman context for the digest lookup is found. That
    holds because every app's manifest path is built from <app>_user_home.

<policy-file>
    JSON, rendered from monitoring_image_update_policies. Keyed by repository
    ("docker.io/library/postgres"), see _Policy below. A repository with no
    entry is still reported, with policy="unknown" and update_available=0, so
    a newly added service shows up as a gap rather than going quietly
    unwatched.

Registries
----------
Tags come from the registry v2 API (/v2/<repo>/tags/list) rather than any
vendor-specific one, so docker.io, ghcr.io and registry.gitlab.com are all
handled by the same code path. Auth is the standard bearer dance: an
unauthenticated request answers 401 with a WWW-Authenticate realm, and that
realm issues an anonymous pull token.

Tag listing is a catalog operation and does not spend the Docker Hub *pull*
limit; the manifest HEADs behind --drift do. That budget (100 per 6h per
anonymous IP, shared with real `podman pull`s from the same address) is why
the Telegraf instance running this polls twice a day and not hourly.

Measurements
------------
container_image_update
    tags:   app, container, registry, repository, current_tag, track
    fields: update_available, versions_behind, latest_tag, latest_any_tag,
            majors_behind, current_is_release, tags_seen

    update_available, versions_behind and latest_tag are emitted for every
    container whatever its policy, so a dashboard can pivot the three without
    some rows missing a column. update_available also covers digest drift: a
    published rebuild the pod has not been restarted onto is an available
    update, and for the :latest images it is the only one there can be.

container_image_digest
    tags:   app, container, registry, repository, tag
    fields: drift, registry_digest, local_digest

container_image_update_collector
    fields: images, checked, outdated, drifted, unknown_policy, errors,
            duration_ms

A note on "outdated": update_available only ever counts releases the policy's
`track` allows. A new major on a database is a migration, not an update, so it
is reported as majors_behind/latest_any_tag - visible, never alarming.
"""

from __future__ import annotations

import argparse
import fnmatch
import glob
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import NoReturn

PROGRAM = "image-update-metrics"

# Most apps render to k8s/deployment/; nextcloud and paperless use
# k8s/apps/. Both are listed rather than widening this to k8s/*/ so a
# non-manifest yaml dropped under k8s/ cannot start contributing rows.
DEFAULT_MANIFEST_GLOBS = (
    "/home/*/k8s/deployment/*.yml",
    "/home/*/k8s/apps/*.yml",
)
DEFAULT_POLICY_FILE = "/etc/telegraf/image-update-policies.json"
DEFAULT_HTTP_TIMEOUT = 15.0

# Accepted manifest media types. Without the OCI index types a multi-arch
# image answers the HEAD with a 404 on some registries.
_MANIFEST_ACCEPT = ", ".join(
    (
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    )
)

_TAG_ESCAPES = str.maketrans({",": r"\,", "=": r"\=", " ": r"\ "})

# Parsed by line rather than with PyYAML, to keep the collector stdlib-only
# like the others in this directory.
#
# The container name is matched on its *key column*, not on "the last name we
# saw": `image:` does not always follow `- name:` directly. Jellyfin puts the
# env block in between, and in its compact style the env entry is also a
# `- name:` - so a nearest-preceding rule reports the container as "TZ". A
# container's `name` key and its `image` key are siblings and therefore start
# at the same column, while an env entry's sits deeper.
_NAME_RE = re.compile(r"^(?P<lead>\s*(?:-\s+)?)name:\s*(?P<name>\S+)\s*$")
_IMAGE_RE = re.compile(r"^(?P<indent>\s*)image:\s*(?P<image>\S+)\s*$")

_WWW_AUTH_RE = re.compile(r'(\w+)="([^"]*)"')
_LINK_NEXT_RE = re.compile(r'<([^>]+)>\s*;\s*rel="?next"?')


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


# ── Image references ──────────────────────────────────────────────────────────


class ImageRef:
    """One `image:` value, split into the parts the registry API needs."""

    __slots__ = ("raw", "registry", "repository", "tag", "digest")

    def __init__(self, raw: str) -> None:
        self.raw = raw
        remainder = raw
        self.digest: str | None = None
        if "@" in remainder:
            remainder, _, self.digest = remainder.partition("@")

        # A leading component is the registry only when it looks like a host.
        head, _, rest = remainder.partition("/")
        if rest and ("." in head or ":" in head or head == "localhost"):
            self.registry, remainder = head, rest
        else:
            self.registry = "docker.io"

        path, sep, tag = remainder.rpartition(":")
        if sep and "/" not in tag:
            remainder, self.tag = path, tag
        else:
            self.tag = "latest"
        # `repo:tag@sha256:...` carries both; the digest is what actually runs,
        # so the tag beside it is decoration and the image cannot move at all.
        if self.digest:
            self.tag = None

        # docker.io addresses bare names under library/.
        if self.registry == "docker.io" and "/" not in remainder:
            remainder = f"library/{remainder}"
        self.repository = remainder

    @property
    def key(self) -> str:
        """How the policy file addresses this image."""
        return f"{self.registry}/{self.repository}"

    @property
    def api_host(self) -> str:
        return "registry-1.docker.io" if self.registry == "docker.io" else self.registry


# ── Policy ────────────────────────────────────────────────────────────────────


class Policy:
    """
    How far an image may move before it counts as out of date.

    track    patch | minor | major | none
             `none` means "do not compare tags at all" - for images whose tags
             carry no orderable version (the :latest rebuilds), where digest
             drift is the only meaningful signal.
    release  Regex a tag must match *in full* to count as a release.
             (?P<ver>...) selects the orderable part. (?P<variant>...) is
             optional and selects a flavour suffix; candidates are then only
             ever compared against tags carrying the *same* variant as the
             one actually running. That matters because one repository can be
             deployed several ways at once - library/postgres is 18.6 under
             Nextcloud and 18.6-alpine under Authentik, and 18.6-alpine must
             not be offered 19.0 as its upgrade.
    drift    Whether to HEAD the manifest and compare it with the running
             image. Defaults to **true**: most manifests carry floating tags,
             and for those the tag comparison has nothing to order, so drift
             is the only signal there is. Set it false per repository to keep
             an image off the Docker Hub pull-limit budget - it costs one
             manifest request per image per run.
    """

    __slots__ = ("track", "release", "drift", "source")

    _TRACKS = ("patch", "minor", "major", "none")

    def __init__(self, raw: dict | None, source: str) -> None:
        raw = raw or {}
        self.source = source
        self.track = str(raw.get("track", "minor")).lower()
        if self.track not in self._TRACKS:
            _warn(f"{source}: unknown track {self.track!r}, falling back to minor")
            self.track = "minor"
        self.drift = bool(raw.get("drift", True))
        pattern = raw.get("release")
        self.release: re.Pattern | None = None
        if pattern:
            try:
                self.release = re.compile(pattern)
            except re.error as exc:
                _warn(f"{source}: bad release regex {pattern!r}: {exc}")

    def parse(self, tag: str) -> tuple[tuple[int, ...], str] | None:
        """
        Split a release tag into its orderable key and its variant.

        None when the tag is not a release under this policy at all.
        """
        if self.release is None:
            return None
        match = self.release.fullmatch(tag)
        if not match:
            return None
        groups = match.groupdict()
        version = _version_key(groups.get("ver") or match.group(0))
        if version is None:
            return None
        return version, groups.get("variant") or ""


def _version_key(text: str) -> tuple[int, ...] | None:
    """
    Order a version string by its integer components.

    One comparator covers every tag shape in this homelab: semver (8.10.1),
    calendar versions (2026.9.3), Collabora's five-part builds (26.04.4.1.1)
    and aio-talk's build stamps (20260916_075031) all reduce to a tuple of
    ints that sorts correctly.
    """
    parts = tuple(int(p) for p in re.findall(r"\d+", text))
    return parts or None


def _in_track(current: tuple[int, ...], candidate: tuple[int, ...], track: str) -> bool:
    """Is `candidate` an update this policy is willing to call available?"""
    if candidate <= current:
        return False
    if track == "major":
        return True
    if track == "minor":
        return candidate[:1] == current[:1]
    if track == "patch":
        return candidate[:2] == current[:2]
    return False


def _load_policies(path: str) -> dict[str, dict]:
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        _warn(f"no policy file at {path}; every image will report policy=unknown")
        return {}
    except (OSError, json.JSONDecodeError) as exc:
        _die(f"cannot read policy file {path}: {exc}")
    if not isinstance(data, dict):
        _die(f"policy file {path} must hold an object keyed by repository")
    return data


def _match_policy(policies: dict[str, dict], key: str) -> dict | None:
    """Exact repository match, then glob - so 'docker.io/sebgad/*' can be one entry."""
    if key in policies:
        return policies[key]
    for pattern, policy in policies.items():
        if ("*" in pattern or "?" in pattern) and fnmatch.fnmatch(key, pattern):
            return policy
    return None


# ── Manifests on disk ─────────────────────────────────────────────────────────


def _parse_manifest(path: str) -> list[tuple[str, str]]:
    """Every (container, image) pair in one rendered manifest."""
    pairs: list[tuple[str, str]] = []
    names_by_column: dict[int, str] = {}
    try:
        with open(path, encoding="utf-8") as handle:
            for raw_line in handle:
                name = _NAME_RE.match(raw_line)
                if name:
                    names_by_column[len(name.group("lead"))] = name.group("name")
                    continue
                image = _IMAGE_RE.match(raw_line)
                if image:
                    column = len(image.group("indent"))
                    if column in names_by_column:
                        container = names_by_column[column]
                    else:
                        # Unknown layout: fall back to the nearest enclosing name.
                        outer = [c for c in names_by_column if c <= column]
                        container = names_by_column[max(outer)] if outer else ""
                    pairs.append((container, image.group("image")))
    except OSError as exc:
        _warn(f"cannot read {path}: {exc}")
    return pairs


def _owner_of(path: str) -> str | None:
    """The service user from /home/<user>/k8s/deployment/<app>.yml."""
    parts = os.path.normpath(path).split(os.sep)
    if len(parts) > 2 and parts[1] == "home":
        return parts[2]
    return None


# ── Registry ──────────────────────────────────────────────────────────────────


class Registry:
    """Anonymous read-only registry v2 client with a per-repository token cache."""

    def __init__(self, timeout: float) -> None:
        self.timeout = timeout
        self._tokens: dict[tuple[str, str], str | None] = {}
        self.errors = 0

    def _request(self, url: str, token: str | None, method: str = "GET"):
        request = urllib.request.Request(url, method=method)
        request.add_header("Accept", _MANIFEST_ACCEPT)
        request.add_header("User-Agent", PROGRAM)
        if token:
            request.add_header("Authorization", f"Bearer {token}")
        return urllib.request.urlopen(request, timeout=self.timeout)

    def _token(self, host: str, repository: str) -> str | None:
        """
        Anonymous pull token, discovered the registry-agnostic way: the 401 on
        /v2/ names the realm to ask.
        """
        if (host, repository) in self._tokens:
            return self._tokens[(host, repository)]

        token: str | None = None
        try:
            self._request(f"https://{host}/v2/", None)
        except urllib.error.HTTPError as exc:
            if exc.code == 401:
                challenge = dict(_WWW_AUTH_RE.findall(exc.headers.get("WWW-Authenticate", "")))
                realm = challenge.get("realm")
                if realm:
                    query = f"?scope=repository:{repository}:pull"
                    if challenge.get("service"):
                        query += f"&service={urllib.parse.quote(challenge['service'])}"
                    try:
                        with self._request(realm + query, None) as response:
                            payload = json.load(response)
                        token = payload.get("token") or payload.get("access_token")
                    except (urllib.error.URLError, json.JSONDecodeError, OSError) as inner:
                        _warn(f"{host}/{repository}: token request failed: {inner}")
        except (urllib.error.URLError, OSError) as exc:
            _warn(f"{host}: /v2/ probe failed: {exc}")

        self._tokens[(host, repository)] = token
        return token

    def tags(self, ref: ImageRef) -> list[str]:
        """Every tag of a repository, following the Link pagination header."""
        host, repository = ref.api_host, ref.repository
        token = self._token(host, repository)
        url = f"https://{host}/v2/{repository}/tags/list?n=1000"
        collected: list[str] = []
        seen_urls: set[str] = set()

        while url and url not in seen_urls:
            seen_urls.add(url)
            try:
                with self._request(url, token) as response:
                    payload = json.load(response)
                    link = response.headers.get("Link", "")
            except (urllib.error.URLError, json.JSONDecodeError, OSError) as exc:
                _warn(f"{ref.key}: tag listing failed: {exc}")
                self.errors += 1
                return collected

            collected.extend(payload.get("tags") or [])
            nxt = _LINK_NEXT_RE.search(link)
            url = f"https://{host}{nxt.group(1)}" if nxt else ""

        return collected

    def digest(self, ref: ImageRef, tag: str) -> str | None:
        """The registry's current digest for a tag. One pull-limit request."""
        host, repository = ref.api_host, ref.repository
        token = self._token(host, repository)
        url = f"https://{host}/v2/{repository}/manifests/{tag}"
        try:
            with self._request(url, token, method="HEAD") as response:
                return response.headers.get("Docker-Content-Digest")
        except (urllib.error.URLError, OSError) as exc:
            _warn(f"{ref.key}:{tag}: digest lookup failed: {exc}")
            self.errors += 1
            return None


# ── Local image state ─────────────────────────────────────────────────────────


_DIGEST_RE = re.compile(r"sha256:[0-9a-f]{64}")

# Both .Digest and .RepoDigests, because they are not the same thing and only
# one of them is comparable with what the registry reports - see
# _digests_from_inspect.
_INSPECT_FORMAT = "{{.Digest}} {{range .RepoDigests}}{{.}} {{end}}"


def _digests_from_inspect(output: str) -> set[str]:
    """
    Every digest Podman associates with a local image.

    This has to be a set, not one value. For a multi-arch image `.Digest` is
    the digest of the *architecture-specific* manifest, while a registry HEAD
    answers with the digest of the *manifest list*; the two never match, so
    comparing .Digest alone reports drift on every multi-arch image - which is
    almost all of them. .RepoDigests carries both, so membership in the whole
    set is the honest test.
    """
    return set(_DIGEST_RE.findall(output))


def _local_digests(user: str, image: str) -> set[str]:
    """
    The digests Podman holds for `image` in `user`'s rootless store.

    Needs root, the same way podman_monitor.py reaches per-user pods - hence
    the sudoers rule for exactly this script. Without it the drift series
    carries only the registry side, which still shows the tag moving.
    """
    if os.geteuid() != 0:
        return set()
    try:
        uid = subprocess.check_output(["id", "-u", user], text=True).strip()
        output = subprocess.check_output(
            [
                "runuser", "-u", user, "--",
                "env",
                f"XDG_RUNTIME_DIR=/run/user/{uid}",
                f"DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{uid}/bus",
                "podman", "image", "inspect", image, "--format", _INSPECT_FORMAT,
            ],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except (subprocess.CalledProcessError, OSError):
        return set()
    return _digests_from_inspect(output)


# ── Collection ────────────────────────────────────────────────────────────────


def _collect(
    manifests: list[str],
    policies: dict[str, dict],
    registry: Registry,
    check_drift: bool,
) -> tuple[list[str | None], dict[str, int]]:
    lines: list[str | None] = []
    counts = {"images": 0, "checked": 0, "outdated": 0, "drifted": 0, "unknown_policy": 0}
    tag_cache: dict[str, list[str]] = {}

    for path in manifests:
        app = os.path.splitext(os.path.basename(path))[0]
        owner = _owner_of(path)

        for container, image in _parse_manifest(path):
            counts["images"] += 1
            ref = ImageRef(image)
            raw_policy = _match_policy(policies, ref.key)
            policy = Policy(raw_policy, ref.key)

            base_tags = {
                "app": app,
                "container": container,
                "registry": ref.registry,
                "repository": ref.repository,
            }

            # A digest pin cannot drift and has no tag to order against, so it
            # needs no policy and is not counted as a missing one.
            if ref.tag is None:
                lines.append(
                    _line(
                        "container_image_update",
                        {**base_tags, "current_tag": "digest", "track": "digest-pinned"},
                        {
                            "update_available": 0,
                            "versions_behind": 0,
                            "latest_tag": "digest",
                            "current_is_release": False,
                        },
                    )
                )
                continue

            if raw_policy is None:
                counts["unknown_policy"] += 1
            track = "unknown" if raw_policy is None else policy.track

            # Digest first, because for a :latest rebuild it *is* the update
            # signal and has to reach update_available below. Doing it here
            # keeps "does this container need attention" answerable from the
            # single container_image_update measurement.
            digest_line: str | None = None
            drift = None
            if check_drift and policy.drift:
                remote = registry.digest(ref, ref.tag)
                local = _local_digests(owner, ref.raw) if owner else set()
                if remote and local:
                    drift = 0 if remote in local else 1
                    counts["drifted"] += drift
                digest_line = _line(
                    "container_image_digest",
                    {**base_tags, "tag": ref.tag},
                    {
                        "drift": drift,
                        "registry_digest": remote,
                        # The comparable one when they agree; otherwise just
                        # something identifiable for the inspector.
                        "local_digest": (remote if drift == 0 else sorted(local)[0]) if local else None,
                    },
                )

            # These three are always present, whatever the policy, so a panel
            # can pivot them without some rows missing a column.
            update_fields: dict[str, object] = {
                "update_available": 0,
                "versions_behind": 0,
                "latest_tag": ref.tag,
                "current_is_release": False,
            }

            if raw_policy is not None and policy.track != "none":
                if ref.key not in tag_cache:
                    tag_cache[ref.key] = registry.tags(ref)
                tags = tag_cache[ref.key]

                running = policy.parse(ref.tag)
                if running is None:
                    _warn(
                        f"{ref.key}: running tag {ref.tag!r} does not match the policy's "
                        f"release pattern; only digest drift will be reported"
                    )
                else:
                    current, variant = running
                    # Same flavour only: 18.6-alpine is not an upgrade path to 19.0.
                    releases = {}
                    for tag in tags:
                        parsed = policy.parse(tag)
                        if parsed is not None and parsed[1] == variant:
                            releases[tag] = parsed[0]

                    update_fields["tags_seen"] = len(releases)

                if running is not None and releases:
                    counts["checked"] += 1
                    update_fields["current_is_release"] = True

                    in_track = [t for t, v in releases.items() if _in_track(current, v, policy.track)]

                    update_fields["versions_behind"] = len(in_track)
                    update_fields["latest_any_tag"] = max(releases, key=lambda t: releases[t])
                    update_fields["majors_behind"] = len(
                        {v[0] for v in releases.values() if v[0] > current[0]}
                    )
                    if in_track:
                        update_fields["update_available"] = 1
                        update_fields["latest_tag"] = max(in_track, key=lambda t: releases[t])
                        counts["outdated"] += 1

            # A published rebuild the pod has not been restarted onto is an
            # available update too - and for the :latest images it is the only
            # one there can ever be, since they carry no version tags.
            if drift == 1 and not update_fields["update_available"]:
                update_fields["update_available"] = 1
                update_fields["latest_tag"] = "rebuild published"
                counts["outdated"] += 1

            lines.append(
                _line(
                    "container_image_update",
                    {**base_tags, "current_tag": ref.tag, "track": track},
                    update_fields,
                )
            )
            if digest_line:
                lines.append(digest_line)

    return lines, counts


# ── Entry point ───────────────────────────────────────────────────────────────


def _warn(message: str) -> None:
    sys.stderr.write(f"{PROGRAM}: {message}\n")


def _die(message: str) -> NoReturn:
    _warn(message)
    sys.exit(1)


def main() -> None:
    parser = argparse.ArgumentParser(
        prog=PROGRAM,
        description="Emit container image update availability as InfluxDB line protocol.",
    )
    parser.add_argument(
        "--manifest-glob",
        action="append",
        default=[],
        metavar="GLOB",
        dest="manifest_globs",
        help=(
            "rendered k8s manifests to read; repeatable, because the apps do "
            f"not agree on a subdirectory (default: {' '.join(DEFAULT_MANIFEST_GLOBS)})"
        ),
    )
    parser.add_argument(
        "--policy-file",
        default=DEFAULT_POLICY_FILE,
        metavar="FILE",
        help=f"per-repository update policy, JSON (default: {DEFAULT_POLICY_FILE})",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_HTTP_TIMEOUT,
        metavar="SECONDS",
        help=f"per-request registry timeout (default: {DEFAULT_HTTP_TIMEOUT})",
    )
    parser.add_argument(
        "--no-drift",
        action="store_true",
        help="skip the manifest HEADs, and with them the digest drift series",
    )
    args = parser.parse_args()

    started = time.monotonic()

    globs = args.manifest_globs or list(DEFAULT_MANIFEST_GLOBS)
    manifests = sorted({m for g in globs for m in glob.glob(g)})
    if not manifests:
        _die(
            "no manifests matched " + ", ".join(globs)
            + " (if the paths do look right, check ProtectHome in the "
            "systemd unit - it blanks /home for the whole service)"
        )

    policies = _load_policies(args.policy_file)
    registry = Registry(args.timeout)

    lines, counts = _collect(manifests, policies, registry, not args.no_drift)
    lines.append(
        _line(
            "container_image_update_collector",
            {},
            {
                **counts,
                "manifests": len(manifests),
                "errors": registry.errors,
                "duration_ms": round((time.monotonic() - started) * 1000, 3),
            },
        )
    )

    print("\n".join(line for line in lines if line))


if __name__ == "__main__":
    main()
