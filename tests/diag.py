#!/usr/bin/env python3
"""Checks the diagnostics account: that homelab-diag.py builds exactly the
commands it should and refuses everything else. Needs no root and no server.

  python3 tests/diag.py
"""
import contextlib
import getpass
import importlib.util
import io
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = REPO / "roles/diag-account/files/homelab-diag.py"

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("diag", SCRIPT)
diag = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diag)

SERVICES = {
    "immich": diag.Service("immich", 1003, "/home/immich"),
    "dovecot": diag.Service("dovecot", 1013, "/home/dovecot"),
}
CONTAINERS = {"immich": ["immich-server", "immich-redis"], "dovecot": ["dovecot"]}
AS_IMMICH = ["/usr/sbin/runuser", "-u", "immich", "--", "/usr/bin/env", "-i",
             "HOME=/home/immich", "XDG_RUNTIME_DIR=/run/user/1003", "PATH=/usr/bin:/bin"]


def captured(function, *args, **kwargs):
    """Returns the result of the function, its stdout and its stderr."""
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        result = function(*args, **kwargs)
    return result, out.getvalue(), err.getvalue()


class Diag(unittest.TestCase):
    def cmd(self, request):
        return diag.commands(request, SERVICES, lambda service: CONTAINERS[service.name])

    def test_1_exact_commands(self):
        self.assertEqual(
            self.cmd("logs immich immich-server --since 2h --lines 50"),
            [AS_IMMICH + ["/usr/bin/podman", "logs", "--since", "7200s", "--tail", "50", "immich-server"]])
        self.assertEqual(
            self.cmd("journal nginx.service"),
            [["/usr/bin/journalctl", "--quiet", "--no-pager", "--output=short-iso",
              "--lines=200", "--since=-86400s", "--unit=nginx.service"]])
        self.assertEqual(
            self.cmd("journal immich/immich.service --since 30m")[0][-6:],
            ["--since=-1800s", "_UID=1003", "_SYSTEMD_USER_UNIT=immich.service",
             "+", "_UID=1003", "USER_UNIT=immich.service"])
        self.assertEqual(
            self.cmd("pods immich"),
            [AS_IMMICH + ["/usr/bin/podman", "ps", "-a", "--format",
                          "table {{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Ports}}"]])

    def test_1_every_command_in_the_help_works(self):
        for request in ["system", "mounts", "ports", "firewall", "failed", "units", "units immich",
                        "unit nginx.service", "unit immich/immich.service", "images immich", "zfs",
                        "snapshots kubernetes-fast/immich"]:
            with self.subTest(request):
                self.assertTrue(self.cmd(request))
                self.assertIn(f"\n  {request.split()[0]}", diag.HELP)
        self.assertEqual([self.cmd("help"), self.cmd(""), self.cmd("services")], [[], [], []])
        # The system's failed units and those of both services.
        self.assertEqual(len(self.cmd("failed")), 3)

    def test_2_refuses_shell_syntax(self):
        for request in ["pods immich; id", "pods immich && id", "pods $(id)", "pods `id`",
                        "pods immich | cat", "pods immich > /tmp/x", "pods ../immich",
                        "pods immich\nid", "pods 'immich", "x" * 301, "sh", "inspect immich",
                        "exec immich id"]:
            with self.subTest(request), self.assertRaises(diag.Refused):
                self.cmd(request)

    def test_3_refuses_bad_arguments(self):
        for request in ["journal -Mroot", "journal --since=1h", "journal *.service",
                        "journal session-4.scope", "journal nobody/x.service", "unit ../x.service",
                        "logs immich immich-server --lines -1", "logs immich immich-server --lines 5001",
                        "logs immich immich-server --lines 0", "logs immich immich-server --lines",
                        "logs immich immich-server --since yesterday", "logs immich immich-server --follow",
                        "pods", "pods root", "pods immich dovecot", "snapshots -r", "snapshots a@b",
                        "system now", "logs immich"]:
            with self.subTest(request), self.assertRaises(diag.Refused):
                self.cmd(request)

    def test_4_only_containers_of_the_service(self):
        with self.assertRaisesRegex(diag.Refused, "immich-server, immich-redis"):
            self.cmd("logs immich dovecot")

    def test_5_clean(self):
        self.assertEqual(diag.clean("a\x1b[31mb\x07\r\n\tc\x9b2J\u202e"), "a[31mb\n\tc2J")

    def test_6_run(self):
        result, out, _ = captured(diag.run, ["/bin/sh", "-c", "echo broken >&2; exit 3"])
        self.assertEqual((result, out), (1, "broken\n"))
        # A child of the program must not keep the output open either.
        result, out, _ = captured(diag.run, ["/bin/sh", "-c", "sleep 5; true"], timeout=0.2)
        self.assertEqual(result, 1)
        self.assertIn("timed out", out)
        result, out, _ = captured(diag.run, ["/nonexistent"])
        self.assertEqual(result, 1)
        self.assertIn("not available", out)
        result, out, _ = captured(diag.run, ["/bin/sh", "-c", "yes | head -c 3000000; echo end"])
        self.assertEqual(result, 0)
        self.assertLess(len(out), 1_100_000)
        self.assertIn("cut", out.splitlines()[0])
        self.assertEqual(out.splitlines()[-1], "end")

    def test_7_no_secret_sources(self):
        source = SCRIPT.read_text()
        for word in ["inspect", "shell=True", "os.system", ".Command", 'systemctl", "status"']:
            self.assertNotIn(word, source)

    def test_services_are_the_lingering_users(self):
        with tempfile.TemporaryDirectory() as linger:
            for name in ["root", "no-such-user", getpass.getuser()]:
                pathlib.Path(linger, name).touch()
            self.assertEqual(list(diag.load_services(linger)), [getpass.getuser()])

    def test_main(self):
        status, out, _ = captured(diag.main, ["homelab-diag", ""])
        self.assertEqual((status, out), (0, diag.HELP))
        status, out, err = captured(diag.main, ["homelab-diag", "pods immich; id"])
        self.assertEqual((status, out), (2, ""))
        self.assertIn("help", err)
        status, _, _ = captured(diag.main, ["homelab-diag", "pods", "immich"])
        self.assertEqual(status, 2)

    def test_8_forced_command(self):
        """sshd hands the command to the login shell; the request must survive it as one argument."""
        template = (REPO / "roles/diag-account/templates/authorized_keys.j2").read_text()
        line = next(x for x in template.splitlines() if "command=" in x)
        self.assertTrue(line.startswith('restrict,from="{{ desktop_lan_address }}",command="'))
        forced = re.search(r'command="((?:[^"\\]|\\.)*)"', line)[1].replace('\\"', '"')
        program = "/usr/bin/sudo -n /usr/local/sbin/homelab-diag"
        self.assertTrue(forced.startswith(program + " "))
        with tempfile.TemporaryDirectory() as tmp:
            stub = pathlib.Path(tmp, "stub")
            stub.write_text('#!/bin/sh\nprintf "%s|" "$#" "$@"\n')
            stub.chmod(0o755)
            owned = pathlib.Path(tmp, "owned")
            for request in [f"pods immich; touch {owned}", f"$(touch {owned})", f"`touch {owned}`",
                            f'" ; touch {owned} ; "', "a \"b\" 'c' *", "-u root id", None]:
                with self.subTest(request):
                    environment = {k: v for k, v in os.environ.items() if k != "SSH_ORIGINAL_COMMAND"}
                    if request is not None:
                        environment["SSH_ORIGINAL_COMMAND"] = request
                    got = subprocess.run(["/bin/sh", "-c", forced.replace(program, shlex.quote(str(stub)))],
                                         env=environment, capture_output=True, text=True, check=True)
                    self.assertEqual(got.stdout, f"1|{request or ''}|")
                    self.assertFalse(owned.exists())

    def test_9_wrapper(self):
        with tempfile.TemporaryDirectory() as tmp:
            stub = pathlib.Path(tmp, "ssh")
            stub.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\nexit 7\n')
            stub.chmod(0o755)

            def wrapper(*args):
                return subprocess.run([REPO / "scripts/diag.sh", *args], capture_output=True, text=True,
                                      env={**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}"})

            options = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
            got = wrapper("podman", "pods", "immich")
            self.assertEqual(got.stdout.splitlines(), [*options, "diag-podman", "pods immich"])
            self.assertEqual(got.returncode, 7)  # that of ssh
            self.assertEqual(wrapper("dns").stdout.splitlines(), [*options, "diag-dns", "help"])
            for args in [("pve", "help"), (), ("podman", "-oProxyCommand=id"), ("-oProxyCommand=id", "help")]:
                with self.subTest(args):
                    got = wrapper(*args)
                    self.assertEqual((got.returncode, got.stdout), (2, ""))


if __name__ == "__main__":
    unittest.main()
