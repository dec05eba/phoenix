const std = @import("std");
const DisplayX11 = @import("DisplayX11.zig");
const phx = @import("../../phoenix.zig");
const x11 = phx.x11;

const Self = @This();

allocator: std.mem.Allocator,
io: std.Io,
impl: DisplayImpl,
messages: std.ArrayListUnmanaged(Message) = .empty,
messages_mutex: std.Io.Mutex = .init,

pub fn create_x11(server: *phx.Server, allocator: std.mem.Allocator, io: std.Io) !Self {
    const display_x11 = try allocator.create(DisplayX11);
    errdefer allocator.destroy(display_x11);

    display_x11.* = try .init(server, allocator, io);
    errdefer display_x11.deinit();

    try display_x11.run_update_thread();

    return .{
        .allocator = allocator,
        .io = io,
        .impl = .{ .x11 = display_x11 },
    };
}

pub fn destroy(self: *Self) void {
    switch (self.impl) {
        inline else => |item| {
            item.deinit();
            self.allocator.destroy(item);
        },
    }
    self.messages.deinit(self.allocator);
}

/// Returns a reference. The fd is owned by the backend
pub fn get_drm_card_fd(self: *Self) std.posix.fd_t {
    switch (self.impl) {
        inline else => |item| return item.get_drm_card_fd(),
    }
}

pub fn export_pixmap(self: *Self, pixmap: *phx.Pixmap) !phx.Graphics.DmabufExport {
    return switch (self.impl) { inline else => |item| item.export_pixmap(pixmap) };
}

pub fn create_window(self: *Self, window: *const phx.Window) !*phx.Graphics.GraphicsWindow {
    switch (self.impl) {
        inline else => |item| return item.create_window(window),
    }
}

pub fn move_in_tree(self: *Self, window: *phx.Window, parent: *phx.Window, next: ?*phx.Window) !void {
    return switch (self.impl) { inline else => |item| item.move_in_tree(window, parent, next), };
}

pub fn configure_window(self: *Self, window: *phx.Window, geometry: phx.Geometry) !void {
    return switch (self.impl) {
        inline else => |item| item.configure_window(window, geometry),
    };
}

pub fn set_window_mapped(self: *Self, window: *phx.Window, mapped: bool) !void {
    return switch (self.impl) { inline else => |item| item.set_window_mapped(window, mapped) };
}

pub fn set_visual_shape(self: *Self, window: *phx.Window, shape: ?[]phx.Render.Rectangle) void {
    switch (self.impl) { inline else => |item| item.set_visual_shape(window, shape) }
}

pub fn set_manual_redirect(self: *Self, window: *phx.Window, redirected: bool) void {
    switch (self.impl) { inline else => |item| item.set_manual_redirect(window, redirected) }
}

pub fn destroy_window(self: *Self, window: *phx.Window) void {
    switch (self.impl) {
        inline else => |item| return item.destroy_window(window),
    }
}

pub fn name_window_pixmap(self: *Self, window: *phx.Window, pixmap: *phx.Pixmap) !void {
    return switch (self.impl) { inline else => |item| item.name_window_pixmap(window, pixmap) };
}

pub fn create_pixmap(self: *Self, pixmap: *phx.Pixmap) !void {
    return switch (self.impl) {
        inline else => |item| item.create_pixmap(pixmap),
    };
}

pub fn destroy_pixmap(self: *Self, pixmap: *phx.Pixmap) void {
    switch (self.impl) {
        inline else => |item| return item.destroy_pixmap(pixmap),
    }
}

pub fn present_pixmap(self: *Self, pixmap: *phx.Pixmap, window: *const phx.Window, serial: phx.x11.Card32, target_msc: u64, divisor: u64, remainder: u64, immediate: bool, regions: ?[]const phx.Render.Rectangle, x_off: i16, y_off: i16, notifies: []const phx.Graphics.PresentNotify, notifies_allocator: ?std.mem.Allocator, wait_fence: ?*phx.Fence, idle_fence: ?*phx.Fence) !void {
    return switch (self.impl) {
        inline else => |item| item.present_pixmap(pixmap, window, serial, target_msc, divisor, remainder, immediate, regions, x_off, y_off, notifies, notifies_allocator, wait_fence, idle_fence),
    };
}

pub fn notify_msc(self: *Self, window: *const phx.Window, serial: u32, target: u64, divisor: u64, remainder: u64) !void {
    return switch (self.impl) { inline else => |item| item.notify_msc(window, serial, target, divisor, remainder) };
}

pub fn get_supported_modifiers(self: *Self, window: *phx.Window, depth: u8, bpp: u8, modifiers: *[64]u64) ![]const u64 {
    return switch (self.impl) {
        inline else => |item| item.get_supported_modifiers(window, depth, bpp, modifiers),
    };
}

/// Increases the ref count of the shm segment until the operation is done
pub fn put_image(self: *Self, op: *const phx.Graphics.PutImageArguments) !void {
    try switch (self.impl) {
        inline else => |item| item.put_image(op),
    };
    const server = switch (op.drawable.item) { inline else => |d| d.server };
    phx.Damage.report(server, op.drawable, &.{.{ .x = op.dst_x, .y = op.dst_y, .width = op.src_width, .height = op.src_height }});
}

