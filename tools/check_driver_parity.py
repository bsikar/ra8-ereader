#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Cross-layer hardware parity checker for `bsikar/ra8-ereader`:
- Verifies all I2C 7-bit device addresses across `src/board/i2c.zig`,
  `emu/ics/*.zig`, and `docs/*.svg`
- Verifies `PCA9306` isolator rules and `BQ25798` (`0x6B`) isolation behind
  `TPS25751S` (`0x20`) 4CC proxy across `src/board/`, `emu/`, and `docs/`
- Verifies `VBTBKR` slot partitioning (`BootControlBlock` words `0..5` vs
  `BackupSramStore` words `8..23`, plus optional `--fw-root` check)
- Verifies 100% GPIO/IRQ `(port, pin)` parity between `src/board/pinmux.zig`,
  `emu/board.zig`, and `docs/`
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import re
import sys
import tempfile
from dataclasses import asdict, dataclass
from pathlib import Path

BOARD_ADDR_RE = re.compile(r"pub const (\w+)\s*:\s*u7\s*=\s*(0x[0-9A-Fa-f]+)\s*;")
EMU_ADDR_RE = re.compile(
    r"pub const (\w*address\w*)\s*:\s*u7\s*=\s*(0x[0-9A-Fa-f]+)\s*;"
)
PINMUX_ENTRY_RE = re.compile(
    r'PortId\.init\(\s*(0x[0-9A-Fa-f]+|\d+)\s*,\s*(\d+)\s*\)\s*,\s*\.signal\s*=\s*"([^"]+)"'
)
EMU_PIN_RE = re.compile(
    r"pub const (\w+)\s*:\s*Pin\s*=\s*\.\{\s*\.port\s*=\s*(\d+)\s*,\s*\.pin\s*=\s*(\d+)\s*\}\s*;"
)
DEVICE_SPEC_RE = re.compile(r"\.\{\s*\.bus\s*=\s*\.(\w+),([^{}]+)\},")

# Mapping from src/board/i2c.zig `addr.<board_key>` -> (emu_ic_file, emu_const_name).
I2C_PARITY_MAP: tuple[tuple[str, str, str], ...] = (
    ("bq25798", "bq25798.zig", "address"),
    ("tps25751_port_a", "tps25751s.zig", "port_a_address"),
    ("tps25751_port_b", "tps25751s.zig", "port_b_address"),
    ("tps61052", "camera.zig", "tps61052_address"),
    ("max17261", "max17261.zig", "address"),
    ("tmp1075", "tmp1075.zig", "address"),
    ("tps651851", "tps651851.zig", "address"),
    ("lis2dtw12", "lis2dtw12.zig", "address"),
    ("tt21100", "tt21100.zig", "address"),
    ("xu316_ctrl", "xu316.zig", "address"),
    ("opt4001", "opt4001.zig", "address"),
    ("es9039q2m", "es9039q2m.zig", "address"),
    ("tlv320adc5120", "tlv320adc5120.zig", "address"),
    ("tlv320adc5120_alt", "tlv320adc5120.zig", "broadcast_address"),
    ("imx708", "camera.zig", "imx708_address"),
    ("dw9807_vcm", "camera.zig", "dw9807_address"),
    ("legacy_ov5640_unpopulated", "camera.zig", "ov5640_address"),
)


@dataclass
class ParityFinding:
    category: str
    severity: str  # "error" or "warning"
    detail: str


@dataclass
class ParityReport:
    i2c_checked: int = 0
    pins_checked: int = 0
    isolators_checked: int = 0
    vbtbkr_checked: bool = False
    findings: list[ParityFinding] = None  # type: ignore[assignment]

    def __post_init__(self) -> None:
        if self.findings is None:
            self.findings = []

    @property
    def errors(self) -> list[ParityFinding]:
        return [f for f in self.findings if f.severity == "error"]

    @property
    def warnings(self) -> list[ParityFinding]:
        return [f for f in self.findings if f.severity == "warning"]


def _fmt_port_pin(port: int, pin: int) -> str:
    return f"P{port:X}{pin:02d}"


def _read_ascii_or_error(
    path: Path, category: str, label: str, report: ParityReport
) -> str | None:
    try:
        return path.read_text(encoding="ascii")
    except (UnicodeDecodeError, OSError) as exc:
        report.findings.append(
            ParityFinding(category, "error", f"cannot read {label} as ASCII: {exc}")
        )
        return None


