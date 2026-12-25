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
pub const app = @import("app.zig");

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
pub const ReaderApp = app.ReaderApp;
pub const APP_DESCRIPTOR = app.APP_DESCRIPTOR;

test {
    _ = settings;
    _ = library;
    _ = reader;
    _ = annotations;
    _ = translate_overlay;
    _ = sync;
    _ = controller;
    _ = render;
    _ = app;
}
