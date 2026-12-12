const std = @import("std");
const phx = @import("../phoenix.zig");
const x11 = phx.x11;

pub const Resource = union(enum) {
    window: *phx.Window,
    pixmap: *phx.Pixmap,
    fence: *phx.Fence,
    event_context: phx.EventContext,
    colormap: phx.Colormap,
    glx_context: phx.GlxContext,
    glx_pixmap: phx.GlxDrawable,
    glx_window: phx.GlxDrawable.WindowAlias,
    shm_segment: phx.ShmSegment,
    counter: phx.Counter,
    picture: phx.Picture,
    cursor: phx.Cursor,
    graphics_context: phx.GraphicsContext,
    glyph_set: phx.GlyphSet,
    region: phx.Xfixes.Region,
    damage: *phx.Damage.Damage,

    pub fn deinit(self: *Resource) void {
        switch (self.*) {
            .window => |item| {
                item.remove_from_owner_recursive();
                item.destroy();
            },
            .pixmap => |item| {
                phx.Damage.detach(item.server, @fromBackingInt(@backingInt(item.id)));
                item.unref();
            },
            .glx_pixmap => |*item| item.deinit(),
            .damage => |item| item.deinit(),
            .fence => |item| item.deinit(),
            .shm_segment => |*item| item.unref(),
            .picture => |*item| item.deinit(),
            .cursor => |*item| item.deinit(),
            .glyph_set => |*item| item.deinit(),
            .region => |*item| item.deinit(),
            .graphics_context => |*item| item.deinit(),
            .event_context, .colormap, .glx_context, .glx_window, .counter => {},
        }
    }
};

pub const ResourceHashMap = std.HashMap(x11.ResourceId, Resource, struct {
    pub fn hash(_: @This(), key: x11.ResourceId) u64 {
        return key.to_int();
    }

    pub fn eql(_: @This(), a: x11.ResourceId, b: x11.ResourceId) bool {
        return a == b;
    }
}, std.hash_map.default_max_load_percentage);
