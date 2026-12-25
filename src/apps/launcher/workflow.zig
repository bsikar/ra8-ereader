//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 5 full E2E system workflows for the first-party Home Launcher:
//! wires `fw_os` P4/P5 (`CrashRecovery`, `Scheduler`, `FsService`) and
//! `fw_drv_sensors.SensorHub` into `LauncherApp` with safe-mode banner
//! enforcement, tickless wake planning, and unified sensor dispatch.

const std = @import("std");
const app_mod = @import("app.zig");
const interaction = @import("interaction.zig");

pub const LauncherApp = app_mod.LauncherApp;

pub const WorkflowError = error{
    SafeModeFwappBlocked,
    InvalidTile,
    PathFormatFailed,
};

pub const SafeModeBanner = struct {
    visible: bool = false,
    fwapps_blocked: bool = false,
    reason_code: u8 = 0,
    consecutive_boot_loops: u16 = 0,
    has_crash_report: bool = false,
    summary_buf: [160]u8 = @splat(0),
    summary_len: u8 = 0,

    pub fn summary(self: *const SafeModeBanner) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
};

pub const WakeSleepKind = enum(u8) {
    stay_awake,
    light_sleep,
    deep_sleep,
};

pub const WakePlanView = struct {
    kind: WakeSleepKind = .stay_awake,
    wake_after_ms: ?u32 = null,
    active_task_count: u8 = 0,
    deep_sleep_allowed: bool = false,
};

pub const SensorDispatchSummary = struct {
    events_processed: u8 = 0,
    cover_woke: bool = false,
    cover_slept: bool = false,
    orientation_deg: ?u16 = null,
    frontlight_updated: bool = false,
    touch_events: u8 = 0,
    drop_impacts: u8 = 0,
    sensor_faults: u8 = 0,
};

