#!/usr/bin/env python3
"""Check that a test filter cannot leave a Win32 runtime file's tests out.

Zig compiles a file's tests only once analyzed code refers to the file, and
with -Dtest-filter a named test that does not match is not analyzed. A file
that only such tests reach is then dropped from the test executable without
a warning, and a filter for one of its own tests runs nothing. An unnamed
test block is always analyzed, so src/apprt/win32.zig names every file with
tests in one. This reads the sources; it builds nothing.
"""
from pathlib import Path
import re
import unittest


REPO = Path(__file__).resolve().parents[2]
ROOT = REPO / "src" / "apprt" / "win32.zig"
RUNTIME = REPO / "src" / "apprt" / "win32"

UNNAMED_TEST = re.compile(r"^test \{\n(.*?)^\}", re.MULTILINE | re.DOTALL)
IMPORT = re.compile(r'@import\("([^"]+\.zig)"\)')
DISCARD = re.compile(r"^\s*_ = (\w+);", re.MULTILINE)
TEST = re.compile(r"^test\b", re.MULTILINE)


def referenced(source: Path) -> set[Path]:
    """The files that the unnamed test blocks of `source` refer to."""
    text = source.read_text(encoding="utf-8")
    found = set()
    for body in UNNAMED_TEST.findall(text):
        paths = IMPORT.findall(body)
        # `_ = Name;` refers to a file through `const Name = @import(...)`.
        for name in DISCARD.findall(body):
            alias = re.search(
                rf'^(?:pub )?const {name} = @import\("([^"]+\.zig)"\);',
                text,
                re.MULTILINE,
            )
            if alias:
                paths.append(alias.group(1))
        found.update((source.parent / path).resolve() for path in paths)
    return found


def discovered() -> set[Path]:
    """Every file reached from the root through unnamed test blocks."""
    seen = set()
    pending = [ROOT.resolve()]
    while pending:
        source = pending.pop()
        if source in seen or not source.is_file():
            continue
        seen.add(source)
        pending.extend(referenced(source))
    return seen


class TestDiscovery(unittest.TestCase):
    def test_every_runtime_file_with_tests_is_named(self):
        with_tests = {
            path.resolve()
            for path in RUNTIME.glob("*.zig")
            if TEST.search(path.read_text(encoding="utf-8"))
        }
        self.assertIn((RUNTIME / "Surface.zig").resolve(), with_tests)
        missing = sorted(path.name for path in with_tests - discovered())
        self.assertEqual(
            [],
            missing,
            "name these files in an unnamed test block that "
            "src/apprt/win32.zig reaches, or a test filter can drop their tests",
        )


if __name__ == "__main__":
    unittest.main()
