//! Native Damage tracking. All resource mutations and event emission run on
//! the X protocol thread. Graphics requests report conservative dirty areas.
const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
const Rect = phx.Render.Rectangle;
const Algebra = phx.Xfixes.Algebra;
pub const Id = enum(u32) { _ };
pub const Level = enum(u8) { raw_rectangles = 0, delta_rectangles = 1, bounding_box = 2, non_empty = 3 };

pub const Damage = struct {
    id: Id,
    owner: *phx.Client,
    drawable: x11.DrawableId,
    attached: bool = true,
    level: Level,
    pending: []Rect,

    pub fn deinit(self: *Damage) void {
        const list = &self.owner.server.damage_objects;
        for (list.items, 0..) |item, i| if (item == self) { _ = list.swapRemove(i); break; };
        self.owner.allocator.free(self.pending);
        self.owner.allocator.destroy(self);
    }
};

const Header = struct { major_opcode: u8, minor_opcode: u8, length: u16 };
const Query = struct { header: Header, major: u32, minor: u32 };
const Create = struct { header: Header, damage: Id, drawable: x11.DrawableId, level: u8, pad: [3]u8 };
const Destroy = struct { header: Header, damage: Id };
const Subtract = struct { header: Header, damage: Id, repair: phx.Xfixes.RegionId, parts: phx.Xfixes.RegionId };
const Add = struct { header: Header, drawable: x11.DrawableId, region: phx.Xfixes.RegionId };
const VersionReply = struct { type: phx.reply.ReplyType = .reply, pad: u8 = 0, sequence_number: u16, length: u32 = 0, major: u32, minor: u32, pad2: [16]u8 = @splat(0) };

pub fn handle_request(ctx: *phx.RequestContext) !void {
    switch (ctx.header.minor_opcode) {
        0 => {
            var req = try ctx.client.read_request(Query, ctx.allocator); defer req.deinit();
            const version = phx.Version.min(.{ .major = 1, .minor = 1 }, .{ .major = req.request.major, .minor = req.request.minor });
            var rep = VersionReply{ .sequence_number = ctx.sequence_number, .major = version.major, .minor = version.minor };
            try ctx.client.write_reply(&rep);
        },
        1 => {
            var req = try ctx.client.read_request(Create, ctx.allocator); defer req.deinit();
            const r = req.request;
            const drawable = ctx.server.get_drawable(r.drawable) orelse return ctx.client.write_error(ctx, .drawable, @backingInt(r.drawable));
            if (drawable.item == .window and drawable.item.window.attributes.class == .input_only) return ctx.client.write_error(ctx, .match, @backingInt(r.drawable));
            const level = std.enums.fromInt(Level, r.level) orelse return ctx.client.write_error(ctx, .value, r.level);
            const a = ctx.client.allocator;
            const damage = try a.create(Damage); errdefer a.destroy(damage);
            const pending = try a.alloc(Rect, 0); errdefer a.free(pending);
            damage.* = .{ .id = r.damage, .owner = ctx.client, .drawable = r.drawable, .level = level, .pending = pending };
            try ctx.server.damage_objects.append(ctx.server.allocator, damage);
            errdefer _ = ctx.server.damage_objects.pop();
            try ctx.client.add_damage(damage);
            // A newly watched drawable may already contain pixels.
            if (drawable.item == .pixmap or drawable.item.window.attributes.mapped) report_one(damage, drawable, &.{full_rect(drawable)}) catch |err| std.log.warn("Initial Damage report: {s}", .{@errorName(err)});
        },
        2 => {
            var req = try ctx.client.read_request(Destroy, ctx.allocator); defer req.deinit();
            const id = req.request.damage;
            const d = get(ctx.server, id) orelse return ctx.client.write_error(ctx, .damage, @backingInt(id));
            d.deinit();
            ctx.server.remove_resource(@fromBackingInt(@backingInt(id)));
        },
        3 => {
            var req = try ctx.client.read_request(Subtract, ctx.allocator); defer req.deinit();
            const r = req.request;
            const d = get(ctx.server, r.damage) orelse return ctx.client.write_error(ctx, .damage, @backingInt(r.damage));
            const repair = if (@backingInt(r.repair) == 0) null else ctx.server.get_region(r.repair) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.repair));
            const parts = if (@backingInt(r.parts) == 0) null else ctx.server.get_region(r.parts) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.parts));
            const a = d.owner.allocator;
            const next = if (repair) |reg| try Algebra.combine(a, d.pending, reg.rectangles, .subtract) else try a.alloc(Rect, 0);
            errdefer a.free(next);
            if (parts) |reg| {
                const removed = if (repair) |re| try Algebra.combine(reg.allocator, d.pending, re.rectangles, .intersect) else try reg.allocator.dupe(Rect, d.pending);
                reg.allocator.free(reg.rectangles);
                reg.rectangles = removed;
            }
            a.free(d.pending);
            d.pending = next;
            if (d.attached and d.level == .non_empty and next.len != 0) {
                if (ctx.server.get_drawable(d.drawable)) |drawable| notify(d, drawable, Algebra.extents(next), false) catch |err| std.log.warn("Damage subtract notification: {s}", .{@errorName(err)});
            }
        },
        4 => {
            var req = try ctx.client.read_request(Add, ctx.allocator); defer req.deinit();
            const r = req.request;
            const drawable = ctx.server.get_drawable(r.drawable) orelse return ctx.client.write_error(ctx, .drawable, @backingInt(r.drawable));
            const region = ctx.server.get_region(r.region) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.region));
            report(ctx.server, drawable, region.rectangles);
        },
        else => try ctx.client.write_error(ctx, .request, 0),
    }
}
fn get(server: *phx.Server, id: Id) ?*Damage {
    return if (server.client_manager.get_resource_of_type(@fromBackingInt(@backingInt(id)), .damage)) |d| d.* else null;
}
pub fn drawable_id(drawable: phx.Drawable) x11.DrawableId {
    return switch (drawable.item) { inline else => |d| @fromBackingInt(@backingInt(d.id)) };
}
pub fn full_rect(drawable: phx.Drawable) Rect {
    const geo = drawable.get_geometry();
    return .{ .x = 0, .y = 0, .width = @intCast(@min(geo.width, 65535)), .height = @intCast(@min(geo.height, 65535)) };
}
pub fn report_full(server: *phx.Server, drawable: phx.Drawable) void {
    report(server, drawable, &.{full_rect(drawable)});
}
pub fn report(server: *phx.Server, drawable: phx.Drawable, rects: []const Rect) void {
    if (!server.experimental_extensions or server.shutting_down.load(.acquire) or server.damage_objects.items.len == 0) return;
    report_local(server, drawable, rects);
    if (drawable.item == .window and rects.len != 0 and drawable.item.window.get_map_state() == .viewable)
        report_ancestors(drawable.item.window);
}

