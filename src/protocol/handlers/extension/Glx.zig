const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;

// For some reason string8 is null terminated in glx but not in the core x11 protocol.
// This is not documented anywhere.

const server_vendor_name = "SGI";
const server_version_str = "1.4";
const glvnd = "mesa"; // TODO: gbm_device_get_backend_name

pub fn handle_request(request_context: *phx.RequestContext) !void {
    std.log.info("Handling glx request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });

    // TODO: Remove
    const minor_opcode = std.enums.fromInt(MinorOpcode, request_context.header.minor_opcode) orelse {
        std.log.err("Unimplemented glx request: {d}:{d}", .{ request_context.header.major_opcode, request_context.header.minor_opcode });
        return request_context.client.write_error(request_context, .implementation, 0);
    };

    return switch (minor_opcode) {
        .create_window => create_window(request_context),
        .destroy_window => destroy_window(request_context),
        .create_context_attribs_arb => create_context_attribs_arb(request_context),
        .create_pixmap => create_pixmap(request_context),
        .destroy_pixmap => destroy_pixmap(request_context),
        .create_new_context => create_new_context(request_context),
        .create_context => create_context(request_context),
        .destroy_context => destroy_context(request_context),
        .is_direct => is_direct(request_context),
        .query_version => query_version(request_context),
        .get_visual_configs => get_visual_configs(request_context),
        .query_server_string => query_server_string(request_context),
        .get_fb_configs => get_fb_configs(request_context),
        .get_drawable_attributes => get_drawable_attributes(request_context),
        .set_client_info_arb => set_client_info_arb(request_context),
        .set_client_info2_arb => set_client_info2_arb(request_context),
    };
}

// Experimental FBConfig IDs must match the order in GetFBConfigs. There
// are 2 double-buffer * 3 depth-buffer * 2 stencil variants per alpha size.
const experimental_fbconfig_base: u32 = 0x100;
const experimental_fbconfig_count: u32 = 24;
const GLX_TEXTURE_FORMAT_NONE_EXT: u32 = 0x20D8;
const GLX_TEXTURE_FORMAT_RGB_EXT: u32 = 0x20D9;
const GLX_TEXTURE_FORMAT_RGBA_EXT: u32 = 0x20DA;

fn config_has_alpha(id: u32) ?bool {
    if (id < experimental_fbconfig_base or id >= experimental_fbconfig_base + experimental_fbconfig_count) return null;
    return id - experimental_fbconfig_base < 12;
}

fn create_window(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.CreateWindow, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    if (r.num_attributes != r.attributes.items.len or @as(usize, r.length) != 6 + 2 * r.attributes.items.len) return ctx.client.write_error(ctx, .length, 0);
    if (!ctx.server.experimental_extensions) return ctx.client.write_error(ctx, .implementation, 0);
    if (r.screen != ctx.server.screen) return ctx.client.write_error(ctx, .value, @backingInt(r.screen));
    const alpha = config_has_alpha(r.fbconfig) orelse return ctx.client.write_error(ctx, .glx_fbconfig, r.fbconfig);
    const window = ctx.server.get_window(r.window) orelse return ctx.client.write_error(ctx, .window, @backingInt(r.window));
    const depth: u8 = if (alpha) 32 else 24;
    if (window.attributes.class != .input_output or window.attributes.depth != depth or window.attributes.visual.id != (if (alpha) phx.Server.screen_argb_visual_id else phx.Server.screen_true_color_visual_id))
        return ctx.client.write_error(ctx, .match, @backingInt(r.window));
    // GLX 1.3 defines no standard CreateWindow attributes.
    if (r.attributes.items.len != 0) return ctx.client.write_error(ctx, .value, r.attributes.items[0].type);
    try ctx.client.add_glx_window(r.glx_window, .{ .window_id = window.id, .generation = window.generation, .fbconfig_id = r.fbconfig });
}

fn destroy_window(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.DestroyWindow, ctx.allocator);
    defer req.deinit();
    const id = req.request.glx_window;
    if (!ctx.server.experimental_extensions) return ctx.client.write_error(ctx, .implementation, 0);
    const resource = ctx.client.get_resource(id.to_id()) orelse return ctx.client.write_error(ctx, .glx_window, @backingInt(id));
    if (std.meta.activeTag(resource.*) != .glx_window) return ctx.client.write_error(ctx, .glx_window, @backingInt(id));
    // A stale alias can still be explicitly freed; the core window is untouched.
    ctx.client.remove_resource(id.to_id());
}

