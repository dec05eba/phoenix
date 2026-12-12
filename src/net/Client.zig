const std = @import("std");
const builtin = @import("builtin");
const Fifo = @import("fifo.zig").Fifo;
const phx = @import("../phoenix.zig");
const x11 = phx.x11;

const Self = @This();
const SaveSetEntry = struct { id: x11.WindowId, generation: u64 };

allocator: std.mem.Allocator,
socket: std.posix.socket_t,
state: State,

read_buffer: ReadDataBuffer,
write_buffer: WriteDataBuffer,

read_buffer_fds: RequestFdsBuffer,
write_buffer_fds: ReplyFdsBuffer,
write_stream_offset: u64 = 0,

resource_id_base: u32,
sequence_number: u16,
sequence_number_counter: u16,
resources: phx.ResourceHashMap,
client_connected_timestamp_sec: f64,

listening_to_windows: std.ArrayListUnmanaged(*phx.Window) = .empty,
save_set: std.ArrayListUnmanaged(SaveSetEntry) = .empty,

server: *phx.Server,

extension_versions: ExtensionVersions = .{
    .client_glx = .{ .major = 1, .minor = 0 },
    .server_glx = .{ .major = 1, .minor = 4 },
    .dri3 = .{ .major = 0, .minor = 0 },
    .present = .{ .major = 0, .minor = 0 },
    .sync = .{ .major = 0, .minor = 0 },
    .xfixes = .{ .major = 0, .minor = 0 },
    // The server ignores the client requested version
    //.xkb = .{ .major = 1, .minor = 0 },
    .render = .{ .major = 0, .minor = 0 },
    .randr = .{ .major = 0, .minor = 0 },
    .generic_event = .{ .major = 0, .minor = 0 },
    .mit_shm = .{ .major = 0, .minor = 0 },
},

xkb_initialized: bool = false,

last_error_value: u32 = 0,
poll_flags: u32,
input_deferred: bool = false,

pub fn init(
    socket: std.posix.socket_t,
    resource_id_base: u32,
    server: *phx.Server,
    poll_flags: u32,
    allocator: std.mem.Allocator,
) Self {
    return .{
        .allocator = allocator,
        .socket = socket,
        .state = .connecting,

        .read_buffer = .init(max_read_buffer_size),
        .write_buffer = .init(max_write_buffer_size),

        .read_buffer_fds = .init(max_fds_buffer_size),
        .write_buffer_fds = .init(max_fds_buffer_size),

        .resource_id_base = resource_id_base,
        .sequence_number = 1,
        .sequence_number_counter = 1,
        .resources = .init(allocator),
        .client_connected_timestamp_sec = phx.time.clock_get_monotonic_seconds(),

        .server = server,

        .poll_flags = poll_flags,
    };
}

pub fn deinit(self: *Self) void {
    self.server.remove_pointer_client(self);
    phx.Composite.remove_client(self.server, self);
    for (self.listening_to_windows.items) |window| {
        window.remove_all_event_listeners_for_client(self);
    }
    self.listening_to_windows.deinit(self.allocator);

    self.listening_to_windows = .empty;
    self.server.xfixes_remove_subscriptions_for_client(self);
    self.server.selection_owner_manager.clear_selections_by_client(self.server, self);

    if (!self.server.shutting_down.load(.acquire)) self.restore_save_set();
    self.save_set.deinit(self.allocator);

    // Window destruction also removes descendants from this and other maps.
    // Never keep a hash-map iterator or value pointer across that operation.
    while (self.resources.count() != 0) {
        var it = self.resources.iterator();
        const entry = it.next().?;
        var removed = self.resources.fetchRemove(entry.key_ptr.*).?;
        removed.value.deinit();
    }
    self.resources.deinit();

    phx.os.close(self.socket);

    self.read_buffer.deinit(self.allocator);
    self.write_buffer.deinit(self.allocator);

    for (self.read_buffer_fds.get_slices()) |read_fds| {
        for (read_fds) |read_fd| {
            if (read_fd > 0)
                phx.os.close(read_fd);
        }
    }

    for (self.write_buffer_fds.get_slices()) |reply_fds| {
        for (reply_fds) |*reply_fd| {
            reply_fd.deinit();
        }
    }

    self.read_buffer_fds.deinit(self.allocator);
    self.write_buffer_fds.deinit(self.allocator);
}