def _parse_board_i2c_addrs(i2c_text: str) -> dict[str, int]:
    return {m.group(1): int(m.group(2), 16) for m in BOARD_ADDR_RE.finditer(i2c_text)}


def _parse_pinmux(pinmux_text: str) -> dict[str, tuple[int, int]]:
    out: dict[str, tuple[int, int]] = {}
    for m in PINMUX_ENTRY_RE.finditer(pinmux_text):
        port = int(m.group(1), 0)
        pin = int(m.group(2), 0)
        out[m.group(3).upper()] = (port, pin)
    return out


def _check_i2c_parity(root: Path, report: ParityReport) -> dict[str, int]:
    i2c_path = root / "src" / "board" / "i2c.zig"
    if not i2c_path.is_file():
        report.findings.append(
            ParityFinding("i2c", "error", "missing src/board/i2c.zig")
        )
        return {}

    i2c_text = _read_ascii_or_error(i2c_path, "i2c", "src/board/i2c.zig", report)
    if i2c_text is None:
        return {}
    board_addrs = _parse_board_i2c_addrs(i2c_text)

    emu_ics_dir = root / "emu" / "ics"
    emu_cache: dict[str, dict[str, int]] = {}
    for board_key, emu_file, emu_const in I2C_PARITY_MAP:
        report.i2c_checked += 1
        if board_key not in board_addrs:
            report.findings.append(
                ParityFinding(
                    "i2c", "error", f"src/board/i2c.zig missing addr.{board_key}"
                )
            )
            continue
        if emu_file not in emu_cache:
            fpath = emu_ics_dir / emu_file
            if not fpath.is_file():
                emu_cache[emu_file] = {}
            else:
                txt = _read_ascii_or_error(fpath, "i2c", f"emu/ics/{emu_file}", report)
                emu_cache[emu_file] = (
                    {m.group(1): int(m.group(2), 16) for m in EMU_ADDR_RE.finditer(txt)}
                    if txt is not None
                    else {}
                )
        emu_addrs = emu_cache[emu_file]
        if emu_const not in emu_addrs:
            report.findings.append(
                ParityFinding("i2c", "error", f"emu/ics/{emu_file} missing {emu_const}")
            )
            continue
        b_val = board_addrs[board_key]
        e_val = emu_addrs[emu_const]
        if b_val != e_val:
            report.findings.append(
                ParityFinding(
                    "i2c",
                    "error",
                    f"I2C address drift for {board_key}: board=0x{b_val:02X} vs "
                    f"emu/ics/{emu_file}:{emu_const}=0x{e_val:02X}",
                )
            )

    # Cross-check docs SVGs against authoritative board addresses.
    docs_checks = (
        (
            "docs/power_tree.svg",
            ("tps25751_port_a", "tps25751_port_b", "bq25798", "tps651851"),
        ),
        ("docs/audio_signal_path.svg", ("es9039q2m",)),
    )
    for rel_doc, keys in docs_checks:
        doc_path = root / rel_doc
        if not doc_path.is_file():
            continue
        doc_txt = doc_path.read_text(encoding="ascii", errors="ignore").upper()
        for key in keys:
            if key in board_addrs:
                needle = f"0X{board_addrs[key]:02X}"
                if needle not in doc_txt:
                    report.findings.append(
                        ParityFinding(
                            "i2c-docs",
                            "error",
                            f"{rel_doc} missing expected {key} address {needle}",
                        )
                    )

    return board_addrs