fn create_context_attribs_arb(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.CreateContextAttribsArb, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    if (r.num_attributes != r.attributes.items.len or @as(usize, r.length) != 7 + 2 * r.attributes.items.len) return ctx.client.write_error(ctx, .length, 0);
    if (!ctx.server.experimental_extensions or !r.is_direct) return ctx.client.write_error(ctx, .implementation, 0);
    if (r.screen != ctx.server.screen) return ctx.client.write_error(ctx, .value, @backingInt(r.screen));
    const alpha = config_has_alpha(r.fbconfig) orelse return ctx.client.write_error(ctx, .glx_fbconfig, r.fbconfig);
    if (@backingInt(r.share_list) != 0) {
        const shared = ctx.server.get_glx_context(r.share_list) orelse return ctx.client.write_error(ctx, .glx_context, @backingInt(r.share_list));
        if (!shared.is_direct) return ctx.client.write_error(ctx, .match, @backingInt(r.share_list));
    }
    var major: u32 = 1;
    var minor: u32 = 0;
    var flags: u32 = 0;
    var profile: u32 = 0;
    var explicit_profile = false;
    for (r.attributes.items) |attribute| switch (attribute.type) {
        0x2091 => major = attribute.value,
        0x2092 => minor = attribute.value,
        0x2094 => flags = attribute.value,
        0x9126 => { profile = attribute.value; explicit_profile = true; },
        else => return ctx.client.write_error(ctx, .value, attribute.type),
    };
    // Only desktop GL, debug and forward-compatible flags are handled here.
    // Mesa validates actual version availability before creating its context.
    const max_minor: u32 = switch (major) { 1 => 5, 2 => 1, 3 => 3, 4 => 6, else => return ctx.client.write_error(ctx, .match, major) };
    if (minor > max_minor) return ctx.client.write_error(ctx, .match, minor);
    if ((flags & ~@as(u32, 3)) != 0) return ctx.client.write_error(ctx, .value, flags);
    if ((flags & 2) != 0 and major < 3) return ctx.client.write_error(ctx, .match, flags);
    if (major > 3 or (major == 3 and minor >= 2)) {
        if (!explicit_profile) profile = 1; // core profile default
        if (profile != 1 and profile != 2) return ctx.client.write_error(ctx, .glx_profile, profile);
    } else profile = 0; // GLX_ARB_create_context_profile ignores this below 3.2
    const visual = ctx.server.get_visual_by_id(if (alpha) phx.Server.screen_argb_visual_id else phx.Server.screen_true_color_visual_id) orelse unreachable;
    try ctx.client.add_glx_context(.{ .id = r.context, .visual = visual, .is_direct = true,
        .fbconfig_id = r.fbconfig, .requested_major = major, .requested_minor = minor,
        .requested_flags = flags, .requested_profile = profile });
}

fn create_pixmap(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.CreatePixmap, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    if (r.num_attributes != r.attributes.items.len) return ctx.client.write_error(ctx, .length, 0);
    if (!ctx.server.experimental_extensions) return ctx.client.write_error(ctx, .implementation, 0);
    if (r.screen != ctx.server.screen) return ctx.client.write_error(ctx, .value, @backingInt(r.screen));
    const alpha = config_has_alpha(r.fbconfig) orelse return ctx.client.write_error(ctx, .glx_fbconfig, r.fbconfig);
    const pixmap = ctx.server.get_pixmap(r.pixmap) orelse return ctx.client.write_error(ctx, .pixmap, @backingInt(r.pixmap));
    const expected_depth: u8 = if (alpha) 32 else 24;
    if (pixmap.dmabuf_data.depth != expected_depth or pixmap.dmabuf_data.bpp != 32) {
        std.log.err("GLX CreatePixmap mismatch: pixmap=0x{x}, depth={d}, bpp={d}, config=0x{x}, expected depth={d}", .{ @backingInt(r.pixmap), pixmap.dmabuf_data.depth, pixmap.dmabuf_data.bpp, r.fbconfig, expected_depth });
        return ctx.client.write_error(ctx, .match, @backingInt(r.pixmap));
    }

    var format: u32 = GLX_TEXTURE_FORMAT_NONE_EXT;
    var target: u32 = GLX_TEXTURE_2D_EXT;
    for (r.attributes.items) |attribute| {
        switch (attribute.type) {
            0x20D5 => format = attribute.value,
            0x20D6 => target = attribute.value,
            0x20D7 => if (attribute.value != 0) return ctx.client.write_error(ctx, .match, attribute.value),
            else => return ctx.client.write_error(ctx, .value, attribute.type),
        }
    }
    if (target != GLX_TEXTURE_2D_EXT and target != 0x20DB and target != 0x20DD)
        return ctx.client.write_error(ctx, .match, target);
    if (target == 0x20DB and pixmap.dmabuf_data.height != 1)
        return ctx.client.write_error(ctx, .match, target);
    if (format != GLX_TEXTURE_FORMAT_NONE_EXT and format != GLX_TEXTURE_FORMAT_RGB_EXT and format != GLX_TEXTURE_FORMAT_RGBA_EXT)
        return ctx.client.write_error(ctx, .match, format);
    // A SHM pixmap cannot use the existing DRI3 exporter; fail explicitly.
    if (format != GLX_TEXTURE_FORMAT_NONE_EXT and pixmap.shm_segment != null)
        return ctx.client.write_error(ctx, .match, @backingInt(r.pixmap));

    var drawable = phx.GlxDrawable.init_pixmap(pixmap, r.fbconfig, format, target);
    errdefer drawable.deinit();
    try ctx.client.add_glx_pixmap(r.glx_pixmap, drawable);
}

