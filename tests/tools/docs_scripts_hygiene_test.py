"""Regression checks for repository docs links, SVG diagrams, example recipes, and hygiene."""

from __future__ import annotations

import importlib.util
import re
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LINK_RE = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
IMG_RE = re.compile(r'<img\b[^>]*\bsrc="([^"]+)"')
BADGE_RE = re.compile(
    r"img\.shields\.io|github\.com/bsikar/ra8-emulator/actions/workflows/"
)
PRIVATE_IP_RE = re.compile(
    r"\b(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01])|"
    r"100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7]))\.\d{1,3}\.\d{1,3}\b"
)


class DocsScriptsHygieneTests(unittest.TestCase):
    def test_readme_and_docs_relative_links_and_images_resolve(self) -> None:
        docs = [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]
        missing: list[str] = []
        for md in docs:
            text = md.read_text(encoding="utf-8")
            for pattern in (LINK_RE, IMG_RE):
                for match in pattern.finditer(text):
                    target = match.group(1).strip()
                    if not target or target.startswith(
                        ("http://", "https://", "mailto:", "#")
                    ):
                        continue
                    path_part = target.split("#", 1)[0]
                    if path_part and not (md.parent / path_part).resolve().exists():
                        missing.append(f"{md.relative_to(ROOT)} -> {target}")
        self.assertEqual([], missing, f"broken doc references: {missing}")

    def test_readme_keeps_eight_badges(self) -> None:
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        badge_lines = [line for line in readme.splitlines() if BADGE_RE.search(line)]
        self.assertEqual(8, len(badge_lines))

    def test_diagram_svgs_parse_as_valid_xml(self) -> None:
        svgs = sorted((ROOT / "docs/diagrams").glob("*.svg"))
        self.assertGreaterEqual(len(svgs), 6)
        for svg in svgs:
            root = ET.parse(svg).getroot()
            self.assertTrue(
                root.tag.endswith("svg"), f"unexpected root tag in {svg.name}"
            )

    def test_examples_build_recipes_reference_existing_files(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "examples_build", ROOT / "examples/build.py"
        )
        self.assertIsNotNone(spec)
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertGreaterEqual(len(module.RECIPES), 20)
        base = ROOT / "examples"
        for name, recipe in module.RECIPES.items():
            for key in ("source", "script", "startup"):
                if key in recipe:
                    target = base / recipe[key]
                    self.assertTrue(target.exists(), f"{name}: missing {key} {target}")

    def test_docs_and_examples_have_no_test_banners_or_private_ips(self) -> None:
        targets = [
            ROOT / "README.md",
            *sorted((ROOT / "docs").glob("*.md")),
            *sorted((ROOT / "examples").rglob("*.zig")),
            *sorted((ROOT / "examples").rglob("*.py")),
            *sorted((ROOT / "tests/tools").glob("*.py")),
            *sorted((ROOT / "tests/tools").glob("*.sh")),
        ]
        for path in targets:
            text = path.read_text(encoding="utf-8")
            banner = "// " + "--- tests ---"
            self.assertNotIn(banner, text, str(path.relative_to(ROOT)))
            if path.name != "docs_scripts_hygiene_test.py":
                self.assertIsNone(
                    PRIVATE_IP_RE.search(text),
                    f"private IP in {path.relative_to(ROOT)}",
                )


if __name__ == "__main__":
    unittest.main()
