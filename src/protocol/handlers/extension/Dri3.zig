const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
const c = phx.c;

pub fn handle_request(request_context: *phx.RequestContext) !void {
    std.log.info("Handling dri3 request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });

    // TODO: Remove
    const minor_opcode = std.enums.fromInt(MinorOpcode, request_context.header.minor_opcode) orelse {
        std.log.err("Unimplemented dri3 request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });
        return request_context.client.write_error(request_context, .implementation, 0);
    };

    return switch (minor_opcode) {
        .query_version => query_version(request_context),
        .open => open(request_context),
        .pixmap_from_buffer => pixmap_from_buffer(request_context),
        .buffer_from_pixmap => buffer_from_pixmap(request_context, false),
        .buffers_from_pixmap => buffer_from_pixmap(request_context, true),
        .fence_from_fd => fence_from_fd(request_context),
        .fd_from_fence => fd_from_fence(request_context),
        .get_supported_modifiers => get_supported_modifiers(request_context),
        .pixmap_from_buffers => pixmap_from_buffers(request_context),
    };
}

fn query_version(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.QueryExtension, request_context.allocator);
    defer req.deinit();

    const server_version = phx.Version{ .major = 1, .minor = if (request_context.server.experimental_extensions) 2 else 4 };
    const client_version = phx.Version{ .major = req.request.major_version, .minor = req.request.minor_version };
    request_context.client.extension_versions.dri3 = phx.Version.min(server_version, client_version);

    var rep = Reply.QueryExtension{
        .sequence_number = request_context.sequence_number,
        .major_version = request_context.client.extension_versions.dri3.major,
        .minor_version = request_context.client.extension_versions.dri3.minor,
    };
    try request_context.client.write_reply(&rep);
}

fn validate_drm_auth(card_fd: std.posix.fd_t, render_fd: std.posix.fd_t) bool {
    // Note: this logic and comment is from the Xorg server
    // Before FD passing in the X protocol with DRI3 (and increased
    // security of rendering with per-process address spaces on the
    // GPU), the kernel had to come up with a way to have the server
    // decide which clients got to access the GPU, which was done by
    // each client getting a unique (magic) number from the kernel,
    // passing it to the server, and the server then telling the
    // kernel which clients were authenticated for using the device.
    //
    // Now that we have FD passing, the server can just set up the
    // authentication on its own and hand the prepared FD off to the
    // client.
    var magic: c.drm_magic_t = undefined;
    if (c.drmGetMagic(render_fd, &magic) < 0) {
        if (std.c._errno().* == @backingInt(std.c.E.ACCES)) {
            //Assume that we're on a render node, and the fd is
            //already as authenticated as it should be.
            return true;
        } else {
            // TODO: Handle this
            std.log.err("drm magic fail", .{});
            return false;
        }
    } else if (c.drmAuthMagic(card_fd, magic) < 0) {
        std.log.err("drm auth magic fail", .{});
        // TODO: Handle this
        return false;
    }
    return true;
}

fn open(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.Open, request_context.allocator);
    defer req.deinit();

    if (request_context.server.get_drawable(req.request.drawable) == null)
        return request_context.client.write_error(request_context, .drawable, @backingInt(req.request.drawable));
    if (@backingInt(req.request.provider) != 0)
        return request_context.client.write_error(request_context, .match, 0);

    const card_fd = request_context.server.display.get_drm_card_fd();
    if (card_fd < 0) return request_context.client.write_error(request_context, .access, 0);

    const render_path = c.drmGetRenderDeviceNameFromFd(card_fd) orelse return error.FailedToGetCardRenderPath;
    defer std.c.free(render_path);

    var render_fd = phx.os.open(render_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch |err| {
        std.log.err("Dri3Open: failed to open render path {s}, error: {s}", .{ render_path, @errorName(err) });
        return request_context.client.write_error(request_context, .access, 0);
    };
    defer {
        if (render_fd >= 0)
            phx.os.close(render_fd);
    }

    if (c.drmGetNodeTypeFromFd(render_fd) != c.DRM_NODE_RENDER and !validate_drm_auth(card_fd, render_fd))
        return request_context.client.write_error(request_context, .access, 0);

    var open_reply = Reply.Open{
        .sequence_number = request_context.sequence_number,
    };
    try request_context.client.write_reply_with_fds(&open_reply, &.{
        .{
            .fd = render_fd,
            .close_after_sent = true,
        },
    });
    render_fd = -1;
}

fn pixmap_from_buffer(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.PixmapFromBuffer, request_context.allocator);
    defer req.deinit();

    var read_fds_buf: [4]std.posix.fd_t = undefined;
    const read_fds = request_context.client.get_read_fds(&read_fds_buf);

    std.log.info("DRI3PixmapFromBuffer request: {f}, fd: {any}", .{ x11.stringify_fmt(req.request), read_fds });
    if (read_fds.len < 1) {
        return request_context.client.write_error(request_context, .length, 0);
    }

    const depth_supported = depth_is_supported(req.request.depth);
    const bpp_supported = bpp_is_supported(req.request.bpp);
    if (!depth_supported or !bpp_supported) {
        request_context.client.discard_and_close_read_fds(1);
        return request_context.client.write_error(request_context, .value, if (!depth_supported) req.request.depth else req.request.bpp);
    }

    const dmabuf_fd = read_fds[0];
    // TODO: Close fds if failure, or always close them on discard but have a "steal" function. When those are passed to import_dmabuf, they should be cleaned up there
    defer request_context.client.discard_read_fds(1);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var resolved_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    const path = try std.fmt.bufPrint(&path_buf, "/proc/self/fd/{d}", .{dmabuf_fd});
    const resolved_path = phx.os.readlink(path, &resolved_path_buf) catch "unknown";
    std.log.info("dmabuf: {d}: {s}", .{ dmabuf_fd, resolved_path });

    const import_dmabuf = phx.Graphics.DmabufImport{
        .fd = [_]std.posix.fd_t{ dmabuf_fd, 0, 0, 0 },
        .stride = [_]u32{ req.request.stride, 0, 0, 0 },
        .offset = [_]u32{ 0, 0, 0, 0 },
        .modifier = [_]?u64{ null, null, null, null },
        // TODO: Use size?
        //.size = req.request.size,
        .width = req.request.width,
        .height = req.request.height,
        .depth = req.request.depth,
        .bpp = req.request.bpp,
        .num_items = 1,
    };

    var pixmap = try phx.Pixmap.create(
        req.request.pixmap,
        &import_dmabuf,
        request_context.server,
        request_context.allocator,
    );
    errdefer pixmap.unref();

    try request_context.client.add_pixmap(pixmap);
}

