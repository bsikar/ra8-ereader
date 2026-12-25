#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Repository hygiene gate for `bsikar/ra8-ereader`:
- `<= 1000` production lines for `.zig` (lines before first top-level `test`)
  and `<= 1000` total lines for `.py` scripts
- Zero `pub ` declarations after the first top-level `test` block in `.zig`
- 100% 7-bit ASCII across text/source/docs files
- Zero test-section divider banners
- Zero PII / RFC1918 / CGNAT IPv4 addresses or private-key markers
- Zero legacy branding tokens
- Valid well-formed XML on all `.svg` assets
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import asdict, dataclass
from pathlib import Path

MAX_PROD_LINES = 1000

SKIP_DIRS = {
    ".git",
    ".zig-cache",
    "zig-out",
    "__pycache__",
    ".pytest_cache",
    ".ruff_cache",
}

TEXT_EXTENSIONS = {
    ".zig",
    ".zon",
    ".py",
    ".md",
    ".svg",
    ".json",
    ".yml",
    ".yaml",
    ".txt",
    ".ld",
    ".sh",
}

TEST_START_RE = re.compile(r"^test(?:\s|\{)")

# Constructed via concatenation so this script does not contain forbidden literals verbatim.
BANNED_BANNERS = (
    "/" + "/ --- " + "tests ---",
    "/" + "/ ---- " + "Tests ----",
)

BANNED_BRANDING_RE = re.compile(
    r"\b(?:" + "rev" + r"_1|" + "ra8" + r"_os)\b",
    re.IGNORECASE,
)

PRIVATE_IP_RE = re.compile(
    r"\b(?:"
    r"10\.\d{1,3}\.\d{1,3}\.\d{1,3}|"
    r"192\.168\.\d{1,3}\.\d{1,3}|"
    r"172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|"
    r"100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}"
    r")\b"
)

PRIVATE_KEY_MARKER = "-----BEGIN " + "PRIVATE KEY-----"
RSA_KEY_MARKER = "-----BEGIN " + "RSA PRIVATE KEY-----"


@dataclass
class Violation:
    path: str
    rule: str
    detail: str
    line: int = 0


def _iter_repo_files(root: Path) -> list[Path]:
    found: list[Path] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        rel_parts = path.relative_to(root).parts
        if any(part in SKIP_DIRS for part in rel_parts):
            continue
        if path.suffix.lower() in TEXT_EXTENSIONS:
            found.append(path)
    return found


def check_file(root: Path, path: Path) -> list[Violation]:
    """Run all hygiene rules against a single repository file."""
    rel = path.relative_to(root).as_posix()
    violations: list[Violation] = []
    raw = path.read_bytes()

    for idx, byte_val in enumerate(raw):
        if byte_val > 0x7F:
            line_no = raw[:idx].count(b"\n") + 1
            violations.append(
                Violation(
                    path=rel,
                    rule="ascii-only",
                    detail=f"non-ASCII byte 0x{byte_val:02x}",
                    line=line_no,
                )
            )
            break

    text = raw.decode("ascii", errors="ignore")
    lines = text.splitlines()

    for line_no, line in enumerate(lines, 1):
        for banner in BANNED_BANNERS:
            if banner in line:
                violations.append(
                    Violation(
                        path=rel,
                        rule="no-test-banner",
                        detail="forbidden test section banner",
                        line=line_no,
                    )
                )
        if PRIVATE_KEY_MARKER in line or RSA_KEY_MARKER in line:
            violations.append(
                Violation(
                    path=rel,
                    rule="no-secrets",
                    detail="private key material marker detected",
                    line=line_no,
                )
            )
        ip_match = PRIVATE_IP_RE.search(line)
        if ip_match:
            violations.append(
                Violation(
                    path=rel,
                    rule="no-private-ip",
                    detail=f"RFC1918/CGNAT IP literal {ip_match.group(0)}",
                    line=line_no,
                )
            )
        brand_match = BANNED_BRANDING_RE.search(line)
        if brand_match:
            violations.append(
                Violation(
                    path=rel,
                    rule="no-legacy-branding",
                    detail=f"legacy branding token {brand_match.group(0)!r}",
                    line=line_no,
                )
            )

    suffix = path.suffix.lower()
    if suffix == ".zig":
        first_test_line: int | None = None
        for line_no, line in enumerate(lines, 1):
            if first_test_line is None and TEST_START_RE.match(line):
                first_test_line = line_no
            elif first_test_line is not None and line.startswith("pub "):
                violations.append(
                    Violation(
                        path=rel,
                        rule="no-pub-after-test",
                        detail="pub declaration appears after first test block",
                        line=line_no,
                    )
                )
        prod_lines = (
            (first_test_line - 1) if first_test_line is not None else len(lines)
        )
        if prod_lines > MAX_PROD_LINES:
            violations.append(
                Violation(
                    path=rel,
                    rule="file-size",
                    detail=f"{prod_lines} production lines exceeds {MAX_PROD_LINES}",
                    line=MAX_PROD_LINES,
                )
            )
    elif suffix == ".py":
        if len(lines) > MAX_PROD_LINES:
            violations.append(
                Violation(
                    path=rel,
                    rule="file-size",
                    detail=f"{len(lines)} lines exceeds {MAX_PROD_LINES}",
                    line=MAX_PROD_LINES,
                )
            )
    elif suffix == ".svg":
        try:
            elem = ET.fromstring(raw)
            tag = elem.tag.rsplit("}", 1)[-1]
            if tag != "svg":
                violations.append(
                    Violation(
                        path=rel,
                        rule="svg-xml",
                        detail=f"expected root <svg>, got <{tag}>",
                        line=1,
                    )
                )
        except ET.ParseError as exc:
            violations.append(
                Violation(
                    path=rel,
                    rule="svg-xml",
                    detail=f"malformed SVG XML: {exc}",
                    line=1,
                )
            )

    return violations


