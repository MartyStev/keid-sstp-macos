"""Offline tests for the scheduled check and its build inputs."""

import contextlib
import io
import unittest

from scripts import check_dependencies as deps


BUILD = (deps.ROOT / "scripts/build-sstpc.sh").read_text()
PINS = """SSTP_VER=1.0.22
OPENSSL_VER=3.5.10
LIBEVENT_VER=2.1.13-stable
"""


def releases(*tags):
    return [{"tag_name": tag} for tag in tags]


class Dependencies(unittest.TestCase):
    def test_build_pins_and_notices_match(self):
        notices = (deps.ROOT / "THIRD_PARTY_NOTICES.md").read_text()
        for key, (name, _, _) in deps.SOURCES.items():
            with self.subTest(component=name):
                version = deps.pinned_version(BUILD, key)
                if key == "LIBEVENT":
                    version += "-stable"
                row = next(line for line in notices.splitlines() if line.startswith(f"| {name} "))
                self.assertEqual(row.split("|")[2].strip(), version)
                self.assertRegex(BUILD, rf"(?m)^{key}_SHA=[0-9a-f]{{64}}$")

    def test_lts_only_with_numeric_patch_order(self):
        data = releases("openssl-4.1.1", "openssl-3.5.10", "openssl-3.5.9", "openssl-3.5.11-beta1")
        self.assertEqual(deps.latest_version("OPENSSL", "3.5.9", data), "3.5.10")

    def test_only_stable_published_tags(self):
        data = releases("1.0.23-rc1", "1.0.22", "1.0.9")
        for flag in ("prerelease", "upcoming_release", "draft"):
            data.append({"tag_name": "1.0.24", flag: True})
        self.assertEqual(deps.latest_version("SSTP", "1.0.22", data), "1.0.22")
        data = releases("release-2.2.0-alpha", "release-2.1.14-stable")
        self.assertEqual(deps.latest_version("LIBEVENT", "2.1.13", data), "2.1.14")

    def test_unknown_data_cannot_report_success(self):
        for data in (None, {}, [], [{}], releases("openssl-4.0.4")):
            with self.assertRaises(ValueError):
                deps.latest_version("OPENSSL", "3.5.10", data)
        for script in ("", PINS * 2, "SSTP_VER=invalid"):
            with self.assertRaises(ValueError):
                deps.pinned_version(script, "SSTP")

    def test_exit_codes_and_partial_failure(self):
        data = {
            deps.SOURCES["SSTP"][1]: releases("1.0.22"),
            deps.SOURCES["OPENSSL"][1]: releases("openssl-3.5.10"),
            deps.SOURCES["LIBEVENT"][1]: releases("release-2.1.13-stable"),
        }
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(deps.check(PINS, data.__getitem__), 0)
            data[deps.SOURCES["SSTP"][1]] = releases("1.0.23")
            self.assertEqual(deps.check(PINS, data.__getitem__), 1)
            self.assertIn("1.0.23 (update available)", out.getvalue())

            def unavailable(url):
                if "gitlab.com" in url:
                    raise OSError("timeout")
                return data[url]

            out.truncate(0)
            out.seek(0)
            self.assertEqual(deps.check(PINS, unavailable), 2)
            self.assertIn("timeout", err.getvalue())
            self.assertIn("libevent", out.getvalue())
