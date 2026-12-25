//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed, freestanding RA8P1 MMIO register-map glue for the ereader board:
//! - RIIC0 (`I2C_SENS`), RIIC1 (`IIC1_CAM`), RIIC2 (`I2C_PWR`) (HUM Ch 39.2)
//! - SCI5 (`FSC-BT1058` Bluetooth UART) & SCI0 (`ESP32-C6` UART) (HUM Ch 38)
//! - OSPI0 / xSPI0 (`IS25LX512M` 64 MiB Octal NOR on `OM_0_CS1`) (HUM Ch 44)
//! - Port 9 `PCNTR3` atomic single-write EPD strobe (`EPD_D0..D7` + `EPD_SPH`) & `PmnPFS` (HUM Ch 19-20)
//! - GPT10 dual-channel Cool/Warm frontlight PWM (`FL_COOL_PWM`/`FL_WARM_PWM`) & AGT0 timer (HUM Ch 22, 24)
//! - Armv8-M PMSAv8 MPU register loader for Cortex-M85 & Cortex-M33 (`0xE000_ED90`)
//!
//! All register addresses match Renesas RA8P1 HUM and `ra8_hal` / `ra8_mpu` verbatim.
//! Generic over `MmioBus` so host unit tests exercise every register write sequence
//! deterministically while freestanding M85/M33 builds bind directly to `HardwareMmio`.

const std = @import("std");
const gpio = @import("gpio.zig");
const i2c = @import("i2c.zig");
const ipc_layout = @import("ipc_layout.zig");
const mcu = @import("mcu.zig");

/// Freestanding typed MMIO bus vtable (zero heap, zero libc, mockable on host).
pub const MmioBus = struct {
    ptr: *anyopaque,
    read8Fn: *const fn (*anyopaque, addr: usize) u8,
    write8Fn: *const fn (*anyopaque, addr: usize, val: u8) void,
    read16Fn: *const fn (*anyopaque, addr: usize) u16,
    write16Fn: *const fn (*anyopaque, addr: usize, val: u16) void,
    read32Fn: *const fn (*anyopaque, addr: usize) u32,
    write32Fn: *const fn (*anyopaque, addr: usize, val: u32) void,
    barrierFn: *const fn (*anyopaque) void,

    pub fn read8(self: MmioBus, addr: usize) u8 {
        return self.read8Fn(self.ptr, addr);
    }
    pub fn write8(self: MmioBus, addr: usize, val: u8) void {
        self.write8Fn(self.ptr, addr, val);
    }
    pub fn read16(self: MmioBus, addr: usize) u16 {
        return self.read16Fn(self.ptr, addr);
    }
    pub fn write16(self: MmioBus, addr: usize, val: u16) void {
        self.write16Fn(self.ptr, addr, val);
    }
    pub fn read32(self: MmioBus, addr: usize) u32 {
        return self.read32Fn(self.ptr, addr);
    }
    pub fn write32(self: MmioBus, addr: usize, val: u32) void {
        self.write32Fn(self.ptr, addr, val);
    }
    pub fn barrier(self: MmioBus) void {
        self.barrierFn(self.ptr);
    }
};

/// Direct volatile MMIO implementation for Cortex-M85 & Cortex-M33 freestanding silicon.
pub const HardwareMmio = struct {
    var token: u8 = 0;

    pub fn bus() MmioBus {
        return .{
            .ptr = @ptrCast(&token),
            .read8Fn = hwRead8,
            .write8Fn = hwWrite8,
            .read16Fn = hwRead16,
            .write16Fn = hwWrite16,
            .read32Fn = hwRead32,
            .write32Fn = hwWrite32,
            .barrierFn = hwBarrier,
        };
    }

    fn hwRead8(_: *anyopaque, addr: usize) u8 {
        if (addr == 0) return 0;
        return @as(*const volatile u8, @ptrFromInt(addr)).*;
    }
    fn hwWrite8(_: *anyopaque, addr: usize, val: u8) void {
        if (addr == 0) return;
        @as(*volatile u8, @ptrFromInt(addr)).* = val;
    }
    fn hwRead16(_: *anyopaque, addr: usize) u16 {
        if (addr == 0 or (addr & 1) != 0) return 0;
        return @as(*const volatile u16, @ptrFromInt(addr)).*;
    }
    fn hwWrite16(_: *anyopaque, addr: usize, val: u16) void {
        if (addr == 0 or (addr & 1) != 0) return;
        @as(*volatile u16, @ptrFromInt(addr)).* = val;
    }
    fn hwRead32(_: *anyopaque, addr: usize) u32 {
        if (addr == 0 or (addr & 3) != 0) return 0;
        return @as(*const volatile u32, @ptrFromInt(addr)).*;
    }
    fn hwWrite32(_: *anyopaque, addr: usize, val: u32) void {
        if (addr == 0 or (addr & 3) != 0) return;
        @as(*volatile u32, @ptrFromInt(addr)).* = val;
    }
    fn hwBarrier(_: *anyopaque) void {
        const builtin = @import("builtin");
        if (builtin.cpu.arch == .thumb) {
            asm volatile ("dsb sy\nisb sy" ::: .{ .memory = true });
        }
    }
};

