const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
pub const Algebra = @import("../../../misc/Region.zig");

pub fn handle_request(request_context: *phx.RequestContext) !void {
    std.log.info("Handling xfixes request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });

    // TODO: Remove
    const minor_opcode = std.enums.fromInt(MinorOpcode, request_context.header.minor_opcode) orelse {
        std.log.err("Unimplemented xfixes request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });
        return request_context.client.write_error(request_context, .implementation, 0);
    };

    return switch (minor_opcode) {
        .query_version => query_version(request_context),
        .select_selection_input => select_selection_input(request_context),
        .create_region => create_region(request_context),
        .destroy_region => destroy_region(request_context),
        .set_region => set_region(request_context),
        .copy_region => copy_region(request_context),
        .union_region, .intersect_region, .subtract_region => combine_region(request_context, minor_opcode),
        .invert_region => invert_region(request_context),
        .translate_region => translate_region(request_context),
        .region_extents => region_extents(request_context),
        .fetch_region => fetch_region(request_context),
        .set_window_shape_region => set_window_shape_region(request_context),
        .set_cursor_name => set_cursor_name(request_context),
    };
}

fn query_version(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.QueryVersion, request_context.allocator);
    defer req.deinit();

    const server_version = phx.Version{ .major = 6, .minor = 1 };
    const client_version = phx.Version{ .major = req.request.major_version, .minor = req.request.minor_version };
    request_context.client.extension_versions.xfixes = phx.Version.min(server_version, client_version);

    var rep = Reply.QueryVersion{
        .sequence_number = request_context.sequence_number,
        .major_version = request_context.client.extension_versions.xfixes.major,
        .minor_version = request_context.client.extension_versions.xfixes.minor,
    };
    try request_context.client.write_reply(&rep);
}

fn select_selection_input(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.SelectSelectionInput, request_context.allocator);
    defer req.deinit();

    const window = request_context.server.get_window(req.request.window) orelse {
        std.log.err("XfixesSelectSelectionInput: invalid window {d}", .{req.request.window});
        return request_context.client.write_error(request_context, .window, @backingInt(req.request.window));
    };

    if (request_context.server.atom_manager.get_atom_by_id(req.request.selection) == null) {
        std.log.err("XfixesSelectSelectionInput: invalid selection atom {d}", .{req.request.selection});
        return request_context.client.write_error(request_context, .atom, @backingInt(req.request.selection));
    }

    try request_context.server.xfixes_select_selection_input(
        request_context.client,
        window,
        req.request.selection,
        req.request.event_mask,
    );
}

// Regions are client-owned X resources. Store an owned copy, not the request
// arena's temporary rectangle list. The rectangles describe a union; banding
// and boolean operations maintain canonical banding.
pub const Region = struct {
    id: RegionId,
    allocator: std.mem.Allocator,
    rectangles: []phx.Render.Rectangle,

    pub fn deinit(self: *Region) void {
        self.allocator.free(self.rectangles);
    }

    pub fn replace(self: *Region, rectangles: []const phx.Render.Rectangle) !void {
        // Allocate before freeing: source may alias the destination (CopyRegion).
        const owned = try Algebra.combine(self.allocator, rectangles, &.{}, .union_);
        self.allocator.free(self.rectangles);
        self.rectangles = owned;
    }
};

fn create_region(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.CreateRegion, request_context.allocator);
    defer req.deinit();

    const allocator = request_context.client.allocator;
    const rectangles = try Algebra.combine(allocator, req.request.rectangles.items, &.{}, .union_);
    errdefer allocator.free(rectangles);
    try request_context.client.add_region(.{
        .id = req.request.region,
        .allocator = allocator,
        .rectangles = rectangles,
    });
}

fn destroy_region(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.DestroyRegion, request_context.allocator);
    defer req.deinit();

    const region = request_context.server.get_region(req.request.region) orelse
        return request_context.client.write_error(request_context, .xfixes_region, @backingInt(req.request.region));
    // remove_resource only removes the hash-map entry; release its payload first.
    region.deinit();
    request_context.server.remove_resource(req.request.region.to_id());
}

