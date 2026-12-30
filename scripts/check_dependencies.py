"""Compare the build pins with published releases. Never update or execute a pin."""

import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
SOURCES = {
    "SSTP": ("sstp-client", "https://gitlab.com/api/v4/projects/sstp-project%2Fsstp-client/releases",
             r"([0-9]+\.[0-9]+\.[0-9]+)"),
    "OPENSSL": ("OpenSSL", "https://api.github.com/repos/openssl/openssl/releases",
                r"openssl-([0-9]+\.[0-9]+\.[0-9]+)"),
    "LIBEVENT": ("libevent", "https://api.github.com/repos/libevent/libevent/releases",
                 r"release-([0-9]+\.[0-9]+\.[0-9]+)-stable"),
}


def pinned_version(script, key):
    suffix = "-stable" if key == "LIBEVENT" else ""
    matches = re.findall(rf"^{key}_VER=([0-9]+\.[0-9]+\.[0-9]+){suffix}$", script, re.M)
    if len(matches) != 1:
        raise ValueError(f"Expected one {key}_VER in scripts/build-sstpc.sh")
    return matches[0]


def version_tuple(version):
    return tuple(map(int, version.split(".")))


def latest_version(key, pinned, releases):
    if not isinstance(releases, list):
        raise ValueError("Invalid release list")
    candidates = []
    for release in releases:
        if not isinstance(release, dict) or not isinstance(release.get("tag_name"), str):
            raise ValueError("Missing release tag")
        if any(release.get(flag) for flag in ("draft", "prerelease", "upcoming_release")):
            continue
        match = re.fullmatch(SOURCES[key][2], release["tag_name"])
        if not match:
            continue
        version = match[1]
        # Follow the pinned OpenSSL LTS branch, independently of newer majors.
        if key == "OPENSSL" and version_tuple(version)[:2] != version_tuple(pinned)[:2]:
            continue
        candidates.append(version)
    if not candidates:
        raise ValueError("No matching stable releases found")
    return max(candidates, key=version_tuple)


def fetch(url):
    result = subprocess.run(
        ["curl", "-q", "-fsSL", "--max-time", "30", "--retry", "2", url + "?per_page=50"],
        stdout=subprocess.PIPE, check=True,
    )
    return json.loads(result.stdout)


def check(script, load=fetch):
    updates = failed = False
    for key, (name, url, _) in SOURCES.items():
        try:
            current = pinned_version(script, key)
            latest = latest_version(key, current, load(url))
        except (ValueError, OSError, subprocess.CalledProcessError) as error:
            print(f"Could not check {name}: {error}", file=sys.stderr)
            failed = True
            continue
        newer = version_tuple(latest) > version_tuple(current)
        print(f"{name}: pinned {current}, latest {latest}" + (" (update available)" if newer else ""))
        updates |= newer
    return 2 if failed else int(updates)


if __name__ == "__main__":
    sys.exit(check((ROOT / "scripts/build-sstpc.sh").read_text()))
