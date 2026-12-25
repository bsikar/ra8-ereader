//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the first-party Home Launcher & `.fwapp` app module.

pub const registry = @import("registry.zig");
pub const recent = @import("recent.zig");
pub const quick_shade = @import("quick_shade.zig");
pub const app = @import("app.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const render = @import("render.zig");
pub const drivers = @import("drivers.zig");
pub const ui_wiring = @import("ui_wiring.zig");
pub const interaction = @import("interaction.zig");
pub const workflow = @import("workflow.zig");
pub const shell_integration = @import("shell_integration.zig");

pub const Adapter = os_adapter.Adapter;
pub const Renderer = render.Renderer;
pub const OsLauncherBridge = drivers.OsLauncherBridge;
pub const PersistenceBridge = ui_wiring.PersistenceBridge;
pub const UiShell = ui_wiring.UiShell;
pub const TouchController = interaction.TouchController;
pub const HallCoverController = interaction.HallCoverController;
pub const OrientationController = interaction.OrientationController;
pub const ScreenAngle = interaction.ScreenAngle;
pub const LauncherSystemWorkflow = workflow.LauncherSystemWorkflow;
pub const SafeModeBanner = workflow.SafeModeBanner;
pub const WakePlanView = workflow.WakePlanView;
pub const SensorDispatchSummary = workflow.SensorDispatchSummary;
pub const LauncherShellBridge = shell_integration.LauncherShellBridge;
pub const ShellLayerId = shell_integration.ShellLayerId;
pub const ShellChordDispatch = shell_integration.ShellChordDispatch;
pub const ShellFrameSummary = shell_integration.ShellFrameSummary;

pub const LauncherApp = app.LauncherApp;
pub const Action = app.Action;
pub const AppRegistry = registry.AppRegistry;
pub const AppEntry = registry.AppEntry;
pub const AppKind = registry.AppKind;
pub const TileIcon = registry.TileIcon;
pub const FwappDescriptor = registry.FwappDescriptor;
pub const RecentActivity = recent.RecentActivity;
pub const RecentItem = recent.RecentItem;
pub const ActivityKind = recent.ActivityKind;
pub const QuickShade = quick_shade.QuickShade;
pub const AudioRoute = quick_shade.AudioRoute;
pub const RefreshMode = quick_shade.RefreshMode;
pub const FrontlightPreset = quick_shade.FrontlightPreset;

test {
    @import("std").testing.refAllDecls(@This());
}
