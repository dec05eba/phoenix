const phx = @import("../phoenix.zig");

const Self = @This();

item: union(enum) {
    window: *phx.Window,
    pixmap: *phx.Pixmap,
},
fbconfig_id: u32 = 0,
texture_format: u32 = 0x20D8, // GLX_TEXTURE_FORMAT_NONE_EXT
texture_target: u32 = 0x20DC, // GLX_TEXTURE_2D_EXT

/// A GLXWindow is an XID alias, not a second window. Never retain a raw
/// pointer across requests: the core window can be destroyed by another client.
pub const WindowAlias = struct {
    window_id: phx.x11.WindowId,
    generation: u64,
    fbconfig_id: u32,

    pub fn resolve(self: WindowAlias, server: *phx.Server) ?Self {
        const window = server.get_window(self.window_id) orelse return null;
        if (window.generation != self.generation) return null;
        var drawable = Self.init_window(window);
        drawable.fbconfig_id = self.fbconfig_id;
        return drawable;
    }
};

pub fn init_window(window: *phx.Window) Self {
    return .{ .item = .{ .window = window } };
}

/// GLX pixmaps keep the underlying X pixmap alive independently of its XID.
pub fn init_pixmap(pixmap: *phx.Pixmap, config: u32, format: u32, target: u32) Self {
    pixmap.ref();
    return .{ .item = .{ .pixmap = pixmap }, .fbconfig_id = config,
        .texture_format = format, .texture_target = target };
}

pub fn deinit(self: *Self) void {
    switch (self.item) {
        .pixmap => |pixmap| pixmap.unref(),
        .window => {},
    }
}

pub fn get_geometry(self: Self) phx.Geometry {
    return switch (self.item) {
        inline else => |item| return item.get_geometry(),
    };
}