fn fence_from_fd(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.FenceFromFd, request_context.allocator);
    defer req.deinit();

    var read_fds_buf: [4]std.posix.fd_t = undefined;
    const read_fds = request_context.client.get_read_fds(&read_fds_buf);
    std.log.info("Dri3FenceFromFd request: {f}, fd: {any}", .{ x11.stringify_fmt(req.request), read_fds });

    if (read_fds.len < 1) {
        return request_context.client.write_error(request_context, .length, 0);
    }


    const fence_fd = read_fds[0];
    defer request_context.client.discard_read_fds(1);

    var close_fds = true;
    defer {
        if (close_fds)
            phx.os.close(fence_fd);
    }

    if (req.request.length != 4) return request_context.client.write_error(request_context, .length, 0);
    if (request_context.server.get_drawable(req.request.drawable) == null)
        return request_context.client.write_error(request_context, .drawable, @backingInt(req.request.drawable));
    const id = req.request.fence.to_id();
    if (!request_context.client.is_owner_of_resource(id) or request_context.client.get_resource(id) != null)
        return request_context.client.write_error(request_context, .id_choice, id.to_int());
    const fence = phx.Fence.init_from_fd(req.request.fence, fence_fd, request_context.server.allocator) catch
        return request_context.client.write_error(request_context, .match, 0);
    close_fds = false;
    errdefer fence.deinit();
    if (req.request.initially_triggered) _ = fence.shm_fence.trigger();
    try request_context.client.add_fence(fence);
}