/// RIIC0 (`I2C_SENS`), RIIC1 (`IIC1_CAM`), RIIC2 (`I2C_PWR`) register map (HUM Ch 39.2.1).
pub const riic = struct {
    pub const base_addr: usize = 0x4025_E000;
    pub const channel_stride: usize = 0x100;
    pub const channel_count: u8 = 3;

    pub const off_iccr1: usize = 0x00;
    pub const off_iccr2: usize = 0x01;
    pub const off_icmr1: usize = 0x02;
    pub const off_icfer: usize = 0x05;
    pub const off_icsr2: usize = 0x09;
    pub const off_icbrl: usize = 0x10;
    pub const off_icbrh: usize = 0x11;
    pub const off_icdrt: usize = 0x12;
    pub const off_icdrr: usize = 0x13;

    pub const iccr1_iicrst: u8 = 1 << 6;
    pub const iccr1_ice: u8 = 1 << 7;
    pub const iccr2_st: u8 = 1 << 1;
    pub const iccr2_rs: u8 = 1 << 2;
    pub const iccr2_sp: u8 = 1 << 3;
    pub const iccr2_bbsy: u8 = 1 << 7;
    pub const icfer_male: u8 = 1 << 1;
    pub const icfer_nacke: u8 = 1 << 4;
    pub const icfer_scle: u8 = 1 << 6;
    pub const icfer_fmpe: u8 = 1 << 7;
    pub const icsr2_al: u8 = 1 << 1;
    pub const icsr2_start: u8 = 1 << 2;
    pub const icsr2_stop: u8 = 1 << 3;
    pub const icsr2_nackf: u8 = 1 << 4;
    pub const icsr2_tdre: u8 = 1 << 7;

    pub fn channelForBus(bus_id: i2c.BusId) ?u8 {
        return switch (bus_id) {
            .i2c_sens => 0,
            .iic1_cam => 1,
            .i2c_pwr => 2,
            .i2c_pd_local, .i2c_pdb_local => null,
        };
    }

    pub fn base(channel: u8) ?usize {
        if (channel >= channel_count) return null;
        return base_addr + @as(usize, channel) * channel_stride;
    }

    /// Execute HUM Ch 39.3.2 RIIC reset + bitrate + enable sequence.
    pub fn configureController(mmio: MmioBus, channel: u8, cks: u3, icbrl: u8, icbrh: u8, fast_plus: bool) bool {
        const b = base(channel) orelse return false;
        // 1. Disable ICE, assert IICRST, re-enable ICE for register programming.
        mmio.write8(b + off_iccr1, 0);
        mmio.write8(b + off_iccr1, iccr1_iicrst);
        mmio.write8(b + off_iccr1, iccr1_ice | iccr1_iicrst);
        // 2. Clock divider + bit-rate high/low + single-master feature enables.
        mmio.write8(b + off_icmr1, (@as(u8, cks) << 4) | 0x08);
        mmio.write8(b + off_icbrl, icbrl | 0xE0);
        mmio.write8(b + off_icbrh, icbrh | 0xE0);
        var fer: u8 = icfer_male | icfer_nacke | icfer_scle;
        if (fast_plus) fer |= icfer_fmpe;
        mmio.write8(b + off_icfer, fer);
        // 3. Release IICRST while keeping ICE asserted.
        mmio.write8(b + off_iccr1, iccr1_ice);
        return true;
    }
};

