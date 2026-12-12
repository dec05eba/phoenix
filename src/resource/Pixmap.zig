const std = @import("std");
const phx = @import("../phoenix.zig");
const x11 = phx.x11;

const Self = @This();

id: x11.PixmapId,
dmabuf_data: phx.Graphics.DmabufImport,
texture_id: u32 = 0,
linear_buffer: ?phx.Graphics.LinearBuffer = null,
window_backing: ?*phx.Graphics.WindowBacking = null,
shm_segment: ?phx.ShmSegment = null,
shm_offset: u32 = 0,
server: *phx.Server,
refcount: phx.Refcount,
allocator: std.mem.Allocator,

pub fn create(
    id: x11.PixmapId,
    dmabuf_data: *const phx.Graphics.DmabufImport,
    server: *phx.Server,
    allocator: std.mem.Allocator,
) !*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .id = id,
        .dmabuf_data = dmabuf_data.*,
        .server = server,
        .refcount = .init(),
        .allocator = allocator,
    };

    // TODO: If import dmabuf fails then return match error
    try server.display.create_pixmap(self);
    return self;
}

/// Named pixmaps share the live composited backing for a window generation.
pub fn create_named(id: x11.PixmapId, window: *phx.Window, allocator: std.mem.Allocator) !*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    const geometry = window.get_geometry();
    self.* = .{
        .id = id,
        .dmabuf_data = .{
            .fd = @splat(0), .stride = @splat(0), .offset = @splat(0), .modifier = @splat(null),
            .width = geometry.width, .height = geometry.height,
            .depth = window.attributes.depth, .bpp = switch (window.attributes.depth) { 1 => 1, 4, 8 => 8, 15, 16 => 16, else => 32 }, .num_items = 0,
        },
        .server = window.server, .refcount = .init(), .allocator = allocator,
    };
    try window.server.display.name_window_pixmap(window, self);
    return self;
}

/// Only read on the graphics thread with the graphics mutex held.
pub fn get_texture_id(self: *const Self) u32 {
    return if (self.window_backing) |backing| backing.texture_id else self.texture_id;
}

pub fn create_from_shm(
    id: x11.PixmapId,
    dmabuf_data: *const phx.Graphics.DmabufImport,
    shm_segment: *phx.ShmSegment,
    offset: u32,
    server: *phx.Server,
    allocator: std.mem.Allocator,
) !*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    var shm_ref = shm_segment.*;
    shm_ref.ref();
    errdefer shm_ref.unref();

    self.* = .{
        .id = id,
        .dmabuf_data = dmabuf_data.*,
        .shm_segment = shm_ref,
        .shm_offset = offset,
        .server = server,
        .refcount = .init(),
        .allocator = allocator,
    };

    try server.display.create_pixmap(self);
    return self;
}

pub fn ref(self: *Self) void {
    self.refcount.ref();
}

pub fn unref(self: *Self) void {
    if (self.refcount.unref() == 0) {
        // XXX: Ugly hack
        if (!self.server.shutting_down.load(.acquire))
            self.server.display.destroy_pixmap(self)
        else if (self.window_backing) |backing| {
            // EGL context teardown frees remaining GL objects.
            _ = backing.release();
        }

        for (self.dmabuf_data.fd[0..self.dmabuf_data.num_items]) |dmabuf_fd| {
            if (dmabuf_fd > 0)
                phx.os.close(dmabuf_fd);
        }

        if (self.linear_buffer) |buffer| phx.os.close(buffer.fd);
        if (self.shm_segment) |*shm| shm.unref();

        self.allocator.destroy(self);
    }
}

pub fn get_geometry(self: *const Self) phx.Geometry {
    return .{
        .x = 0,
        .y = 0,
        .width = @intCast(self.dmabuf_data.width),
        .height = @intCast(self.dmabuf_data.height),
    };
}

pub fn get_bpp(self: *const Self) u8 {
    return self.dmabuf_data.bpp;
}