fn destroy_pixmap(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.DestroyPixmap, ctx.allocator);
    defer req.deinit();
    const id = req.request.glx_pixmap;
    if (!ctx.server.experimental_extensions) return ctx.client.write_error(ctx, .implementation, 0);
    const resource = ctx.client.get_resource(id.to_id()) orelse return ctx.client.write_error(ctx, .glx_pixmap, @backingInt(id));
    if (std.meta.activeTag(resource.*) != .glx_pixmap) return ctx.client.write_error(ctx, .glx_pixmap, @backingInt(id));
    resource.deinit();
    ctx.client.remove_resource(id.to_id());
}

fn create_new_context(ctx: *phx.RequestContext) !void {
    var req = try ctx.client.read_request(Request.CreateNewContext, ctx.allocator);
    defer req.deinit();
    const r = req.request;
    if (!ctx.server.experimental_extensions or !r.is_direct) return ctx.client.write_error(ctx, .implementation, 0);
    if (r.screen != ctx.server.screen) return ctx.client.write_error(ctx, .value, @backingInt(r.screen));
    const alpha = config_has_alpha(r.fbconfig) orelse return ctx.client.write_error(ctx, .glx_fbconfig, r.fbconfig);
    if (r.render_type != 0x8014) return ctx.client.write_error(ctx, .match, r.render_type); // GLX_RGBA_TYPE
    if (@backingInt(r.share_list) != 0) {
        const shared = ctx.server.get_glx_context(r.share_list) orelse return ctx.client.write_error(ctx, .glx_context, @backingInt(r.share_list));
        if (!shared.is_direct) return ctx.client.write_error(ctx, .match, @backingInt(r.share_list));
    }
    const visual = ctx.server.get_visual_by_id(if (alpha) phx.Server.screen_argb_visual_id else phx.Server.screen_true_color_visual_id) orelse unreachable;
    // Mesa owns the actual direct rendering context and share group.
    try ctx.client.add_glx_context(.{ .id = r.context, .visual = visual, .is_direct = true, .fbconfig_id = r.fbconfig });
}

fn create_context(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.CreateContext, request_context.allocator);
    defer req.deinit();

    // TODO: Maybe force direct? does that work? the client does glXIsDirect afterwards
    // so maybe it works
    if (!req.request.is_direct) {
        std.log.err("Received indirect GlxCreateContext which isn't supported", .{});
        return request_context.client.write_error(request_context, .implementation, 0);
    }

    if (req.request.screen != request_context.server.screen) {
        std.log.err("Received invalid screen {d} in GlxCreateContext request", .{req.request.screen});
        return request_context.client.write_error(request_context, .value, @backingInt(req.request.screen));
    }

    const visual = request_context.server.get_visual_by_id(req.request.visual) orelse {
        std.log.err("Received invalid visual {d} in GlxCreateContext request", .{req.request.visual});
        return request_context.client.write_error(request_context, .value, @backingInt(req.request.visual));
    };

    // TODO: Use req.request.share_list
    const glx_context = phx.GlxContext{
        .id = req.request.context,
        .visual = visual,
        .is_direct = req.request.is_direct,
    };
    try request_context.client.add_glx_context(glx_context);
}

fn destroy_context(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.DestroyContext, request_context.allocator);
    defer req.deinit();

    const glx_context = request_context.server.get_glx_context(req.request.context) orelse {
        std.log.err("Received invalid glx context {d} in GlxDestroyContext request", .{req.request.context});
        return request_context.client.write_error(request_context, .glx_context, @backingInt(req.request.context));
    };
    request_context.server.remove_resource(glx_context.id.to_id());
}

fn is_direct(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.IsDirect, request_context.allocator);
    defer req.deinit();

    const glx_context = request_context.server.get_glx_context(req.request.context) orelse {
        std.log.err("Received invalid glx context {d} in GlxIsDirect request", .{req.request.context});
        return request_context.client.write_error(request_context, .glx_context, @backingInt(req.request.context));
    };

    var rep = Reply.IsDirect{
        .sequence_number = request_context.sequence_number,
        .is_direct = glx_context.is_direct,
    };
    try request_context.client.write_reply(&rep);
}

fn query_version(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.QueryVersion, request_context.allocator);
    defer req.deinit();

    const server_version = phx.Version{ .major = 1, .minor = 4 };
    const client_version = phx.Version{ .major = req.request.major_version, .minor = req.request.minor_version };
    request_context.client.extension_versions.server_glx = phx.Version.min(server_version, client_version);

    var rep = Reply.QueryVersion{
        .sequence_number = request_context.sequence_number,
        .major_version = request_context.client.extension_versions.server_glx.major,
        .minor_version = request_context.client.extension_versions.server_glx.minor,
    };
    try request_context.client.write_reply(&rep);
}