/// SCI_B (`SCI0` ESP32-C6 service UART, `SCI5` FSC-BT1058 BT UART) (HUM Ch 38).
pub const sci = struct {
    pub const base_addr: usize = 0x4035_8000;
    pub const channel_stride: usize = 0x100;
    pub const channel_count: u8 = 10;
    pub const esp32_channel: u8 = 0;
    pub const bt_channel: u8 = 5;

    pub const off_rdr: usize = 0x00;
    pub const off_tdr: usize = 0x04;
    pub const off_ccr0: usize = 0x08;
    pub const off_ccr1: usize = 0x0C;
    pub const off_ccr2: usize = 0x10;
    pub const off_ccr3: usize = 0x14;
    pub const off_fcr: usize = 0x24;
    pub const off_csr: usize = 0x48;
    pub const off_cfclr: usize = 0x68;
    pub const off_ffclr: usize = 0x70;

    pub const ccr0_re: u32 = 1 << 0;
    pub const ccr0_te: u32 = 1 << 4;
    pub const ccr1_ctse: u32 = 1 << 0;
    pub const csr_tdre: u32 = 1 << 29;
    pub const csr_tend: u32 = 1 << 30;
    pub const csr_rdrf: u32 = 1 << 31;

    pub fn base(channel: u8) ?usize {
        if (channel >= channel_count) return null;
        return base_addr + @as(usize, channel) * channel_stride;
    }

    pub fn configureAsyncUart(mmio: MmioBus, channel: u8, brr: u8, hw_flow_ctrl: bool) bool {
        const b = base(channel) orelse return false;
        mmio.write32(b + off_ccr0, 0);
        mmio.write32(b + off_ccr1, if (hw_flow_ctrl) ccr1_ctse else 0);
        mmio.write32(b + off_ccr2, (@as(u32, brr) << 8) | 0x0000_0004);
        mmio.write32(b + off_ccr3, 0x0000_1203); // 8N1 async
        mmio.write32(b + off_cfclr, 0xFFFF_FFFF);
        mmio.write32(b + off_ccr0, ccr0_re | ccr0_te);
        return true;
    }

    pub fn writeByteBlocking(mmio: MmioBus, channel: u8, byte: u8, poll_limit: u32) bool {
        const b = base(channel) orelse return false;
        var tries: u32 = 0;
        while (tries < poll_limit) : (tries += 1) {
            if ((mmio.read32(b + off_csr) & csr_tdre) != 0) {
                mmio.write32(b + off_tdr, byte);
                return true;
            }
        }
        return false;
    }
};

/// OSPI0 / xSPI0 (`IS25LX512M-JHLE` 64 MiB Octal NOR on `OM_0_CS1`, XIP `0x9000_0000`).
pub const ospi0 = struct {
    pub const base_addr: usize = 0x4026_8000;
    pub const off_wrapcfg: usize = 0x000;
    pub const off_comcfg: usize = 0x004;
    pub const off_liocfg0: usize = 0x050;
    pub const off_liocfg1: usize = 0x054;
    pub const off_bmctl0: usize = 0x060;
    pub const off_cmctlch0: usize = 0x068;
    pub const off_cmctlch1: usize = 0x06C;
    pub const off_cdctl0: usize = 0x070;
    pub const off_cdbuf0: usize = 0x080;
    pub const off_lioctl: usize = 0x108;
    pub const off_inte: usize = 0x198;

    /// `IS25LX512M` chip select sits on CS1 (`CDCTL0.CSSEL` bit 3 = 1).
    pub const cs1_select: u32 = 1 << 3;
    pub const cdctl0_trreq: u32 = 1 << 0;
    pub const lioctl_rstcs1: u32 = 1 << 17;

    pub fn configureCs1XipWindow(mmio: MmioBus, liocfg1_val: u32, bmctl0_val: u32) void {
        mmio.write32(base_addr + off_liocfg1, liocfg1_val);
        mmio.write32(base_addr + off_bmctl0, bmctl0_val);
        mmio.barrier();
    }

    pub fn issueCs1DirectCommand(mmio: MmioBus, cmd_word: u32) void {
        mmio.write32(base_addr + off_cdbuf0, cmd_word);
        mmio.write32(base_addr + off_cdctl0, cs1_select | cdctl0_trreq);
        mmio.barrier();
    }
};

