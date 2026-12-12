//! Experimental Composite redirection, named pixmaps and overlay.
//! Experimental discovery only; border-clip and subtree support remain incomplete.
const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
const Header = struct { major_opcode: u8, minor_opcode: u8, length: u16 };
const Query = struct { header: Header, major: u32, minor: u32 };
const VersionReply = struct { type: phx.reply.ReplyType = .reply, pad: u8 = 0, sequence_number: u16, length: u32 = 0, major: u32, minor: u32, pad2: [16]u8 = @splat(0) };
const NamePixmap = struct { header: Header, window: x11.WindowId, pixmap: x11.PixmapId };
const Redirect = struct { header: Header, window: x11.WindowId, update: u8, pad: [3]u8 };
pub const Mode = enum(u8) { automatic = 0, manual = 1 };
pub const Subscription = struct {
    owner: *phx.Client,
    window: *phx.Window,
    subwindows: bool,
    mode: Mode,
};

fn applies(s: Subscription, w: *phx.Window) bool {
    if (w.composite_overlay) return false;
    return if (s.subwindows) w.parent == s.window else w == s.window;
}
pub fn is_redirected(w: *phx.Window) bool {
    for (w.server.composite_redirects.items) |s| if (applies(s, w)) return true;
    return false;
}
pub fn manual_owner(server: *phx.Server, w: *phx.Window) ?*phx.Client {
    for (server.composite_redirects.items) |s| if (s.mode == .manual and applies(s, w)) return s.owner;
    return null;
}
pub fn update_window(w: *phx.Window) void {
    if (w.server.shutting_down.load(.acquire) or w.attributes.class == .input_only or w.composite_overlay) return;
    w.server.display.set_manual_redirect(w, manual_owner(w.server, w) != null);
}
fn refresh(s: Subscription) void {
    if (s.subwindows) {
        for (s.window.children.items) |w| update_window(w);
    } else update_window(s.window);
}
pub fn remove_client(server: *phx.Server, client: *phx.Client) void {
    if (server.shutting_down.load(.acquire)) return;
    release_overlay(server, client) catch |err| std.log.warn("Overlay release: {s}", .{@errorName(err)});
    var i: usize = 0;
    while (i < server.composite_redirects.items.len) {
        if (server.composite_redirects.items[i].owner == client) {
            const s = server.composite_redirects.swapRemove(i);
            refresh(s);
        } else i += 1;
    }
}
pub fn remove_window(w: *phx.Window) void {
    if (w.composite_overlay) w.server.composite_overlay = null;
    if (w.server.shutting_down.load(.acquire)) return;
    const list = &w.server.composite_redirects;
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i].window == w) { _ = list.swapRemove(i); } else i += 1;
    }
}
fn name_window_pixmap(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(NamePixmap, ctx.allocator); defer req.deinit();
    const r = req.request;
    const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
    if (w.composite_overlay or w.parent == null or w.attributes.class == .input_only or w.get_map_state() != .viewable)
        return ctx.client.write_error(ctx, .match, @backingInt(r.window));
    var redirected = false;
    for (ctx.server.composite_redirects.items) |s| {
        if (applies(s, w)) { redirected = true; break; }
    }
    if (!redirected) return ctx.client.write_error(ctx, .match, @backingInt(r.window));
    // The existing backing excludes borders; fail rather than claim a wrong size.
    if (w.attributes.border_width != 0) return ctx.client.write_error(ctx, .implementation, @backingInt(r.window));
    const id = r.pixmap.to_id();
    if (!ctx.client.is_owner_of_resource(id) or ctx.client.get_resource(id) != null)
        return ctx.client.write_error(ctx, .id_choice, @backingInt(r.pixmap));
    const pixmap = try phx.Pixmap.create_named(r.pixmap, w, ctx.server.allocator);
    errdefer pixmap.unref();
    try ctx.client.add_pixmap(pixmap);
}