fn get_visual_configs(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.GetVisualConfigs, request_context.allocator);
    defer req.deinit();

    if (req.request.screen != request_context.server.screen) {
        std.log.err("Received invalid screen {d} in GlxGetVisualConfigs request", .{req.request.screen});
        return request_context.client.write_error(request_context, .value, @backingInt(req.request.screen));
    }

    const screen_visual = request_context.server.get_visual_by_id(phx.Server.screen_true_color_visual_id) orelse unreachable;

    const alpha_size_values = [_]x11.Card32{
        screen_visual.bits_per_color_component,
        0,
    };

    const double_buffer_values = [_]Bool32{
        .true,
        .false,
    };

    const depth_size_values = [_]x11.Card32{
        screen_visual.bits_per_color_component * 4,
        screen_visual.bits_per_color_component * 3,
        0,
    };

    const stencil_size_values = [_]x11.Card32{
        screen_visual.bits_per_color_component,
        0,
    };

    const num_visuals = alpha_size_values.len * double_buffer_values.len * depth_size_values.len * stencil_size_values.len;
    var visuals: [num_visuals]VisualProperties = undefined;
    var i: usize = 0;

    for (alpha_size_values) |alpha_size| {
        for (double_buffer_values) |double_buffer| {
            for (depth_size_values) |depth_size| {
                for (stencil_size_values) |stencil_size| {
                    visuals[i] = .{
                        .visual = if (request_context.server.experimental_extensions and alpha_size != 0) phx.Server.screen_argb_visual_id else screen_visual.id,
                        .class = @backingInt(screen_visual.class),
                        .rgba = .true,
                        .red_size = screen_visual.bits_per_color_component,
                        .green_size = screen_visual.bits_per_color_component,
                        .blue_size = screen_visual.bits_per_color_component,
                        .alpha_size = alpha_size,
                        .accum_red_size = 0,
                        .accum_green_size = 0,
                        .accum_blue_size = 0,
                        .accum_alpha_size = 0,
                        .double_buffer = double_buffer,
                        .stereo = .false,
                        .buffer_size = screen_visual.bits_per_color_component * 3 + alpha_size,
                        .depth_size = depth_size,
                        .stencil_size = stencil_size,
                        .aux_buffers = 0,
                        .level = 0,
                    };
                    i += 1;
                }
            }
        }
    }

    var rep = Reply.GetVisualConfigs{
        .sequence_number = request_context.sequence_number,
        .properties = .{ .items = &visuals },
    };
    try request_context.client.write_reply(&rep);
}

fn query_server_string(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.QueryServerString, request_context.allocator);
    defer req.deinit();

    if (req.request.screen != request_context.server.screen) {
        std.log.err("Received invalid screen {d} in GlxQueryServerString request", .{req.request.screen});
        return request_context.client.write_error(request_context, .value, @backingInt(req.request.screen));
    }

    var buffer: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = fba.allocator();

    var result_string = std.ArrayListUnmanaged(u8).empty;
    defer result_string.deinit(allocator);

    switch (req.request.name) {
        .vendor => result_string.appendSlice(allocator, server_vendor_name ++ "\x00") catch unreachable,
        .version => result_string.appendSlice(allocator, server_version_str ++ "\x00") catch unreachable,
        .extensions => {
            for (extensions) |extension| {
                // Experimental context handler accepts only desktop GL version,
                // debug/forward-compatible flags and desktop profiles.
                if (request_context.server.experimental_extensions) {
                    const unsupported_context_extensions = [_][]const u8{
                        "GLX_ARB_context_flush_control", "GLX_ARB_create_context_no_error",
                        "GLX_ARB_create_context_robustness", "GLX_EXT_create_context_es2_profile",
                        "GLX_EXT_create_context_es_profile", "GLX_EXT_no_config_context",
                    };
                    var supported = true;
                    for (unsupported_context_extensions) |unsupported| {
                        if (std.mem.eql(u8, extension, unsupported)) supported = false;
                    }
                    if (!supported) continue;
                }
                result_string.appendSlice(allocator, extension) catch unreachable;
                result_string.append(allocator, ' ') catch unreachable;
            }
            result_string.append(allocator, '\x00') catch unreachable;
        },
        .vendor_names => result_string.appendSlice(allocator, glvnd ++ "\x00") catch unreachable,
    }

    var rep = Reply.QueryServerString{
        .sequence_number = request_context.sequence_number,
        .string = .{ .items = result_string.items },
    };
    try request_context.client.write_reply(&rep);
}

