"""Exercise the packaging script with a fixture build, without GUI or a compiler."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
BASH = shutil.which("bash")


@unittest.skipUnless(BASH, "bash is required")
class WindowsPackage(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ghostty-package-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "checkout"
        self.scripts = self.root / "dist/windows"
        self.scripts.mkdir(parents=True)
        for name in ("package.sh", "package.ps1"):
            shutil.copy2(REPO / "dist/windows" / name, self.scripts / name)
        (self.root / "LICENSE").write_text("fixture license")
        (self.root / ".gitignore").write_text("zig-out/\ndist/windows/_stage/\ndist/windows/*.zip\n")
        self.payload = self.root / "zig-out"
        self.files = (
            "bin/ghostwin.exe", "bin/conpty.dll", "bin/OpenConsole.exe",
            "share/terminfo/ghostty.terminfo", "share/licenses/conpty/LICENSE.txt",
            "share/ghostty/themes/Fixture Theme",
            "share/ghostty/shell-integration/powershell/ghostty-shell-integration.ps1",
        )
        for name in self.files:
            path = self.payload / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture " + name)
        # Bypass compilation and package.ps1. test_package.ps1 exercises that
        # script with a real build; this tests the wrapper's guards and the
        # arguments it passes, on Linux CI.
        self.commands = Path(self.temp.name) / "commands"
        self.commands.mkdir()
        self.log = Path(self.temp.name) / "powershell-arguments"
        self.build_log = Path(self.temp.name) / "build-arguments"
        for name, contents in {
            "bash": '#!/bin/sh\nprintf "%s\\n" "$@" > "$PACKAGE_TEST_BUILD_LOG"\n',
            # Stand-in for package.ps1: record the arguments, leave a file
            # where the ZIP goes and report the version the way Windows
            # PowerShell does, after other output and with CRLF line ends.
            "powershell.exe": (
                "#!/bin/sh\n"
                'printf "%s\\n" "$@" > "$PACKAGE_TEST_LOG"\n'
                'if [ -n "$PACKAGE_TEST_FAILURE" ]; then\n'
                '    echo "$PACKAGE_TEST_FAILURE" >&2\n'
                "    exit 1\n"
                "fi\n"
                'if [ -n "$PACKAGE_TEST_VERSION" ]; then\n'
                '    : > "$PACKAGE_TEST_OUT/ghostwin-x64-$PACKAGE_TEST_VERSION.zip"\n'
                "fi\n"
                'printf "host output\\r\\n%s\\r\\n" "$PACKAGE_TEST_VERSION"\n'
            ),
            "wslpath": '#!/bin/sh\nprintf "%s\\n" "$2"\n',
        }.items():
            path = self.commands / name
            path.write_text(contents)
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.commands) + os.pathsep + os.environ["PATH"],
                        PACKAGE_TEST_VERSION="1.4.0-dev+abc1234",
                        PACKAGE_TEST_LOG=str(self.log), PACKAGE_TEST_OUT=str(self.scripts),
                        PACKAGE_TEST_BUILD_LOG=str(self.build_log), PACKAGE_TEST_FAILURE="")
        self.git("init", "--quiet")
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "fixture")

    def git(self, *args):
        return subprocess.run(
            ["git", "-c", "user.name=Package Test", "-c", "user.email=package@example.invalid", *args],
            cwd=self.root, capture_output=True, text=True, check=True,
        )

    def package(self, *args):
        return subprocess.run([BASH, str(self.scripts / "package.sh"), *args],
                              cwd=self.root, env=self.env, capture_output=True, text=True)

    def logged_argument(self, name):
        arguments = self.log.read_text().splitlines()
        return arguments[arguments.index(name) + 1]

    def test_development_package_passes_the_build_and_commit(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.logged_argument("-File"), str(self.scripts / "package.ps1"))
        self.assertEqual(self.logged_argument("-BuildDir"), str(self.payload))
        self.assertEqual(self.logged_argument("-OutDir"), str(self.scripts))
        self.assertEqual(self.logged_argument("-Commit"), self.git("rev-parse", "HEAD").stdout.strip())
        self.assertNotIn("-ExpectedVersion", self.log.read_text().splitlines())
        self.assertIn("ghostwin-x64-1.4.0-dev+abc1234.zip", result.stdout)
        self.assertEqual([path.name for path in self.scripts.glob("*.zip")],
                         ["ghostwin-x64-1.4.0-dev+abc1234.zip"])
        self.assertIn("-Doptimize=fast", self.build_log.read_text().splitlines())

    def test_candidate_expects_the_version_with_the_commit(self):
        short = self.git("rev-parse", "--short", "HEAD").stdout.strip()
        self.env["PACKAGE_TEST_VERSION"] = f"1.5.0-rc.1+{short}"
        result = self.package("--candidate", "1.5.0-rc.1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.logged_argument("-ExpectedVersion"), f"1.5.0-rc.1+{short}")
        self.assertIn(f"-Dversion-string=1.5.0-rc.1+{short}", self.build_log.read_text().splitlines())

    def test_missing_resources_fail_before_producing_zip(self):
        for name in self.files:
            with self.subTest(name=name):
                path = self.payload / name
                contents = path.read_bytes()
                path.unlink()
                try:
                    result = self.package()
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Incomplete Windows build", result.stderr)
                    self.assertFalse(list(self.scripts.glob("*.zip")))
                finally:
                    path.write_bytes(contents)

    def test_version_failure_does_not_fall_back_to_a_git_tag(self):
        self.env["PACKAGE_TEST_VERSION"] = ""
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("semantic executable version", result.stderr)
        self.assertFalse(list(self.scripts.glob("*.zip")))

    def test_packaging_failure_stops_the_wrapper_and_shows_the_error(self):
        self.env["PACKAGE_TEST_FAILURE"] = "refused by package.ps1"
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refused by package.ps1", result.stderr)
        self.assertNotIn("Package created", result.stdout)

    def test_release_requires_exact_annotated_tag_and_clean_tree(self):
        result = self.package("--release")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exact annotated", result.stderr)
        self.git("tag", "win-v1.4.0")
        result = self.package("--release")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exact annotated", result.stderr)
        self.git("tag", "-d", "win-v1.4.0")
        self.git("tag", "-a", "win-v1.4.0", "-m", "fixture release")
        (self.root / "LICENSE").write_text("modified license")
        result = self.package("--release")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("clean working tree", result.stderr)

    def test_release_rejects_wrong_binary_version_and_packages_matching_version(self):
        self.git("tag", "-a", "win-v1.4.0", "-m", "fixture release")
        # package.ps1 refuses a mismatch before it writes anything, which
        # test_package.ps1 covers. This is the wrapper's own second check.
        result = self.package("--release")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match release tag", result.stderr)
        self.env["PACKAGE_TEST_VERSION"] = "1.4.0"
        result = self.package("--release")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.scripts / "ghostwin-x64-1.4.0.zip").is_file())
        self.assertEqual(self.logged_argument("-ExpectedVersion"), "1.4.0")

    def test_release_rejects_debug_optimization(self):
        result = self.package("debug", "--release")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fast optimization", result.stderr)


class InstallerId(unittest.TestCase):
    def test_updater_and_installer_agree(self):
        # The updater finds an installed copy by the ID that Setup registers.
        guid = "5AE9D390-71CC-4D51-9D5B-29D1AE546650"
        setup = (REPO / "dist/windows/installer/ghostwin.iss").read_text()
        self.assertIn(f'#define AppGuid "{guid}"', setup)
        product = (REPO / "src/apprt/win32/product.zig").read_text()
        self.assertIn(f'installer_guid = "{guid}"', product)


if __name__ == "__main__":
    unittest.main()