/// RA8P1 I/O Ports (`PCNTR1..3`) & Pin Function Select (`PmnPFS`), plus atomic Port 9 EPD strobe.
pub const port_io = struct {
    pub const port0_base: usize = 0x4040_0000;
    pub const port_stride: usize = 0x20;
    pub const off_pcntr1: usize = 0x00;
    pub const off_pcntr2: usize = 0x04;
    pub const off_pcntr3: usize = 0x08;
    pub const pfs_base: usize = 0x4040_0800;
    pub const pwpr_addr: usize = 0x4040_0D0C;
    pub const pwprs_addr: usize = 0x4040_0D14;
    pub const pwpr_pfswe: u8 = 1 << 6;
    pub const pwpr_b0wi: u8 = 1 << 7;

    /// `PORT9.PCNTR3` address (`0x4040_0000 + 9 * 0x20 + 0x08 = 0x4040_0128`).
    pub const port9_pcntr3_addr: usize = port0_base + (9 * port_stride) + off_pcntr3;

    pub fn pcntr3Addr(bank: u4) usize {
        return port0_base + @as(usize, bank) * port_stride + off_pcntr3;
    }

    pub fn pfsAddr(p: mcu.PortId) usize {
        return pfs_base + (@as(usize, p.bank) * 16 + @as(usize, p.pin)) * 4;
    }

    /// Encode an atomic single-write `PORT9.PCNTR3` word driving `EPD_D0..D7` and `EPD_SPH`
    /// while leaving all non-EPD Port 9 pins (`P905..P909`) strictly undisturbed.
    pub fn encodePort9EpdPcntr3(data: u8, sph_high: bool) u32 {
        const bit_pins = [8]u4{
            gpio.epd.d0.port.pin,
            gpio.epd.d1.port.pin,
            gpio.epd.d2.port.pin,
            gpio.epd.d3.port.pin,
            gpio.epd.d4.port.pin,
            gpio.epd.d5.port.pin,
            gpio.epd.d6.port.pin,
            gpio.epd.d7.port.pin,
        };
        var posr: u16 = 0;
        var porr: u16 = 0;
        for (bit_pins, 0..) |pin_idx, bit_i| {
            const bit_mask: u16 = @as(u16, 1) << pin_idx;
            if (((data >> @intCast(bit_i)) & 1) != 0) {
                posr |= bit_mask;
            } else {
                porr |= bit_mask;
            }
        }
        const sph_mask: u16 = @as(u16, 1) << gpio.epd.sph.port.pin;
        if (sph_high) {
            posr |= sph_mask;
        } else {
            porr |= sph_mask;
        }
        return (@as(u32, porr) << 16) | @as(u32, posr);
    }

    /// Perform one atomic 32-bit `PORT9.PCNTR3` write for an 8-bit EPD pixel byte + `SPH`.
    pub fn strobePort9Epd(mmio: MmioBus, data: u8, sph_high: bool) void {
        mmio.write32(port9_pcntr3_addr, encodePort9EpdPcntr3(data, sph_high));
    }

    /// Unlock `PWPR` (`B0WI=0` -> `PFSWE=1`), write `PmnPFS`, and re-lock (`PFSWE=0` -> `B0WI=1`).
    pub fn writePfs(mmio: MmioBus, p: mcu.PortId, pfs_val: u32) void {
        mmio.write8(pwpr_addr, 0);
        mmio.write8(pwpr_addr, pwpr_pfswe);
        mmio.write32(pfsAddr(p), pfs_val);
        mmio.write8(pwpr_addr, 0);
        mmio.write8(pwpr_addr, pwpr_b0wi);
    }
};