fn get_fb_configs(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.GetFbConfigs, request_context.allocator);
    defer req.deinit();

    if (req.request.screen != request_context.server.screen) {
        std.log.err("Received invalid screen {d} in GlxGetFbConfigs request", .{req.request.screen});
        return request_context.client.write_error(request_context, .value, @backingInt(req.request.screen));
    }

    const screen_visual = request_context.server.get_visual_by_id(phx.Server.screen_true_color_visual_id) orelse unreachable;
    const version_1_3 = (phx.Version{ .major = 1, .minor = 3 }).to_int();
    const server_glx_version = request_context.client.extension_versions.server_glx.to_int();

    const alpha_size_values = [_]x11.Card32{
        screen_visual.bits_per_color_component,
        0,
    };

    const double_buffer_values = [_]Bool32{
        .true,
        .false,
    };

    const depth_size_values = [_]x11.Card32{
        screen_visual.bits_per_color_component * 4,
        screen_visual.bits_per_color_component * 3,
        0,
    };

    const stencil_size_values = [_]x11.Card32{
        screen_visual.bits_per_color_component,
        0,
    };

    const num_fbconfigs = alpha_size_values.len * double_buffer_values.len * depth_size_values.len * stencil_size_values.len;

    var buffer: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = fba.allocator();

    var properties = std.ArrayListUnmanaged(FbAttributePair).empty;
    defer properties.deinit(allocator);

    // TODO: Associate fbconfig with a window when creating a regular window as well
    const experimental = request_context.server.experimental_extensions;
    var fbconfig_id: x11.Card32 = if (experimental) experimental_fbconfig_base else 0;
    var num_properties: x11.Card32 = 0;
    for (alpha_size_values) |alpha_size| {
        for (double_buffer_values) |double_buffer| {
            for (depth_size_values) |depth_size| {
                for (stencil_size_values) |stencil_size| {
                    const properties_size_start: u32 = @intCast(properties.items.len);

                    if (server_glx_version >= version_1_3) {
                        properties.append(allocator, .{ .type = .visual_id, .value = @backingInt(if (experimental and alpha_size != 0) phx.Server.screen_argb_visual_id else screen_visual.id) }) catch unreachable;
                        switch (screen_visual.class) {
                            .true_color => properties.append(allocator, .{ .type = .x_visual_type, .value = GLX_TRUE_COLOR }) catch unreachable,
                        }
                        properties.append(allocator, .{ .type = .fbconfig_id, .value = fbconfig_id }) catch unreachable;
                    }

                    properties.append(allocator, .{ .type = .rgba, .value = @intFromBool(experimental or alpha_size > 0) }) catch unreachable;
                    properties.append(allocator, .{ .type = .red_size, .value = screen_visual.bits_per_color_component }) catch unreachable;
                    properties.append(allocator, .{ .type = .green_size, .value = screen_visual.bits_per_color_component }) catch unreachable;
                    properties.append(allocator, .{ .type = .blue_size, .value = screen_visual.bits_per_color_component }) catch unreachable;
                    properties.append(allocator, .{ .type = .alpha_size, .value = alpha_size }) catch unreachable;
                    properties.append(allocator, .{ .type = .accum_red_size, .value = 0 }) catch unreachable;
                    properties.append(allocator, .{ .type = .accum_green_size, .value = 0 }) catch unreachable;
                    properties.append(allocator, .{ .type = .accum_blue_size, .value = 0 }) catch unreachable;
                    properties.append(allocator, .{ .type = .accum_alpha_size, .value = 0 }) catch unreachable;
                    properties.append(allocator, .{ .type = .doublebuffer, .value = @backingInt(double_buffer) }) catch unreachable;
                    properties.append(allocator, .{ .type = .stereo, .value = @intFromBool(false) }) catch unreachable;
                    properties.append(allocator, .{ .type = .buffer_size, .value = screen_visual.bits_per_color_component * 3 + alpha_size }) catch unreachable;
                    properties.append(allocator, .{ .type = .depth_size, .value = depth_size }) catch unreachable;
                    properties.append(allocator, .{ .type = .stencil_size, .value = stencil_size }) catch unreachable;
                    properties.append(allocator, .{ .type = .aux_buffers, .value = 0 }) catch unreachable;
                    properties.append(allocator, .{ .type = .level, .value = 0 }) catch unreachable;

                    if (experimental) {
                        properties.append(allocator, .{ .type = .drawable_type, .value = GLX_WINDOW_BIT | GLX_PIXMAP_BIT }) catch unreachable;
                        properties.append(allocator, .{ .type = .render_type, .value = 1 }) catch unreachable; // GLX_RGBA_BIT
                        properties.append(allocator, .{ .type = .x_renderable, .value = 1 }) catch unreachable;
                        properties.append(allocator, .{ .type = .config_caveat, .value = GLX_NONE }) catch unreachable;
                        properties.append(allocator, .{ .type = .bind_to_texture_rgb_ext, .value = 1 }) catch unreachable;
                        properties.append(allocator, .{ .type = .bind_to_texture_rgba_ext, .value = 1 }) catch unreachable;
                        properties.append(allocator, .{ .type = .bind_to_mipmap_texture_ext, .value = 0 }) catch unreachable;
                        properties.append(allocator, .{ .type = .bind_to_texture_targets_ext, .value = 7 }) catch unreachable; // 1D | 2D | rectangle (direct Mesa)
                        properties.append(allocator, .{ .type = .y_inverted_ext, .value = 1 }) catch unreachable;
                        properties.append(allocator, .{ .type = .sample_buffers, .value = 0 }) catch unreachable;
                        properties.append(allocator, .{ .type = .samples, .value = 0 }) catch unreachable;
                    }
                    const properties_size_end: u32 = @intCast(properties.items.len);
                    num_properties = properties_size_end - properties_size_start;
                    fbconfig_id += 1;
                }
            }
        }
    }

    var rep = Reply.GetFbConfigs{
        .sequence_number = request_context.sequence_number,
        .num_fbconfigs = num_fbconfigs,
        .num_properties = num_properties,
        .properties = .{ .items = properties.items },
    };
    try request_context.client.write_reply(&rep);
}

