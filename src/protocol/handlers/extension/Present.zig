const std = @import("std");
const phx = @import("../../../phoenix.zig");
const Xfixes = @import("Xfixes.zig");
const Randr = @import("Randr.zig");
const x11 = phx.x11;
const PresentClock = @import("../../../misc/PresentClock.zig");

pub fn handle_request(request_context: *phx.RequestContext) !void {
    std.log.info("Handling present request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });

    // TODO: Remove
    const minor_opcode = std.enums.fromInt(MinorOpcode, request_context.header.minor_opcode) orelse {
        std.log.err("Unimplemented  request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });
        return request_context.client.write_error(request_context, .implementation, 0);
    };

    return switch (minor_opcode) {
        .query_version => query_version(request_context),
        .present_pixmap => present_pixmap(request_context),
        .select_input => select_input(request_context),
        .notify_msc => notify_msc(request_context),
        .query_capabilities => query_capabilities(request_context),
    };
}

fn query_version(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.QueryVersion, request_context.allocator);
    defer req.deinit();

    const server_version = phx.Version{ .major = 1, .minor = 0 };
    const client_version = phx.Version{ .major = req.request.major_version, .minor = req.request.minor_version };
    request_context.client.extension_versions.present = phx.Version.min(server_version, client_version);

    var rep = Reply.QueryVersion{
        .sequence_number = request_context.sequence_number,
        .major_version = request_context.client.extension_versions.present.major,
        .minor_version = request_context.client.extension_versions.present.minor,
    };
    try request_context.client.write_reply(&rep);
}

fn present_pixmap(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.PresentPixmap, request_context.allocator);
    defer req.deinit();

    for (req.request.notifies.items) |notify| {
        _ = request_context.server.get_window(notify.window) orelse {
            std.log.err("Received invalid notify window {d} in PresentPixmap request", .{notify.window});
            return request_context.client.write_error(request_context, .window, @backingInt(notify.window));
        };
    }

    const window = request_context.server.get_window(req.request.window) orelse {
        std.log.err("Received invalid window {d} in PresentPixmap request", .{req.request.window});
        return request_context.client.write_error(request_context, .window, @backingInt(req.request.window));
    };

    const pixmap = request_context.server.get_pixmap(req.request.pixmap) orelse {
        std.log.err("Received invalid pixmap {d} in PresentPixmap request", .{req.request.pixmap});
        return request_context.client.write_error(request_context, .pixmap, @backingInt(req.request.pixmap));
    };

    if (window.attributes.depth != pixmap.dmabuf_data.depth)
        return request_context.client.write_error(request_context, .match, 0);
    if (!PresentClock.valid(req.request.divisor, req.request.remainder))
        return request_context.client.write_error(request_context, .value, 0);
    if (req.request.target_crtc != .none and request_context.server.screen_resources.get_crtc_by_id(req.request.target_crtc) == null)
        return request_context.client.write_error(request_context, .randr_crtc, @backingInt(req.request.target_crtc));
    // Advertise only 1.0. UST scheduling and newer options are unsupported.
    const options: u32 = @bitCast(req.request.options);
    if ((options & ~@as(u32, 3)) != 0)
        return request_context.client.write_error(request_context, .value, options);
    const wait_fence = try resolve_fence(request_context, req.request.wait_fence) orelse return;
    const idle_fence = try resolve_fence(request_context, req.request.idle_fence) orelse return;
    // Waiting on the same fence that this operation is meant to signal
    // cannot make forward progress when the fence is untriggered.
    if (wait_fence.fence != null and wait_fence.fence == idle_fence.fence)
        return request_context.client.write_error(request_context, .match, 0);

    const valid = try resolve_region(request_context, req.request.valid_area) orelse return;
    const update = try resolve_region(request_context, req.request.update_area) orelse return;
    const allocator = request_context.server.allocator;
    const regions: ?[]const phx.Render.Rectangle = if (valid.rectangles) |a|
        if (update.rectangles) |b| try Xfixes.Algebra.combine(allocator, a, b, .intersect) else try allocator.dupe(phx.Render.Rectangle, a)
    else if (update.rectangles) |b| try allocator.dupe(phx.Render.Rectangle, b) else null;
    errdefer if (regions) |rs| allocator.free(rs);

    const notifies_in: []const Notify = req.request.notifies.items;
    var notifies_copy: []phx.Graphics.PresentNotify = &.{};
    var notifies_allocator: ?std.mem.Allocator = null;
    if (notifies_in.len > 0) {
        notifies_copy = try request_context.server.allocator.alloc(phx.Graphics.PresentNotify, notifies_in.len);
        notifies_allocator = request_context.server.allocator;
        for (notifies_in, 0..) |notify, i| {
            notifies_copy[i] = .{ .window = notify.window, .generation = request_context.server.get_window(notify.window).?.generation, .serial = notify.serial };
        }
    }
    errdefer if (notifies_allocator) |notify_allocator| notify_allocator.free(notifies_copy);

    try request_context.server.display.present_pixmap(pixmap, window, req.request.serial, req.request.target_msc, req.request.divisor, req.request.remainder, req.request.options.async, regions, req.request.x_off, req.request.y_off, notifies_copy, notifies_allocator, wait_fence.fence, idle_fence.fence);
}