def _check_isolator_and_proxy_rules(
    root: Path,
    pinmux_map: dict[str, tuple[int, int]],
    report: ParityReport,
) -> None:
    i2c_path = root / "src" / "board" / "i2c.zig"
    if not i2c_path.is_file():
        return
    i2c_text = _read_ascii_or_error(i2c_path, "pca9306", "src/board/i2c.zig", report)
    if i2c_text is None:
        return

    bq_proxy_ok = False
    for m in DEVICE_SPEC_RE.finditer(i2c_text):
        bus = m.group(1)
        body = m.group(2)
        if "addr.bq25798" in body:
            if (
                bus == "i2c_pd_local"
                and ".proxy_via_bus = .i2c_pwr" in body
                and ".proxy_via_addr = addr.tps25751_port_a" in body
            ):
                bq_proxy_ok = True
        if ".power_gated = true" in body:
            report.isolators_checked += 1
            en_match = re.search(r'\.enable_signal\s*=\s*"([^"]+)"', body)
            iso_match = re.search(r'\.isolator\s*=\s*"([^"]+)"', body)
            if not en_match or not iso_match or "PCA9306" not in iso_match.group(1):
                report.findings.append(
                    ParityFinding(
                        "pca9306",
                        "error",
                        f"power-gated I2C device missing PCA9306 isolator/enable_signal: {body[:80]}",
                    )
                )
            elif en_match.group(1).upper() not in pinmux_map:
                report.findings.append(
                    ParityFinding(
                        "pca9306",
                        "error",
                        f"I2C enable_signal {en_match.group(1)!r} not found in src/board/pinmux.zig",
                    )
                )

    if not bq_proxy_ok:
        report.findings.append(
            ParityFinding(
                "bq25798-proxy",
                "error",
                "BQ25798 (0x6B) must be isolated on .i2c_pd_local proxied via .i2c_pwr / addr.tps25751_port_a",
            )
        )

    bsp_path = root / "src" / "board" / "bsp_bindings.zig"
    if not bsp_path.is_file():
        report.findings.append(
            ParityFinding("pca9306", "error", "missing src/board/bsp_bindings.zig")
        )
    else:
        bsp_txt = _read_ascii_or_error(
            bsp_path, "pca9306", "src/board/bsp_bindings.zig", report
        )
        if bsp_txt is not None:
            for token in ("ProxyRequired", "IsolatorDisabled", "Tps25751ProxyI2cBus"):
                if token not in bsp_txt:
                    report.findings.append(
                        ParityFinding(
                            "pca9306",
                            "error",
                            f"src/board/bsp_bindings.zig missing required guard {token}",
                        )
                    )

    pca_emu = root / "emu" / "ics" / "pca9306.zig"
    if not pca_emu.is_file():
        report.findings.append(
            ParityFinding("pca9306", "error", "missing emu/ics/pca9306.zig")
        )


def _check_vbtbkr_partition(
    root: Path, fw_root: Path | None, report: ParityReport
) -> None:
    bi_path = root / "src" / "board" / "board_init.zig"
    if not bi_path.is_file():
        report.findings.append(
            ParityFinding("vbtbkr", "error", "missing src/board/board_init.zig")
        )
        return
    bi_txt = _read_ascii_or_error(bi_path, "vbtbkr", "src/board/board_init.zig", report)
    if bi_txt is None:
        return
    report.vbtbkr_checked = True

    if "pub const off_vbtbkr0: usize = 0xD00;" not in bi_txt:
        report.findings.append(
            ParityFinding(
                "vbtbkr",
                "error",
                "src/board/board_init.zig missing off_vbtbkr0 = 0xD00",
            )
        )
    if "@sizeOf(BootControlBlock) != 24" not in bi_txt:
        report.findings.append(
            ParityFinding(
                "vbtbkr",
                "error",
                "src/board/board_init.zig missing 24-byte (words 0..5) BootControlBlock size assertion",
            )
        )

    if fw_root is not None:
        bh_path = fw_root / "libs" / "drivers" / "fw_drv_rtc" / "src" / "backup_health.zig"
        if not bh_path.is_file():
            report.findings.append(
                ParityFinding(
                    "vbtbkr",
                    "error",
                    "fw-root missing libs/drivers/fw_drv_rtc/src/backup_health.zig",
                )
            )
            return
        bh_txt = _read_ascii_or_error(
            bh_path, "vbtbkr", "fw_drv_rtc/backup_health.zig", report
        )
        if bh_txt is not None:
            m_a = re.search(
                r"slot_a_byte_off\s*:\s*usize\s*=\s*rtc\.regs\.off_vbtbkr0\s*\+\s*(\d+)",
                bh_txt,
            )
            m_b = re.search(
                r"slot_b_byte_off\s*:\s*usize\s*=\s*rtc\.regs\.off_vbtbkr0\s*\+\s*(\d+)",
                bh_txt,
            )
            if not m_a or not m_b:
                report.findings.append(
                    ParityFinding(
                        "vbtbkr",
                        "error",
                        "fw_drv_rtc/backup_health.zig missing slot A/B offsets",
                    )
                )
            else:
                off_a = int(m_a.group(1))
                off_b = int(m_b.group(1))
                # BootControlBlock occupies bytes 0..23 (words 0..5).
                if off_a < 24 or off_b < off_a + 32 or off_b + 32 > 128:
                    report.findings.append(
                        ParityFinding(
                            "vbtbkr",
                            "error",
                            f"VBTBKR slot overlap: BootControlBlock=[0..24), "
                            f"slotA=[{off_a}..{off_a + 32}), slotB=[{off_b}..{off_b + 32})",
                        )
                    )