/// GPT10 dual-channel Cool/Warm frontlight PWM (`FL_COOL_PWM` GTIOC10A, `FL_WARM_PWM` GTIOC10B)
/// and AGT0 low-power timer (HUM Ch 22 & Ch 24).
pub const timers = struct {
    pub const gpt_base_addr: usize = 0x4032_2000;
    pub const gpt_stride: usize = 0x100;
    pub const gpt_channel_count: u8 = 14;
    pub const gpt_frontlight_channel: u8 = 10;
    pub const gtclkcr_addr: usize = 0x4032_3F10;
    pub const gtclkcr_bpen: u32 = 1 << 0;

    pub const off_gtwp: usize = 0x00;
    pub const off_gtstr: usize = 0x04;
    pub const off_gtstp: usize = 0x08;
    pub const off_gtcr: usize = 0x2C;
    pub const off_gtior: usize = 0x34;
    pub const off_gtber: usize = 0x40;
    pub const off_gtcnt: usize = 0x48;
    pub const off_gtccra: usize = 0x4C;
    pub const off_gtccrb: usize = 0x50;
    pub const off_gtpr: usize = 0x64;
    pub const off_gtpbr: usize = 0x68;

    pub const gtwp_unlock: u32 = 0xA500;
    pub const gtwp_lock: u32 = 0xA501;
    pub const gtcr_cst: u32 = 1 << 0;

    pub const agt_base_addr: usize = 0x4022_1000;
    pub const agt_stride: usize = 0x100;
    pub const agt_channel_count: u8 = 10;
    pub const off_agt: usize = 0x00;
    pub const off_agtcr: usize = 0x08;
    pub const off_agtmr1: usize = 0x09;
    pub const off_agtmr2: usize = 0x0A;
    pub const agtcr_tstart: u8 = 1 << 0;

    pub fn gptBase(channel: u8) ?usize {
        if (channel >= gpt_channel_count) return null;
        return gpt_base_addr + @as(usize, channel) * gpt_stride;
    }

    pub fn agtBase(channel: u8) ?usize {
        if (channel >= agt_channel_count) return null;
        return agt_base_addr + @as(usize, channel) * agt_stride;
    }

    /// Program GPT10 period & Cool (`GTCCRA`) / Warm (`GTCCRB`) frontlight PWM duties with `GTWP` bracketing.
    pub fn setFrontlightPwm(mmio: MmioBus, period: u32, cool_duty: u32, warm_duty: u32) bool {
        if (period == 0 or cool_duty > period or warm_duty > period) return false;
        const b = gptBase(gpt_frontlight_channel) orelse return false;
        mmio.write32(b + off_gtwp, gtwp_unlock);
        mmio.write32(b + off_gtpr, period);
        mmio.write32(b + off_gtpbr, period);
        mmio.write32(b + off_gtccra, cool_duty);
        mmio.write32(b + off_gtccrb, warm_duty);
        mmio.write32(b + off_gtstr, @as(u32, 1) << gpt_frontlight_channel);
        mmio.write32(b + off_gtwp, gtwp_lock);
        return true;
    }

    /// Program a single GPT10 frontlight channel (`GTCCRA` for cool, `GTCCRB` for warm)
    /// without overwriting the sibling channel's compare register.
    pub fn setFrontlightChannelPwm(mmio: MmioBus, is_warm: bool, period: u32, duty: u32) bool {
        if (period == 0 or duty > period) return false;
        const b = gptBase(gpt_frontlight_channel) orelse return false;
        mmio.write32(b + off_gtwp, gtwp_unlock);
        mmio.write32(b + off_gtpr, period);
        mmio.write32(b + off_gtpbr, period);
        mmio.write32(b + (if (is_warm) off_gtccrb else off_gtccra), duty);
        mmio.write32(b + off_gtstr, @as(u32, 1) << gpt_frontlight_channel);
        mmio.write32(b + off_gtwp, gtwp_lock);
        return true;
    }

    /// Configure and start an AGT low-power periodic timer (`reload` counts).
    pub fn startAgtPeriodic(mmio: MmioBus, channel: u8, reload: u16, mr1: u8, mr2: u8) bool {
        const b = agtBase(channel) orelse return false;
        mmio.write8(b + off_agtcr, 0);
        mmio.write8(b + off_agtmr1, mr1);
        mmio.write8(b + off_agtmr2, mr2);
        mmio.write16(b + off_agt, reload);
        mmio.write8(b + off_agtcr, agtcr_tstart);
        return true;
    }
};

