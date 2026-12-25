#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Verify all EPUB archives in `content/library/` (Git LFS corpus):
- ZIP magic header (`PK\x03\x04`) and valid central directory
- `mimetype` entry present and equals `application/epub+zip`
- `META-INF/container.xml` present and parses to a safe OPF `full-path`
- OPF package XML valid with non-empty title, author, and >= 1 spine itemref
- Zero Zip-Slip path traversal entries (no `..`, leading `/`, `\\`, or control chars)
- Size budget and zip-bomb ratio enforcement
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
import zlib
from dataclasses import asdict, dataclass, field
from pathlib import Path

ZIP_LOCAL_MAGIC = b"PK\x03\x04"
LFS_POINTER_PREFIX = b"version https://git-lfs.github.com/spec/v1"
EXPECTED_MIMETYPE = b"application/epub+zip"
DEFAULT_EXPECTED_COUNT = 64
MAX_ARCHIVE_BYTES = 16 * 1024 * 1024
MAX_ENTRY_UNCOMPRESSED_BYTES = 8 * 1024 * 1024
MAX_COMPRESSION_RATIO = 100
RATIO_THRESHOLD_BYTES = 64 * 1024
MAX_TOTAL_LIBRARY_BYTES = 256 * 1024 * 1024


@dataclass
class BookReport:
    filename: str
    size_bytes: int
    entry_count: int = 0
    opf_path: str = ""
    title: str = ""
    author: str = ""
    spine_count: int = 0
    is_lfs_pointer: bool = False
    errors: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return not self.errors


def is_safe_zip_path(member_path: str) -> bool:
    """Return True iff `member_path` is a safe relative ZIP archive path."""
    if not member_path or member_path.startswith("/"):
        return False
    if "\\" in member_path:
        return False
    for ch in member_path:
        code = ord(ch)
        if code < 0x20 or code == 0x7F:
            return False
    parts = member_path.split("/")
    if ":" in parts[0]:
        return False
    return ".." not in parts


def _local_tag(tag: str) -> str:
    if "}" in tag:
        return tag.rsplit("}", 1)[1]
    return tag


def _extract_container_opf_path(xml_bytes: bytes) -> str | None:
    root = ET.fromstring(xml_bytes)
    for elem in root.iter():
        if _local_tag(elem.tag) == "rootfile":
            full_path = elem.attrib.get("full-path", "").strip()
            if full_path:
                return full_path
    return None


def _parse_opf_metadata(xml_bytes: bytes) -> tuple[str, str, int]:
    root = ET.fromstring(xml_bytes)
    title = ""
    author = ""
    spine_count = 0
    for elem in root.iter():
        name = _local_tag(elem.tag)
        if name == "title" and not title:
            title = (elem.text or "").strip()
        elif name == "creator" and not author:
            author = (elem.text or "").strip()
        elif name == "itemref":
            spine_count += 1
    return title, author, spine_count