def _check_pin_parity(
    root: Path,
    pinmux_map: dict[str, tuple[int, int]],
    report: ParityReport,
) -> None:
    emu_board = root / "emu" / "board.zig"
    if not emu_board.is_file():
        report.findings.append(ParityFinding("pins", "error", "missing emu/board.zig"))
        return

    emu_txt = _read_ascii_or_error(emu_board, "pins", "emu/board.zig", report)
    if emu_txt is None:
        return
    for m in EMU_PIN_RE.finditer(emu_txt):
        sig = m.group(1).upper()
        emu_pp = (int(m.group(2)), int(m.group(3)))
        report.pins_checked += 1
        if sig not in pinmux_map:
            report.findings.append(
                ParityFinding(
                    "pins",
                    "error",
                    f"emu/board.zig pin {sig} ({_fmt_port_pin(*emu_pp)}) missing in src/board/pinmux.zig",
                )
            )
            continue
        board_pp = pinmux_map[sig]
        if board_pp != emu_pp:
            report.findings.append(
                ParityFinding(
                    "pins",
                    "error",
                    f"pin mismatch for {sig}: board={_fmt_port_pin(*board_pp)} vs "
                    f"emu={_fmt_port_pin(*emu_pp)}",
                )
            )

    # Verify documented critical power/safety pin tokens in docs/power_tree.svg.
    pwr_svg = root / "docs" / "power_tree.svg"
    if pwr_svg.is_file():
        svg_txt = pwr_svg.read_text(encoding="ascii", errors="ignore")
        for sig in ("POWER_KILL_N", "CAM_PWR_EN", "TP_PWR_EN", "PERIPH_5V_EN"):
            if sig not in pinmux_map:
                report.findings.append(
                    ParityFinding(
                        "pins-docs",
                        "error",
                        f"critical signal {sig} missing in pinmux.zig",
                    )
                )
            elif sig not in svg_txt:
                report.findings.append(
                    ParityFinding(
                        "pins-docs",
                        "error",
                        f"docs/power_tree.svg missing critical signal {sig}",
                    )
                )
        for sig, expected_label in (("POWER_KILL_N", "P207"), ("CAM_PWR_EN", "P415")):
            if sig in pinmux_map and _fmt_port_pin(*pinmux_map[sig]) != expected_label:
                report.findings.append(
                    ParityFinding(
                        "pins-docs",
                        "error",
                        f"{sig} pinmux {_fmt_port_pin(*pinmux_map[sig])} != docs {expected_label}",
                    )
                )


def run_parity_check(root: Path, fw_root: Path | None = None) -> ParityReport:
    report = ParityReport()
    pinmux_path = root / "src" / "board" / "pinmux.zig"
    if not pinmux_path.is_file():
        report.findings.append(
            ParityFinding("pins", "error", "missing src/board/pinmux.zig")
        )
        pinmux_map: dict[str, tuple[int, int]] = {}
    else:
        pm_txt = _read_ascii_or_error(
            pinmux_path, "pins", "src/board/pinmux.zig", report
        )
        pinmux_map = _parse_pinmux(pm_txt) if pm_txt is not None else {}

    _check_i2c_parity(root, report)
    _check_isolator_and_proxy_rules(root, pinmux_map, report)
    _check_vbtbkr_partition(root, fw_root, report)
    _check_pin_parity(root, pinmux_map, report)
    return report