pub fn change_save_set(self: *Self, window: *phx.Window, insert: bool) !void {
    for (self.save_set.items, 0..) |entry, i| {
        if (entry.id != window.id) continue;
        if (insert) {
            self.save_set.items[i].generation = window.generation;
        } else {
            _ = self.save_set.swapRemove(i);
        }
        return;
    }
    if (insert) try self.save_set.append(self.allocator, .{ .id = window.id, .generation = window.generation });
}

fn restore_save_set(self: *Self) void {
    for (self.save_set.items) |entry| {
        const window = self.server.get_window(entry.id) orelse continue;
        if (window.generation != entry.generation) continue;
        const old_parent = window.parent orelse continue;
        var safe_parent = old_parent;
        // Escape the highest ancestor owned by the departing client, not
        // just the immediate frame (a foreign intermediate may also die).
        var ancestor: ?*phx.Window = old_parent;
        while (ancestor) |a| : (ancestor = a.parent) {
            if (self.is_owner_of_resource(a.id.to_id())) {
                if (a.parent) |p| safe_parent = p;
            }
        }
        if (safe_parent != old_parent) {
            // Preserve the outer position relative to the new parent's origin,
            // including the border of each intervening ancestor.
            var x: i64 = window.attributes.geometry.x;
            var y: i64 = window.attributes.geometry.y;
            var current = old_parent;
            while (current != safe_parent) {
                x += @as(i64, current.attributes.geometry.x) + current.attributes.border_width;
                y += @as(i64, current.attributes.geometry.y) + current.attributes.border_width;
                current = current.parent.?;
            }
            window.reparent(safe_parent, @intCast(std.math.clamp(x, std.math.minInt(i16), std.math.maxInt(i16))), @intCast(std.math.clamp(y, std.math.minInt(i16), std.math.maxInt(i16)))) catch |err| {
                std.log.err("Save-set reparent failed: {s}", .{@errorName(err)});
                continue;
            };
        }
        window.map(null) catch |err| std.log.err("Save-set map failed: {s}", .{@errorName(err)});
    }
}

// Resource ownership is determined by the client's allocated XID base.
pub fn is_owner_of_resource(self: *Self, resource_id: x11.ResourceId) bool {
    return (resource_id.to_int() & phx.ResourceIdBaseManager.resource_id_base_mask) == self.resource_id_base;
}

pub fn read_buffer_data_size(self: *Self) usize {
    return self.read_buffer.size;
}

/// Returns null if the size requested is larger than the read buffer
pub fn peek_read_buffer(self: *Self, comptime T: type) ?T {
    var data: T = undefined;
    const data_slice = self.read_buffer.read_to_slice(std.mem.bytesAsSlice(u8, std.mem.asBytes(&data)));
    return if (data_slice.len == @sizeOf(T)) data else null;
}

pub fn read_client_data_to_buffer(self: *Self) !void {
    // TODO: Write directly to read_buffer instead from socket
    var read_buffer: [4096]u8 = undefined;
    while (true) {
        var recv_result = phx.netutils.recvmsg(self.socket, &read_buffer) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };

        if (recv_result.data.len == 0) {
            recv_result.deinit();
            break;
        }

        errdefer recv_result.deinit();
        try self.read_buffer.append_slice(self.allocator, recv_result.data);
        errdefer _ = self.read_buffer.discard_write_end(recv_result.data.len);
        try self.read_buffer_fds.append_slice(self.allocator, recv_result.get_fds());
    }
}

pub fn flush_write_buffer(self: *Self) !void {
    var reply_fds_buf: [phx.netutils.max_fds]phx.message.ReplyFd = undefined;
    var fd_buf: [phx.netutils.max_fds]std.posix.fd_t = undefined;
    while (self.write_buffer.size > 0) {
        const bytes = self.write_buffer.get_slices()[0];
        const pending = self.write_buffer_fds.read_to_slice(&reply_fds_buf);
        var count: usize = 0;
        var limit = bytes.len;
        if (pending.len > 0) {
            std.debug.assert(pending[0].stream_offset >= self.write_stream_offset);
            const distance = pending[0].stream_offset - self.write_stream_offset;
            if (distance > 0) {
                limit = @intCast(@min(distance, bytes.len));
            } else {
                for (pending) |entry| {
                    if (entry.stream_offset != self.write_stream_offset) break;
                    fd_buf[count] = entry.fd;
                    count += 1;
                }
                // Attach descriptors to exactly the first byte of this reply.
                limit = 1;
            }
        }
        const written = phx.netutils.sendmsg(self.socket, bytes[0..limit], fd_buf[0..count]) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        if (written == 0) return;
        self.write_stream_offset += written;
        _ = self.write_buffer.discard(written);
        for (pending[0..count]) |entry| entry.deinit();
        _ = self.write_buffer_fds.discard(count);
    }
}