/// Armv8-M PMSAv8 MPU register loader (`0xE000_ED90`) shared by Cortex-M85 & Cortex-M33.
pub const pmsav8_mpu = struct {
    pub const base_addr: usize = 0xE000_ED90;
    pub const shcsr_addr: usize = 0xE000_ED24;
    pub const shcsr_memfaultena: u32 = 1 << 16;

    pub const off_type: usize = 0x00;
    pub const off_ctrl: usize = 0x04;
    pub const off_rnr: usize = 0x08;
    pub const off_rbar: usize = 0x0C;
    pub const off_rlar: usize = 0x10;
    pub const off_mair0: usize = 0x30;
    pub const off_mair1: usize = 0x34;

    pub const ctrl_enable: u32 = 1 << 0;
    pub const ctrl_hfnmiena: u32 = 1 << 1;
    pub const ctrl_privdefena: u32 = 1 << 2;

    /// Boot MAIR0 matching `ra8_mpu` (`Attr0 = 0xFF` WBWA, `Attr1 = 0x44` Non-Cacheable, `Attr2 = 0x04` Device-nGnRE).
    pub const default_mair0: u32 = 0x0004_44FF;
    pub const default_mair1: u32 = 0x0000_0000;

    /// Disable MPU, load MAIR0/1 + validated `Pmsav8Region` descriptors, enable MemManage fault + MPU.
    pub fn loadRegions(mmio: MmioBus, regions: []const ipc_layout.Pmsav8Region, mair0: u32, mair1: u32) bool {
        for (regions) |r| {
            if (!r.isValid()) return false;
        }
        mmio.barrier();
        mmio.write32(base_addr + off_ctrl, 0);
        mmio.write32(base_addr + off_mair0, mair0);
        mmio.write32(base_addr + off_mair1, mair1);
        for (regions) |r| {
            mmio.write32(base_addr + off_rnr, r.region_index);
            mmio.write32(base_addr + off_rbar, r.rbar());
            mmio.write32(base_addr + off_rlar, r.rlar());
        }
        const shcsr_val = mmio.read32(shcsr_addr);
        mmio.write32(shcsr_addr, shcsr_val | shcsr_memfaultena);
        mmio.write32(base_addr + off_ctrl, ctrl_enable | ctrl_privdefena);
        mmio.barrier();
        return true;
    }
};

const MockOp = struct {
    addr: usize,
    val: u32,
    width: u8,
};

const MockMmio = struct {
    ops: [64]MockOp = undefined,
    op_count: usize = 0,
    barrier_count: usize = 0,
    read32_val: u32 = 0,

    fn bus(self: *MockMmio) MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = onBarrier,
        };
    }

    fn push(self: *MockMmio, addr: usize, val: u32, width: u8) void {
        if (self.op_count < self.ops.len) {
            self.ops[self.op_count] = .{ .addr = addr, .val = val, .width = width };
            self.op_count += 1;
        }
    }

    fn r8(_: *anyopaque, _: usize) u8 {
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 1);
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 2);
    }
    fn r32(ptr: *anyopaque, _: usize) u32 {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        return self.read32_val;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.push(addr, val, 4);
    }
    fn onBarrier(ptr: *anyopaque) void {
        const self: *MockMmio = @ptrCast(@alignCast(ptr));
        self.barrier_count += 1;
    }
};

test "Port 9 atomic PCNTR3 encoder maps EPD_D0..D7 + SPH and never disturbs P905..P909" {
    const reserved_p9_mask: u16 =
        (@as(u16, 1) << 5) | (@as(u16, 1) << 6) | (@as(u16, 1) << 7) |
        (@as(u16, 1) << 8) | (@as(u16, 1) << 9);

    const w_all_high = port_io.encodePort9EpdPcntr3(0xFF, true);
    const posr_high: u16 = @truncate(w_all_high);
    const porr_high: u16 = @truncate(w_all_high >> 16);
    try std.testing.expectEqual(gpio.epd.port9_data_and_sph_mask, posr_high);
    try std.testing.expectEqual(@as(u16, 0), porr_high);
    try std.testing.expectEqual(@as(u16, 0), posr_high & reserved_p9_mask);

    const w_pattern = port_io.encodePort9EpdPcntr3(0xA5, false);
    const posr_pat: u16 = @truncate(w_pattern);
    const porr_pat: u16 = @truncate(w_pattern >> 16);
    try std.testing.expectEqual(@as(u16, 0), posr_pat & porr_pat);
    try std.testing.expectEqual(gpio.epd.port9_data_and_sph_mask, posr_pat | porr_pat);
    try std.testing.expectEqual(@as(u16, 0), (posr_pat | porr_pat) & reserved_p9_mask);

    var mock: MockMmio = .{};
    port_io.strobePort9Epd(mock.bus(), 0x5A, true);
    try std.testing.expectEqual(@as(usize, 1), mock.op_count);
    try std.testing.expectEqual(@as(usize, 0x4040_0128), mock.ops[0].addr);
}

