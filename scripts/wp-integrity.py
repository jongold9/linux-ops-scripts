#!/usr/bin/env python3
"""Compare a WordPress tree with the official wordpress.org checksums. Read-only.

    ssh root@host 'python3 - /var/www/site' < wp-integrity.py

Files are only read as data: no PHP is executed and WordPress is not loaded, so a
compromised site cannot influence the result through its own code.

Exit codes:
  0  everything that has official checksums was compared and nothing was found
  1  findings: modified, missing, unexpected or suspicious files
  2  wrong arguments
  3  no findings, but something could not be checked
"""

import argparse
import hashlib
import http.client
import json
import os
import pathlib
import re
import stat
import sys
import urllib.error
import urllib.parse
import urllib.request

CORE_URL = "https://api.wordpress.org/core/checksums/1.0/"
PLUGIN_URL = "https://downloads.wordpress.org/plugin-checksums/"

PHP_NAME = re.compile(r"\.(php\d?|phtml|pht|phar)$", re.I)
# Placeholder that stops directory listings. Harmless and very common in uploads. No "?" in the comment:
# "?>" would end it and start new code on the same line.
SILENCE = re.compile(rb"\s*<\?php\s*(//[^\n?]*golden[^\n?]*)?\s*(\?>)?\s*", re.I)
MAX_SCAN = 10 * 1024 * 1024

# Files that are never run may differ. Files that administrators routinely delete may be absent.
EDITABLE_CORE = {"license.txt", "readme.html"}
OPTIONAL_CORE = EDITABLE_CORE | {"wp-config-sample.php"}
OPTIONAL_PLUGIN = {"readme.txt", "readme.md"}

INPUT = rb"\$_(?:GET|POST|REQUEST|COOKIE)\b"
DECODERS = rb"(?:base64_decode|gzinflate|gzuncompress|gzdecode|str_rot13|hex2bin|strrev)"
PATTERNS = [
    (name, re.compile(regex, re.I))
    for name, regex in (
        ("runs decoded code", rb"\b(?:eval|assert)\s*\(\s*@?\s*" + DECODERS + rb"\s*\("),
        ("runs code from the request", rb"\b(?:eval|assert)\s*\(\s*[^;]{0,80}" + INPUT),
        (
            "shell command from the request",
            rb"\b(?:system|exec|shell_exec|passthru|popen|proc_open)\s*\(\s*[^;]{0,80}" + INPUT,
        ),
        ("function name from the request", INPUT + rb"\s*\[[^\]]{1,40}\]\s*\("),
        ("includes a file named in the request", rb"\b(?:include|require)(?:_once)?\b[^;\n]{0,80}" + INPUT),
        (
            "includes an image or icon as code",
            rb"\b(?:include|require)(?:_once)?\b[^;\n]{0,200}\.(?:ico|jpe?g|png|gif)\b",
        ),
        ("long run of escaped characters", rb"(?:\\x[0-9a-f]{2}){20}"),
    )
]


class Report:
    def __init__(self):
        self.findings = []
        self.not_checked = []
        self.no_checksums = set()

    def print(self):
        # File names come from a possibly hostile tree, so control characters must not reach the terminal.
        def clean(text):
            return "".join(c if c.isprintable() else c.encode("unicode_escape", "surrogatepass").decode() for c in text)

        for kind, path in sorted(self.findings):
            print(f"{kind + ':':<12}{clean(path)}")
        for path, reason in sorted(self.not_checked):
            print(f"{'NOT CHECKED:':<13}{clean(path)}: {clean(reason)}")
        if self.no_checksums:
            print("No official checksums exist for these, only scanned for suspicious code:")
            for path in sorted(self.no_checksums):
                print(f"  {clean(path)}")
        print(f"\n{len(self.findings)} findings, {len(self.not_checked)} not checked")

    def exit_code(self):
        return 1 if self.findings else 3 if self.not_checked else 0


def get_json(url):
    request = urllib.request.Request(url, headers={"User-Agent": "wp-integrity"})
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)


def fetch_checksums(url, key):
    """Return ({path: hashes}, None) or (None, reason). An empty or odd answer is a failure, never "no files"."""
    try:
        files = get_json(url).get(key)
        if not files:
            return None, "wordpress.org has no checksums for this version"
        files = {path: hashes if isinstance(hashes, dict) else {"md5": hashes} for path, hashes in files.items()}
        if not all("md5" in hashes or "sha256" in hashes for hashes in files.values()):
            return None, "checksum list has an unknown format"
        return files, None
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None, "not on wordpress.org in this version (commercial, custom or withdrawn)"
        return None, f"checksum download failed: {error}"
    except (OSError, ValueError, AttributeError, http.client.HTTPException) as error:
        return None, f"checksum download failed: {error}"


