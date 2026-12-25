#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Deterministic JSON SBOM generator for `bsikar/ra8-ereader`:
- Parses pinned ZON package metadata and dependencies from `build.zig.zon`
- Computes sorted SHA-256 inventory of all EPUBs in `content/library/`
- Produces bit-for-bit reproducible pure-ASCII JSON with zero host paths,
  zero timestamps, and zero PII/RFC1918 literals
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import io
import json
import re
import sys
import tempfile
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1

ZON_FIELD_RE = re.compile(r'\.(\w+)\s*=\s*"([^"]+)"')
ZON_IDENT_RE = re.compile(r"\.name\s*=\s*\.(\w+)")
ZON_FINGERPRINT_RE = re.compile(r"\.fingerprint\s*=\s*(0x[0-9A-Fa-f]+)")
DEP_BLOCK_RE = re.compile(
    r"\.(\w+)\s*=\s*\.\{([^{}]*)\}",
    re.DOTALL,
)
ARCHIVE_SHA_RE = re.compile(r"/archive/([0-9a-fA-F]{7,40})\.tar\.gz$")


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_build_zig_zon(zon_path: Path) -> dict[str, Any]:
    """Extract deterministic package metadata and pinned dependencies from `build.zig.zon`."""
    try:
        text = zon_path.read_text(encoding="ascii")
    except UnicodeDecodeError as exc:
        raise ValueError(f"non-ASCII content in {zon_path.name}: {exc}") from exc

    name_m = ZON_IDENT_RE.search(text)
    fp_m = ZON_FINGERPRINT_RE.search(text)
    ver_m = re.search(r'\.version\s*=\s*"([^"]+)"', text)
    zig_m = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', text)
    if not name_m or not ver_m:
        raise ValueError(f"malformed {zon_path.name}: missing .name or .version")

    deps_idx = text.find(".dependencies")
    deps_list: list[dict[str, Any]] = []
    if deps_idx >= 0:
        brace_start = text.find("{", deps_idx)
        if brace_start < 0:
            raise ValueError(f"malformed {zon_path.name}: .dependencies missing '{{'")
        depth = 0
        brace_end = -1
        for i in range(brace_start, len(text)):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    brace_end = i
                    break
        if brace_end < 0:
            raise ValueError(
                f"malformed {zon_path.name}: unbalanced .dependencies braces"
            )
        deps_body = text[brace_start + 1 : brace_end]
        for m in DEP_BLOCK_RE.finditer(deps_body):
            dep_name = m.group(1)
            body = m.group(2)
            fields = dict(ZON_FIELD_RE.findall(body))
            url = fields.get("url", "")
            sha_m = ARCHIVE_SHA_RE.search(url)
            lazy = ".lazy = true" in body
            deps_list.append(
                {
                    "commit_sha": sha_m.group(1) if sha_m else "",
                    "hash": fields.get("hash", ""),
                    "lazy": lazy,
                    "name": dep_name,
                    "url": url,
                }
            )

    deps_list.sort(key=lambda d: d["name"])
    return {
        "dependencies": deps_list,
        "fingerprint": fp_m.group(1) if fp_m else "",
        "minimum_zig_version": zig_m.group(1) if zig_m else "",
        "name": name_m.group(1) if name_m else "",
        "version": ver_m.group(1) if ver_m else "",
    }


def collect_library_inventory(root: Path) -> dict[str, Any]:
    """Compute sorted SHA-256 inventory over `content/library/*.epub`."""
    lib_dir = root / "content" / "library"
    entries: list[dict[str, Any]] = []
    total_bytes = 0

    if lib_dir.is_dir():
        for epub in sorted(lib_dir.glob("*.epub"), key=lambda p: p.name):
            if not epub.is_file():
                continue
            size_bytes = epub.stat().st_size
            digest = _sha256_file(epub)
            rel_path = f"content/library/{epub.name}"
            entries.append(
                {
                    "path": rel_path,
                    "sha256": digest,
                    "size_bytes": size_bytes,
                }
            )
            total_bytes += size_bytes

    rolling = hashlib.sha256()
    for e in entries:
        rolling.update(
            f"{e['path']}\0{e['sha256']}\0{e['size_bytes']}\n".encode("utf-8")
        )

    return {
        "count": len(entries),
        "entries": entries,
        "manifest_sha256": rolling.hexdigest(),
        "total_bytes": total_bytes,
    }


def generate_sbom(root: Path) -> dict[str, Any]:
    """Generate deterministic JSON-serializable SBOM object for `root`."""
    zon_path = root / "build.zig.zon"
    if not zon_path.is_file():
        raise FileNotFoundError(f"missing {zon_path}")

    pkg = parse_build_zig_zon(zon_path)
    lib = collect_library_inventory(root)

    return {
        "content_library": lib,
        "dependencies": pkg["dependencies"],
        "package": {
            "fingerprint": pkg["fingerprint"],
            "minimum_zig_version": pkg["minimum_zig_version"],
            "name": pkg["name"],
            "version": pkg["version"],
        },
        "schema_version": SCHEMA_VERSION,
    }


def format_sbom_json(sbom: dict[str, Any]) -> str:
    return json.dumps(sbom, indent=2, sort_keys=True, ensure_ascii=True) + "\n"


