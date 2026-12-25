# E-Reader App (`src/apps/reader/`)

First-party E-Reader application module for `bsikar/ra8-ereader`, built on `libs/os/fw_os/` with zero heap allocation in the steady-state tick loop and freestanding Cortex-M85 compatibility.

## Module Layout

| File | Responsibility |
| --- | --- |
| `library.zig` | Book shelf, grid/list layout metrics, bitmask collections, sort/filter, reading progress %, and `FullTextSearchProvider` contract for `packages/fw_library`. |
| `reader.zig` | EPUB/CBZ/CBR/Manga (RTL)/Longstrip reader state machine, tap-zone/swipe/hardware-button navigation, pinch & double-tap zoom with pan clamping, TOC jump + return stack, progress save/resume, and E-Ink refresh hinting. |
| `annotations.zig` | Bookmarks, highlights, notes, CRC-32 binary round-trip serialization, and zero-heap Markdown/JSON export. |
| `translate_overlay.zig` | Offline Ethos-U55 NPU manga speech-bubble translation overlay state machine, source/target language switching, confidence badges, per-bubble original-text peek, and graceful fallback when NPU is unavailable or thermal-throttled. |
| `sync.zig` | OPDS 1.2 Atom catalog browser, Calibre/LAN drop upload session state, KOSync bi-directional conflict resolution policies, and USB-MSC host-mount lock & safe-eject rescan hook. |
| `settings.zig` | Typography (font family/size, margins, line spacing), dual cool/warm frontlight presets with gamma PWM duty mixing, GC16 cadence policy, RTL default, and CRC-32 binary persistence. |
| `controller.zig` | Screen router and unified E-Reader controller coordinating shelf, reader engine, annotations, NPU overlay, sync, and settings. |
| `render.zig` | Full 1072x1448 16-gray `fw_os.Canvas` renderer for Library grid/list, Reading viewport (LTR/RTL, zoom minimap, HUD), Manga Translate bubbles + peek popup, TOC drawer, Annotations drawer, Settings sheet, and OPDS/KOSync modals with Light/Dark themes. |
| `epub_adapter.zig` | Zero-heap streaming EPUB OPF/NCX parser, XML/HTML entity decoder, configurable XHTML word-wrap reflow, chapter-local page index, and deterministic byte-offset bookmark mapping. |
| `cbz_adapter.zig` | CBZ/Manga natural-sorted page index, RTL dual-page spread & landscape solo pairing, gutter-crop rects, zoom minimap normalized viewport math, and lookahead preload window. |
| `sync_protocol.zig` | Pure-Zig OPDS 1.2 Atom XML parser, float-free KOSync JSON progress encode/decode & conflict reconciliation, and 6-digit PIN LAN drop chunked receiver with SHA-256 verification. |
| `zip_reader.zig` | Zero-heap ZIP central directory parser and pure-Zig RFC 1951 raw DEFLATE (stored/fixed/dynamic Huffman) entry reader with IEEE CRC-32 verification, tested directly against real EPUBs in `content/library/`. |
| `search.zig` | Zero-heap in-book full-text search over XHTML/plain chapters with tag stripping, entity decode, whole-word matching, page mapping, and context snippets. |
| `dict_popup.zig` | Offline dictionary popup with built-in sorted lexicon, inflection stemmer fallback, pluggable external `DictBackend` vtable, history stack, and `fw_os.Canvas` card rendering. |
| `catalog_scanner.zig` | O(1)-RAM EPUB metadata catalog scanner built on `zip_reader` + `epub_adapter` (title, author, RTL/LTR, spine count, deterministic 64-bit book ID), sweep-tested across all 64 real EPUBs in `content/library/`. |
| `stats.zig` | Zero-heap reading session timer, rolling WPM estimator, daily reading-goal progress, multi-day streak tracker, book completion ETA, and CRC-32 snapshot persistence. |
| `export_notes.zig` | Zero-heap RFC 8259 JSON and structured Markdown export/import round-trip for bookmarks, highlights, and notes with exact UTF-8 & escape handling. |
| `app.zig` | `fw_os.App` vtable adapter (`ReaderApp`) mapping `fw_os.Event` inputs, syncing frontlight & GC16 cadence to `fw_os.AppContext`, and rendering 16-gray E-Ink screens onto `fw_os.Canvas`. |
| `os_wiring.zig` | Comptime `fw_os.ui.*` (`ListView`/`GridView`/`ModalDialog`/`ToastQueue`/`VirtualKeyboard` search + 6-digit PIN) shell and `fw_os.StateStore` persistence (namespace `0x50`) for theme, typography, margins, RTL default, position, and `ReadingStats`. |
| `comms_sensors_bridge.zig` | Comptime bridges for `fw_drv_comms` (`HttpClient` OPDS/KOSync + `SdhiBlockDevice` hot-eject) and `fw_drv_sensors` (`TT21100` gestures + `LIS2DTW12` 0/90/180/270 deg orientation). |
| `storage_sync_bridge.zig` | Comptime bridges for `fw_drv_comms.fat32` (`/books/` directory walk -> `catalog_scanner` -> `LibraryShelf`), `fw_drv_display.{bitmap_font,transitions}` (4-bpp AA typography, icons, `DU` strip page turns, `GC16` anti-ghost clear), and `fw_drv_rtc.calendar` (UTC/local DST timestamps for bookmarks & reading stats). |
| `sync_security_bridge.zig` | Comptime bridges for `fw_os_sync` (`SyncQueue` offline turn coalescing, `LamportClock` + `mergeAnnotations` union, `SyncScheduler` battery/thermal/DSD512 gate, `CatalogBrowser`/`DownloadQueue`, and `BundleWriter`/`BundleReader` `'FBK1'` secret-excluding backup/restore), `fw_os_security` (`EncryptedSecretStore` at-rest KOSync/OPDS credentials + fail-closed `TlsPinTable` SPKI pinning), and `fw_os_diagnostics` (`FlightRecorder` structured telemetry). |
| `epub_fuzz.zig` | Adversarial ZIP/EPUB/OPF/NCX/XHTML/OPDS/JSON hardening helpers (`HardeningPolicy`, `auditZipArchive`, `validateEntryLimits`) and deterministic fuzz/regression test suite covering zip-bombs, 32-bit offset wraparounds, Zip-Slip traversal, DEFLATE block floods, XML nesting DoS, and real-EPUB corpus mutation fuzzing. |
| `root.zig` | Package facade re-exporting all sub-modules and `ReaderApp`. |

## Testing

Every domain sub-module is standalone-testable on host with `zig test`:

```sh
zig test src/apps/reader/settings.zig
zig test src/apps/reader/library.zig
zig test src/apps/reader/annotations.zig
zig test src/apps/reader/translate_overlay.zig
zig test src/apps/reader/sync.zig
zig test src/apps/reader/reader.zig
zig test src/apps/reader/controller.zig
```

Full `fw_os.App` integration tests run with `fw_os` wired via `zig build test` in `bsikar/ra8-ereader`.
