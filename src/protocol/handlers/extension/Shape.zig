//! Experimental SHAPE rectangle, input and notification subset. Pixmap masks
//! and exact border rendering remain unsupported.
const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
const Rect = phx.Render.Rectangle;
const Algebra = phx.Xfixes.Algebra;
const Header = struct { major_opcode: u8, minor_opcode: u8, length: u16 };
const Rectangles = struct {
    major_opcode: u8, minor_opcode: u8, length: u16,
    op: u8, kind: u8, ordering: u8, pad: u8,
    window: x11.WindowId, dx: i16, dy: i16,
    rectangles: x11.ListOf(Rect, .{ .length_field = "length", .length_field_type = .request_remainder }),
};
const Mask = struct { header: Header, op: u8, kind: u8, pad: u16, window: x11.WindowId, dx: i16, dy: i16, pixmap: u32 };
const Combine = struct { header: Header, op: u8, kind: u8, source_kind: u8, pad: u8, window: x11.WindowId, dx: i16, dy: i16, source: x11.WindowId };
const Offset = struct { header: Header, kind: u8, pad: [3]u8, window: x11.WindowId, dx: i16, dy: i16 };
const Get = struct { header: Header, window: x11.WindowId, kind: u8, pad: [3]u8 };
const WindowRequest = struct { header: Header, window: x11.WindowId };
const SelectRequest = struct { header: Header, window: x11.WindowId, enable: u8, pad: [3]u8 };
const SelectReply = struct { type: phx.reply.ReplyType = .reply, enabled: u8, sequence_number: u16, length: u32 = 0, pad: [24]u8 = @splat(0) };
const ExtentsReply = struct { type: phx.reply.ReplyType = .reply, pad: u8 = 0, sequence_number: u16, length: u32 = 0, bounding_shaped: u8, clip_shaped: u8, pad2: u16 = 0, bounding: Rect, clip: Rect, pad3: u32 = 0 };
const ShapeNotify = extern struct {
    code: u8 = phx.event.shape_first_event, kind: u8, sequence_number: u16 = 0,
    window: x11.WindowId = .none, x: i16, y: i16, width: u16, height: u16,
    time: x11.Timestamp, shaped: u8, pad: [11]u8 = @splat(0),
    pub fn get_extension_major_opcode(_: *const ShapeNotify) phx.opcode.Major { return .shape; }
    pub fn to_event_mask(_: *const ShapeNotify) u32 { return 1; }
    comptime { std.debug.assert(@sizeOf(@This()) == 32); }
};
const VersionReply = struct { type: phx.reply.ReplyType = .reply, pad: u8 = 0, sequence_number: u16, length: u32 = 0, major: u16 = 1, minor: u16 = 1, pad2: [20]u8 = @splat(0) };
const RectanglesReply = struct { type: phx.reply.ReplyType = .reply, ordering: u8 = 3, sequence_number: u16, length: u32 = 0, count: u32 = 0, pad: [20]u8 = @splat(0), rectangles: x11.ListOf(Rect, .{ .length_field = "count" }) };

fn default_rect(w: *const phx.Window, kind: u8) Rect {
    const border: u16 = if (kind == 1) 0 else w.attributes.border_width;
    const b: i16 = @intCast(@min(border, 32767));
    const g = w.attributes.geometry;
    return .{ .x = -b, .y = -b, .width = @intCast(@min(g.width + 2 * @as(u32, border), 65535)), .height = @intCast(@min(g.height + 2 * @as(u32, border), 65535)) };
}

pub fn rectangles(w: *const phx.Window, kind: u8, fallback: *Rect) []Rect {
    if (shape_value(w, kind)) |rs| return rs;
    fallback.* = default_rect(w, kind);
    return @as(*[1]Rect, @ptrCast(fallback))[0..];
}

fn shape_value(w: *const phx.Window, kind: u8) ?[]Rect {
    return switch (kind) { 0 => w.bounding_shape, 1 => w.clip_shape, 2 => w.input_shape, else => unreachable };
}

fn replace_shape(w: *phx.Window, kind: u8, next: ?[]Rect) !void {
    const slot = switch (kind) { 0 => &w.bounding_shape, 1 => &w.clip_shape, 2 => &w.input_shape, else => unreachable };
    // Prepare an independent canonical renderer snapshot before committing.
    if (kind != 2) {
        const bounding = if (kind == 0) next else w.bounding_shape;
        const clip = if (kind == 1) next else w.clip_shape;
        const visual: ?[]Rect = if (bounding) |b| (if (clip) |c| try Algebra.combine(w.allocator, b, c, .intersect) else try w.allocator.dupe(Rect, b)) else if (clip) |c| try w.allocator.dupe(Rect, c) else null;
        w.server.display.set_visual_shape(w, visual);
    }
    if (slot.*) |old| w.allocator.free(old);
    slot.* = next;
    if (kind != 2 and w.get_map_state() == .viewable) phx.Damage.report_full(w.server, phx.Drawable.init_window(w));
    if (kind != 1) phx.Window.refresh_pointer(w.server);
    var fallback: Rect = undefined;
    const bounds = Algebra.extents(rectangles(w, kind, &fallback));
    var ev = ShapeNotify{ .kind = kind, .x = bounds.x, .y = bounds.y, .width = bounds.width, .height = bounds.height, .time = w.server.get_timestamp_milliseconds(), .shaped = @intFromBool(next != null) };
    w.write_extension_event_to_event_listeners(&ev);
}

pub fn reset(w: *phx.Window) !void {
    try replace_shape(w, 0, null);
    try replace_shape(w, 1, null);
    try replace_shape(w, 2, null);
}

