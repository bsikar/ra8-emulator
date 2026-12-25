//! second: the files of src/chip/core/second/.
const module_place = @import("../module_place.zig");
const state_mod = @import("state.zig");

pub const core = @import("core.zig");
pub const wiring = @import("wiring.zig");
pub const zig = @import("zig/zig.zig");

test {
    _ = core;
    _ = state_mod;
    _ = wiring;
    _ = zig.run;
    _ = module_place;
}
