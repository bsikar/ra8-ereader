//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the first-party Audiophile DAP app module.

pub const library = @import("library.zig");
pub const dsp = @import("dsp.zig");
pub const output = @import("output.zig");
pub const app = @import("app.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const render = @import("render.zig");
pub const drivers = @import("drivers.zig");
pub const media_wiring = @import("media_wiring.zig");
pub const interaction = @import("interaction.zig");
pub const workflow = @import("workflow.zig");
pub const shell_integration = @import("shell_integration.zig");

pub const Adapter = os_adapter.Adapter;
pub const Renderer = render.Renderer;
pub const AudioBridge = drivers.AudioBridge;
pub const PowerThermalBridge = drivers.PowerThermalBridge;
pub const MediaBridge = media_wiring.MediaBridge;
pub const PersistenceBridge = media_wiring.PersistenceBridge;
pub const UiShell = media_wiring.UiShell;
pub const TouchController = interaction.TouchController;
pub const AudioDriverPhase2Bridge = interaction.AudioDriverPhase2Bridge;
pub const HardwareDspControls = interaction.HardwareDspControls;
pub const DapHardwareWorkflow = workflow.DapHardwareWorkflow;
pub const AudioPostSummary = workflow.AudioPostSummary;
pub const CalibrationView = workflow.CalibrationView;
pub const ProtectionStatusView = workflow.ProtectionStatusView;
pub const Uac2SessionState = workflow.Uac2SessionState;
pub const DapShellBridge = shell_integration.DapShellBridge;
pub const MiniAudioBarSnapshot = shell_integration.MiniAudioBarSnapshot;
pub const DapInputDispatch = shell_integration.DapInputDispatch;

pub const DapApp = app.DapApp;
pub const Screen = app.Screen;
pub const Action = app.Action;
pub const BrowseTab = library.BrowseTab;
pub const Codec = library.Codec;
pub const TrackMeta = library.TrackMeta;
pub const TrackSpec = library.TrackSpec;
pub const MusicLibrary = library.MusicLibrary;
pub const EqPreset = dsp.EqPreset;
pub const CrossfeedMode = dsp.CrossfeedMode;
pub const LoudnessNorm = dsp.LoudnessNorm;
pub const VolumeControl = dsp.VolumeControl;
pub const DspState = dsp.DspState;
pub const OutputRoute = output.OutputRoute;
pub const AmpMode = output.AmpMode;
pub const ThermalTier = output.ThermalTier;
pub const LockoutReason = output.LockoutReason;
pub const EnvironmentTelemetry = output.EnvironmentTelemetry;
pub const OutputController = output.OutputController;
pub const MicSource = output.MicSource;
pub const MicRecorderStub = output.MicRecorderStub;

test {
    @import("std").testing.refAllDecls(@This());
}