/// Shared by SHAPE and XFixes. Null resets a shape; empty is an explicit shape.
pub fn apply(ctx: *phx.RequestContext, w: *phx.Window, kind: u8, op: u8, dx: i16, dy: i16, source: ?[]const Rect) !void {
    if (kind > 2) return ctx.client.write_error(ctx, .value, kind);
    if (op > 4) return ctx.client.write_error(ctx, .value, op);
    if (w.parent == null) return;
    if (source == null) {
        if (op != 0) return ctx.client.write_error(ctx, .implementation, op);
        return replace_shape(w, kind, null);
    }
    const a = w.allocator;
    const translated = try Algebra.translated(a, source.?, dx, dy);
    if (op == 0) {
        errdefer a.free(translated);
        return replace_shape(w, kind, translated);
    }
    defer a.free(translated);
    var fallback: Rect = undefined;
    const old = rectangles(w, kind, &fallback);
    const next = switch (op) {
        1 => try Algebra.combine(a, old, translated, .union_),
        2 => try Algebra.combine(a, old, translated, .intersect),
        3 => try Algebra.combine(a, old, translated, .subtract),
        4 => try Algebra.combine(a, translated, old, .subtract),
        else => unreachable,
    };
    errdefer a.free(next);
    return replace_shape(w, kind, next);
}

pub fn handle_request(ctx: *phx.RequestContext) !void {
    switch (ctx.header.minor_opcode) {
        0 => {
            var req = try ctx.client.read_request(Header, ctx.allocator); defer req.deinit();
            var rep = VersionReply{ .sequence_number = ctx.sequence_number };
            return ctx.client.write_reply(&rep);
        },
        1 => {
            var req = try ctx.client.read_request(Rectangles, ctx.allocator); defer req.deinit();
            const r = req.request;
            const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
            if (r.ordering > 3) return ctx.client.write_error(ctx, .value, r.ordering);
            return apply(ctx, w, r.kind, r.op, r.dx, r.dy, r.rectangles.items);
        },
        2 => {
            var req = try ctx.client.read_request(Mask, ctx.allocator); defer req.deinit();
            const r = req.request;
            const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
            if (r.pixmap != 0) {
                _ = ctx.server.get_pixmap(@fromBackingInt(r.pixmap)) orelse return ctx.client.write_error(ctx, .pixmap, r.pixmap);
                return ctx.client.write_error(ctx, .implementation, r.pixmap);
            }
            return apply(ctx, w, r.kind, r.op, r.dx, r.dy, null);
        },
        3 => {
            var req = try ctx.client.read_request(Combine, ctx.allocator); defer req.deinit();
            const r = req.request;
            const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
            const src = ctx.server.get_window(r.source) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.source));
            if (r.source_kind > 2) return ctx.client.write_error(ctx, .value, r.source_kind);
            var fallback: Rect = undefined;
            return apply(ctx, w, r.kind, r.op, r.dx, r.dy, rectangles(src, r.source_kind, &fallback));
        },
        4 => {
            var req = try ctx.client.read_request(Offset, ctx.allocator); defer req.deinit();
            const r = req.request;
            const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
            if (r.kind > 2) return ctx.client.write_error(ctx, .value, r.kind);
            if (w.parent == null) return;
            if (shape_value(w, r.kind)) |rs| return apply(ctx, w, r.kind, 0, r.dx, r.dy, rs);
        },
        5 => {
            var req = try ctx.client.read_request(WindowRequest, ctx.allocator); defer req.deinit();
            const w = ctx.server.get_window(req.request.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(req.request.window));
            var b: Rect = undefined;
            var c: Rect = undefined;
            var rep = ExtentsReply{ .sequence_number = ctx.sequence_number, .bounding_shaped = @intFromBool(w.bounding_shape != null), .clip_shaped = @intFromBool(w.clip_shape != null), .bounding = Algebra.extents(rectangles(w, 0, &b)), .clip = Algebra.extents(rectangles(w, 1, &c)) };
            return ctx.client.write_reply(&rep);
        },
        6 => {
            var req = try ctx.client.read_request(SelectRequest, ctx.allocator); defer req.deinit();
            const w = ctx.server.get_window(req.request.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(req.request.window));
            const id: x11.ResourceId = @fromBackingInt(0);
            if (req.request.enable > 1) return ctx.client.write_error(ctx, .value, req.request.enable);
            if (req.request.enable == 0) w.remove_extension_event_listener(ctx.client, id, .shape)
            else if (w.get_extension_event_listener_index(ctx.client, id, .shape) == null) try w.add_extension_event_listener(ctx.client, id, .shape, 1);
        },
        7 => {
            var req = try ctx.client.read_request(WindowRequest, ctx.allocator); defer req.deinit();
            const w = ctx.server.get_window(req.request.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(req.request.window));
            var rep = SelectReply{ .sequence_number = ctx.sequence_number, .enabled = @intFromBool(w.get_extension_event_listener_index(ctx.client, @fromBackingInt(0), .shape) != null) };
            return ctx.client.write_reply(&rep);
        },
        8 => {
            var req = try ctx.client.read_request(Get, ctx.allocator); defer req.deinit();
            const r = req.request;
            const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
            if (r.kind > 2) return ctx.client.write_error(ctx, .value, r.kind);
            var fallback: Rect = undefined;
            var rep = RectanglesReply{ .sequence_number = ctx.sequence_number, .rectangles = .{ .items = rectangles(w, r.kind, &fallback) } };
            return ctx.client.write_reply(&rep);
        },
        else => return ctx.client.write_error(ctx, .implementation, 0),
    }
}