def check_repo(root: Path) -> tuple[int, list[Violation]]:
    """Scan all eligible files under `root` and return (files_scanned, violations)."""
    files = _iter_repo_files(root)
    all_violations: list[Violation] = []
    for path in files:
        all_violations.extend(check_file(root, path))
    return len(files), all_violations


def run_selftest() -> int:
    """Run adversarial self-tests covering every hygiene rule."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "src").mkdir()
        (root / "docs").mkdir()

        # 1. Clean repo passes.
        (root / "src" / "clean.zig").write_text(
            'pub const x: u32 = 1;\ntest "ok" {}\n',
            encoding="ascii",
        )
        (root / "docs" / "ok.svg").write_text(
            '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>\n',
            encoding="ascii",
        )
        scanned, viols = check_repo(root)
        assert scanned == 2 and not viols, f"clean repo failed: {viols}"

        # 2. >1000 production lines in .zig rejected.
        big_zig = root / "src" / "big.zig"
        big_zig.write_text(
            "const a: u8 = 0;\n" * (MAX_PROD_LINES + 5), encoding="ascii"
        )
        v_big = check_file(root, big_zig)
        assert any(v.rule == "file-size" for v in v_big)
        big_zig.unlink()

        # 3. pub after test rejected.
        pub_after = root / "src" / "pub_after.zig"
        pub_after.write_text('test "t" {}\npub const bad: u8 = 1;\n', encoding="ascii")
        assert any(v.rule == "no-pub-after-test" for v in check_file(root, pub_after))
        pub_after.unlink()

        # 4. Non-ASCII byte rejected.
        non_ascii = root / "src" / "utf8.zig"
        non_ascii.write_bytes(b"// cafe\xc3\xa9\n")
        assert any(v.rule == "ascii-only" for v in check_file(root, non_ascii))
        non_ascii.unlink()

        # 5. Forbidden test banner rejected.
        banner = root / "src" / "banner.zig"
        banner.write_text(BANNED_BANNERS[0] + "\n", encoding="ascii")
        assert any(v.rule == "no-test-banner" for v in check_file(root, banner))
        banner.unlink()

        # 6. RFC1918 and CGNAT IP literals rejected.
        priv_ip = root / "src" / "ip.zig"
        priv_ip.write_text(
            f"// {'.'.join(('192', '168', '1', '10'))} {'.'.join(('100', '64', '0', '1'))}\n",
            encoding="ascii",
        )
        ip_viols = [v for v in check_file(root, priv_ip) if v.rule == "no-private-ip"]
        assert ip_viols
        priv_ip.unlink()

        # 7. Legacy branding rejected.
        brand = root / "docs" / "brand.md"
        brand.write_text(
            f"Old {'rev' + '_1'} and {'ra8' + '_os'} names.\n", encoding="ascii"
        )
        assert any(v.rule == "no-legacy-branding" for v in check_file(root, brand))
        brand.unlink()

        # 8. Malformed SVG XML rejected.
        bad_svg = root / "docs" / "broken.svg"
        bad_svg.write_text("<svg><rect></svg>\n", encoding="ascii")
        assert any(v.rule == "svg-xml" for v in check_file(root, bad_svg))
        bad_svg.unlink()

    print("check_ereader_hygiene.py --selftest: ALL PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Check ra8-ereader repository hygiene."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory to scan",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON report")
    parser.add_argument(
        "--selftest", action="store_true", help="Run built-in self-tests"
    )
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    scanned, violations = check_repo(args.root)
    if args.json:
        print(
            json.dumps(
                {
                    "root": str(args.root),
                    "files_scanned": scanned,
                    "violation_count": len(violations),
                    "violations": [asdict(v) for v in violations],
                },
                indent=2,
            )
        )
    else:
        print(
            f"check_ereader_hygiene: {scanned} files scanned, {len(violations)} violation(s)"
        )
        for v in violations:
            loc = f"{v.path}:{v.line}" if v.line else v.path
            print(f"  FAIL [{v.rule}] {loc}: {v.detail}", file=sys.stderr)

    return 0 if not violations else 1


if __name__ == "__main__":
    raise SystemExit(main())