fn fd_from_fence(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.FDFromFence, ctx.allocator);
    defer req.deinit();
    if (req.request.length != 3) return ctx.client.write_error(ctx, .length, 0);
    if (ctx.server.get_drawable(req.request.drawable) == null)
        return ctx.client.write_error(ctx, .drawable, @backingInt(req.request.drawable));
    const fence = ctx.server.get_fence(req.request.fence) orelse
        return ctx.client.write_error(ctx, .sync_fence, req.request.fence.to_id().to_int());
    const fd = c.fcntl(fence.fence_fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
    if (fd < 0) return ctx.client.write_error(ctx, .alloc, 0);
    errdefer phx.os.close(fd);
    var rep = Reply.Open{ .sequence_number = ctx.sequence_number };
    try ctx.client.write_reply_with_fds(&rep, &.{.{ .fd = fd, .close_after_sent = true }});
}

fn get_supported_modifiers(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.GetSupportedModifiers, request_context.allocator);
    defer req.deinit();

    const window = request_context.server.get_window(req.request.window) orelse {
        return request_context.client.write_error(request_context, .window, @backingInt(req.request.window));
    };

    // TODO: Handle screen as well
    var modifiers_buf: [64]u64 = undefined;
    const modifiers = request_context.server.display.get_supported_modifiers(window, req.request.depth, req.request.bpp, &modifiers_buf) catch |err| switch (err) {
        error.InvalidDepth, error.FailedToQueryDmaBufModifiers => {
            return request_context.client.write_error(request_context, .match, 0);
        },
    };

    std.log.info("modifiers: {any}", .{modifiers});

    var rep = Reply.GetSupportedModifiers{
        .sequence_number = request_context.sequence_number,
        .num_window_modifiers = @intCast(modifiers.len),
        .num_screen_modifiers = @intCast(modifiers.len),
        .window_modifiers = .{ .items = modifiers_buf[0..modifiers.len] },
        .screen_modifiers = .{ .items = modifiers_buf[0..modifiers.len] },
    };
    try request_context.client.write_reply(&rep);
}

fn pixmap_from_buffers(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.PixmapFromBuffers, request_context.allocator);
    defer req.deinit();

    var read_fds_buf: [4]std.posix.fd_t = undefined;
    const read_fds = request_context.client.get_read_fds(&read_fds_buf);
    std.log.info("Dri3PixmapFromBuffers request: {f}, fd: {any}", .{ x11.stringify_fmt(req.request), read_fds });

    // TODO: What about the read fds?
    if (read_fds.len < req.request.num_buffers) {
        return request_context.client.write_error(request_context, .length, 0);
    }

    if (req.request.num_buffers > 4) {
        request_context.client.discard_and_close_read_fds(4);
        return request_context.client.write_error(request_context, .length, 0);
    }

    const depth_supported = depth_is_supported(req.request.depth);
    const bpp_supported = bpp_is_supported(req.request.bpp);
    if (!depth_supported or !bpp_supported) {
        request_context.client.discard_and_close_read_fds(req.request.num_buffers);
        return request_context.client.write_error(request_context, .value, if (!depth_supported) req.request.depth else req.request.bpp);
    }

    const dmabuf_fds = read_fds[0..req.request.num_buffers];
    defer request_context.client.discard_read_fds(req.request.num_buffers);

    // TODO: Use size?
    // const size = @mulWithOverflow(strides[i], req.request.height);
    // if (size[1] != 0) {
    //     const err = x11_error.Error{
    //         .code = .value,
    //         .sequence_number = request_context.sequence_number,
    //         .value = 0,
    //         .minor_opcode = request_context.header.minor_opcode,
    //         .major_opcode = request_context.header.major_opcode,
    //     };
    //     return request_context.client.write_error(&err);
    // }

    const strides: [4]u32 = .{ req.request.stride0, req.request.stride1, req.request.stride2, req.request.stride3 };
    const offsets: [4]u32 = .{ req.request.offset0, req.request.offset1, req.request.offset2, req.request.offset3 };

    var import_dmabuf: phx.Graphics.DmabufImport = undefined;
    import_dmabuf.width = req.request.width;
    import_dmabuf.height = req.request.height;
    import_dmabuf.depth = req.request.depth;
    import_dmabuf.bpp = req.request.bpp;
    import_dmabuf.num_items = @intCast(dmabuf_fds.len);

    for (dmabuf_fds, 0..) |dmabuf_fd, i| {
        import_dmabuf.fd[i] = dmabuf_fd;
        import_dmabuf.stride[i] = strides[i];
        import_dmabuf.offset[i] = offsets[i];
        import_dmabuf.modifier[i] = req.request.modifier;
    }

    var pixmap = try phx.Pixmap.create(
        req.request.pixmap,
        &import_dmabuf,
        request_context.server,
        request_context.allocator,
    );
    errdefer pixmap.unref();

    try request_context.client.add_pixmap(pixmap);
}