const ResolvedRegion = struct { rectangles: ?[]const phx.Render.Rectangle };
fn resolve_region(ctx: *phx.RequestContext, id: Xfixes.RegionId) !?ResolvedRegion {
    if (@backingInt(id) == 0) return .{ .rectangles = null };
    const region = ctx.server.get_region(id) orelse {
        try ctx.client.write_error(ctx, .xfixes_region, @backingInt(id));
        return null;
    };
    return .{ .rectangles = region.rectangles };
}

fn notify_msc(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.NotifyMSC, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    const window = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
    if (!PresentClock.valid(r.divisor, r.remainder)) return ctx.client.write_error(ctx, .value, 0);
    try ctx.server.display.notify_msc(window, r.serial, r.target_msc, r.divisor, r.remainder);
}

fn query_capabilities(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.QueryCapabilities, ctx.allocator);
    defer req.deinit();
    const target = req.request.target;
    if (ctx.server.get_window(@fromBackingInt(target)) == null and ctx.server.screen_resources.get_crtc_by_id(@fromBackingInt(target)) == null)
        return ctx.client.write_error(ctx, .window, target);
    // Fence support, but no hardware async, UST or syncobj capability.
    var rep = Reply.QueryCapabilities{ .sequence_number = ctx.sequence_number, .capabilities = 2 };
    try ctx.client.write_reply(&rep);
}

/// Copy-mode windows use a window-sized backing with no drawable offset.
/// DRI3 clients use this XGE notification to invalidate old-sized buffers.
pub fn send_configure_notify(window: *phx.Window) void {
    const g = window.attributes.geometry;
    var event = Event.ConfigureNotify{
        .window = window.id,
        .x = @intCast(g.x), .y = @intCast(g.y),
        .width = @intCast(g.width), .height = @intCast(g.height),
        .pixmap_width = @intCast(g.width), .pixmap_height = @intCast(g.height),
    };
    window.write_extension_event_to_event_listeners(&event);
}

pub fn send_msc_notify(window: *phx.Window, serial: u32, msc: u64, ust: u64) void {
    var event = Event.CompleteNotify{ .kind = .msc_notify, .mode = .copy, .window = window.id, .serial = serial, .msc = msc, .ust = ust };
    window.write_extension_event_to_event_listeners(&event);
}

const ResolvedFence = struct { fence: ?*phx.Fence };
fn resolve_fence(ctx: *phx.RequestContext, id: phx.Sync.FenceId) !?ResolvedFence {
    if (id.to_id().to_int() == 0) return .{ .fence = null };
    const fence = ctx.server.get_fence(id) orelse {
        try ctx.client.write_error(ctx, .sync_fence, id.to_id().to_int());
        return null;
    };
    return .{ .fence = fence };
}

/// Only called after the graphics thread has finished reading the pixmap,
/// or canceled it without submitting a copy. Fence lifetime is independent
/// of the resource ID, which may already have been reused by a client.
pub fn retire(server: *phx.Server, op: *const phx.Graphics.PresentPixmapOperation) void {
    if (op.idle_fence) |fence| _ = fence.shm_fence.trigger();
    const window = server.get_window(op.window_id) orelse return;
    if (window.generation != op.window_generation) return;
    var idle = Event.IdleNotify{
        .window = op.window_id, .serial = op.serial, .pixmap = op.pixmap.id,
        .idle_fence = if (op.idle_fence) |f| f.id else @fromBackingInt(0),
    };
    window.write_extension_event_to_event_listeners(&idle);
}

pub fn send_complete_notify(server: *phx.Server, window_id: x11.WindowId, serial: x11.Card32, msc: u64, ust: u64, copied: bool) void {
    const window = server.get_window(window_id) orelse return;
    var complete_event = Event.CompleteNotify{
        .kind = .pixmap,
        .mode = if (copied) .copy else .skip,
        .window = window_id,
        .serial = serial,
        .ust = ust,
        .msc = msc,
    };
    window.write_extension_event_to_event_listeners(&complete_event);
}