pub fn handle_request(ctx: *phx.RequestContext) !void {
    const minor = ctx.header.minor_opcode;
    if (minor == 0) {
        var req = try ctx.client.read_request(Query, ctx.allocator); defer req.deinit();
        // Experimental 0.3 subset includes overlay acquisition; not full conformance.
        const version = phx.Version.min(.{ .major = 0, .minor = 3 }, .{ .major = req.request.major, .minor = req.request.minor });
        var rep = VersionReply{ .sequence_number = ctx.sequence_number, .major = version.major, .minor = version.minor };
        return ctx.client.write_reply(&rep);
    }
    if (minor == 6) return name_window_pixmap(ctx);
    if (minor == 7 or minor == 8) return overlay_request(ctx, minor == 7);
    // This is deliberately a development-only subset, not Composite 0.4.
    if (minor < 1 or minor > 4) return ctx.client.write_error(ctx, .implementation, 0);
    var req = try ctx.client.read_request(Redirect, ctx.allocator); defer req.deinit();
    const r = req.request;
    const w = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
    const mode = std.enums.fromInt(Mode, r.update) orelse return ctx.client.write_error(ctx, .value, r.update);
    const subwindows = minor == 2 or minor == 4;
    if (w.composite_overlay or w.attributes.class == .input_only or (!subwindows and w.parent == null)) return ctx.client.write_error(ctx, .match, @backingInt(r.window));
    const list = &ctx.server.composite_redirects;
    const s = Subscription{ .owner = ctx.client, .window = w, .subwindows = subwindows, .mode = mode };
    var existing: ?usize = null;
    for (list.items, 0..) |item, i| {
        if (item.window == w and item.subwindows == subwindows and item.mode == mode) {
            if (item.owner == ctx.client) existing = i else if (mode == .manual and minor <= 2) return ctx.client.write_error(ctx, .access, @backingInt(r.window));
        }
    }
    if (minor >= 3) {
        const i = existing orelse return ctx.client.write_error(ctx, .value, @backingInt(r.window));
        _ = list.swapRemove(i);
        refresh(s);
        return;
    }
    if (existing != null) return;
    if (mode == .manual) {
        if (subwindows) {
            for (w.children.items) |child| if (manual_owner(ctx.server, child)) |owner| {
                if (owner != ctx.client) return ctx.client.write_error(ctx, .access, @backingInt(r.window));
            };
        } else if (manual_owner(ctx.server, w)) |owner| {
            if (owner != ctx.client) return ctx.client.write_error(ctx, .access, @backingInt(r.window));
        }
    }
    try list.append(ctx.server.allocator, s);
    refresh(s);
}

const WindowRequest = struct { header: Header, window: x11.WindowId };
const OverlayReply = struct { type: phx.reply.ReplyType = .reply, pad: u8 = 0, sequence_number: u16, length: u32 = 0, overlay: x11.WindowId, pad2: [20]u8 = @splat(0) };

pub fn client_has_overlay(server: *phx.Server, client: *phx.Client) bool {
    return std.mem.indexOfScalar(*phx.Client, server.composite_overlay_clients.items, client) != null;
}

pub fn overlay_id(server: *phx.Server) x11.WindowId {
    return @fromBackingInt(0x3b3 | server.root_client.resource_id_base);
}

fn overlay_request(ctx: *phx.RequestContext, acquire: bool) !void {
    var req = try ctx.client.read_request(WindowRequest, ctx.allocator); defer req.deinit();
    _ = ctx.server.get_window(req.request.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(req.request.window));
    // Any valid window identifies the screen; Phoenix has one screen.
    const server = ctx.server;
    if (!acquire) {
        if (std.mem.indexOfScalar(*phx.Client, server.composite_overlay_clients.items, ctx.client) == null)
            return ctx.client.write_error(ctx, .match, @backingInt(req.request.window));
        return release_overlay(server, ctx.client);
    }
    const w = server.root_window;
    const overlay = if (server.composite_overlay) |o| o else blk: {
        var attrs = w.attributes;
        attrs.mapped = false;
        attrs.override_redirect = true;
        attrs.background_pixel = 0;
        attrs.background_pixmap = null;
        attrs.border_pixmap = null;
        attrs.border_width = 0;
        attrs.cursor = null;
        const o = try phx.Window.create(w, overlay_id(server), &attrs, server, server.allocator);
        server.composite_overlay = o;
        break :blk o;
    };
    const clients = &server.composite_overlay_clients;
    // Multiple GetOverlayWindow requests from one client are idempotent.
    if (std.mem.indexOfScalar(*phx.Client, clients.items, ctx.client) == null) {
        try clients.ensureUnusedCapacity(server.allocator, 1);
        if (clients.items.len == 0) {
            try server.display.set_window_mapped(overlay, true);
            overlay.attributes.mapped = true;
            phx.Window.refresh_pointer(server);
        }
        clients.appendAssumeCapacity(ctx.client);
    }
    var rep = OverlayReply{ .sequence_number = ctx.sequence_number, .overlay = overlay.id };
    try ctx.client.write_reply(&rep);
}

fn release_overlay(server: *phx.Server, client: *phx.Client) !void {
    const clients = &server.composite_overlay_clients;
    const i = std.mem.indexOfScalar(*phx.Client, clients.items, client) orelse return;
    _ = clients.swapRemove(i);
    if (clients.items.len != 0) return;
    const overlay = server.composite_overlay orelse return;
    try server.display.set_window_mapped(overlay, false);
    overlay.attributes.mapped = false;
    // Reset shape for the next compositor. Keep XID/storage alive for now.
    try phx.Shape.reset(overlay);
    phx.Window.revert_input_focus_if_unviewable(server);
    phx.Window.refresh_pointer(server);
}