fn get_drawable_attributes(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.GetDrawableAttributes, request_context.allocator);
    defer req.deinit();

    const glx_drawable = request_context.server.get_glx_drawable(req.request.drawable) orelse {
        std.log.err("Received invalid glx drawable {d} in GlxGetDrawableAttributes request", .{req.request.drawable});
        return request_context.client.write_error(request_context, .glx_drawable, @backingInt(req.request.drawable));
    };
    const geometry = glx_drawable.get_geometry();

    const is_pixmap = std.meta.activeTag(glx_drawable.item) == .pixmap;

    const config_id = if (!is_pixmap and glx_drawable.fbconfig_id == 0 and request_context.server.experimental_extensions)
        experimental_fbconfig_base + @as(u32, if (glx_drawable.item.window.attributes.depth == 32) 0 else 12)
    else glx_drawable.fbconfig_id;
    // TODO: Check version?? why doesn't xorg server do that
    var properties = [_]FbAttributePair{
        .{ .type = .y_inverted_ext, .value = @intFromBool(is_pixmap) },
        .{ .type = .width, .value = @intCast(geometry.width) },
        .{ .type = .height, .value = @intCast(geometry.height) },
        .{ .type = .screen, .value = @backingInt(request_context.server.screen) },
        .{ .type = .texture_target_ext, .value = glx_drawable.texture_target },
        .{ .type = .event_mask, .value = 0 }, // TODO: Return a real value
        .{ .type = .fbconfig_id, .value = config_id },
        .{ .type = .stereo_tree_ext, .value = @intFromBool(false) },
        .{ .type = .drawable_type, .value = if (is_pixmap) GLX_PIXMAP_BIT else GLX_WINDOW_BIT },
        .{ .type = .texture_format_ext, .value = glx_drawable.texture_format },
        .{ .type = .mipmap_texture_ext, .value = 0 },
    };

    var rep = Reply.GetDrawableAttributes{
        .sequence_number = request_context.sequence_number,
        .properties = .{ .items = if (is_pixmap) &properties else properties[0..9] },
    };
    try request_context.client.write_reply(&rep);
}

fn set_client_info_arb(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.SetClientInfoArb, request_context.allocator);
    defer req.deinit();

    const server_version = phx.Version{ .major = 1, .minor = 4 };
    const client_version = phx.Version{ .major = req.request.major_version, .minor = req.request.minor_version };
    request_context.client.extension_versions.client_glx = phx.Version.min(server_version, client_version);
    // TODO: Do something with the data, see https://registry.khronos.org/OpenGL/extensions/ARB/GLX_ARB_create_context.txt
}

fn set_client_info2_arb(request_context: *phx.RequestContext) !void {
    var req = try request_context.client.read_request(Request.SetClientInfo2Arb, request_context.allocator);
    defer req.deinit();

    const server_version = phx.Version{ .major = 1, .minor = 4 };
    const client_version = phx.Version{ .major = req.request.major_version, .minor = req.request.minor_version };
    request_context.client.extension_versions.client_glx = phx.Version.min(server_version, client_version);
    // TODO: Do something with the data, see https://registry.khronos.org/OpenGL/extensions/ARB/GLX_ARB_create_context.txt
}

const MinorOpcode = enum(x11.Card8) {
    create_context = 3,
    create_pixmap = 22,
    destroy_pixmap = 23,
    create_new_context = 24,
    destroy_context = 4,
    is_direct = 6,
    query_version = 7,
    get_visual_configs = 14,
    query_server_string = 19,
    get_fb_configs = 21,
    get_drawable_attributes = 29,
    set_client_info_arb = 33,
    create_window = 31,
    destroy_window = 32,
    create_context_attribs_arb = 34,
    set_client_info2_arb = 35,
};

const extensions = &[_][]const u8{
    "GLX_ARB_context_flush_control",
    "GLX_ARB_create_context",
    "GLX_ARB_create_context_no_error",
    "GLX_ARB_create_context_profile",
    "GLX_ARB_create_context_robustness",
    "GLX_ARB_fbconfig_float",
    "GLX_ARB_framebuffer_sRGB",
    "GLX_ARB_multisample",
    "GLX_EXT_create_context_es2_profile",
    "GLX_EXT_create_context_es_profile",
    "GLX_EXT_fbconfig_packed_float",
    "GLX_EXT_framebuffer_sRGB",
    "GLX_EXT_get_drawable_type",
    "GLX_EXT_libglvnd",
    "GLX_EXT_no_config_context",
    "GLX_EXT_texture_from_pixmap",
    "GLX_EXT_visual_info",
    "GLX_EXT_visual_rating",
    "GLX_MESA_copy_sub_buffer",
    "GLX_OML_swap_method",
    "GLX_SGIS_multisample",
    "GLX_SGIX_fbconfig",
    "GLX_SGIX_pbuffer",
    "GLX_SGIX_visual_select_group",
    "GLX_SGI_make_current_read",
};

const Bool32 = enum(x11.Card32) {
    false,
    true,
};

const VisualProperties = struct {
    visual: x11.VisualId,
    class: x11.Card32,
    rgba: Bool32,
    red_size: x11.Card32,
    green_size: x11.Card32,
    blue_size: x11.Card32,
    alpha_size: x11.Card32,
    accum_red_size: x11.Card32,
    accum_green_size: x11.Card32,
    accum_blue_size: x11.Card32,
    accum_alpha_size: x11.Card32,
    double_buffer: Bool32,
    stereo: Bool32,
    buffer_size: x11.Card32,
    depth_size: x11.Card32,
    stencil_size: x11.Card32,
    aux_buffers: x11.Card32,
    level: i32,
};