test "RIIC, SCI5, OSPI0, GPT10 frontlight, AGT0, and PMSAv8 MPU register glue emit exact RA8P1 sequences" {
    const sens_ch = riic.channelForBus(.i2c_sens) orelse return error.TestUnexpectedResult;
    const cam_ch = riic.channelForBus(.iic1_cam) orelse return error.TestUnexpectedResult;
    const pwr_ch = riic.channelForBus(.i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?usize, 0x4025_E000), riic.base(sens_ch));
    try std.testing.expectEqual(@as(?usize, 0x4025_E100), riic.base(cam_ch));
    try std.testing.expectEqual(@as(?usize, 0x4025_E200), riic.base(pwr_ch));
    try std.testing.expectEqual(@as(?u8, null), riic.channelForBus(.i2c_pd_local));
    try std.testing.expectEqual(@as(?usize, 0x4035_8500), sci.base(sci.bt_channel));
    try std.testing.expectEqual(@as(?usize, 0x4032_2A00), timers.gptBase(timers.gpt_frontlight_channel));
    try std.testing.expectEqual(@as(?usize, 0x4022_1000), timers.agtBase(0));

    var mock: MockMmio = .{ .read32_val = sci.csr_tdre };
    try std.testing.expect(riic.configureController(mock.bus(), 2, 1, 0x10, 0x0F, false));
    try std.testing.expect(sci.configureAsyncUart(mock.bus(), sci.bt_channel, 25, true));
    try std.testing.expect(sci.writeByteBlocking(mock.bus(), sci.bt_channel, 'A', 4));
    ospi0.configureCs1XipWindow(mock.bus(), 0x0001_0000, 0x0000_00FF);
    ospi0.issueCs1DirectCommand(mock.bus(), 0x9F00_0000);
    try std.testing.expect(timers.setFrontlightPwm(mock.bus(), 1000, 300, 700));
    try std.testing.expect(!timers.setFrontlightPwm(mock.bus(), 1000, 1001, 0));
    try std.testing.expect(timers.startAgtPeriodic(mock.bus(), 0, 32_767, 0x40, 0x00));

    // PMSAv8 MPU loader programming CPU0 IPC region + snapshot RO region.
    var mpu_mock: MockMmio = .{};
    const regions = [_]ipc_layout.Pmsav8Region{
        ipc_layout.cpu0_ipc_mpu_region,
        ipc_layout.cpu0_snapshot_ro_mpu_region,
    };
    try std.testing.expect(pmsav8_mpu.loadRegions(mpu_mock.bus(), &regions, pmsav8_mpu.default_mair0, pmsav8_mpu.default_mair1));
    try std.testing.expectEqual(@as(usize, 2), mpu_mock.barrier_count);
    try std.testing.expectEqual(@as(usize, pmsav8_mpu.base_addr + pmsav8_mpu.off_ctrl), mpu_mock.ops[0].addr);
    try std.testing.expectEqual(@as(u32, 0), mpu_mock.ops[0].val);
    try std.testing.expectEqual(@as(usize, pmsav8_mpu.base_addr + pmsav8_mpu.off_ctrl), mpu_mock.ops[mpu_mock.op_count - 1].addr);
    try std.testing.expectEqual(pmsav8_mpu.ctrl_enable | pmsav8_mpu.ctrl_privdefena, mpu_mock.ops[mpu_mock.op_count - 1].val);

    // Reject unaligned PMSAv8 region cleanly without touching MPU registers.
    var bad_mock: MockMmio = .{};
    const bad = [_]ipc_layout.Pmsav8Region{.{
        .region_index = 4,
        .base = ipc_layout.region_base + 8,
        .size = 64,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    }};
    try std.testing.expect(!pmsav8_mpu.loadRegions(bad_mock.bus(), &bad, pmsav8_mpu.default_mair0, 0));
    try std.testing.expectEqual(@as(usize, 0), bad_mock.op_count);
}

test "HardwareMmio rejects null and misaligned 16/32-bit addresses without trapping" {
    const mmio = HardwareMmio.bus();
    try std.testing.expectEqual(@as(u8, 0), mmio.read8(0));
    mmio.write8(0, 0x5A);
    try std.testing.expectEqual(@as(u16, 0), mmio.read16(0));
    try std.testing.expectEqual(@as(u16, 0), mmio.read16(0x4000_0001));
    mmio.write16(0, 0x1234);
    mmio.write16(0x4000_0003, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0));
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0x4000_0001));
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0x4000_0002));
    try std.testing.expectEqual(@as(u32, 0), mmio.read32(0x4000_0003));
    mmio.write32(0, 0xDEAD_BEEF);
    mmio.write32(0x4000_0002, 0xDEAD_BEEF);
}