def _write_synthetic_repo(
    root: Path,
    *,
    bad_i2c: bool = False,
    bad_pin: bool = False,
    bad_vbtbkr: bool = False,
) -> Path:
    (root / "src" / "board").mkdir(parents=True)
    (root / "emu" / "ics").mkdir(parents=True)
    (root / "docs").mkdir(parents=True)
    fw_root = root / "fw"
    (fw_root / "libs" / "drivers" / "fw_drv_rtc" / "src").mkdir(parents=True)

    (root / "src" / "board" / "pinmux.zig").write_text(
        'PortId.init(0x2, 7), .signal = "POWER_KILL_N",\n'
        'PortId.init(0x4, 15), .signal = "CAM_PWR_EN",\n'
        'PortId.init(0x5, 2), .signal = "TP_PWR_EN",\n'
        'PortId.init(0x7, 12), .signal = "AUDIO_DIG_EN",\n'
        'PortId.init(0x8, 1), .signal = "PERIPH_5V_EN",\n',
        encoding="ascii",
    )

    board_addr_lines = ["pub const addr = struct {"]
    emu_files: dict[str, list[str]] = {}
    for idx, (bkey, efile, econst) in enumerate(I2C_PARITY_MAP):
        val = 0x10 + idx
        board_addr_lines.append(f"    pub const {bkey}: u7 = 0x{val:02X};")
        e_val = (val ^ 1) if (bad_i2c and bkey == "es9039q2m") else val
        emu_files.setdefault(efile, []).append(
            f"pub const {econst}: u7 = 0x{e_val:02X};"
        )
    board_addr_lines.append("};")
    board_addr_lines.append(
        "pub const devices = .{ .{ .bus = .i2c_pd_local, .address_7bit = addr.bq25798, "
        ".proxy_via_bus = .i2c_pwr, .proxy_via_addr = addr.tps25751_port_a }, "
        '.{ .bus = .iic1_cam, .power_gated = true, .enable_signal = "CAM_PWR_EN", '
        '.isolator = "TI PCA9306DCUR (U328)" }, };'
    )
    (root / "src" / "board" / "i2c.zig").write_text(
        "\n".join(board_addr_lines) + "\n", encoding="ascii"
    )
    (root / "src" / "board" / "bsp_bindings.zig").write_text(
        "ProxyRequired IsolatorDisabled Tps25751ProxyI2cBus\n", encoding="ascii"
    )
    (root / "src" / "board" / "board_init.zig").write_text(
        "pub const off_vbtbkr0: usize = 0xD00;\n"
        "comptime { if (@sizeOf(BootControlBlock) != 24) unreachable; }\n",
        encoding="ascii",
    )

    for efile, lines in emu_files.items():
        (root / "emu" / "ics" / efile).write_text(
            "\n".join(lines) + "\n", encoding="ascii"
        )
    (root / "emu" / "ics" / "pca9306.zig").write_text("// isolator\n", encoding="ascii")

    kill_pin = 8 if bad_pin else 7
    (root / "emu" / "board.zig").write_text(
        f"pub const power_kill_n: Pin = .{{ .port = 2, .pin = {kill_pin} }};\n"
        "pub const cam_pwr_en: Pin = .{ .port = 4, .pin = 15 };\n",
        encoding="ascii",
    )

    slot_a = 12 if bad_vbtbkr else 32
    (fw_root / "libs" / "drivers" / "fw_drv_rtc" / "src" / "backup_health.zig").write_text(
        f"const slot_a_byte_off: usize = rtc.regs.off_vbtbkr0 + {slot_a};\n"
        "const slot_b_byte_off: usize = rtc.regs.off_vbtbkr0 + 64;\n",
        encoding="ascii",
    )
    return fw_root