const GLX_TRUE_COLOR: x11.Card32 = 0x8002;
const GLX_DIRECT_COLOR: x11.Card32 = 0x8003;
const GLX_PSEUDO_COLOR: x11.Card32 = 0x8004;
const GLX_STATIC_COLOR: x11.Card32 = 0x8005;
const GLX_GRAY_SCALE: x11.Card32 = 0x8006;
const GLX_STATIC_GRAY: x11.Card32 = 0x8007;
const GLX_NONE: x11.Card32 = 0x8000;
const GLX_DONT_CARE: x11.Card32 = 0xFFFFFFFF;
const GLX_WINDOW_BIT: x11.Card32 = 0x00000001;
const GLX_PIXMAP_BIT: x11.Card32 = 0x00000002;
const GLX_PBUFFER_BIT: x11.Card32 = 0x00000004;
const GLX_TEXTURE_2D_EXT: x11.Card32 = 0x20DC;

const FbAttributeType = enum(x11.Card32) {
    use_gl = 1,
    buffer_size = 2,
    level = 3,
    rgba = 4,
    doublebuffer = 5,
    stereo = 6,
    aux_buffers = 7,
    red_size = 8,
    green_size = 9,
    blue_size = 10,
    alpha_size = 11,
    depth_size = 12,
    stencil_size = 13,
    accum_red_size = 14,
    accum_green_size = 15,
    accum_blue_size = 16,
    accum_alpha_size = 17,

    // GLX 1.3 and later
    config_caveat = 0x20,
    x_visual_type = 0x22,
    drawable_type = 0x8010,
    render_type = 0x8011,
    x_renderable = 0x8012,
    visual_id = 0x800B,
    screen = 0x800C,
    rgba_type = 0x8014,
    preserved_contents = 0x801B,
    width = 0x801D,
    height = 0x801E,
    window = 0x8022,
    pbuffer = 0x8023,
    pbuffer_height = 0x8040,
    pbuffer_width = 0x8041,
    // TODO: Is this part of GLX 1.3?
    bind_to_texture_rgb_ext = 0x20D0,
    bind_to_texture_rgba_ext = 0x20D1,
    bind_to_mipmap_texture_ext = 0x20D2,
    bind_to_texture_targets_ext = 0x20D3,
    y_inverted_ext = 0x20D4,
    texture_format_ext = 0x20D5,
    mipmap_texture_ext = 0x20D7,
    texture_target_ext = 0x20D6,
    event_mask = 0x801F,
    fbconfig_id = 0x8013,
    stereo_tree_ext = 0x20F5,

    // GLX 1.4 and later
    sample_buffers = 0x186a0,
    samples = 0x186a1,
};

const RawAttributePair = struct { type: x11.Card32, value: x11.Card32 };

const FbAttributePair = extern struct {
    type: FbAttributeType,
    value: x11.Card32,

    comptime {
        std.debug.assert(@sizeOf(FbAttributePair) == 8);
    }
};

const ContextVersion = struct {
    major: x11.Card32,
    minor: x11.Card32,
};

const ContextVersion2 = struct {
    major: x11.Card32,
    minor: x11.Card32,
    profile_mask: x11.Card32,
};

pub const ContextId = enum(x11.Card32) {
    _,

    pub fn to_id(self: ContextId) x11.ResourceId {
        return @fromBackingInt(@backingInt(self));
    }
};

// One of x11.WindowId, PbufferId, PixmapId, WindowId
pub const DrawableId = enum(x11.Card32) {
    _,

    pub fn to_id(self: DrawableId) x11.ResourceId {
        return @fromBackingInt(@backingInt(self));
    }
};

const PbufferId = enum(x11.Card32) {
    _,
};

const PixmapId = enum(x11.Card32) {
    _,
};

const WindowId = enum(x11.Card32) {
    _,
};

fn null_term_to_slice(str: []const u8) []const u8 {
    return if (str.len > 0 and str[str.len - 1] == '\x00') str[0 .. str.len - 1] else str;
}

