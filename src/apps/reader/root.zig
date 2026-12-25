//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public facade for the first-party E-Reader application module (`src/apps/reader/`).

pub const settings = @import("settings.zig");
pub const library = @import("library.zig");
pub const reader = @import("reader.zig");
pub const annotations = @import("annotations.zig");
pub const translate_overlay = @import("translate_overlay.zig");
pub const sync = @import("sync.zig");
pub const controller = @import("controller.zig");
pub const render = @import("render.zig");
pub const epub_adapter = @import("epub_adapter.zig");
pub const cbz_adapter = @import("cbz_adapter.zig");
pub const sync_protocol = @import("sync_protocol.zig");
pub const zip_reader = @import("zip_reader.zig");
pub const search = @import("search.zig");
pub const dict_popup = @import("dict_popup.zig");
pub const catalog_scanner = @import("catalog_scanner.zig");
pub const stats = @import("stats.zig");
pub const export_notes = @import("export_notes.zig");
pub const app = @import("app.zig");
pub const os_wiring = @import("os_wiring.zig");
pub const comms_sensors_bridge = @import("comms_sensors_bridge.zig");
pub const storage_sync_bridge = @import("storage_sync_bridge.zig");

pub const ReaderSettings = settings.ReaderSettings;
pub const FontFamily = settings.FontFamily;
pub const FrontlightPreset = settings.FrontlightPreset;
pub const FrontlightState = settings.FrontlightState;
pub const LibraryShelf = library.LibraryShelf;
pub const BookEntry = library.BookEntry;
pub const BookFormat = library.BookFormat;
pub const ReaderEngine = reader.ReaderEngine;
pub const ReadingMode = reader.ReadingMode;
pub const AnnotationManager = annotations.AnnotationManager;
pub const HighlightColor = annotations.HighlightColor;
pub const TranslateOverlay = translate_overlay.TranslateOverlay;
pub const SyncManager = sync.SyncManager;
pub const KosyncManager = sync.KosyncManager;
pub const ReaderController = controller.ReaderController;
pub const ThemeMode = render.ThemeMode;
pub const Palette = render.Palette;
pub const RenderStats = render.RenderStats;
pub const OpfPackage = epub_adapter.OpfPackage;
pub const OpfSummary = epub_adapter.OpfSummary;
pub const ReflowConfig = epub_adapter.ReflowConfig;
pub const ChapterPageIndex = epub_adapter.ChapterPageIndex;
pub const CbzAdapter = cbz_adapter.CbzAdapter;
pub const SpreadMode = cbz_adapter.SpreadMode;
pub const OpdsFeed = sync_protocol.OpdsFeed;
pub const KosyncPayload = sync_protocol.KosyncPayload;
pub const LanDropReceiver = sync_protocol.LanDropReceiver;
pub const ZipArchive = zip_reader.ZipArchive;
pub const ZipEntry = zip_reader.ZipEntry;
pub const InBookSearch = search.InBookSearch;
pub const InBookHit = search.InBookHit;
pub const DictPopup = dict_popup.DictPopup;
pub const DictEntry = dict_popup.DictEntry;
pub const BookCatalogEntry = catalog_scanner.BookCatalogEntry;
pub const ReadingStats = stats.ReadingStats;
pub const ImportReport = export_notes.ImportReport;
pub const ReaderApp = app.ReaderApp;
pub const APP_DESCRIPTOR = app.APP_DESCRIPTOR;
pub const OsWiring = os_wiring.OsWiring;
pub const DefaultOsWiring = os_wiring.DefaultOsWiring;
pub const CommsBridge = comms_sensors_bridge.CommsBridge;
pub const SensorsBridge = comms_sensors_bridge.SensorsBridge;
pub const Fat32CatalogBridge = storage_sync_bridge.Fat32CatalogBridge;
pub const DisplayAaBridge = storage_sync_bridge.DisplayAaBridge;
pub const RtcCalendarBridge = storage_sync_bridge.RtcCalendarBridge;

test {
    _ = settings;
    _ = library;
    _ = reader;
    _ = annotations;
    _ = translate_overlay;
    _ = sync;
    _ = controller;
    _ = render;
    _ = epub_adapter;
    _ = cbz_adapter;
    _ = sync_protocol;
    _ = zip_reader;
    _ = search;
    _ = dict_popup;
    _ = catalog_scanner;
    _ = stats;
    _ = export_notes;
    _ = app;
    _ = os_wiring;
    _ = comms_sensors_bridge;
    _ = storage_sync_bridge;
}
