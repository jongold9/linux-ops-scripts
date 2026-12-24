"""Tests for wp-integrity.py against a small tree and a local stand-in for wordpress.org.

Suspicious samples are comments that only look like bad code. None of them would do anything if run.
"""

import functools
import hashlib
import http.server
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest

SCRIPT = pathlib.Path(__file__).parent.parent / "scripts/wp-integrity.py"

CORE = {
    "index.php": "<?php // front page",
    "readme.html": "about",
    "wp-config-sample.php": "<?php // sample",
    "wp-admin/admin.php": "<?php // admin",
    "wp-includes/version.php": "<?php\n$wp_version = '9.9.1';\n",
    "wp-content/plugins/hello.php": "<?php // Plugin Name: Hello",
}
PLUGIN = {
    "shop.php": "<?php\n/* Plugin Name: Shop\n   Version: 2.1 */",
    "lib/cart.php": "<?php // cart",
    "readme.txt": "Shop",
}


def md5(text):
    return hashlib.md5(text.encode()).hexdigest()


class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.startswith("/cut/"):  # the connection breaks in the middle of the answer
            self.send_response(200)
            self.send_header("Content-Length", "1000")
            self.end_headers()
            self.wfile.write(b'{"checksums": {')
        else:
            super().do_GET()


class WpIntegrityTest(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.site = self.tmp / "site"
        self.api = self.tmp / "api"
        for name, text in CORE.items():
            self.write(name, text)
        for name, text in PLUGIN.items():
            self.write(f"wp-content/plugins/shop/{name}", text)
        self.write("wp-config.php", "<?php // settings")
        self.write("wp-content/uploads/index.php", "<?php\n// Silence is golden.\n")
        self.write("wp-content/themes/own/functions.php", "<?php // theme")
        self.publish("core", {"checksums": {name: md5(text) for name, text in CORE.items()}})
        # Several valid hashes for one file is a real case in the wordpress.org API.
        self.publish("shop/2.1.json", {"files": {name: {"md5": ["0", md5(text)]} for name, text in PLUGIN.items()}})
        self.server = http.server.ThreadingHTTPServer(
            ("127.0.0.1", 0), functools.partial(Handler, directory=str(self.api))
        )
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def write(self, name, text):
        path = self.site / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def publish(self, name, data):
        path = self.api / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data if isinstance(data, str) else json.dumps(data))

    def check(self, exit_code, *expected, core="core", **options):
        """Run the script through stdin, as over SSH, and compare the exit code and the output."""
        url = f"http://127.0.0.1:{self.server.server_port}"
        result = subprocess.run(
            [sys.executable, "-", self.site, "--core-url", f"{url}/{core}", "--plugin-url", f"{url}/"],
            input=SCRIPT.read_text(),
            capture_output=True,
            text=True,
            check=False,
            **options,
        )
        self.assertEqual(result.returncode, exit_code, result.stdout + result.stderr)
        self.assertEqual(result.stderr, "")
        for text in expected:
            self.assertIn(text, result.stdout)
        return result.stdout

    def test_clean_tree(self):
        before = {p: p.stat().st_mtime_ns for p in self.site.rglob("*")}
        output = self.check(0, "WordPress 9.9.1", "0 findings, 0 not checked", "wp-content/themes/own")
        self.assertNotIn("hello.php", output)
        self.assertEqual(before, {p: p.stat().st_mtime_ns for p in self.site.rglob("*")})

    def test_modified_core_file(self):
        self.write("wp-admin/admin.php", "<?php // changed")
        self.check(1, "modified:   wp-admin/admin.php")

    def test_modified_sample_configuration(self):
        self.write("wp-config-sample.php", "<?php // changed")
        self.check(1, "modified:   wp-config-sample.php")
        (self.site / "wp-config-sample.php").unlink()
        self.check(0)

    def test_edited_text_file(self):
        self.write("readme.html", "edited")
        self.check(0)

    def test_modified_plugin_file(self):
        self.write("wp-content/plugins/shop/lib/cart.php", "<?php // changed")
        self.check(1, "modified:   wp-content/plugins/shop/lib/cart.php")

    def test_missing_files(self):
        (self.site / "wp-admin/admin.php").unlink()
        (self.site / "wp-content/plugins/shop/lib/cart.php").unlink()
        self.check(1, "missing:    wp-admin/admin.php", "missing:    wp-content/plugins/shop/lib/cart.php")

    def test_replaced_files(self):
        """Something else in the place of an official file is a finding, not an unreadable file."""
        elsewhere = self.tmp / "elsewhere.php"
        elsewhere.write_text("<?php // x")
        for name in ("wp-admin/admin.php", "wp-config-sample.php", "wp-content/plugins/shop/lib/cart.php"):
            path = self.site / name
            for kind, create in {
                "directory": path.mkdir,
                "link": functools.partial(path.symlink_to, elsewhere),
                "pipe": functools.partial(os.mkfifo, path),
            }.items():
                with self.subTest(name=name, kind=kind):
                    original = path.read_text()
                    path.unlink()
                    create()
                    self.check(1, f"replaced:   {name}")
                    path.rmdir() if kind == "directory" else path.unlink()
                    path.write_text(original)

    def test_linked_directory(self):
        (self.site / "wp-admin").rename(self.tmp / "shared")
        (self.site / "wp-admin").symlink_to(self.tmp / "shared")
        output = self.check(3, "NOT CHECKED: wp-admin: symbolic link")
        self.assertNotIn("missing", output)

    def test_unexpected_files(self):
        self.write("wp-includes/cache.txt", "x")
        self.write("wp-info.php", "<?php // x")
        self.write("wp-content/plugins/shop/extra.php", "<?php // x")
        self.write("robots.txt", "x")
        output = self.check(
            1,
            "unexpected: wp-includes/cache.txt",
            "unexpected: wp-info.php",
            "unexpected: wp-content/plugins/shop/extra.php",
        )
        self.assertNotIn("robots.txt", output)

    def test_harmless_differences(self):
        (self.site / "readme.html").unlink()
        self.write("wp-content/plugins/shop/readme.txt", "edited")
        self.write("wp-content/plugins/hello.php", "<?php // Plugin Name: Hello, newer")
        self.check(0)

    def test_php_in_uploads(self):
        self.write("wp-content/uploads/2026/photo.PhP5", "<?php // x")
        self.check(1, "uploads:    wp-content/uploads/2026/photo.PhP5")

    def test_code_after_the_placeholder_comment(self):
        self.write("wp-content/uploads/index.php", "<?php // Silence is golden ?><?php // more code")
        self.check(1, "uploads:    wp-content/uploads/index.php")

    def test_all_unverified_php_is_mentioned(self):
        names = ["cache/a.php", "languages/b.php", "new/deep/er/c.php", "advanced-cache.php", "mu-plugins/d.php"]
        for name in names:
            self.write(f"wp-content/{name}", "<?php // x")
        listed = ["wp-config.php", "wp-content/cache/a.php", "wp-content/languages/b.php", "wp-content/new/deep"]
        self.check(0, *listed, "wp-content/advanced-cache.php", "wp-content/mu-plugins/d.php")

    def test_suspicious_code(self):
        samples = {
            "runs decoded code": "eval( base64_decode('aGVsbG8='));",
            "runs code from the request": "assert($_POST['x']);",
            "shell command from the request": "system($_GET['x']);",
            "function name from the request": "$_GET['x']('y');",
            "includes a file named in the request": "include $_GET['x'];",
            "includes an image or icon as code": "include 'a/favicon.ico';",
            "long run of escaped characters": '"' + r"\x61" * 20 + '"',
        }
        for number, (name, code) in enumerate(samples.items()):
            with self.subTest(name):
                path = f"wp-content/themes/own/{number}.php"
                self.write(path, f"<?php\n// {code}")
                self.check(1, f"suspicious: {path}:2: {name}")

    def test_official_file_that_matches_a_pattern(self):
        odd = "<?php // eval(base64_decode('aGVsbG8='));"
        self.write("wp-includes/odd.php", odd)
        self.publish(
            "core", {"checksums": {name: md5(text) for name, text in {**CORE, "wp-includes/odd.php": odd}.items()}}
        )
        self.check(0)

    def test_core_checksums_unavailable(self):
        for case, content in {
            "missing": None,
            "unknown version": {"checksums": False},
            "empty": {"checksums": {}},
            "not JSON": "<html>busy</html>",
            "other format": {"checksums": {"index.php": {"crc": "1"}}},
        }.items():
            with self.subTest(case):
                if content is None:
                    (self.api / "core").unlink()
                else:
                    self.publish("core", content)
                self.check(3, "NOT CHECKED: core")

    def test_server_unreachable(self):
        self.server.shutdown()
        self.server.server_close()
        self.check(3, "NOT CHECKED: core", "NOT CHECKED: plugin shop 2.1")

    def test_download_cut_off(self):
        self.check(3, "NOT CHECKED: core: checksum download failed", core="cut/core")

    def test_plugin_without_checksums(self):
        (self.api / "shop/2.1.json").unlink()
        self.check(3, "NOT CHECKED: plugin shop 2.1: not on wordpress.org")

    def test_findings_win_over_not_checked(self):
        (self.api / "shop/2.1.json").unlink()
        self.write("wp-admin/admin.php", "<?php // changed")
        self.check(1, "NOT CHECKED: plugin shop", "modified:   wp-admin/admin.php")

    def test_core_without_version(self):
        self.write("wp-includes/version.php", "<?php")
        self.check(3, "NOT CHECKED: core: no version")

    def test_symbolic_links_and_special_files(self):
        (self.site / "wp-content/uploads/link").symlink_to("/etc")
        os.mkfifo(self.site / "wp-content/uploads/pipe.php")  # opening it would block forever
        self.check(3, "NOT CHECKED: wp-content/uploads/link: symbolic link", timeout=20)

    @unittest.skipIf(shutil.which("runuser") is None or os.geteuid() != 0, "needs root and runuser")
    def test_unreadable_file(self):
        self.tmp.chmod(0o755)
        (self.site / "wp-admin/admin.php").chmod(0o600)
        self.check(3, "NOT CHECKED: wp-admin/admin.php: Permission denied", user="nobody", cwd="/")

    @unittest.skipIf(shutil.which("runuser") is None or os.geteuid() != 0, "needs root and runuser")
    def test_directory_that_can_only_be_listed(self):
        self.tmp.chmod(0o755)
        (self.site / "wp-admin").chmod(0o744)
        self.check(3, "NOT CHECKED: wp-admin/admin.php: Permission denied", user="nobody", cwd="/")

    def test_control_characters_in_names(self):
        self.write("wp-includes/\x1b[2Jx.php", "<?php")
        self.assertNotIn("\x1b", self.check(1, r"wp-includes/\x1b[2Jx.php"))

    def test_php_is_never_started(self):
        (self.tmp / "bin").mkdir()
        fake = self.tmp / "bin/php"
        fake.write_text(f"#!/bin/sh\ntouch {self.tmp}/started\n")
        fake.chmod(0o755)
        self.check(0, env={"PATH": f"{self.tmp}/bin:{os.environ['PATH']}"})
        self.assertFalse((self.tmp / "started").exists())

    def test_wrong_directory(self):
        result = subprocess.run([sys.executable, SCRIPT, self.tmp], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