fn report_local(server: *phx.Server, drawable: phx.Drawable, rects: []const Rect) void {
    const id = drawable_id(drawable);
    for (server.damage_objects.items) |d| {
        if (d.attached and d.drawable == id) report_one(d, drawable, rects) catch |err| std.log.warn("Damage report: {s}", .{@errorName(err)});
    }
}

/// Full ancestor damage is conservative but covers movement, clipping and
/// stacking. Stop at an independently manually redirected window: its pixels
/// are not included in its parent's composed backing.
pub fn report_ancestors(window: *phx.Window) void {
    const server = window.server;
    if (!server.experimental_extensions or server.shutting_down.load(.acquire) or server.damage_objects.items.len == 0) return;
    var child = window;
    while (child.parent) |parent| {
        if (child.composite_overlay or phx.Composite.manual_owner(server, child) != null) break;
        if (parent.get_map_state() != .viewable) break;
        if (phx.Composite.is_redirected(parent)) {
            const drawable = phx.Drawable.init_window(parent);
            report_local(server, drawable, &.{full_rect(drawable)});
        }
        child = parent;
    }
}
/// Retire watches before a drawable XID can be reused. The resource remains
/// destroyable by its owner but no longer receives notifications.
pub fn detach(server: *phx.Server, id: x11.DrawableId) void {
    if (server.shutting_down.load(.acquire)) return;
    for (server.damage_objects.items) |d| if (d.drawable == id) { d.attached = false; };
}
fn report_one(d: *Damage, drawable: phx.Drawable, rects: []const Rect) !void {
    const a = d.owner.allocator;
    const clipped = try Algebra.combine(a, rects, &.{full_rect(drawable)}, .intersect); defer a.free(clipped);
    if (clipped.len == 0) return;
    if (d.level == .raw_rectangles) {
        for (clipped, 0..) |r, i| try notify(d, drawable, r, i + 1 < clipped.len);
        return;
    }
    const before = Algebra.extents(d.pending);
    const was_empty = d.pending.len == 0;
    const next = try Algebra.combine(a, d.pending, clipped, .union_);
    const delta = Algebra.combine(a, clipped, d.pending, .subtract) catch |err| { a.free(next); return err; };
    defer a.free(delta);
    a.free(d.pending);
    d.pending = next;
    switch (d.level) {
        .raw_rectangles => unreachable,
        .delta_rectangles => for (delta, 0..) |r, i| try notify(d, drawable, r, i + 1 < delta.len),
        .bounding_box => {
            const after = Algebra.extents(next);
            if (!std.meta.eql(before, after)) try notify(d, drawable, after, false);
        },
        .non_empty => if (was_empty) try notify(d, drawable, Algebra.extents(next), false),
    }
}
fn write_rect(buf: *[8]u8, r: Rect) void {
    std.mem.writeInt(i16, buf[0..2], r.x, x11.native_endian);
    std.mem.writeInt(i16, buf[2..4], r.y, x11.native_endian);
    std.mem.writeInt(u16, buf[4..6], r.width, x11.native_endian);
    std.mem.writeInt(u16, buf[6..8], r.height, x11.native_endian);
}
fn notify(d: *Damage, drawable: phx.Drawable, area: Rect, more: bool) !void {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = phx.event.damage_first_event;
    bytes[1] = @backingInt(d.level) | @as(u8, if (more) 128 else 0);
    std.mem.writeInt(u32, bytes[4..8], @backingInt(d.drawable), x11.native_endian);
    std.mem.writeInt(u32, bytes[8..12], @backingInt(d.id), x11.native_endian);
    std.mem.writeInt(u32, bytes[12..16], @backingInt(d.owner.server.get_timestamp_milliseconds()), x11.native_endian);
    write_rect(bytes[16..24], area);
    var geometry = full_rect(drawable);
    if (drawable.item == .window) {
        const pos = drawable.item.window.get_absolute_position();
        geometry.x = @intCast(std.math.clamp(pos[0], -32768, 32767));
        geometry.y = @intCast(std.math.clamp(pos[1], -32768, 32767));
    }
    write_rect(bytes[24..32], geometry);
    try d.owner.write_raw_event_bytes(&bytes);
}