fn set_region(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.SetRegion, request_context.allocator);
    defer req.deinit();

    const region = request_context.server.get_region(req.request.region) orelse
        return request_context.client.write_error(request_context, .xfixes_region, @backingInt(req.request.region));
    try region.replace(req.request.rectangles.items);
}

fn copy_region(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.CopyRegion, request_context.allocator);
    defer req.deinit();

    const source = request_context.server.get_region(req.request.source) orelse
        return request_context.client.write_error(request_context, .xfixes_region, @backingInt(req.request.source));
    const destination = request_context.server.get_region(req.request.destination) orelse
        return request_context.client.write_error(request_context, .xfixes_region, @backingInt(req.request.destination));
    if (source != destination) try destination.replace(source.rectangles);
}

fn combine_region(ctx: *phx.RequestContext, opcode: MinorOpcode) !void {
    var req = try ctx.client.read_request(Request.CombineRegion, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    const a = ctx.server.get_region(r.source1) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.source1));
    const b = ctx.server.get_region(r.source2) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.source2));
    const dst = ctx.server.get_region(r.destination) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.destination));
    const op: Algebra.Operation = switch (opcode) { .union_region => .union_, .intersect_region => .intersect, .subtract_region => .subtract, else => unreachable };
    const next = try Algebra.combine(dst.allocator, a.rectangles, b.rectangles, op);
    dst.allocator.free(dst.rectangles);
    dst.rectangles = next;
}
fn invert_region(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.InvertRegion, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    const src = ctx.server.get_region(r.source) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.source));
    const dst = ctx.server.get_region(r.destination) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.destination));
    const next = try Algebra.combine(dst.allocator, &.{r.bounds}, src.rectangles, .subtract);
    dst.allocator.free(dst.rectangles);
    dst.rectangles = next;
}
fn translate_region(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.TranslateRegion, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    const dst = ctx.server.get_region(r.region) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.region));
    const next = try Algebra.translated(dst.allocator, dst.rectangles, r.dx, r.dy);
    dst.allocator.free(dst.rectangles);
    dst.rectangles = next;
}
fn region_extents(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.CopyRegion, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    const src = ctx.server.get_region(r.source) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.source));
    const dst = ctx.server.get_region(r.destination) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.destination));
    const bounds = Algebra.extents(src.rectangles);
    try dst.replace(&.{bounds});
}
fn fetch_region(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.DestroyRegion, ctx.allocator);
    defer req.deinit();
    const r = ctx.server.get_region(req.request.region) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(req.request.region));
    var rep = Reply.FetchRegion{ .sequence_number = ctx.sequence_number, .bounds = Algebra.extents(r.rectangles), .rectangles = .{ .items = r.rectangles } };
    try ctx.client.write_reply(&rep);
}

fn set_cursor_name(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.SetCursorName, request_context.allocator);
    defer req.deinit();

    const cursor = request_context.server.get_cursor(req.request.cursor) orelse {
        std.log.err("XfixesSetCursorName: invalid cursor {d}", .{@backingInt(req.request.cursor)});
        return request_context.client.write_error(request_context, .cursor, @backingInt(req.request.cursor));
    };

    try cursor.set_name(request_context.client.allocator, req.request.name.items);
}

const MinorOpcode = enum(x11.Card8) {
    query_version = 0,
    select_selection_input = 2,
    create_region = 5,
    destroy_region = 10,
    set_region = 11,
    copy_region = 12,
    union_region = 13,
    intersect_region = 14,
    subtract_region = 15,
    invert_region = 16,
    translate_region = 17,
    region_extents = 18,
    fetch_region = 19,
    set_window_shape_region = 21,
    set_cursor_name = 23,
};

pub const SelectionEventMask = packed struct(x11.Card32) {
    set_selection_owner: bool,
    selection_window_destroy: bool,
    selection_client_close: bool,
    _padding: u29 = 0,

    pub fn sanitize(self: SelectionEventMask) SelectionEventMask {
        var result = self;
        result._padding = 0;
        return result;
    }

    pub fn to_int(self: SelectionEventMask) x11.Card32 {
        return @bitCast(self);
    }
};