pub fn send_complete_notify_for_notifies(server: *phx.Server, notifies: []const phx.Graphics.PresentNotify, msc: u64, ust: u64, copied: bool) void {
    for (notifies) |notify| {
        const window = server.get_window(notify.window) orelse continue;
        if (window.generation == notify.generation) send_complete_notify(server, notify.window, notify.serial, msc, ust, copied);
    }
}

fn select_input(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.SelectInput, request_context.allocator);
    defer req.deinit();

    const event_id = req.request.event_id.to_id();
    if (request_context.client.get_resource(event_id)) |resource| {
        if (std.meta.activeTag(resource.*) != .event_context)
            return request_context.client.write_error(request_context, .value, event_id.to_int());

        if (req.request.window != resource.event_context.window.id)
            return request_context.client.write_error(request_context, .match, 0);

        if (req.request.event_mask.is_empty()) {
            resource.event_context.window.remove_extension_event_listener(request_context.client, event_id, .present);
            request_context.client.remove_resource(event_id);
            return;
        }

        resource.event_context.window.modify_extension_event_listener(request_context.client, event_id, .present, @bitCast(req.request.event_mask));
    } else {
        const window = request_context.server.get_window(req.request.window) orelse {
            std.log.err("Received invalid window {d} in PresentSelectInput request", .{req.request.window});
            return request_context.client.write_error(request_context, .window, @backingInt(req.request.window));
        };

        if (req.request.event_mask.is_empty())
            return;

        const event_context = phx.EventContext{ .id = event_id, .window = window };

        try request_context.client.add_event_context(event_context);
        errdefer request_context.client.remove_resource(event_context.id);

        try window.add_extension_event_listener(request_context.client, event_context.id, .present, @bitCast(req.request.event_mask));
    }
}

const MinorOpcode = enum(x11.Card8) {
    query_version = 0,
    present_pixmap = 1,
    notify_msc = 2,
    select_input = 3,
    query_capabilities = 4,
};

const Notify = struct {
    window: x11.WindowId,
    serial: x11.Card32,
};

const Options = packed struct(x11.Card32) {
    async: bool,
    copy: bool,
    ust: bool,
    suboptimal: bool,
    asyncmaytear: bool,

    _padding: u27 = 0,

    pub fn sanitize(self: Options) Options {
        var result = self;
        result._padding = 0;
        return result;
    }
};

const EventMask = packed struct(x11.Card32) {
    configure_notify_mask: bool,
    complete_notify_mask: bool,
    idle_notify_mask: bool,
    // This doesn't exist yet, it has only been proposed
    //subredirect_notify_mask: bool,

    _padding: u29 = 0,

    pub fn sanitize(self: EventMask) EventMask {
        var result = self;
        result._padding = 0;
        return result;
    }

    pub fn is_empty(self: EventMask) bool {
        return @as(u32, @bitCast(self.sanitize())) == 0;
    }

    comptime {
        std.debug.assert(@sizeOf(@This()) == @sizeOf(x11.Card32));
        std.debug.assert(@bitSizeOf(@This()) == @bitSizeOf(x11.Card32));
    }
};

const EventCode = enum(x11.Card16) {
    configure_notify = 0,
    complete_notify = 1,
    idle_notify = 2,
    // This doesn't exist yet, it has only been proposed
    //redirect_notify = 3,
};

const EventId = enum(x11.Card32) {
    _,

    pub fn to_id(self: EventId) x11.ResourceId {
        return @fromBackingInt(@backingInt(self));
    }
};

const CompleteKind = enum(x11.Card8) {
    pixmap = 0,
    msc_notify = 1,
};

const CompleteMode = enum(x11.Card8) {
    copy = 0,
    flip = 1,
    skip = 2,
    suboptimal_copy = 3,
};

