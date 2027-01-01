"""Exercise zlinter static analysis and baseline enforcement."""
import sys
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/lint"))
from run import report  # noqa: E402
from test_baseline import BaselineTests, ReportRetryTests  # noqa: E402
from test_lazy_import import LazyImportTests  # noqa: E402

__all__ = [
    "BaselineTests",
    "LazyImportTests",
    "LintTests",
    "ReportRetryTests",
]


class LintTests(unittest.TestCase):
    def test_new_debt_fails_and_prune_cannot_accept_it(self):
        baseline = ROOT / "tools/lint/baseline.json"
        before = baseline.read_bytes()
        with tempfile.TemporaryDirectory(prefix="lint-regression-", dir=ROOT / "tools") as temporary:
            path = Path(temporary) / "new_debt.zig"
            path.write_text("pub fn f(e: anyerror!void) void { e catch {}; }\n")
            for extra in ([], ["--prune-baseline"]):
                result = subprocess.run([sys.executable, "-B", str(ROOT / "tools/lint/run.py"),
                                         "--zig", ZIG, *extra], cwd=ROOT, capture_output=True, timeout=600)
                self.assertEqual(1, result.returncode, result.stderr.decode())
                self.assertIn(b"no_swallow_error", result.stdout)
                self.assertEqual(before, baseline.read_bytes())

    def test_syntax_errors_cannot_be_baselined(self):
        with tempfile.TemporaryDirectory(prefix=".lint-invalid-", dir=ROOT / "tests") as temporary:
            directory = Path(temporary)
            (directory / "broken.zig").write_text("pub fn {\n")
            with self.assertRaises((ValueError, RuntimeError)):
                report(ZIG, [directory])


if __name__ == "__main__":
    at = sys.argv.index("--zig")
    ZIG = sys.argv[at + 1]
    LazyImportTests.zig = ZIG
    del sys.argv[at:at + 2]
    unittest.main()
