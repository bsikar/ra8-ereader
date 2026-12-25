//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the first-party System Settings app module.

pub const connectivity = @import("connectivity.zig");
pub const device = @import("device.zig");
pub const system = @import("system.zig");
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
pub const PowerDriverBridge = drivers.PowerDriverBridge;
pub const OsServicesBridge = drivers.OsServicesBridge;
pub const PersistenceBridge = ui_wiring.PersistenceBridge;
pub const UiShell = ui_wiring.UiShell;
pub const TouchController = interaction.TouchController;
pub const PowerBudgetView = interaction.PowerBudgetView;
pub const PowerBudgetBridge = interaction.PowerBudgetBridge;
pub const DisplayDiagnosticsView = interaction.DisplayDiagnosticsView;
pub const DisplayDiagnosticsBridge = interaction.DisplayDiagnosticsBridge;
pub const SettingsHardwareWorkflow = workflow.SettingsHardwareWorkflow;
pub const OtaBootSummary = workflow.OtaBootSummary;
pub const AudioDiagnosticsView = workflow.AudioDiagnosticsView;
pub const SdCardHealthView = workflow.SdCardHealthView;
pub const SettingsSecurityDiagnosticsBridge = shell_integration.SettingsSecurityDiagnosticsBridge;
pub const IdentityStatusView = shell_integration.IdentityStatusView;
pub const PinTableSummary = shell_integration.PinTableSummary;
pub const SupportExportResult = shell_integration.SupportExportResult;

pub const SettingsApp = app.SettingsApp;
pub const Section = app.Section;
pub const Action = app.Action;
pub const WifiSettings = connectivity.WifiSettings;
pub const WifiState = connectivity.WifiState;
pub const WifiSecurity = connectivity.WifiSecurity;
pub const BluetoothSettings = connectivity.BluetoothSettings;
pub const BtCodec = connectivity.BtCodec;
pub const BtPairState = connectivity.BtPairState;
pub const DisplaySettings = device.DisplaySettings;
pub const RefreshPreference = device.RefreshPreference;
pub const PowerStatus = device.PowerStatus;
pub const ChargeState = device.ChargeState;
pub const PdVoltage = device.PdVoltage;
pub const StorageInfo = device.StorageInfo;
pub const ThermalTelemetry = device.ThermalTelemetry;
pub const ThermalTier = device.ThermalTier;
pub const AboutInfo = system.AboutInfo;
pub const OtaController = system.OtaController;
pub const OtaState = system.OtaState;
pub const FactoryResetController = system.FactoryResetController;
pub const FactoryResetStage = system.FactoryResetStage;

test {
    @import("std").testing.refAllDecls(@This());
}