pub const Request = struct {
    pub const CreateWindow = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .create_window,
        length: x11.Card16,
        screen: x11.ScreenId,
        fbconfig: x11.Card32,
        window: x11.WindowId,
        glx_window: DrawableId,
        num_attributes: x11.Card32,
        attributes: x11.ListOf(RawAttributePair, .{ .length_field = "length", .length_field_type = .request_remainder }),
    };

    pub const DestroyWindow = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .destroy_window,
        length: x11.Card16,
        glx_window: DrawableId,
    };

    pub const CreateContextAttribsArb = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .create_context_attribs_arb,
        length: x11.Card16,
        context: ContextId,
        fbconfig: x11.Card32,
        screen: x11.ScreenId,
        share_list: ContextId,
        is_direct: bool,
        pad1: x11.Card8,
        pad2: x11.Card16,
        num_attributes: x11.Card32,
        attributes: x11.ListOf(RawAttributePair, .{ .length_field = "length", .length_field_type = .request_remainder }),
    };

    pub const CreatePixmap = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .create_pixmap,
        length: x11.Card16,
        screen: x11.ScreenId,
        fbconfig: x11.Card32,
        pixmap: x11.PixmapId,
        glx_pixmap: DrawableId,
        num_attributes: x11.Card32,
        attributes: x11.ListOf(RawAttributePair, .{ .length_field = "length", .length_field_type = .request_remainder }),
    };

    pub const DestroyPixmap = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .destroy_pixmap,
        length: x11.Card16,
        glx_pixmap: DrawableId,
    };

    pub const CreateNewContext = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .create_new_context,
        length: x11.Card16,
        context: ContextId,
        fbconfig: x11.Card32,
        screen: x11.ScreenId,
        render_type: x11.Card32,
        share_list: ContextId,
        is_direct: bool,
        pad1: x11.Card8,
        pad2: x11.Card16,
    };

    pub const CreateContext = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .create_context,
        length: x11.Card16,
        context: ContextId,
        visual: x11.VisualId,
        screen: x11.ScreenId,
        share_list: ContextId,
        is_direct: bool,
        pad1: x11.Card8,
        pad2: x11.Card16,
    };

    pub const DestroyContext = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .destroy_context,
        length: x11.Card16,
        context: ContextId,
    };

    pub const IsDirect = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .is_direct,
        length: x11.Card16,
        context: ContextId,
    };

    pub const QueryVersion = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .query_version,
        length: x11.Card16,
        major_version: x11.Card32,
        minor_version: x11.Card32,
    };

    pub const GetVisualConfigs = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .get_visual_configs,
        length: x11.Card16,
        screen: x11.ScreenId,
    };

    pub const QueryServerString = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .query_server_string,
        length: x11.Card16,
        screen: x11.ScreenId,
        name: enum(x11.Card32) {
            vendor = 0x1,
            version = 0x2,
            extensions = 0x3,
            vendor_names = 0x20F6,
        },
    };

    pub const GetFbConfigs = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .get_fb_configs,
        length: x11.Card16,
        screen: x11.ScreenId,
    };

    pub const GetDrawableAttributes = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .get_drawable_attributes,
        length: x11.Card16,
        drawable: DrawableId,
    };

    pub const SetClientInfoArb = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .set_client_info_arb,
        length: x11.Card16,
        major_version: x11.Card32,
        minor_version: x11.Card32,
        num_context_versions: x11.Card32,
        gl_extension_string_length: x11.Card32,
        glx_extension_string_length: x11.Card32,
        context_versions: x11.ListOf(ContextVersion, .{ .length_field = "num_context_versions" }),
        gl_extension_string: x11.ListOf(x11.Card8, .{ .length_field = "gl_extension_string_length" }),
        pad1: x11.AlignmentPadding = .{},
        glx_extension_string: x11.ListOf(x11.Card8, .{ .length_field = "glx_extension_string_length" }),
        pad2: x11.AlignmentPadding = .{},
    };

    pub const SetClientInfo2Arb = struct {
        major_opcode: phx.opcode.Major = .glx,
        minor_opcode: MinorOpcode = .set_client_info2_arb,
        length: x11.Card16,
        major_version: x11.Card32,
        minor_version: x11.Card32,
        num_context_versions: x11.Card32,
        gl_extension_string_length: x11.Card32,
        glx_extension_string_length: x11.Card32,
        context_versions: x11.ListOf(ContextVersion2, .{ .length_field = "num_context_versions" }),
        gl_extension_string: x11.ListOf(x11.Card8, .{ .length_field = "gl_extension_string_length" }),
        pad1: x11.AlignmentPadding = .{},
        glx_extension_string: x11.ListOf(x11.Card8, .{ .length_field = "glx_extension_string_length" }),
        pad2: x11.AlignmentPadding = .{},
    };
};

pub const Reply = struct {
    pub const IsDirect = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        is_direct: bool,
        pad2: [23]x11.Card8 = @splat(0),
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

    pub const GetVisualConfigs = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        num_visuals: x11.Card32 = 0,
        num_properties: x11.Card32 = @typeInfo(VisualProperties).@"struct".field_names.len,
        pad2: [16]x11.Card8 = @splat(0),
        properties: x11.ListOf(VisualProperties, .{ .length_field = "num_visuals" }),
    };

    pub const QueryServerString = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        pad2: x11.Card32 = 0,
        string_length: x11.Card32 = 0,
        pad3: [16]x11.Card8 = @splat(0),
        string: x11.ListOf(x11.Card8, .{ .length_field = "string_length" }),
        pad4: x11.AlignmentPadding = .{},
    };

    pub const GetFbConfigs = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        num_fbconfigs: x11.Card32,
        num_properties: x11.Card32,
        pad2: [16]x11.Card8 = @splat(0),
        properties: x11.ListOf(FbAttributePair, .{ .length_field = null }),
    };

    pub const GetDrawableAttributes = struct {
        type: phx.reply.ReplyType = .reply,
        pad1: x11.Card8 = 0,
        sequence_number: x11.Card16,
        length: x11.Card32 = 0, // This is automatically updated with the size of the reply
        num_attributes: x11.Card32 = 0,
        pad2: [20]x11.Card8 = @splat(0),
        properties: x11.ListOf(FbAttributePair, .{ .length_field = "num_attributes" }),
    };
};