/// Comptime-generic bridge wiring `fw_os` (`CrashRecovery`, `Scheduler`,
/// `FsService`) and `fw_drv_sensors.SensorHub` into `LauncherApp`.
pub fn LauncherSystemWorkflow(comptime Os: type, comptime DrvSensors: type) type {
    return struct {
        /// Evaluate NOINIT boot-loop / crash state on boot and construct the
        /// Launcher safe-mode banner (blocking third-party `.fwapp` launches
        /// whenever `BootMode.safe_mode` is active).
        pub fn evaluateBootRecovery(
            app: *LauncherApp,
            crash: *Os.CrashRecovery,
            reset_reason: Os.ResetReason,
            manual_combo_held: bool,
        ) SafeModeBanner {
            const decision = crash.onBoot(reset_reason, manual_combo_held);
            const in_safe_mode = decision.mode == .safe_mode;

            var banner = SafeModeBanner{
                .visible = in_safe_mode or decision.has_crash_report,
                .fwapps_blocked = in_safe_mode,
                .reason_code = @backingInt(decision.reason),
                .consecutive_boot_loops = decision.consecutive_boot_loops,
                .has_crash_report = decision.has_crash_report,
            };
            const text = crash.formatSummary(&banner.summary_buf);
            banner.summary_len = @intCast(text.len);

            if (banner.visible) {
                app.dirty_refresh = .quality_gc16;
            }
            return banner;
        }

        /// Execute a recovery shell action from the Launcher safe-mode banner.
        pub fn applyRecoveryAction(
            banner: *SafeModeBanner,
            crash: *Os.CrashRecovery,
            action: Os.RecoveryShellAction,
        ) Os.RecoveryShellAction {
            const applied = crash.applyRecoveryAction(action);
            switch (applied) {
                .reboot_normal => {
                    banner.visible = false;
                    banner.fwapps_blocked = false;
                },
                .disable_fwapp => {
                    banner.fwapps_blocked = true;
                },
                .reset_settings, .enter_usb_dfu, .none => {},
            }
            return applied;
        }

        /// Launch a grid tile while enforcing Safe Mode `.fwapp` blocks and
        /// `FsService` SD-mount checks for `/fwapps/<id>.fwapp`.
        pub fn launchWithSafeModeAndFsGuard(
            app: *LauncherApp,
            banner: *const SafeModeBanner,
            fs: *Os.FsService,
            tile_index: usize,
        ) ![]const u8 {
            if (tile_index >= app.reg.count) return WorkflowError.InvalidTile;
            const entry = &app.reg.entries[tile_index];
            if (entry.kind == .third_party_fwapp) {
                if (banner.fwapps_blocked) {
                    return WorkflowError.SafeModeFwappBlocked;
                }
                var path_buf: [64]u8 = undefined;
                const fwapp_path = std.fmt.bufPrint(
                    &path_buf,
                    "/fwapps/{s}.fwapp",
                    .{entry.id()},
                ) catch return WorkflowError.PathFormatFailed;
                _ = try fs.resolve(
                    .{ .first_party_app = LauncherApp.app_id },
                    fwapp_path,
                    .read,
                );
            }
            app.handleAction(.{ .select_tile_index = tile_index });
            app.handleAction(.launch_selected);
            return app.consumeLaunchIntent() orelse entry.id();
        }

        /// Compute tickless MCU sleep / RTC wake plan from `Os.Scheduler`,
        /// forbidding deep sleep while audio is streaming.
        pub fn planTicklessWake(
            scheduler: *const Os.Scheduler,
            now_ms: u64,
            min_light_sleep_ms: u32,
            min_deep_sleep_ms: u32,
            audio_playing: bool,
            cover_closed: bool,
        ) WakePlanView {
            const deep_allowed = !audio_playing and cover_closed;
            const plan = scheduler.planSleep(
                now_ms,
                min_light_sleep_ms,
                min_deep_sleep_ms,
                deep_allowed,
            );
            return .{
                .kind = switch (plan.kind) {
                    .stay_awake => .stay_awake,
                    .light_sleep => .light_sleep,
                    .deep_sleep => .deep_sleep,
                },
                .wake_after_ms = plan.wake_after_ms,
                .active_task_count = plan.active_task_count,
                .deep_sleep_allowed = deep_allowed,
            };
        }

        /// Step the cooperative `Scheduler` and confirm healthy boot uptime
        /// with `CrashRecovery` (dismissing non-safe-mode crash banners once healthy).
        pub fn stepSystemTick(
            crash: *Os.CrashRecovery,
            banner: *SafeModeBanner,
            scheduler: *Os.Scheduler,
            now_ms: u64,
            dt_ms: u32,
        ) bool {
            _ = scheduler.step(now_ms);
            const confirmed = crash.tickHealthy(dt_ms);
            if (confirmed and !banner.fwapps_blocked) {
                banner.visible = false;
            }
            return confirmed;
        }

        /// Poll `fw_drv_sensors.SensorHub` once and dispatch cover wake/sleep,
        /// orientation rotation, ALS auto-frontlight, touch, drop, and faults.
        pub fn dispatchSensorHub(
            app: *LauncherApp,
            hub: *DrvSensors.SensorHub,
            orient: *interaction.OrientationController,
            now_ms: u64,
        ) SensorDispatchSummary {
            const batch = hub.poll(now_ms);
            var out = SensorDispatchSummary{};

            for (batch.slice()) |ev| {
                out.events_processed +|= 1;
                switch (ev) {
                    .cover_sleep => {
                        out.cover_slept = true;
                        if (app.shade.open) {
                            app.handleAction(.shade_close);
                        }
                    },
                    .cover_wake => {
                        out.cover_woke = true;
                        app.dirty_refresh = .quality_gc16;
                    },
                    .orientation_changed => |ori| {
                        out.orientation_deg = ori.rotation_deg;
                        const angle: interaction.ScreenAngle = switch (ori.rotation_deg) {
                            90 => .deg90,
                            180 => .deg180,
                            270 => .deg270,
                            else => .deg0,
                        };
                        if (!orient.locked and orient.angle != angle) {
                            orient.angle = angle;
                            app.dirty_refresh = .quality_gc16;
                        }
                    },
                    .auto_frontlight_target => |fl| {
                        const warm_pct: u8 = @intCast(@min(@as(u16, 100), fl.warm_pwm_permille / 10));
                        const cool_pct: u8 = @intCast(@min(@as(u16, 100), fl.cool_pwm_permille / 10));
                        app.handleAction(.{ .shade_set_warm = warm_pct });
                        app.handleAction(.{ .shade_set_cool = cool_pct });
                        out.frontlight_updated = true;
                    },
                    .touch => |t| {
                        if (!t.palm_rejected and t.count > 0) {
                            out.touch_events +|= 1;
                        }
                    },
                    .gesture => {
                        out.touch_events +|= 1;
                    },
                    .drop_impact => {
                        out.drop_impacts +|= 1;
                    },
                    .sensor_fault => {
                        out.sensor_faults +|= 1;
                    },
                }
            }
            return out;
        }
    };
}