pub const RegionId = enum(x11.Card32) {
    _,

    pub fn to_id(self: RegionId) x11.ResourceId {
        return @fromBackingInt(@backingInt(self));
    }
};

pub const Request = struct {
    pub const QueryVersion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .query_version,
        length: x11.Card16,
        major_version: x11.Card32,
        minor_version: x11.Card32,
    };

    pub const SelectSelectionInput = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .select_selection_input,
        length: x11.Card16,
        window: x11.WindowId,
        selection: x11.AtomId,
        event_mask: SelectionEventMask,
    };

    pub const CreateRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .create_region,
        length: x11.Card16,
        region: RegionId,
        rectangles: x11.ListOf(phx.Render.Rectangle, .{ .length_field = "length", .length_field_type = .request_remainder }),
    };

    pub const DestroyRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .destroy_region,
        length: x11.Card16,
        region: RegionId,
    };

    pub const SetRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .set_region,
        length: x11.Card16,
        region: RegionId,
        rectangles: x11.ListOf(phx.Render.Rectangle, .{ .length_field = "length", .length_field_type = .request_remainder }),
    };

    pub const CopyRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .copy_region,
        length: x11.Card16,
        source: RegionId,
        destination: RegionId,
    };

    pub const CombineRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode,
        length: x11.Card16,
        source1: RegionId,
        source2: RegionId,
        destination: RegionId,
    };
    pub const InvertRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .invert_region,
        length: x11.Card16,
        source: RegionId,
        bounds: phx.Render.Rectangle,
        destination: RegionId,
    };
    pub const TranslateRegion = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .translate_region,
        length: x11.Card16,
        region: RegionId,
        dx: i16,
        dy: i16,
    };
    pub const SetCursorName = struct {
        major_opcode: phx.opcode.Major = .xfixes,
        minor_opcode: MinorOpcode = .set_cursor_name,
        length: x11.Card16,
        cursor: x11.CursorId,
        nbytes: x11.Card16,
        pad1: x11.Card16 = 0,
        name: x11.ListOf(x11.Card8, .{ .length_field = "nbytes" }),
        pad2: x11.AlignmentPadding = .{},
    };
};

const Reply = struct {
    pub const FetchRegion = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: u8 = 0,
        sequence_number: u16,
        length: u32 = 0,
        bounds: phx.Render.Rectangle,
        pad2: [16]u8 = @splat(0),
        rectangles: x11.ListOf(phx.Render.Rectangle, .{ .length_field = null }),
    };
    pub const QueryVersion = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        major_version: x11.Card32,
        minor_version: x11.Card32,
        pad2: [16]x11.Card8 = @splat(0),
    };
};

test "region owns replacement and handles aliasing and empty regions" {
    const allocator = std.testing.allocator;
    const initial = [_]phx.Render.Rectangle{.{ .x = -5, .y = 2, .width = 10, .height = 12 }};
    var region = Region{
        .id = @fromBackingInt(1),
        .allocator = allocator,
        .rectangles = try allocator.dupe(phx.Render.Rectangle, &initial),
    };
    defer region.deinit();
    try region.replace(region.rectangles);
    try std.testing.expectEqualDeep(initial[0], region.rectangles[0]);
    try region.replace(&.{});
    try std.testing.expectEqual(@as(usize, 0), region.rectangles.len);
}

const WindowShapeRegion = struct {
    major_opcode: u8, minor_opcode: u8, length: u16,
    window: x11.WindowId, kind: u8, pad: [3]u8, dx: i16, dy: i16, region: RegionId,
};
fn set_window_shape_region(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(WindowShapeRegion, ctx.allocator); defer req.deinit();
    const r = req.request;
    if (!ctx.server.experimental_extensions) return ctx.client.write_error(ctx, .implementation, 0);
    const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
    const region = if (@backingInt(r.region) == 0) null else ctx.server.get_region(r.region) orelse return ctx.client.write_error(ctx, .xfixes_region, @backingInt(r.region));
    return phx.Shape.apply(ctx, w, r.kind, 0, r.dx, r.dy, if (region) |reg| reg.rectangles else null);
}