pub fn fill_rectangles(self: *Self, op: *const phx.Graphics.FillRectanglesArguments) !void {
    try switch (self.impl) {
        inline else => |item| item.fill_rectangles(op),
    };
    const server = switch (op.drawable.item) { inline else => |d| d.server };
    phx.Damage.report(server, op.drawable, op.rects);
}

pub fn copy_area(self: *Self, op: *const phx.Graphics.CopyAreaArguments) !void {
    try switch (self.impl) {
        inline else => |item| item.copy_area(op),
    };
    const server = switch (op.dst_drawable.item) { inline else => |d| d.server };
    phx.Damage.report(server, op.dst_drawable, &.{.{ .x = op.dst_x, .y = op.dst_y, .width = op.width, .height = op.height }});
}

pub fn composite(self: *Self, op: *const phx.Graphics.CompositeArguments) !void {
    try switch (self.impl) {
        inline else => |item| item.composite(op),
    };
    const server = switch (op.dst_drawable.item) { inline else => |d| d.server };
    phx.Damage.report(server, op.dst_drawable, &.{.{ .x = op.dst_x, .y = op.dst_y, .width = op.width, .height = op.height }});
}

pub fn render_trapezoids(self: *Self, op: *const phx.Graphics.TrapezoidsArguments) !void {
    try switch (self.impl) {
        inline else => |item| item.render_trapezoids(op),
    };
    const server = switch (op.dst_drawable.item) { inline else => |d| d.server };
    phx.Damage.report_full(server, op.dst_drawable);
}

pub fn composite_glyphs(self: *Self, op: *const phx.Graphics.CompositeGlyphsArguments) !void {
    try switch (self.impl) {
        inline else => |item| item.composite_glyphs(op),
    };
    const server = switch (op.dst_drawable.item) { inline else => |d| d.server };
    phx.Damage.report_full(server, op.dst_drawable);
}

pub fn destroy_glyph_set_atlas(self: *Self, glyph_set: *phx.GlyphSet) void {
    return switch (self.impl) {
        inline else => |item| item.destroy_glyph_set_atlas(glyph_set),
    };
}

pub fn get_keycode_range(self: *Self) [2]u8 {
    return switch (self.impl) {
        inline else => |item| item.get_keycode_range(),
    };
}

pub fn get_core_keyboard_mapping(self: *Self, first: u8, count: u8, allocator: std.mem.Allocator) ![]u8 {
    return switch (self.impl) {
        inline else => |item| item.get_core_keyboard_mapping(first, count, allocator),
    };
}

pub fn get_core_modifier_mapping(self: *Self, allocator: std.mem.Allocator) ![]u8 {
    return switch (self.impl) {
        inline else => |item| item.get_core_modifier_mapping(allocator),
    };
}

pub fn get_keyboard_state(self: *Self, params: *const phx.Xkb.Request.GetState, arena: *std.heap.ArenaAllocator) !phx.Xkb.Reply.GetState {
    return switch (self.impl) {
        inline else => |item| item.get_keyboard_state(params, arena),
    };
}

pub fn get_keyboard_controls(self: *Self, params: *const phx.Xkb.Request.GetControls, arena: *std.heap.ArenaAllocator) ![]u8 {
    return switch (self.impl) {
        inline else => |item| item.get_keyboard_controls(params, arena),
    };
}

pub fn get_keyboard_map(self: *Self, params: *const phx.Xkb.Request.GetMap, arena: *std.heap.ArenaAllocator) ![]u8 {
    return switch (self.impl) {
        inline else => |item| item.get_keyboard_map(params, arena),
    };
}

pub fn get_keyboard_names(self: *Self, params: *const phx.Xkb.Request.GetNames, arena: *std.heap.ArenaAllocator) !phx.Xkb.Reply.GetNames {
    return switch (self.impl) {
        inline else => |item| item.get_keyboard_names(params, arena),
    };
}

pub fn get_screen_resources(self: *Self, timestamp: x11.Timestamp, allocator: std.mem.Allocator) !phx.ScreenResources {
    return switch (self.impl) {
        inline else => |item| item.get_screen_resources(timestamp, allocator),
    };
}

pub fn get_cursor_position(self: *Self) @Vector(2, i32) {
    return switch (self.impl) {
        inline else => |item| item.get_cursor_position(),
    };
}

pub fn is_running(self: *Self) bool {
    return switch (self.impl) {
        inline else => |item| item.is_running(),
    };
}

pub fn wakeup(self: *Self) void {
    switch (self.impl) {
        inline else => |item| item.wakeup(),
    }
}

pub fn set_dirty(self: *Self) void {
    switch (self.impl) {
        inline else => |item| item.set_dirty(),
    }
}

/// Thread-safe
pub fn append_message(self: *Self, message: *const Message) !void {
    self.messages_mutex.lockUncancelable(self.io);
    defer self.messages_mutex.unlock(self.io);

    try self.messages.append(self.allocator, message.*);
    if (self.messages.items.len == 1)
        self.wakeup();
}

const DisplayImpl = union(enum) {
    x11: *DisplayX11,
};

pub const Message = union(enum) {
    bla: void,
};

test "x11" {
    //const allocator = std.testing.allocator;
    //const x11 = try Self.create_x11(allocator);
    //defer x11.destroy();
    //try x11.create_window();
}