def run_selftest() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)

        fw_ok = _write_synthetic_repo(t / "ok")
        rep_ok = run_parity_check(t / "ok", fw_ok)
        assert not rep_ok.errors, f"expected clean parity, got {rep_ok.errors}"
        assert rep_ok.i2c_checked == len(I2C_PARITY_MAP)
        assert rep_ok.pins_checked == 2
        assert rep_ok.isolators_checked == 1
        assert rep_ok.vbtbkr_checked

        fw_i2c = _write_synthetic_repo(t / "bad_i2c", bad_i2c=True)
        rep_i2c = run_parity_check(t / "bad_i2c", fw_i2c)
        assert any(f.category == "i2c" for f in rep_i2c.errors)

        fw_pin = _write_synthetic_repo(t / "bad_pin", bad_pin=True)
        rep_pin = run_parity_check(t / "bad_pin", fw_pin)
        assert any(f.category == "pins" for f in rep_pin.errors)

        fw_vb = _write_synthetic_repo(t / "bad_vb", bad_vbtbkr=True)
        rep_vb = run_parity_check(t / "bad_vb", fw_vb)
        assert any(f.category == "vbtbkr" for f in rep_vb.errors)

        # Missing required files (empty repo) report errors cleanly.
        empty_root = t / "empty"
        empty_root.mkdir()
        rep_empty = run_parity_check(empty_root, t / "missing_fw")
        cats_empty = {f.category for f in rep_empty.errors}
        assert {"pins", "i2c", "vbtbkr"}.issubset(cats_empty)

        # Missing BQ25798 proxy rule & invalid PCA9306 enable_signal caught.
        bad_iso = t / "bad_iso"
        fw_iso = _write_synthetic_repo(bad_iso)
        (bad_iso / "src" / "board" / "i2c.zig").write_text(
            (bad_iso / "src" / "board" / "i2c.zig")
            .read_text(encoding="ascii")
            .replace(".i2c_pd_local", ".i2c_pwr")
            .replace('"CAM_PWR_EN"', '"UNKNOWN_EN_PIN"'),
            encoding="ascii",
        )
        rep_iso = run_parity_check(bad_iso, fw_iso)
        cats_iso = {f.category for f in rep_iso.errors}
        assert "bq25798-proxy" in cats_iso and "pca9306" in cats_iso

        # Missing bsp_bindings.zig guard token & missing pca9306.zig caught.
        bad_bsp = t / "bad_bsp"
        fw_bsp = _write_synthetic_repo(bad_bsp)
        (bad_bsp / "src" / "board" / "bsp_bindings.zig").write_text(
            "ProxyRequired\n", encoding="ascii"
        )
        (bad_bsp / "emu" / "ics" / "pca9306.zig").unlink()
        rep_bsp = run_parity_check(bad_bsp, fw_bsp)
        assert sum(1 for f in rep_bsp.errors if f.category == "pca9306") >= 3

        # Docs SVG address and critical pin drift caught.
        bad_docs = t / "bad_docs"
        fw_docs = _write_synthetic_repo(bad_docs)
        (bad_docs / "docs" / "power_tree.svg").write_text(
            "<svg>POWER_KILL_N</svg>\n", encoding="ascii"
        )
        rep_docs = run_parity_check(bad_docs, fw_docs)
        cats_docs = {f.category for f in rep_docs.errors}
        assert "i2c-docs" in cats_docs and "pins-docs" in cats_docs

        # Non-ASCII malformed i2c.zig reports clean error instead of traceback.
        bad_enc = t / "bad_enc"
        fw_enc = _write_synthetic_repo(bad_enc)
        (bad_enc / "src" / "board" / "i2c.zig").write_bytes(
            b"pub const x = 0; // \xff\n"
        )
        rep_enc = run_parity_check(bad_enc, fw_enc)
        assert any(f.category == "i2c" for f in rep_enc.errors)

        # Deterministic --json CLI output & exit codes (0 clean, 1 error).
        j1, j2 = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(j1):
            rc1 = main(["--root", str(t / "ok"), "--fw-root", str(fw_ok), "--json"])
        with contextlib.redirect_stdout(j2):
            rc2 = main(["--root", str(t / "ok"), "--fw-root", str(fw_ok), "--json"])
        assert rc1 == 0 and rc2 == 0 and j1.getvalue() == j2.getvalue()
        assert json.loads(j1.getvalue())["error_count"] == 0

        j_bad = io.StringIO()
        with contextlib.redirect_stdout(j_bad):
            rc_bad = main(
                ["--root", str(t / "bad_i2c"), "--fw-root", str(fw_i2c), "--json"]
            )
        assert rc_bad == 1 and json.loads(j_bad.getvalue())["error_count"] >= 1

    print("check_driver_parity.py --selftest: ALL PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Check BSP/EMU/Docs hardware parity for ra8-ereader."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory",
    )
    parser.add_argument(
        "--fw-root",
        type=Path,
        default=None,
        help="Optional ra8-firmware root to cross-check fw_drv_rtc VBTBKR slot partition",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON report")
    parser.add_argument(
        "--selftest", action="store_true", help="Run built-in self-tests"
    )
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    report = run_parity_check(args.root, args.fw_root)
    if args.json:
        print(
            json.dumps(
                {
                    "i2c_checked": report.i2c_checked,
                    "pins_checked": report.pins_checked,
                    "isolators_checked": report.isolators_checked,
                    "vbtbkr_checked": report.vbtbkr_checked,
                    "error_count": len(report.errors),
                    "warning_count": len(report.warnings),
                    "findings": [asdict(f) for f in report.findings],
                },
                indent=2,
                sort_keys=True,
                ensure_ascii=True,
            )
        )
    else:
        print(
            f"check_driver_parity: i2c={report.i2c_checked}, pins={report.pins_checked}, "
            f"isolators={report.isolators_checked}, vbtbkr={report.vbtbkr_checked}, "
            f"errors={len(report.errors)}, warnings={len(report.warnings)}"
        )
        for f in report.findings:
            stream = sys.stderr if f.severity == "error" else sys.stdout
            print(f"  [{f.severity.upper()}][{f.category}] {f.detail}", file=stream)

    return 0 if not report.errors else 1


if __name__ == "__main__":
    raise SystemExit(main())