pub fn skip_read_bytes(self: *Self, num_bytes: usize) void {
    _ = self.read_buffer.discard(num_bytes);
}

pub fn get_read_fds(self: *Self, buffer: []std.posix.fd_t) []const std.posix.fd_t {
    return self.read_buffer_fds.read_to_slice(buffer);
}

pub fn discard_read_fds(self: *Self, num_fds: usize) void {
    _ = self.read_buffer_fds.discard(num_fds);
}

pub fn discard_and_close_read_fds(self: *Self, num_fds: usize) void {
    var fd_buf: [32]std.posix.fd_t = undefined;
    std.debug.assert(num_fds <= fd_buf.len);
    const fds_to_cleanup = self.read_buffer_fds.read_to_slice(&fd_buf);
    for (fds_to_cleanup) |fd| {
        if (fd > 0)
            phx.os.close(fd);
    }
    _ = self.read_buffer_fds.discard(fds_to_cleanup.len);
}

pub fn read_request(self: *Self, comptime T: type, allocator: std.mem.Allocator) !phx.message.Request(T) {
    const request_header = self.peek_read_buffer(phx.request.RequestHeader) orelse return error.RequestBadLength;
    const request_length = request_header.get_length_in_bytes();
    if (self.read_buffer_data_size() < request_length)
        return error.RequestDataNotAvailableYet;

    return self.read_request_of_size(T, request_length, allocator);
}

pub fn read_request_of_size(self: *Self, comptime T: type, request_length: usize, allocator: std.mem.Allocator) !phx.message.Request(T) {
    var reader = self.read_buffer.reader();
    // TODO: Consider other sizes? it needs a buffer for takeInt to work
    var limited_reader_buf: [64]u8 = undefined;
    var limited_reader = std.Io.Reader.limited(&reader.interface, .limited(request_length), &limited_reader_buf);
    defer _ = self.read_buffer.discard(request_length - limited_reader.remaining.toInt().?);

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const req_data = phx.request.read_request(T, &limited_reader, &arena) catch |err| switch (err) {
        error.EndOfStream => {
            std.log.err("read_request_of_size: reached EndOfStream when reading request of type {s}", .{@typeName(T)});
            return error.InvalidRequestLength;
        },
        else => return err,
    };
    if (limited_reader_has_data_left_to_read(&limited_reader)) {
        std.log.err("read_request_of_size: still has data left to read when reading request of type {s}\n", .{@typeName(T)});
        return error.InvalidRequestLength;
    }

    std.log.debug("{s} request: {f}", .{ @typeName(T), x11.stringify_fmt(req_data) });
    return phx.message.Request(T).init(&req_data, &arena);
}

fn limited_reader_has_data_left_to_read(limited_reader: *const std.Io.Reader.Limited) bool {
    const bytes_remaining = limited_reader.remaining.toInt() orelse return true;
    const still_in_buffer = limited_reader.interface.end - limited_reader.interface.seek;
    return bytes_remaining + still_in_buffer > 0;
}

/// Also flushes the write buffer
pub fn write_reply(self: *Self, reply_data: anytype) !void {
    return write_reply_with_fds(self, reply_data, &.{});
}

/// Also flushes the write buffer
pub fn write_reply_with_fds(self: *Self, reply_data: anytype, fds: []const phx.message.ReplyFd) !void {
    if (@typeInfo(@TypeOf(reply_data)) != .pointer)
        @compileError("Expected reply data to be a pointer");

    const num_bytes_written_before = self.write_buffer.size;
    errdefer _ = self.write_buffer.discard_write_end(self.write_buffer.size - num_bytes_written_before);
    var writer = self.write_buffer.writer(self.allocator);
    try phx.reply.write_reply(@TypeOf(reply_data.*), reply_data, &writer.interface);

    // The X11 protocol says that replies have to be at least 32-bytes
    const num_bytes_written_message = self.write_buffer.size - num_bytes_written_before;
    std.debug.assert(num_bytes_written_message >= 32);

    if (fds.len > phx.netutils.max_fds) return error.TooManyReplyFds;
    var positioned: [phx.netutils.max_fds]phx.message.ReplyFd = undefined;
    for (fds, 0..) |entry, i| {
        positioned[i] = entry;
        positioned[i].stream_offset = self.write_stream_offset + num_bytes_written_before;
    }
    try self.write_buffer_fds.append_slice(self.allocator, positioned[0..fds.len]);
    self.flush_write_buffer_ignore_error();
}

