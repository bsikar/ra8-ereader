#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Repository hygiene gate for `bsikar/ra8-ereader`:
- `<= 1000` production lines for `.zig` (lines before first top-level `test`)
  and `<= 1000` total lines for `.py` scripts
- Zero `pub ` declarations after the first top-level `test` block in `.zig`
- Zero Go-style `*_test.zig` filenames (keep unit tests inline and drop `_test` from standalone suites)
- 100% 7-bit ASCII across text/source/docs files
- Zero test-section divider banners
- Zero PII / RFC1918 / CGNAT IPv4 addresses or private-key markers
- Zero legacy branding tokens
- Valid well-formed XML on all `.svg` assets
"""

from __future__ import annotations

import argparse
import contextlib
import io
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
    "zig-pkg",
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

_OCT = r"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)"

PRIVATE_IP_RE = re.compile(
    rf"\b(?:"
    rf"10\.{_OCT}\.{_OCT}\.{_OCT}|"
    rf"192\.168\.{_OCT}\.{_OCT}|"
    rf"172\.(?:1[6-9]|2\d|3[01])\.{_OCT}\.{_OCT}|"
    rf"100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.{_OCT}\.{_OCT}"
    rf")\b"
)

PRIVATE_KEY_MARKERS = (
    "-----BEGIN " + "PRIVATE KEY-----",
    "-----BEGIN " + "RSA PRIVATE KEY-----",
    "-----BEGIN " + "EC PRIVATE KEY-----",
    "-----BEGIN " + "OPENSSH PRIVATE KEY-----",
)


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
        if any(marker in line for marker in PRIVATE_KEY_MARKERS):
            violations.append(
                Violation(
                    path=rel,
                    rule="no-secrets",
                    detail="private key material marker detected",
                    line=line_no,
                )
            )
        for ip_match in PRIVATE_IP_RE.finditer(line):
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
        if path.name.endswith("_test.zig"):
            violations.append(
                Violation(
                    path=rel,
                    rule="no-test-suffix",
                    detail="Go-style *_test.zig filename is forbidden; inline unit tests or drop _test suffix",
                    line=1,
                )
            )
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

        # 8. Malformed SVG XML and non-<svg> root element rejected.
        bad_svg = root / "docs" / "broken.svg"
        bad_svg.write_text("<svg><rect></svg>\n", encoding="ascii")
        assert any(v.rule == "svg-xml" for v in check_file(root, bad_svg))
        bad_svg.write_text("<html><body>not svg</body></html>\n", encoding="ascii")
        assert any(v.rule == "svg-xml" for v in check_file(root, bad_svg))
        bad_svg.unlink()

        # 9. Private key markers (PEM/RSA/EC/OpenSSH) rejected.
        secret_file = root / "src" / "key.txt"
        for marker in PRIVATE_KEY_MARKERS:
            secret_file.write_text(marker + "\n", encoding="ascii")
            assert any(v.rule == "no-secrets" for v in check_file(root, secret_file))
        secret_file.unlink()

        # 10. Multiple private IPs on one line caught; public IPs & invalid octets ignored.
        multi_ip = root / "src" / "ips.txt"
        multi_ip.write_text(
            f"{'.'.join(('10', '0', '0', '1'))} {'.'.join(('172', '16', '5', '4'))} "
            f"{'.'.join(('8', '8', '8', '8'))} {'.'.join(('10', '999', '0', '1'))}\n",
            encoding="ascii",
        )
        multi_viols = [
            v for v in check_file(root, multi_ip) if v.rule == "no-private-ip"
        ]
        assert len(multi_viols) == 2, f"expected 2 IP violations, got {multi_viols}"
        multi_ip.unlink()

        # 11. >1000 lines in .py rejected.
        big_py = root / "src" / "big.py"
        big_py.write_text("x = 1\n" * (MAX_PROD_LINES + 2), encoding="ascii")
        assert any(v.rule == "file-size" for v in check_file(root, big_py))
        big_py.unlink()

        # 12. Vendored zig-pkg cache directory is skipped cleanly.
        zig_pkg = root / "zig-pkg" / "dep"
        zig_pkg.mkdir(parents=True)
        (zig_pkg / "vendored.zig").write_bytes(b"// non-ascii \xe2\x80\x94\n")
        scanned_after, viols_after = check_repo(root)
        assert scanned_after == 2 and not viols_after

        # 13. Deterministic --json CLI output & exit codes (0 clean, 1 violation).
        buf1, buf2 = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf1):
            rc1 = main(["--root", str(root), "--json"])
        with contextlib.redirect_stdout(buf2):
            rc2 = main(["--root", str(root), "--json"])
        assert rc1 == 0 and rc2 == 0 and buf1.getvalue() == buf2.getvalue()
        parsed_ok = json.loads(buf1.getvalue())
        assert parsed_ok["files_scanned"] == 2 and parsed_ok["violation_count"] == 0

        bad_cli = root / "src" / "bad_cli.zig"
        bad_cli.write_bytes(b"// \xc3\xa9\n")
        buf_bad = io.StringIO()
        with contextlib.redirect_stdout(buf_bad):
            rc_bad = main(["--root", str(root), "--json"])
        assert rc_bad == 1
        assert json.loads(buf_bad.getvalue())["violation_count"] == 1
        bad_cli.unlink()

        # 14. Go-style *_test.zig filename rejected.
        bad_suffix = root / "src" / "legacy_test.zig"
        bad_suffix.write_text('test "ok" {}\n', encoding="ascii")
        assert any(v.rule == "no-test-suffix" for v in check_file(root, bad_suffix))
        bad_suffix.unlink()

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
                sort_keys=True,
                ensure_ascii=True,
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