test "LauncherSystemWorkflow: SafeMode banner, FsService fwapp guard, tickless wake, and SensorHub dispatch" {
    const FakeOs = struct {
        pub const ResetReason = enum(u8) { power_on = 0, watchdog = 2 };
        pub const BootMode = enum(u8) { normal = 0, safe_mode = 1 };
        pub const SafeModeReason = enum(u8) { none = 0, boot_loop_threshold = 1 };
        pub const RecoveryShellAction = enum(u8) { none = 0, reboot_normal = 1, disable_fwapp = 2, reset_settings = 3, enter_usb_dfu = 4 };
        pub const BootDecision = struct {
            mode: BootMode = .safe_mode,
            reason: SafeModeReason = .boot_loop_threshold,
            consecutive_boot_loops: u16 = 3,
            has_crash_report: bool = true,
        };
        pub const CrashRecovery = struct {
            uptime_ms: u32 = 0,
            pub fn onBoot(_: *CrashRecovery, _: ResetReason, _: bool) BootDecision {
                return .{};
            }
            pub fn formatSummary(_: *const CrashRecovery, out: []u8) []const u8 {
                const msg = "SAFE MODE: boot_loop x3";
                @memcpy(out[0..msg.len], msg);
                return out[0..msg.len];
            }
            pub fn applyRecoveryAction(_: *CrashRecovery, act: RecoveryShellAction) RecoveryShellAction {
                return act;
            }
            pub fn tickHealthy(self: *CrashRecovery, dt_ms: u32) bool {
                self.uptime_ms += dt_ms;
                return self.uptime_ms >= 15_000;
            }
        };

        pub const OpenMode = enum(u8) { read, write, create, delete };
        pub const CallerPrincipal = union(enum) { first_party_app: []const u8 };
        pub const ResolvedPath = struct { ok: bool = true };
        pub const FsService = struct {
            sd_mounted: bool = true,
            pub fn resolve(self: *FsService, _: CallerPrincipal, _: []const u8, _: OpenMode) !ResolvedPath {
                if (!self.sd_mounted) return error.MediaNotMounted;
                return .{};
            }
        };

        pub const SleepKind = enum(u8) { stay_awake = 0, light_sleep = 1, deep_sleep = 2 };
        pub const SleepPlan = struct { kind: SleepKind, wake_after_ms: ?u32, active_task_count: u8 };
        pub const StepStats = struct { fired_count: u16 = 1 };
        pub const Scheduler = struct {
            next_ms: ?u32 = 5_000,
            pub fn step(_: *Scheduler, _: u64) StepStats {
                return .{};
            }
            pub fn planSleep(self: *const Scheduler, _: u64, min_light: u32, min_deep: u32, deep_allowed: bool) SleepPlan {
                const w = self.next_ms orelse return .{
                    .kind = if (deep_allowed) .deep_sleep else .light_sleep,
                    .wake_after_ms = null,
                    .active_task_count = 0,
                };
                if (deep_allowed and w >= min_deep) return .{ .kind = .deep_sleep, .wake_after_ms = w, .active_task_count = 1 };
                if (w >= min_light) return .{ .kind = .light_sleep, .wake_after_ms = w, .active_task_count = 1 };
                return .{ .kind = .stay_awake, .wake_after_ms = w, .active_task_count = 1 };
            }
        };
    };

    const FakeDrvSensors = struct {
        pub const TouchSummary = struct { count: u8, primary_x: u16, primary_y: u16, palm_rejected: bool };
        pub const OrientationPayload = struct { rotation_deg: u16 };
        pub const FrontlightTarget = struct { warm_pwm_permille: u16, cool_pwm_permille: u16 };
        pub const HubEvent = union(enum) {
            touch: TouchSummary,
            gesture: u8,
            cover_wake: void,
            cover_sleep: void,
            orientation_changed: OrientationPayload,
            auto_frontlight_target: FrontlightTarget,
            drop_impact: u8,
            sensor_fault: u8,
        };
        pub const EventBatch = struct {
            items: [8]HubEvent = undefined,
            len: usize = 0,
            pub fn slice(self: *const EventBatch) []const HubEvent {
                return self.items[0..self.len];
            }
        };
        pub const SensorHub = struct {
            pub fn poll(_: *SensorHub, _: u64) EventBatch {
                var b = EventBatch{};
                b.items[0] = .cover_wake;
                b.items[1] = .{ .orientation_changed = .{ .rotation_deg = 90 } };
                b.items[2] = .{ .auto_frontlight_target = .{ .warm_pwm_permille = 650, .cool_pwm_permille = 250 } };
                b.items[3] = .{ .touch = .{ .count = 1, .primary_x = 120, .primary_y = 240, .palm_rejected = false } };
                b.items[4] = .{ .sensor_fault = 2 };
                b.len = 5;
                return b;
            }
        };
    };

    const Wf = LauncherSystemWorkflow(FakeOs, FakeDrvSensors);
    var app = LauncherApp.init();
    _ = try app.reg.registerFwapp(.{ .id = "chess", .title = "Chess", .version = "1.0", .storage_kb = 128 });
    var crash = FakeOs.CrashRecovery{};
    var fs = FakeOs.FsService{};
    var sched = FakeOs.Scheduler{};
    var hub = FakeDrvSensors.SensorHub{};
    var orient = interaction.OrientationController{};

    // Safe mode blocks third-party .fwapp launch while still allowing first-party Reader.
    var banner = Wf.evaluateBootRecovery(&app, &crash, .watchdog, false);
    try std.testing.expect(banner.visible);
    try std.testing.expect(banner.fwapps_blocked);
    try std.testing.expectEqualStrings("SAFE MODE: boot_loop x3", banner.summary());
    try std.testing.expectError(WorkflowError.SafeModeFwappBlocked, Wf.launchWithSafeModeAndFsGuard(&app, &banner, &fs, 4));
    const first_party_id = try Wf.launchWithSafeModeAndFsGuard(&app, &banner, &fs, 0);
    try std.testing.expectEqualStrings("reader", first_party_id);

    // Clearing safe mode restores .fwapp launch gated by FsService SD mount.
    _ = Wf.applyRecoveryAction(&banner, &crash, .reboot_normal);
    try std.testing.expect(!banner.fwapps_blocked);
    fs.sd_mounted = false;
    try std.testing.expectError(error.MediaNotMounted, Wf.launchWithSafeModeAndFsGuard(&app, &banner, &fs, 4));
    fs.sd_mounted = true;
    const fwapp_id = try Wf.launchWithSafeModeAndFsGuard(&app, &banner, &fs, 4);
    try std.testing.expectEqualStrings("chess", fwapp_id);

    // Tickless wake planner forbids deep sleep during active audio playback.
    const playing_plan = Wf.planTicklessWake(&sched, 1000, 100, 2000, true, true);
    try std.testing.expectEqual(WakeSleepKind.light_sleep, playing_plan.kind);
    const closed_idle_plan = Wf.planTicklessWake(&sched, 1000, 100, 2000, false, true);
    try std.testing.expectEqual(WakeSleepKind.deep_sleep, closed_idle_plan.kind);

    // SensorHub dispatch updates orientation + warm/cool frontlight + fault count.
    const disp = Wf.dispatchSensorHub(&app, &hub, &orient, 2000);
    try std.testing.expect(disp.cover_woke);
    try std.testing.expectEqual(@as(?u16, 90), disp.orientation_deg);
    try std.testing.expectEqual(interaction.ScreenAngle.deg90, orient.angle);
    try std.testing.expectEqual(@as(u8, 65), app.shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 25), app.shade.frontlight_cool_pct);
    try std.testing.expectEqual(@as(u8, 1), disp.sensor_faults);
    try std.testing.expect(Wf.stepSystemTick(&crash, &banner, &sched, 16_000, 15_000));
}