fn buffer_from_pixmap(ctx: *phx.RequestContext, multi: bool) !void {
    var req = try ctx.client.read_request(Request.BufferFromPixmap, ctx.allocator);
    defer req.deinit();
    if (!ctx.server.experimental_extensions) return ctx.client.write_error(ctx, .implementation, 0);
    if (req.request.length != 2) return ctx.client.write_error(ctx, .length, 0);
    const pixmap = ctx.server.get_pixmap(req.request.pixmap) orelse return ctx.client.write_error(ctx, .pixmap, @backingInt(req.request.pixmap));
    const data = pixmap.dmabuf_data;
    if (data.width == 0 or data.height == 0 or data.width > 65535 or data.height > 65535)
        return ctx.client.write_error(ctx, .match, 0);
    var exported = ctx.server.display.export_pixmap(pixmap) catch return ctx.client.write_error(ctx, .match, 0);
    defer exported.deinit();
    var fds: [4]phx.message.ReplyFd = undefined;
    for (exported.fds[0..exported.count], 0..) |fd, i| fds[i] = .{ .fd = fd, .close_after_sent = true };
    if (multi) {
        var rep = Reply.BuffersFromPixmap{
            .sequence_number = ctx.sequence_number, .nfd = @intCast(exported.count),
            .width = @intCast(data.width), .height = @intCast(data.height),
            .modifier = exported.modifier, .depth = data.depth, .bpp = data.bpp,
            .strides = .{ .items = exported.strides[0..exported.count] },
            .offsets = .{ .items = exported.offsets[0..exported.count] },
        };
        try ctx.client.write_reply_with_fds(&rep, fds[0..exported.count]);
    } else {
        // Legacy DRI3 cannot describe offsets, modifiers, or multiple planes.
        if (exported.count != 1 or exported.offsets[0] != 0 or exported.modifier != 0 or exported.strides[0] > 65535) {
            std.log.err("DRI3 legacy export cannot describe pixmap 0x{x}: planes={d}, offset={d}, modifier=0x{x}, stride={d}", .{ @backingInt(req.request.pixmap), exported.count, exported.offsets[0], exported.modifier, exported.strides[0] });
            return ctx.client.write_error(ctx, .match, 0);
        }
        const size = @mulWithOverflow(exported.strides[0], data.height);
        if (size[1] != 0) return ctx.client.write_error(ctx, .match, 0);
        var rep = Reply.BufferFromPixmap{
            .sequence_number = ctx.sequence_number, .size = size[0],
            .width = @intCast(data.width), .height = @intCast(data.height),
            .stride = @intCast(exported.strides[0]), .depth = data.depth, .bpp = data.bpp,
        };
        try ctx.client.write_reply_with_fds(&rep, fds[0..1]);
    }
    // Ownership transferred to Client's outgoing queue.
    exported.fds = @splat(-1);
}

fn depth_is_supported(depth: u8) bool {
    return switch (depth) {
        16, 24, 30, 32 => true,
        else => false,
    };
}

fn bpp_is_supported(bpp: u8) bool {
    return switch (bpp) {
        16, 24, 30, 32 => true,
        else => false,
    };
}

const MinorOpcode = enum(x11.Card8) {
    query_version = 0,
    open = 1,
    pixmap_from_buffer = 2,
    buffer_from_pixmap = 3,
    fence_from_fd = 4,
    fd_from_fence = 5,
    get_supported_modifiers = 6,
    pixmap_from_buffers = 7,
    buffers_from_pixmap = 8,
};

pub const ProviderId = enum(x11.Card32) {
    _,
};

