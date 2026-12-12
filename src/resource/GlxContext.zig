const phx = @import("../phoenix.zig");
const x11 = phx.x11;

id: phx.Glx.ContextId,
visual: *const phx.Visual,
is_direct: bool,
fbconfig_id: u32 = 0,
requested_major: u32 = 1,
requested_minor: u32 = 0,
requested_flags: u32 = 0,
requested_profile: u32 = 0,