def verify_epub(
    epub_path: Path,
    *,
    allow_lfs_pointers: bool = False,
    max_archive_bytes: int = MAX_ARCHIVE_BYTES,
    max_entry_bytes: int = MAX_ENTRY_UNCOMPRESSED_BYTES,
    max_ratio: int = MAX_COMPRESSION_RATIO,
) -> BookReport:
    """Validate a single EPUB file against ZIP, EPUB, security, and size invariants."""
    if not epub_path.is_file():
        return BookReport(
            filename=epub_path.name, size_bytes=0, errors=["archive not found"]
        )
    size_bytes = epub_path.stat().st_size
    report = BookReport(filename=epub_path.name, size_bytes=size_bytes)

    if size_bytes == 0:
        report.errors.append("empty archive")
        return report

    with epub_path.open("rb") as fh:
        head = fh.read(64)

    if head.startswith(LFS_POINTER_PREFIX):
        report.is_lfs_pointer = True
        if not allow_lfs_pointers:
            report.errors.append("unsmudged Git LFS pointer (run git lfs pull)")
        return report

    if not head.startswith(ZIP_LOCAL_MAGIC):
        report.errors.append("invalid ZIP magic header")
        return report

    if size_bytes > max_archive_bytes:
        report.errors.append(
            f"archive exceeds size budget ({size_bytes} > {max_archive_bytes} bytes)"
        )

    try:
        with zipfile.ZipFile(epub_path, "r") as zf:
            infos = zf.infolist()
            report.entry_count = len(infos)
            names_set: set[str] = set()

            unsafe_for_crc = False
            for info in infos:
                if info.filename in names_set:
                    report.errors.append(f"duplicate ZIP entry: {info.filename!r}")
                if not is_safe_zip_path(info.filename):
                    report.errors.append(f"unsafe Zip-Slip path: {info.filename!r}")
                if info.file_size > max_entry_bytes:
                    unsafe_for_crc = True
                    report.errors.append(
                        f"entry {info.filename!r} exceeds uncompressed cap "
                        f"({info.file_size} > {max_entry_bytes})"
                    )
                if info.compress_type != zipfile.ZIP_STORED and info.file_size > 0:
                    if info.compress_size == 0:
                        unsafe_for_crc = True
                        report.errors.append(
                            f"entry {info.filename!r} has zero compressed size"
                        )
                    elif (
                        info.file_size > RATIO_THRESHOLD_BYTES
                        and info.file_size > info.compress_size * max_ratio
                    ):
                        unsafe_for_crc = True
                        report.errors.append(
                            f"zip-bomb ratio detected on {info.filename!r} "
                            f"({info.file_size}/{info.compress_size} > {max_ratio}x)"
                        )
                names_set.add(info.filename)

            if not unsafe_for_crc:
                bad_member = zf.testzip()
                if bad_member is not None:
                    report.errors.append(f"corrupt ZIP CRC on entry: {bad_member!r}")

            if "mimetype" not in names_set:
                report.errors.append("missing mimetype entry")
            else:
                mime_info = zf.getinfo("mimetype")
                if mime_info.compress_type != zipfile.ZIP_STORED:
                    report.errors.append("mimetype entry is not STORED")
                mime_data = zf.read("mimetype").strip()
                if mime_data != EXPECTED_MIMETYPE:
                    report.errors.append(f"unexpected mimetype: {mime_data!r}")

            if "META-INF/container.xml" not in names_set:
                report.errors.append("missing META-INF/container.xml")
                return report

            try:
                opf_path = _extract_container_opf_path(
                    zf.read("META-INF/container.xml")
                )
            except ET.ParseError as exc:
                report.errors.append(f"malformed container.xml: {exc}")
                return report

            if not opf_path:
                report.errors.append("container.xml missing rootfile full-path")
                return report
            if not is_safe_zip_path(opf_path):
                report.errors.append(f"unsafe OPF rootfile path: {opf_path!r}")
                return report
            report.opf_path = opf_path

            if opf_path not in names_set:
                report.errors.append(f"OPF package missing in archive: {opf_path!r}")
                return report

            try:
                title, author, spine_count = _parse_opf_metadata(zf.read(opf_path))
            except ET.ParseError as exc:
                report.errors.append(f"malformed OPF XML ({opf_path}): {exc}")
                return report

            report.title = title
            report.author = author
            report.spine_count = spine_count
            if not title:
                report.errors.append("OPF missing non-empty dc:title")
            if not author:
                report.errors.append("OPF missing non-empty dc:creator")
            if spine_count < 1:
                report.errors.append("OPF spine has zero itemref entries")
    except (zipfile.BadZipFile, zlib.error, RuntimeError, OSError) as exc:
        report.errors.append(f"corrupt ZIP archive: {exc}")

    return report