/// Also flushes the write buffer
pub fn write_error(self: *Self, request_context: *phx.RequestContext, error_type: phx.ErrorType, value: x11.Card32) !void {
    const err_reply = phx.Error{
        .code = error_type,
        .sequence_number = request_context.sequence_number,
        .value = value,
        .minor_opcode = if (request_context.header.major_opcode <= phx.opcode.core_opcode_max) 0 else request_context.header.minor_opcode,
        .major_opcode = request_context.header.major_opcode,
    };
    std.log.err("Replying with error: {f}", .{x11.stringify_fmt(err_reply)});
    try self.write_buffer.append_slice(self.allocator, std.mem.asBytes(&err_reply));
    self.flush_write_buffer_ignore_error();
}

/// Also flushes the write buffer
pub fn write_event(self: *Self, ev: *phx.event.Event) !void {
    ev.any.sequence_number = self.sequence_number;
    std.log.debug("Replying with event: {f}", .{ev});
    try self.write_buffer.append_slice(self.allocator, std.mem.asBytes(ev));
    self.flush_write_buffer_ignore_error();
}

/// Also flushes the write buffer
pub fn write_event_extension(self: *Self, ev: anytype) !void {
    if (@typeInfo(@TypeOf(ev)) != .pointer)
        @compileError("Expected event data to be a pointer");

    ev.sequence_number = self.sequence_number;
    //std.log.debug("Replying with event: {f}", .{x11.stringify_fmt(ev)});
    try self.write_reply(ev);
    self.flush_write_buffer_ignore_error();
}

// Only used with checked XCB replies from the same-endian host connection.
pub fn write_raw_reply_bytes(self: *Self, bytes: []u8, sequence: u16) !void {
    std.debug.assert(bytes.len >= 32 and bytes[0] == 1);
    std.debug.assert(bytes.len == 32 + @as(usize, std.mem.readInt(u32, bytes[4..8], x11.native_endian)) * 4);
    std.mem.writeInt(u16, bytes[2..4], sequence, x11.native_endian);
    try self.write_buffer.append_slice(self.allocator, bytes);
    self.flush_write_buffer_ignore_error();
}

pub fn write_raw_event_bytes(self: *Self, bytes: *const [32]u8) !void {
    var buf = bytes.*;
    std.mem.writeInt(u16, buf[2..4], self.sequence_number, x11.native_endian);
    try self.write_buffer.append_slice(self.allocator, &buf);
    self.flush_write_buffer_ignore_error();
}

pub fn write_event_static_size(self: *Self, ev: anytype) !void {
    if (@typeInfo(@TypeOf(ev)) != .pointer)
        @compileError("Expected event data to be a pointer");

    ev.sequence_number = self.sequence_number;
    std.log.debug("Replying with event: {f}", .{x11.stringify_fmt(ev)});
    try self.write_buffer.append_slice(self.allocator, std.mem.asBytes(ev));
    self.flush_write_buffer_ignore_error();
}

fn flush_write_buffer_ignore_error(self: *Self) void {
    self.flush_write_buffer() catch |err| {
        std.log.err("Failed to write data to client: {d}, error: {s}", .{ self.socket, @errorName(err) });
        // XXX: What should be done with the client here?
    };
}

pub fn next_sequence_number(self: *Self) u16 {
    self.sequence_number = self.sequence_number_counter;
    self.sequence_number_counter +%= 1;
    return self.sequence_number;
}

fn add_resource(self: *Self, resource_id: x11.ResourceId, resource: phx.Resource) !void {
    if (!self.is_owner_of_resource(resource_id)) {
        self.last_error_value = resource_id.to_int();
        return error.ResourceNotOwnedByClient;
    }

    const result = try self.resources.getOrPut(resource_id);
    if (result.found_existing) {
        self.last_error_value = resource_id.to_int();
        return error.ResourceAlreadyExists;
    }

    result.value_ptr.* = resource;
}

pub fn add_damage(self: *Self, damage: *phx.Damage.Damage) !void {
    return self.add_resource(@fromBackingInt(@backingInt(damage.id)), .{ .damage = damage });
}

pub fn add_region(self: *Self, region: phx.Xfixes.Region) !void {
    return self.add_resource(region.id.to_id(), .{ .region = region });
}

pub fn add_window(self: *Self, window: *phx.Window) !void {
    return self.add_resource(window.id.to_id(), .{ .window = window });
}

pub fn add_event_context(self: *Self, event_context: phx.EventContext) !void {
    return self.add_resource(event_context.id, .{ .event_context = event_context });
}

pub fn add_colormap(self: *Self, colormap: phx.Colormap) !void {
    return self.add_resource(colormap.id.to_id(), .{ .colormap = colormap });
}