def run_selftest() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "content" / "library").mkdir(parents=True)
        (root / "build.zig.zon").write_text(
            ".{\n"
            "    .name = .ra8_ereader,\n"
            '    .version = "0.1.0",\n'
            "    .fingerprint = 0x4e70fdedeb02cab0,\n"
            '    .minimum_zig_version = "0.17.0",\n'
            "    .dependencies = .{\n"
            "        .fw_rpc = .{\n"
            '            .url = "https://github.com/bsikar/fw-rpc/archive/60d778d5cb6b7fb1805764ffa97de42a7718a3e3.tar.gz",\n'
            '            .hash = "fw_rpc-0.1.0-test",\n'
            "            .lazy = true,\n"
            "        },\n"
            "    },\n"
            "}\n",
            encoding="ascii",
        )
        book_a = root / "content" / "library" / "Alpha.epub"
        book_b = root / "content" / "library" / "Beta.epub"
        book_a.write_bytes(b"PK\x03\x04alpha")
        book_b.write_bytes(b"PK\x03\x04beta")

        s1 = format_sbom_json(generate_sbom(root))
        s2 = format_sbom_json(generate_sbom(root))
        assert s1 == s2, "SBOM output is not deterministic"
        assert str(root) not in s1, "host path leaked into SBOM"

        parsed = json.loads(s1)
        assert parsed["schema_version"] == SCHEMA_VERSION
        assert parsed["package"]["name"] == "ra8_ereader"
        assert len(parsed["dependencies"]) == 1
        assert (
            parsed["dependencies"][0]["commit_sha"]
            == "60d778d5cb6b7fb1805764ffa97de42a7718a3e3"
        )
        assert parsed["content_library"]["count"] == 2
        assert (
            parsed["content_library"]["entries"][0]["path"]
            == "content/library/Alpha.epub"
        )
        assert (
            parsed["content_library"]["entries"][0]["sha256"]
            == hashlib.sha256(b"PK\x03\x04alpha").hexdigest()
        )

        # --out write and --check pass/drift round-trip.
        out_path = root / "sbom.json"
        with contextlib.redirect_stdout(io.StringIO()):
            assert main(["--root", str(root), "--out", str(out_path)]) == 0
            assert main(["--root", str(root), "--check", str(out_path)]) == 0

        # Tampering an EPUB payload (same length or new length) triggers SBOM drift.
        book_a.write_bytes(b"PK\x03\x04ALPHA")
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(root), "--check", str(out_path)]) == 1
        book_a.write_bytes(b"PK\x03\x04alpha_extended")
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(root), "--check", str(out_path)]) == 1
        book_a.write_bytes(b"PK\x03\x04alpha")

        # Tampered/corrupt/missing --check files fail cleanly without tracebacks.
        out_path.write_text("{}\n", encoding="ascii")
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(root), "--check", str(out_path)]) == 1
        out_path.write_bytes(b"\xff\xfeinvalid")
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(root), "--check", str(out_path)]) == 1
        with contextlib.redirect_stderr(io.StringIO()):
            assert (
                main(["--root", str(root), "--check", str(root / "missing.json")]) == 1
            )

        # Multiple unordered dependencies sort deterministically; empty library works.
        empty_lib_root = Path(tmp) / "empty_lib"
        empty_lib_root.mkdir()
        (empty_lib_root / "build.zig.zon").write_text(
            ".{\n"
            "    .name = .ra8_ereader,\n"
            '    .version = "0.2.0",\n'
            "    .dependencies = .{\n"
            '        .zeta = .{ .url = "https://example.com/archive/aaaaaaa.tar.gz", .hash = "z" },\n'
            '        .alpha = .{ .url = "https://example.com/archive/bbbbbbb.tar.gz", .hash = "a" },\n'
            "    },\n"
            "}\n",
            encoding="ascii",
        )
        sb_empty = generate_sbom(empty_lib_root)
        assert [d["name"] for d in sb_empty["dependencies"]] == ["alpha", "zeta"]
        assert sb_empty["content_library"]["count"] == 0
        assert sb_empty["content_library"]["total_bytes"] == 0

        # Malformed/unbalanced/non-ASCII/missing build.zig.zon return exit code 1 cleanly.
        bad_root = Path(tmp) / "bad_zon"
        bad_root.mkdir()
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(bad_root)]) == 1
        (bad_root / "build.zig.zon").write_text(
            '.{ .name = .x, .version = "1", .dependencies = .{ .a = .{ ',
            encoding="ascii",
        )
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(bad_root)]) == 1
        (bad_root / "build.zig.zon").write_bytes(b'.{ .name = .x, .version = "\xff" }')
        with contextlib.redirect_stderr(io.StringIO()):
            assert main(["--root", str(bad_root)]) == 1

    print("gen_release_sbom.py --selftest: ALL PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate deterministic JSON SBOM for ra8-ereader."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory",
    )
    parser.add_argument(
        "--out", type=Path, default=None, help="Write SBOM JSON to path"
    )
    parser.add_argument(
        "--check",
        type=Path,
        default=None,
        help="Verify existing SBOM JSON file matches freshly generated SBOM",
    )
    parser.add_argument(
        "--selftest", action="store_true", help="Run built-in self-tests"
    )
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    try:
        rendered = format_sbom_json(generate_sbom(args.root))
    except (FileNotFoundError, ValueError, OSError) as exc:
        print(f"gen_release_sbom: {exc}", file=sys.stderr)
        return 1

    if args.check is not None:
        if not args.check.is_file():
            print(f"gen_release_sbom: missing {args.check}", file=sys.stderr)
            return 1
        try:
            existing = args.check.read_text(encoding="ascii")
        except (UnicodeDecodeError, OSError) as exc:
            print(
                f"gen_release_sbom: unreadable SBOM {args.check}: {exc}",
                file=sys.stderr,
            )
            return 1
        if existing != rendered:
            print(
                f"gen_release_sbom: SBOM drift detected vs {args.check}",
                file=sys.stderr,
            )
            return 1
        print(f"gen_release_sbom: {args.check} matches deterministically")
        return 0

    if args.out is not None:
        args.out.write_text(rendered, encoding="ascii")
        print(f"gen_release_sbom: wrote {len(rendered)} bytes to {args.out}")
        return 0

    sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
