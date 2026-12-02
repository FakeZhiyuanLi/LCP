"""Run setup-updates-vps.sh's server-block search against a fictional nginx tree.

On Debian and Ubuntu every entry in sites-enabled is a symlink to sites-available,
and GNU `grep -r` skips symlinks it meets while recursing; only `grep -R` follows
them. The test runs the script's own search pipeline, with /etc/nginx pointed at a
temporary folder. macOS's BSD grep follows no symlinks with either option unless
given -S, so there a small shim gives it GNU's -r/-R behaviour.
"""

from pathlib import Path
import os
import re
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "deploy/setup-updates-vps.sh"
DOMAIN = "lcp.fictional.invalid"


def candidate_search():
    """The pipeline that feeds CANDIDATES, exactly as written in the script."""
    text = SCRIPT.read_text()
    match = re.search(r"mapfile -t CANDIDATES < <\((.*?\| sort -u)\)\n", text, re.DOTALL)
    assert match, "setup-updates-vps.sh no longer has the CANDIDATES search"
    return match.group(1)


# GNU grep semantics on BSD grep: -R follows symlinks met while recursing, -r doesn't.
GNU_STYLE_GREP = """#!/bin/sh
follow=
for argument in "$@"; do
    case $argument in
        --) break ;;
        --*) ;;
        -*R*) follow=-S ;;
    esac
done
exec /usr/bin/grep $follow "$@"
"""


def bsd_grep():
    version = subprocess.run(["grep", "--version"], capture_output=True, text=True)
    return "BSD grep" in version.stdout


def site(server_name):
    return ("server {\n    listen 80;\n    server_name %s;\n    return 301 https://$host$request_uri;\n}\n"
            "server {\n    listen 443 ssl;\n    server_name %s;\n    root /srv/fictional;\n}\n"
            % (server_name, server_name))


class CandidateSearchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.nginx = Path(self.tmp.name).resolve() / "etc/nginx"
        for folder in ("sites-available", "sites-enabled", "conf.d"):
            (self.nginx / folder).mkdir(parents=True)
        (self.nginx / "nginx.conf").write_text("http {\n    include /etc/nginx/sites-enabled/*;\n}\n")
        self.path = os.environ["PATH"]
        if bsd_grep():
            shim = Path(self.tmp.name) / "bin"
            shim.mkdir()
            (shim / "grep").write_text(GNU_STYLE_GREP)
            (shim / "grep").chmod(0o755)
            self.path = f"{shim}:{self.path}"

    def enable(self, name, server_name):
        (self.nginx / "sites-available" / name).write_text(site(server_name))
        (self.nginx / "sites-enabled" / name).symlink_to(f"../sites-available/{name}")

    def search(self):
        pipeline = candidate_search().replace("/etc/nginx", str(self.nginx))
        result = subprocess.run(["/bin/bash", "-c", pipeline], env={**os.environ, "DOMAIN": DOMAIN, "PATH": self.path},
                                capture_output=True, text=True, check=True)
        return result.stdout.splitlines()

    def test_finds_the_site_through_its_sites_enabled_symlink(self):
        self.enable(DOMAIN, DOMAIN)
        self.enable("other.invalid", "other.invalid")
        self.assertEqual(self.search(), [str(self.nginx / "sites-available" / DOMAIN)])

    def test_the_search_relies_on_grep_following_symlinks(self):
        # With -r instead of -R the symlinked site is missed, as it was on the VPS.
        self.enable(DOMAIN, DOMAIN)
        pipeline = candidate_search().replace("/etc/nginx", str(self.nginx)).replace("grep -R", "grep -r")
        result = subprocess.run(["/bin/bash", "-c", pipeline], env={**os.environ, "DOMAIN": DOMAIN, "PATH": self.path},
                                capture_output=True, text=True, check=True)
        self.assertEqual(result.stdout, "")

    def test_a_site_in_conf_d_is_found_once(self):
        (self.nginx / "conf.d/lcp.conf").write_text(site(DOMAIN))
        self.assertEqual(self.search(), [str(self.nginx / "conf.d/lcp.conf")])

    def test_a_disabled_site_or_a_longer_name_is_not_a_candidate(self):
        (self.nginx / "sites-available" / DOMAIN).write_text(site(DOMAIN))
        self.enable("www", "www." + DOMAIN + " " + DOMAIN + ".example")
        self.assertEqual(self.search(), [])


if __name__ == "__main__":
    unittest.main()