def verify_library_dir(
    library_dir: Path,
    *,
    expected_count: int | None = DEFAULT_EXPECTED_COUNT,
    allow_lfs_pointers: bool = False,
    max_total_bytes: int = MAX_TOTAL_LIBRARY_BYTES,
) -> tuple[list[BookReport], list[str]]:
    """Validate all `.epub` files in `library_dir` and return (book_reports, global_errors)."""
    global_errors: list[str] = []
    if not library_dir.is_dir():
        return [], [f"library directory not found: {library_dir}"]

    epub_files = sorted(library_dir.glob("*.epub"))
    if expected_count is not None and len(epub_files) != expected_count:
        global_errors.append(
            f"expected {expected_count} EPUBs in {library_dir}, found {len(epub_files)}"
        )

    reports: list[BookReport] = []
    total_bytes = 0
    for epub_path in epub_files:
        rep = verify_epub(epub_path, allow_lfs_pointers=allow_lfs_pointers)
        reports.append(rep)
        total_bytes += rep.size_bytes

    if total_bytes > max_total_bytes:
        global_errors.append(
            f"total library size exceeds budget ({total_bytes} > {max_total_bytes} bytes)"
        )

    return reports, global_errors


def _make_test_epub(
    target: Path,
    *,
    mimetype: bytes | None = EXPECTED_MIMETYPE,
    compress_mimetype: bool = False,
    container_xml: bytes | None = None,
    opf_path: str = "OEBPS/content.opf",
    opf_xml: bytes | None = None,
    extra_entries: list[tuple[str, bytes, int]] | None = None,
) -> None:
    default_container = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
        b"<rootfiles>"
        b'<rootfile full-path="' + opf_path.encode("ascii") + b'" '
        b'media-type="application/oebps-package+xml"/>'
        b"</rootfiles></container>"
    )
    default_opf = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
        b'<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
        b"<dc:title>Sample Book</dc:title>"
        b"<dc:creator>Sample Author</dc:creator>"
        b"</metadata>"
        b'<manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
        b'<spine><itemref idref="c1"/></spine>'
        b"</package>"
    )
    with zipfile.ZipFile(target, "w") as zf:
        if mimetype is not None:
            comp = zipfile.ZIP_DEFLATED if compress_mimetype else zipfile.ZIP_STORED
            zf.writestr("mimetype", mimetype, compress_type=comp)
        if container_xml is not False:
            cbytes = default_container if container_xml is None else container_xml
            zf.writestr(
                "META-INF/container.xml", cbytes, compress_type=zipfile.ZIP_DEFLATED
            )
        if opf_xml is not False:
            obytes = default_opf if opf_xml is None else opf_xml
            zf.writestr(opf_path, obytes, compress_type=zipfile.ZIP_DEFLATED)
        for name, data, comp in extra_entries or []:
            zf.writestr(name, data, compress_type=comp)