pub fn add_pixmap(self: *Self, pixmap: *phx.Pixmap) !void {
    return self.add_resource(pixmap.id.to_id(), .{ .pixmap = pixmap });
}

pub fn add_fence(self: *Self, fence: *phx.Fence) !void {
    return self.add_resource(fence.id.to_id(), .{ .fence = fence });
}

pub fn add_glx_window(self: *Self, id: phx.Glx.DrawableId, alias: phx.GlxDrawable.WindowAlias) !void {
    return self.add_resource(id.to_id(), .{ .glx_window = alias });
}

pub fn add_glx_pixmap(self: *Self, id: phx.Glx.DrawableId, drawable: phx.GlxDrawable) !void {
    return self.add_resource(id.to_id(), .{ .glx_pixmap = drawable });
}

pub fn add_glx_context(self: *Self, glx_context: phx.GlxContext) !void {
    return self.add_resource(glx_context.id.to_id(), .{ .glx_context = glx_context });
}

pub fn add_shm_segment(self: *Self, shm_segment: phx.ShmSegment) !void {
    return self.add_resource(shm_segment.id.to_id(), .{ .shm_segment = shm_segment });
}

pub fn add_counter(self: *Self, counter: phx.Counter) !void {
    return self.add_resource(counter.id.to_id(), .{ .counter = counter });
}

pub fn add_picture(self: *Self, picture: phx.Picture) !void {
    return self.add_resource(picture.id.to_id(), .{ .picture = picture });
}

pub fn add_cursor(self: *Self, cursor: phx.Cursor) !void {
    return self.add_resource(cursor.id.to_id(), .{ .cursor = cursor });
}

pub fn add_graphics_context(self: *Self, gc: phx.GraphicsContext) !void {
    return self.add_resource(gc.id.to_id(), .{ .graphics_context = gc });
}

pub fn add_glyph_set(self: *Self, glyph_set: phx.GlyphSet) !void {
    return self.add_resource(glyph_set.id.to_id(), .{ .glyph_set = glyph_set });
}

pub fn remove_resource(self: *Self, id: x11.ResourceId) void {
    _ = self.resources.remove(id);
}

pub fn get_resource(self: *Self, id: x11.ResourceId) ?*phx.Resource {
    return self.resources.getPtr(id);
}

pub fn register_as_window_listener(self: *Self, window: *phx.Window) !void {
    for (self.listening_to_windows.items) |listen_window| {
        if (listen_window == window)
            return;
    }
    try self.listening_to_windows.append(self.allocator, window);
}

pub fn unregister_as_window_event_listener(self: *Self, window: *const phx.Window) void {
    for (self.listening_to_windows.items, 0..) |listen_window, i| {
        if (listen_window == window) {
            _ = self.listening_to_windows.swapRemove(i);
            return;
        }
    }
}

pub fn get_credentials(self: *Self) ?Credentials {
    var peercred: phx.c.ucred = undefined;
    comptime std.debug.assert(builtin.os.tag == .linux);
    phx.os.getsockopt(self.socket, std.posix.SOL.SOCKET, std.posix.SO.PEERCRED, std.mem.asBytes(&peercred)) catch {
        return null;
    };
    return .{
        .process_id = peercred.pid,
        .user_id = peercred.uid,
        .group_id = peercred.gid,
    };
}

const max_read_buffer_size: usize = 1 * 1024 * 1024; // 1mb. If the server doesn't dont manage to read the data fast enough then the client is forcefully disconnected
const max_write_buffer_size: usize = 50 * 1024 * 1024; // 50mb. Clients that dont consume data fast enough are forcefully disconnected
const max_fds_buffer_size: usize = 16384;

const ReadDataBuffer = Fifo(u8);
const WriteDataBuffer = Fifo(u8);

const RequestFdsBuffer = Fifo(std.posix.fd_t);
const ReplyFdsBuffer = Fifo(phx.message.ReplyFd);

const State = enum {
    connecting,
    connected,
};

const ExtensionVersions = struct {
    client_glx: phx.Version,
    server_glx: phx.Version,
    dri3: phx.Version,
    present: phx.Version,
    sync: phx.Version,
    xfixes: phx.Version,
    //xkb: phx.Version,
    render: phx.Version,
    randr: phx.Version,
    generic_event: phx.Version,
    mit_shm: phx.Version,
};

pub const Credentials = struct {
    process_id: std.posix.pid_t,
    user_id: std.posix.uid_t,
    group_id: std.posix.gid_t,
};