pub const Request = struct {
    pub const QueryExtension = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .query_version,
        length: x11.Card16,
        major_version: x11.Card32,
        minor_version: x11.Card32,
    };

    pub const Open = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .open,
        length: x11.Card16,
        drawable: x11.DrawableId,
        provider: ProviderId,
    };

    pub const PixmapFromBuffer = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .pixmap_from_buffer,
        length: x11.Card16,
        pixmap: x11.PixmapId,
        drawable: x11.DrawableId,
        size: x11.Card32,
        width: x11.Card16,
        height: x11.Card16,
        stride: x11.Card16,
        depth: x11.Card8,
        bpp: x11.Card8,
        // TODO: include this. It shouldn't write the data, but it's needed for documentation/protocol files generation
        // buffer: Fd,
    };

    pub const BufferFromPixmap = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode,
        length: x11.Card16,
        pixmap: x11.PixmapId,
    };

    pub const FenceFromFd = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .fence_from_fd,
        length: x11.Card16,
        drawable: x11.DrawableId,
        fence: phx.Sync.FenceId,
        initially_triggered: bool,
        pad1: x11.Card8,
        pad2: x11.Card16,
        // TODO: include this. It shouldn't write the data, but it's needed for documentation/protocol files generation
        // fence_fd: Fd,
    };

    pub const FDFromFence = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .fd_from_fence,
        length: x11.Card16,
        drawable: x11.DrawableId,
        fence: phx.Sync.FenceId,
    };

    pub const GetSupportedModifiers = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .get_supported_modifiers,
        length: x11.Card16,
        window: x11.WindowId,
        depth: x11.Card8,
        bpp: x11.Card8,
        pad1: x11.Card16,
    };

    pub const PixmapFromBuffers = struct {
        major_opcode: phx.opcode.Major = .dri3,
        minor_opcode: MinorOpcode = .pixmap_from_buffers,
        length: x11.Card16,
        pixmap: x11.PixmapId,
        window: x11.WindowId,
        num_buffers: x11.Card8,
        pad1: x11.Card8,
        pad2: x11.Card16,
        width: x11.Card16,
        height: x11.Card16,
        stride0: x11.Card32,
        offset0: x11.Card32,
        stride1: x11.Card32,
        offset1: x11.Card32,
        stride2: x11.Card32,
        offset2: x11.Card32,
        stride3: x11.Card32,
        offset3: x11.Card32,
        depth: x11.Card8,
        bpp: x11.Card8,
        pad3: x11.Card16,
        modifier: x11.Card64,
        // TODO: include this. It shouldn't write the data, but it's needed for documentation/protocol files generation
        // buffers: x11.ListOf(Fd, .{ .length_field = "num_buffers" }),
    };
};

const Reply = struct {
    pub const QueryExtension = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        major_version: x11.Card32,
        minor_version: x11.Card32,
        pad2: [16]x11.Card8 = @splat(0),
    };

    pub const Open = struct {
        type: phx.reply.ReplyType = .reply,
        nfd: x11.Card8 = 1,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        pad1: [24]x11.Card8 = @splat(0),
        // TODO: include this. It shouldn't write the data, but it's needed for documentation/protocol files generation
        // device: Fd,
    };

    pub const BufferFromPixmap = struct {
        type: phx.reply.ReplyType = .reply,
        nfd: x11.Card8 = 1,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0,
        size: x11.Card32,
        width: x11.Card16,
        height: x11.Card16,
        stride: x11.Card16,
        depth: x11.Card8,
        bpp: x11.Card8,
        pad: [12]x11.Card8 = @splat(0),
    };

    pub const BuffersFromPixmap = struct {
        type: phx.reply.ReplyType = .reply,
        nfd: x11.Card8,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0,
        width: x11.Card16,
        height: x11.Card16,
        pad1: x11.Card32 = 0,
        modifier: x11.Card64,
        depth: x11.Card8,
        bpp: x11.Card8,
        pad2: x11.Card16 = 0,
        pad3: x11.Card32 = 0,
        strides: x11.ListOf(x11.Card32, .{ .length_field = "nfd" }),
        offsets: x11.ListOf(x11.Card32, .{ .length_field = "nfd" }),
    };

    pub const GetSupportedModifiers = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        num_window_modifiers: x11.Card32,
        num_screen_modifiers: x11.Card32,
        pad2: [16]x11.Card8 = @splat(0),
        window_modifiers: x11.ListOf(x11.Card64, .{ .length_field = "num_window_modifiers" }),
        screen_modifiers: x11.ListOf(x11.Card64, .{ .length_field = "num_screen_modifiers" }),
    };
};
