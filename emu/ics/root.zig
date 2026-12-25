//! Virtual I2C/UART/GPIO IC models for `bsikar/ra8-ereader`.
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

test {
    std.testing.refAllDecls(@This());
}
