//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the first-party rear Camera app module
//! (RPi Cam 3 SC1223 / Sony IMX708 @ 0x1A + DW9807 @ 0x0C + TPS61052 @ 0x33).

pub const sensor = @import("sensor.zig");
pub const gallery = @import("gallery.zig");
pub const app = @import("app.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const render = @import("render.zig");
pub const drivers = @import("drivers.zig");
pub const pipeline_wiring = @import("pipeline_wiring.zig");
pub const interaction = @import("interaction.zig");
pub const workflow = @import("workflow.zig");
pub const shell_integration = @import("shell_integration.zig");

pub const Adapter = os_adapter.Adapter;
pub const Renderer = render.Renderer;
pub const CameraHardwareBridge = drivers.CameraHardwareBridge;
pub const ThermalBridge = drivers.ThermalBridge;
pub const ViewfinderPipelineBridge = pipeline_wiring.ViewfinderPipelineBridge;
pub const PersistenceBridge = pipeline_wiring.PersistenceBridge;
pub const UiShell = pipeline_wiring.UiShell;
pub const TouchController = interaction.TouchController;
pub const PreviewZoom = interaction.PreviewZoom;
pub const IspAeAdapter = interaction.IspAeAdapter;
pub const CameraExifWorkflow = workflow.CameraExifWorkflow;
pub const ExifCaptureSummary = workflow.ExifCaptureSummary;
pub const CameraShellBridge = shell_integration.CameraShellBridge;
pub const ShutterChordOutcome = shell_integration.ShutterChordOutcome;

pub const CameraApp = app.CameraApp;
pub const Screen = app.Screen;
pub const Action = app.Action;
pub const StatusNotice = app.StatusNotice;
pub const SensorState = sensor.SensorState;
pub const PreviewMode = sensor.PreviewMode;
pub const CaptureResolution = sensor.CaptureResolution;
pub const AfState = sensor.AfState;
pub const FlashMode = sensor.FlashMode;
pub const ThermalStatus = sensor.ThermalStatus;
pub const SensorController = sensor.SensorController;
pub const PhotoEntry = gallery.PhotoEntry;
pub const StorageStatus = gallery.StorageStatus;
pub const Gallery = gallery.Gallery;

test {
    @import("std").testing.refAllDecls(@This());
}
