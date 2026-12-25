//! Virtual I2C/UART/GPIO/SDIO/Wi-Fi IC models for `bsikar/ra8-ereader`.
const std = @import("std");

pub const i2c_bus = @import("i2c_bus.zig");
pub const tps651851 = @import("tps651851.zig");
pub const es9039q2m = @import("es9039q2m.zig");
pub const tlv320adc5120 = @import("tlv320adc5120.zig");
pub const bq25798 = @import("bq25798.zig");
pub const max17261 = @import("max17261.zig");
pub const tps25751s = @import("tps25751s.zig");
pub const tmp1075 = @import("tmp1075.zig");
pub const fsc_bt1058 = @import("fsc_bt1058.zig");
pub const amp_relay = @import("amp_relay.zig");
pub const camera = @import("camera.zig");
pub const tt21100 = @import("tt21100.zig");
pub const esp32_c6 = @import("esp32_c6.zig");
pub const ltc2954 = @import("ltc2954.zig");
pub const sdcard = @import("sdcard.zig");
pub const tps61165 = @import("tps61165.zig");
pub const pca9306 = @import("pca9306.zig");
pub const opt4001 = @import("opt4001.zig");
pub const lis2dtw12 = @import("lis2dtw12.zig");
pub const xu316 = @import("xu316.zig");

test {
    std.testing.refAllDecls(@This());
}