def run_selftest() -> int:
    """Run adversarial self-tests covering valid EPUBs and every failure class."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)

        good = root / "good.epub"
        _make_test_epub(good)
        rep = verify_epub(good)
        assert rep.ok, f"expected valid EPUB to pass, got {rep.errors}"
        assert rep.title == "Sample Book" and rep.author == "Sample Author"
        assert rep.spine_count == 1

        bad_magic = root / "bad_magic.epub"
        bad_magic.write_bytes(b"NOT_A_ZIP_FILE_AT_ALL")
        assert not verify_epub(bad_magic).ok

        lfs_ptr = root / "lfs_ptr.epub"
        lfs_ptr.write_bytes(LFS_POINTER_PREFIX + b"\noid sha256:0000\nsize 123\n")
        assert not verify_epub(lfs_ptr, allow_lfs_pointers=False).ok
        assert verify_epub(lfs_ptr, allow_lfs_pointers=True).ok

        bad_mime = root / "bad_mime.epub"
        _make_test_epub(bad_mime, mimetype=b"text/plain")
        assert not verify_epub(bad_mime).ok

        comp_mime = root / "comp_mime.epub"
        _make_test_epub(comp_mime, compress_mimetype=True)
        assert not verify_epub(comp_mime).ok

        bad_opf = root / "bad_opf.epub"
        _make_test_epub(bad_opf, opf_xml=b"<package><broken")
        assert not verify_epub(bad_opf).ok

        zip_slip = root / "zip_slip.epub"
        _make_test_epub(
            zip_slip,
            extra_entries=[("../escape.xhtml", b"<html/>", zipfile.ZIP_STORED)],
        )
        rep_slip = verify_epub(zip_slip)
        assert not rep_slip.ok and any("Zip-Slip" in e for e in rep_slip.errors)

        bomb = root / "bomb.epub"
        _make_test_epub(
            bomb,
            extra_entries=[
                ("OEBPS/bomb.txt", b"A" * (256 * 1024), zipfile.ZIP_DEFLATED)
            ],
        )
        rep_bomb = verify_epub(bomb)
        assert not rep_bomb.ok and any("zip-bomb" in e for e in rep_bomb.errors)

        # Missing and empty archives fail cleanly.
        assert not verify_epub(root / "does_not_exist.epub").ok
        empty_epub = root / "empty.epub"
        empty_epub.write_bytes(b"")
        assert not verify_epub(empty_epub).ok

        # Tampered CRC-32 inside an archive entry is caught by testzip().
        tampered = root / "tampered.epub"
        _make_test_epub(
            tampered,
            extra_entries=[
                ("OEBPS/ch1.xhtml", b"<html>hello world</html>", zipfile.ZIP_STORED)
            ],
        )
        raw = bytearray(tampered.read_bytes())
        idx = raw.index(b"hello world")
        raw[idx] ^= 0xFF
        tampered.write_bytes(bytes(raw))
        rep_tamp = verify_epub(tampered)
        assert not rep_tamp.ok and any("CRC" in e for e in rep_tamp.errors)

        # Missing mimetype, missing container, malformed container, unsafe OPF path,
        # missing OPF, missing dc:title/dc:creator/spine, and size budgets.
        no_mime = root / "no_mime.epub"
        _make_test_epub(no_mime, mimetype=None)
        assert not verify_epub(no_mime).ok

        no_cont = root / "no_cont.epub"
        _make_test_epub(no_cont, container_xml=False)
        assert not verify_epub(no_cont).ok

        bad_cont = root / "bad_cont.epub"
        _make_test_epub(bad_cont, container_xml=b"<container><broken")
        assert not verify_epub(bad_cont).ok

        evil_opf_cont = (
            b'<container version="1.0"><rootfiles>'
            b'<rootfile full-path="../evil.opf"/>'
            b"</rootfiles></container>"
        )
        unsafe_opf = root / "unsafe_opf.epub"
        _make_test_epub(unsafe_opf, container_xml=evil_opf_cont)
        assert not verify_epub(unsafe_opf).ok

        missing_opf = root / "missing_opf.epub"
        _make_test_epub(missing_opf, opf_xml=False)
        assert not verify_epub(missing_opf).ok

        empty_meta_opf = (
            b'<package xmlns="http://www.idpf.org/2007/opf">'
            b"<metadata/><manifest/><spine/></package>"
        )
        bad_meta = root / "bad_meta.epub"
        _make_test_epub(bad_meta, opf_xml=empty_meta_opf)
        rep_meta = verify_epub(bad_meta)
        assert not rep_meta.ok and len(rep_meta.errors) >= 3

        assert not verify_epub(good, max_archive_bytes=16).ok
        assert not verify_epub(good, max_entry_bytes=8).ok

        assert is_safe_zip_path("OEBPS/ch1.xhtml")
        assert not is_safe_zip_path("../evil.xhtml")
        assert not is_safe_zip_path("/abs/evil.xhtml")
        assert not is_safe_zip_path("OEBPS\\win.xhtml")
        assert not is_safe_zip_path("C:/evil.xhtml")
        assert not is_safe_zip_path("OEBPS/bad\x01.xhtml")

        lib_dir = root / "lib"
        lib_dir.mkdir()
        _make_test_epub(lib_dir / "one.epub")
        reps, gerrs = verify_library_dir(lib_dir, expected_count=1)
        assert len(reps) == 1 and reps[0].ok and not gerrs
        _, gerrs_bad = verify_library_dir(lib_dir, expected_count=2)
        assert gerrs_bad
        _, gerrs_cap = verify_library_dir(lib_dir, expected_count=1, max_total_bytes=16)
        assert gerrs_cap
        _, gerrs_missing = verify_library_dir(root / "no_such_dir", expected_count=1)
        assert gerrs_missing

        # Deterministic --json CLI output and exit codes (0 pass, 1 count mismatch).
        j1, j2 = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(j1):
            rc1 = main(
                ["--library-dir", str(lib_dir), "--expected-count", "1", "--json"]
            )
        with contextlib.redirect_stdout(j2):
            rc2 = main(
                ["--library-dir", str(lib_dir), "--expected-count", "1", "--json"]
            )
        assert rc1 == 0 and rc2 == 0 and j1.getvalue() == j2.getvalue()
        assert json.loads(j1.getvalue())["passed"] == 1

        j_fail = io.StringIO()
        with contextlib.redirect_stdout(j_fail):
            rc_fail = main(
                ["--library-dir", str(lib_dir), "--expected-count", "2", "--json"]
            )
        assert rc_fail == 1 and json.loads(j_fail.getvalue())["global_errors"]

    print("verify_library_manifest.py --selftest: ALL PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify ra8-ereader EPUB library manifest."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root containing content/library/",
    )
    parser.add_argument(
        "--library-dir",
        type=Path,
        default=None,
        help="Explicit directory containing .epub files (overrides --root/content/library)",
    )
    parser.add_argument(
        "--expected-count",
        type=int,
        default=DEFAULT_EXPECTED_COUNT,
        help="Expected EPUB count (use -1 to disable exact count check)",
    )
    parser.add_argument(
        "--allow-lfs-pointers",
        action="store_true",
        help="Accept unsmudged Git LFS pointers instead of failing",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON report")
    parser.add_argument(
        "--selftest", action="store_true", help="Run built-in self-tests"
    )
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    lib_dir = (
        args.library_dir
        if args.library_dir is not None
        else args.root / "content" / "library"
    )
    expected = None if args.expected_count < 0 else args.expected_count
    reports, global_errors = verify_library_dir(
        lib_dir,
        expected_count=expected,
        allow_lfs_pointers=args.allow_lfs_pointers,
    )

    failed_books = [r for r in reports if not r.ok]
    total_bytes = sum(r.size_bytes for r in reports)
    passed = len(reports) - len(failed_books)

    if args.json:
        payload = {
            "library_dir": str(lib_dir),
            "total_epubs": len(reports),
            "passed": passed,
            "failed": len(failed_books),
            "total_bytes": total_bytes,
            "global_errors": global_errors,
            "books": [asdict(r) for r in reports],
        }
        print(json.dumps(payload, indent=2, sort_keys=True, ensure_ascii=True))
    else:
        print(
            f"verify_library_manifest: {passed}/{len(reports)} EPUBs valid "
            f"({total_bytes / (1024 * 1024):.2f} MiB total)"
        )
        for err in global_errors:
            print(f"  ERROR: {err}", file=sys.stderr)
        for bad in failed_books:
            print(f"  FAIL {bad.filename}: {'; '.join(bad.errors)}", file=sys.stderr)

    return 0 if (not global_errors and not failed_books) else 1


if __name__ == "__main__":
    raise SystemExit(main())