pub const Request = struct {
    pub const QueryVersion = struct {
        major_opcode: phx.opcode.Major = .present,
        minor_opcode: MinorOpcode = .query_version,
        length: x11.Card16,
        major_version: x11.Card32,
        minor_version: x11.Card32,
    };

    pub const PresentPixmap = struct {
        major_opcode: phx.opcode.Major = .present,
        minor_opcode: MinorOpcode = .present_pixmap,
        length: x11.Card16,
        window: x11.WindowId,
        pixmap: x11.PixmapId,
        serial: x11.Card32,
        valid_area: Xfixes.RegionId,
        update_area: Xfixes.RegionId,
        x_off: i16,
        y_off: i16,
        target_crtc: Randr.CrtcId,
        wait_fence: phx.Sync.FenceId,
        idle_fence: phx.Sync.FenceId,
        options: Options,
        pad1: x11.Card32,
        target_msc: x11.Card64,
        divisor: x11.Card64,
        remainder: x11.Card64,
        notifies: x11.ListOf(Notify, .{ .length_field = "length", .length_field_type = .request_remainder }),
    };

    pub const NotifyMSC = struct {
        major_opcode: phx.opcode.Major = .present,
        minor_opcode: MinorOpcode = .notify_msc,
        length: x11.Card16,
        window: x11.WindowId,
        serial: x11.Card32,
        pad: x11.Card32,
        target_msc: x11.Card64,
        divisor: x11.Card64,
        remainder: x11.Card64,
    };
    pub const QueryCapabilities = struct {
        major_opcode: phx.opcode.Major = .present,
        minor_opcode: MinorOpcode = .query_capabilities,
        length: x11.Card16,
        target: x11.Card32,
    };
    pub const SelectInput = struct {
        major_opcode: phx.opcode.Major = .present,
        minor_opcode: MinorOpcode = .select_input,
        length: x11.Card16,
        event_id: EventId,
        window: x11.WindowId,
        event_mask: EventMask,
    };
};

const Reply = struct {
    pub const QueryCapabilities = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0,
        capabilities: x11.Card32,
        pad2: [20]x11.Card8 = @splat(0),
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

const Event = struct {
    pub const ConfigureNotify = extern struct {
        code: phx.event.EventCode = .generic_event_extension,
        _extension_opcode: phx.opcode.Major = .present,
        sequence_number: x11.Card16 = 0,
        length: x11.Card32 = 0,
        _event_code: EventCode = .configure_notify,
        pad1: x11.Card16 = 0,
        event_id: EventId = @fromBackingInt(0),
        window: x11.WindowId,
        x: i16,
        y: i16,
        width: x11.Card16,
        height: x11.Card16,
        off_x: i16 = 0,
        off_y: i16 = 0,
        pixmap_width: x11.Card16,
        pixmap_height: x11.Card16,
        pixmap_flags: x11.Card32 = 0,

        pub fn get_extension_major_opcode(_: *const ConfigureNotify) phx.opcode.Major {
            return .present;
        }

        pub fn to_event_mask(_: *const ConfigureNotify) u32 {
            return 1;
        }

        comptime {
            std.debug.assert(@sizeOf(@This()) == 40);
            std.debug.assert(@offsetOf(@This(), "width") == 24);
            std.debug.assert(@offsetOf(@This(), "pixmap_flags") == 36);
        }
    };

    pub const CompleteNotify = extern struct {
        code: phx.event.EventCode = .generic_event_extension,
        _extension_opcode: phx.opcode.Major = .present,
        sequence_number: x11.Card16 = 0, // Filled automatically in Client.write_event_extension
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        _event_code: EventCode = .complete_notify,
        kind: CompleteKind,
        mode: CompleteMode,
        event_id: EventId = @fromBackingInt(0), // This is automatically updated with the event id from the event listener
        window: x11.WindowId,
        serial: x11.Card32,
        ust: x11.Card64,
        msc: x11.Card64,

        pub fn get_extension_major_opcode(self: *const CompleteNotify) phx.opcode.Major {
            _ = self;
            return .present;
        }

        pub fn to_event_mask(self: *const CompleteNotify) u32 {
            _ = self;
            var event_mask: EventMask = @bitCast(@as(u32, 0));
            event_mask.complete_notify_mask = true;
            return @bitCast(event_mask);
        }

        comptime {
            std.debug.assert(@sizeOf(@This()) == 40);
        }
    };

    pub const IdleNotify = extern struct {
        code: phx.event.EventCode = .generic_event_extension,
        _extension_opcode: phx.opcode.Major = phx.opcode.Major.present,
        sequence_number: x11.Card16 = 0, // Filled automatically in Client.write_event_extension
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        _event_code: EventCode = .idle_notify,
        pad1: x11.Card16 = 0,
        event_id: EventId = @fromBackingInt(0), // This is automatically updated with the event id from the event listener
        window: x11.WindowId,
        serial: x11.Card32,
        pixmap: x11.PixmapId,
        idle_fence: phx.Sync.FenceId,

        pub fn get_extension_major_opcode(self: *const IdleNotify) phx.opcode.Major {
            _ = self;
            return .present;
        }

        pub fn to_event_mask(self: *const IdleNotify) u32 {
            _ = self;
            var event_mask: EventMask = @bitCast(@as(u32, 0));
            event_mask.idle_notify_mask = true;
            return @bitCast(event_mask);
        }

        comptime {
            std.debug.assert(@sizeOf(@This()) == 32);
        }
    };
};