def matches(path, hashes):
    """Compare a file with its published hashes; some files have several valid ones."""
    algorithm = "sha256" if "sha256" in hashes else "md5"
    expected = hashes[algorithm]
    digest = hashlib.new(algorithm)
    with open(path, "rb") as file:
        while chunk := file.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest() in (expected if isinstance(expected, list) else [expected])


def read_text(path, limit=65536):
    with open(path, "rb") as file:
        return file.read(limit).decode("utf-8", "replace")


def list_files(root, report):
    """Return regular files relative to root. Anything that is skipped is reported."""
    files = []

    def unreadable(error):
        report.not_checked.append((os.path.relpath(error.filename, root), error.strerror))

    for folder, folders, names in os.walk(root, onerror=unreadable):
        for name in folders + names:
            path = os.path.join(folder, name)
            relative = os.path.relpath(path, root)
            try:
                mode = os.lstat(path).st_mode
            except FileNotFoundError:  # a live site deletes cache files at any time
                continue
            except OSError as error:
                report.not_checked.append((relative, error.strerror))
                continue
            if stat.S_ISLNK(mode):
                report.not_checked.append((relative, "symbolic link, not followed"))
            elif stat.S_ISREG(mode):
                files.append(relative)
            elif not stat.S_ISDIR(mode):
                report.not_checked.append((relative, "not a regular file"))
    return files


def compare(root, files, checksums, prefix, editable, report):
    """Compare files with checksums. Returns the verified ones and the ones that are not in the list."""
    verified, unlisted = set(), []
    for path in files:
        hashes = checksums.get(path[len(prefix) :])
        if hashes is None:
            unlisted.append(path)
            continue
        try:
            if matches(os.path.join(root, path), hashes):
                verified.add(path)
            elif path[len(prefix) :] not in editable:
                report.findings.append(("modified", path))
        except OSError as error:
            report.not_checked.append((path, error.strerror))
    return verified, unlisted


def report_missing(root, files, checksums, prefix, optional, report):
    """Report official files that are gone, or whose place is taken by a directory, link or device."""
    present = set(files)
    skipped = {path for path, _ in report.not_checked}
    for path in (prefix + name for name in checksums):
        if path in present or any(str(parent) in skipped for parent in pathlib.PurePath(path).parents):
            continue  # below a skipped directory nothing is known, and that is already reported
        try:
            os.lstat(os.path.join(root, path))
            report.findings.append(("replaced", path))
        except (FileNotFoundError, NotADirectoryError):
            if path[len(prefix) :] not in optional:
                report.findings.append(("missing", path))
        except OSError:
            pass  # list_files has reported it as not checked


def check_core(root, files, base_url, report):
    try:
        version_file = read_text(os.path.join(root, "wp-includes/version.php"))
    except OSError as error:
        report.not_checked.append(("core", f"cannot read wp-includes/version.php: {error.strerror}"))
        return set()
    version = re.search(r"^\$wp_version\s*=\s*'([^']+)'", version_file, re.M)
    if not version:
        report.not_checked.append(("core", "no version in wp-includes/version.php"))
        return set()
    locale = re.search(r"^\$wp_local_package\s*=\s*'([^']+)'", version_file, re.M)
    query = {"version": version[1], "locale": locale[1] if locale else "en_US"}
    print(f"WordPress {version[1]} ({query['locale']})")
    checksums, problem = fetch_checksums(f"{base_url}?{urllib.parse.urlencode(query)}", "checksums")
    if problem:
        report.not_checked.append(("core", problem))
        return set()

    # Bundled themes and plugins are updated separately from core, so a difference there means nothing.
    # A match still proves that the file is official. Files without a match are listed at the end.
    content = {path: hashes for path, hashes in checksums.items() if path.startswith("wp-content/")}
    core = {path: hashes for path, hashes in checksums.items() if path not in content}
    verified, _ = compare(root, [f for f in files if f in content], content, "", set(content), report)
    own, unlisted = compare(
        root, [f for f in files if not f.startswith("wp-content/")], core, "", EDITABLE_CORE, report
    )
    report_missing(root, files, core, "", OPTIONAL_CORE, report)
    for path in unlisted:
        in_core_folder = path.startswith(("wp-admin/", "wp-includes/"))
        if in_core_folder or (PHP_NAME.search(path) and path != "wp-config.php"):
            report.findings.append(("unexpected", path))
    return verified | own


def plugin_version(root, slug, files):
    """Read the version from the plugin header the way WordPress does."""
    prefix = f"wp-content/plugins/{slug}/"
    top_level = [f for f in files if f.endswith(".php") and "/" not in f[len(prefix) :]]
    for path in sorted(top_level, key=lambda f: (f != f"{prefix}{slug}.php", f)):
        header = read_text(os.path.join(root, path), 8192)
        if re.search(r"^[ \t/*#@]*Plugin Name:", header, re.M | re.I):
            version = re.search(r"^[ \t/*#@]*Version:(.*)$", header, re.M | re.I)
            return re.sub(r"\s*(\*/|\?>).*", "", version[1]).strip() if version else None
    return None


def check_plugins(root, files, base_url, report):
    plugins = {}
    for path in files:
        parts = path.split("/")
        if path.startswith("wp-content/plugins/") and len(parts) > 3:
            plugins.setdefault(parts[2], []).append(path)
    verified = set()
    for slug, own_files in sorted(plugins.items()):
        name = f"plugin {slug}"
        try:
            version = plugin_version(root, slug, own_files)
        except OSError as error:
            report.not_checked.append((name, f"cannot read its header: {error.strerror}"))
            continue
        if not version:
            report.not_checked.append((name, "no plugin header with a version"))
            continue
        url = f"{base_url}{urllib.parse.quote(slug, safe='')}/{urllib.parse.quote(version, safe='')}.json"
        checksums, problem = fetch_checksums(url, "files")
        if problem:
            report.not_checked.append((f"{name} {version}", problem))
            continue
        prefix = f"wp-content/plugins/{slug}/"
        good, unlisted = compare(root, own_files, checksums, prefix, OPTIONAL_PLUGIN, report)
        report_missing(root, own_files, checksums, prefix, OPTIONAL_PLUGIN, report)
        report.findings += [("unexpected", path) for path in unlisted]
        verified |= good
    return verified


def scan(root, path, report):
    """Look for uploaded PHP and suspicious code in one file without official checksums."""
    try:
        with open(os.path.join(root, path), "rb") as file:
            code = file.read(MAX_SCAN + 1)
    except OSError as error:
        report.not_checked.append((path, error.strerror))
        return
    if len(code) > MAX_SCAN:
        report.not_checked.append((path, "too large to scan"))
    if path.startswith("wp-content/uploads/") and not SILENCE.fullmatch(code):
        report.findings.append(("uploads", path))
    for name, pattern in PATTERNS:
        if match := pattern.search(code):
            line = code.count(b"\n", 0, match.start()) + 1
            report.findings.append(("suspicious", f"{path}:{line}: {name}"))


def note_no_checksums(files, verified, report):
    """Name all PHP that is neither verified nor reported elsewhere, so that none goes unmentioned."""
    for path in files:
        parts = path.split("/")
        if path in verified or not PHP_NAME.search(path):
            continue
        in_plugin = parts[:2] == ["wp-content", "plugins"] and len(parts) > 3
        if path == "wp-config.php" or (parts[0] == "wp-content" and parts[1] != "uploads" and not in_plugin):
            report.no_checksums.add("/".join(parts[:3]))


def main():
    parser = argparse.ArgumentParser(description="Compare a WordPress tree with the wordpress.org checksums.")
    parser.add_argument("root", help="directory that contains wp-includes")
    parser.add_argument("--core-url", default=CORE_URL, help="core checksum API")
    parser.add_argument("--plugin-url", default=PLUGIN_URL, help="base URL of the plugin checksums")
    args = parser.parse_args()
    if not os.path.isfile(os.path.join(args.root, "wp-includes/version.php")):
        parser.error(f"{args.root} is not a readable WordPress directory")

    report = Report()
    files = list_files(args.root, report)
    verified = check_core(args.root, files, args.core_url, report)
    verified |= check_plugins(args.root, files, args.plugin_url, report)
    # Official files are skipped: core itself legitimately contains code that looks odd.
    for path in files:
        if path not in verified and PHP_NAME.search(path):
            scan(args.root, path, report)
    note_no_checksums(files, verified, report)
    report.print()
    return report.exit_code()


if __name__ == "__main__":
    sys.exit(main())
