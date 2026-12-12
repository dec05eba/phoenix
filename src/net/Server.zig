const std = @import("std");
const builtin = @import("builtin");
const phx = @import("../phoenix.zig");
const x11 = phx.x11;

const Self = @This();

pub const vendor = "Phoenix";

pub const screen_true_color_visual_id: x11.VisualId = @fromBackingInt(0x21);
const screen_true_color_visual = phx.Visual.create_true_color(screen_true_color_visual_id);
pub const screen_argb_visual_id: x11.VisualId = @fromBackingInt(0x22);
const screen_argb_visual = phx.Visual.create_true_color(screen_argb_visual_id);

pub const screen_true_color_colormap_id: x11.ColormapId = @fromBackingInt(0x20);
const screen_true_color_colormap = phx.Colormap{
    .id = screen_true_color_colormap_id,
    .visual = &screen_true_color_visual,
};

pub const servertime_counter_id: phx.Sync.CounterId = @fromBackingInt(0x30);

const unix_domain_socket_path = "/tmp/.X11-unix/X4";

screen: x11.ScreenId = @fromBackingInt(0),

allocator: std.mem.Allocator,
io: std.Io,
root_client: *phx.Client,
root_window: *phx.Window,
listen_socket: std.posix.socket_t,
private_listener: bool,
epoll_fd: std.posix.fd_t,
epoll_events: [32]std.os.linux.epoll_event = undefined,
signal_fd: std.posix.fd_t,
event_fd: std.posix.fd_t,
messages: std.ArrayListUnmanaged(Message) = .empty,
messages_back: std.ArrayListUnmanaged(Message) = .empty,
messages_mutex: std.Io.Mutex = .init,
resource_id_base_manager: phx.ResourceIdBaseManager,
atom_manager: phx.AtomManager,
client_manager: phx.ClientManager,
selection_owner_manager: phx.SelectionOwnerManager,
display: phx.Display,
input: phx.Input,
input_focus: phx.InputFocus = .{
    .focus = .{ .none = {} },
    .revert_to = .none,
    .last_focus_change_time = @fromBackingInt(1),
},
keyboard_grabbed: bool = false,
pointer_grab: ?PointerGrab = null,
last_pointer_grab_time: x11.Timestamp = .current_time,
passive_pointer_grabs: std.ArrayListUnmanaged(PassivePointerGrab) = .empty,
pointer_pending: std.ArrayListUnmanaged(PointerEvent) = .empty,

server_grab_owner: ?*phx.Client = null,
deferred_client_input: bool = false,

installed_colormaps: std.ArrayListUnmanaged(phx.Colormap) = .empty,
started_time_seconds: f64,

screen_resources: phx.ScreenResources,

cursor_x: i32,
cursor_y: i32,
current_cursor_window: ?*phx.Window = null,

running: bool = false,
shutting_down: std.atomic.Value(bool) = .init(false),

// TODO: Initialize with the current state right when the server starts because the user might hold down a button when the server starts
// and in the case on nested x11 capslock/numlock might be enabled on start.
current_key_but_mask: phx.event.KeyButMask = .{},
keys_pressed: KeysPressed = .{},

all_shm_segments: std.ArrayListUnmanaged(phx.ShmSegment) = .empty,

experimental_extensions: bool = false,
next_window_generation: u64 = 1,
composite_overlay: ?*phx.Window = null,
composite_overlay_clients: std.ArrayListUnmanaged(*phx.Client) = .empty,
composite_redirects: std.ArrayListUnmanaged(phx.Composite.Subscription) = .empty,
damage_objects: std.ArrayListUnmanaged(*phx.Damage.Damage) = .empty,

xfixes_selection_subscriptions: std.ArrayListUnmanaged(XFixesSelectionSubscription) = .empty,

pub const XFixesSelectionSubscription = struct {
    client: *phx.Client,
    window: *phx.Window,
    selection: x11.AtomId,
    mask: phx.Xfixes.SelectionEventMask,
};

/// The server will catch sigint and close down (if |run| has been executed)
pub fn create(allocator: std.mem.Allocator, io: std.Io, private_listener: bool) !*Self {
    var self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    const started_time_seconds = phx.time.clock_get_monotonic_seconds();

    // The Compiz supervisor passes a pre-bound nonblocking socket as stdin.
    // Never unlink another server's socket to acquire a display number.
    const listen_socket = if (private_listener) @as(std.posix.socket_t, 0) else try phx.os.listen_unix_socket(unix_domain_socket_path);
    errdefer if (!private_listener) phx.os.unlink(unix_domain_socket_path) catch {};
    var listen_socket_owned = true;
    errdefer if (listen_socket_owned) phx.os.close(listen_socket);

    var atom_manager = try phx.AtomManager.init(allocator);
    errdefer atom_manager.deinit();

    var client_manager = phx.ClientManager.init(allocator);
    errdefer client_manager.deinit();

    var selection_owner_manager = phx.SelectionOwnerManager.init(allocator);
    errdefer selection_owner_manager.deinit();

    const epoll_fd = try phx.os.epoll_create1(0);
    errdefer phx.os.close(epoll_fd);

    const signal_fd = try create_sigint_signal_fd();
    errdefer phx.os.close(signal_fd);

    const event_fd = try phx.os.eventfd(0, std.os.linux.EFD.CLOEXEC);
    errdefer phx.os.close(event_fd);

    try epoll_add_input(epoll_fd, signal_fd);
    errdefer phx.os.epoll_ctl(epoll_fd, std.os.linux.EPOLL.CTL_DEL, signal_fd, null) catch {};

    try epoll_add_input(epoll_fd, event_fd);
    errdefer phx.os.epoll_ctl(epoll_fd, std.os.linux.EPOLL.CTL_DEL, event_fd, null) catch {};

    // TODO: Choose backend from argv but give an error if phoenix is built without that backend
    var display = try phx.Display.create_x11(self, allocator, io);
    errdefer display.destroy();

    comptime {
        // TODO: Implement input on other operating systems
        std.debug.assert(builtin.os.tag == .linux or builtin.os.tag == .freebsd);
    }
    var input = phx.Input.create_linux();
    errdefer input.deinit();

    input.load_keyboard_mapping();

    var installed_colormaps = std.ArrayListUnmanaged(phx.Colormap).empty;
    errdefer installed_colormaps.deinit(allocator);

    try installed_colormaps.append(allocator, screen_true_color_colormap);

    var screen_resources = try display.get_screen_resources(@fromBackingInt(1), allocator);
    errdefer screen_resources.deinit();

    self.* = .{
        .allocator = allocator,
        .io = io,
        .root_client = undefined,
        .root_window = undefined,
        .listen_socket = listen_socket,
        .private_listener = private_listener,
        .epoll_fd = epoll_fd,
        .signal_fd = signal_fd,
        .event_fd = event_fd,
        .resource_id_base_manager = .{},
        .atom_manager = atom_manager,
        .client_manager = client_manager,
        .selection_owner_manager = selection_owner_manager,
        .display = display,
        .input = input,
        .installed_colormaps = installed_colormaps,
        .started_time_seconds = started_time_seconds,
        .screen_resources = screen_resources,
        .cursor_x = 0,
        .cursor_y = 0,
    };

    listen_socket_owned = false;
    self.root_client = self.add_client(listen_socket) catch |err| {
        std.log.err("Failed to add server client: {d}, error: {s}", .{ listen_socket, @errorName(err) });
        return error.FailedToSetupRootClient;
    };

    try self.root_client.add_colormap(screen_true_color_colormap);
    self.root_window = try self.create_root_window();

    try self.root_client.add_counter(.{
        .id = servertime_counter_id,
        .value = 0,
        .resolution = phx.time.get_resolution(),
        .type = .system,
    });

    return self;
}

pub fn destroy(self: *Self) void {
    self.shutting_down.store(true, .release);
    self.cleanup_messages_resources();
    if (self.composite_overlay) |overlay| {
        overlay.remove_from_owner_recursive();
        overlay.destroy();
    }
    self.composite_overlay_clients.deinit(self.allocator);
    self.client_manager.deinit();
    self.passive_pointer_grabs.deinit(self.allocator);
    self.pointer_pending.deinit(self.allocator);
    self.damage_objects.deinit(self.allocator);
    self.composite_redirects.deinit(self.allocator);
    self.atom_manager.deinit();
    self.selection_owner_manager.deinit();
    self.installed_colormaps.deinit(self.allocator);
    self.screen_resources.deinit();
    self.display.destroy();
    self.input.deinit();
    self.messages.deinit(self.allocator);
    self.messages_back.deinit(self.allocator);
    self.all_shm_segments.deinit(self.allocator);
    self.xfixes_selection_subscriptions.deinit(self.allocator);
    phx.os.close(self.epoll_fd);
    phx.os.close(self.signal_fd);
    phx.os.close(self.event_fd);
    if (!self.private_listener) phx.os.unlink(unix_domain_socket_path) catch {};
    self.allocator.destroy(self);
}

fn epoll_add_input(epoll_fd: std.posix.fd_t, fd: std.posix.fd_t) !void {
    var epoll_event = std.os.linux.epoll_event{
        .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.ET,
        .data = .{ .fd = fd },
    };
    try phx.os.epoll_ctl(epoll_fd, std.os.linux.EPOLL.CTL_ADD, fd, &epoll_event);
}

fn create_sigint_signal_fd() !std.posix.fd_t {
    var signal_mask = std.mem.zeroes(std.os.linux.sigset_t);
    std.os.linux.sigaddset(&signal_mask, std.posix.SIG.INT);
    std.os.linux.sigaddset(&signal_mask, std.posix.SIG.TERM);
    _ = std.os.linux.sigprocmask(std.posix.SIG.BLOCK, &signal_mask, null);

    const signal_fd = std.os.linux.signalfd(-1, &signal_mask, 0);
    if (std.os.linux.errno(signal_fd) != .SUCCESS)
        return error.FailedToCreateSignalFd;

    return @intCast(signal_fd);
}

/// Following the X11 protocol standard
pub fn get_timestamp_milliseconds(self: *Self) x11.Timestamp {
    const now = phx.time.clock_get_monotonic_seconds();
    const elapsed_time_milliseconds: u64 = @intFromFloat((now - self.started_time_seconds) * 1000.0);
    var timestamp_milliseconds: u32 = @intCast(elapsed_time_milliseconds & 0xFFFFFFFF);
    // TODO: Find a better solution. 0 defines the special value CurrentTime and the protocol says that the server
    // timestamp should never be that value
    if (timestamp_milliseconds == 0)
        timestamp_milliseconds = 1;
    return @fromBackingInt(timestamp_milliseconds);
}

pub fn get_timestamp_milliseconds_i64(self: *Self) i64 {
    const now = phx.time.clock_get_monotonic_seconds();
    const elapsed_time_milliseconds: i64 = @intFromFloat((now - self.started_time_seconds) * 1000.0);
    return elapsed_time_milliseconds;
}

fn create_root_window(self: *Self) !*phx.Window {
    const screen_info = self.screen_resources.create_screen_info();
    const root_window_id: x11.WindowId = @fromBackingInt(0x3b2 | self.root_client.resource_id_base);
    const window_attributes = phx.Window.Attributes{
        .depth = 24,
        .geometry = .{
            .x = 0,
            .y = 0,
            .width = screen_info.width,
            .height = screen_info.height,
        },
        .class = .input_output,
        .visual = &screen_true_color_visual,
        .bit_gravity = .forget,
        .win_gravity = .north_west,
        .backing_store = .never,
        .backing_planes = 0xFFFFFFFF,
        .backing_pixel = 0,
        .colormap = screen_true_color_colormap,
        .cursor = null, // TODO: Add a cursor
        .mapped = true,
        .background_pixmap = null,
        .background_pixel = 0,
        .border_pixmap = null,
        .border_pixel = 0,
        .do_not_propagate_mask = @bitCast(@as(u16, 0)), // TODO:
        .save_under = false,
        .override_redirect = false,
    };

    var root_window = try phx.Window.create(null, root_window_id, &window_attributes, self, self.allocator);
    errdefer root_window.destroy();

    try self.root_client.add_window(root_window);
    errdefer self.root_client.remove_resource(root_window.id.to_id());

    try root_window.replace_property(u8, .{ .id = .RESOURCE_MANAGER }, .{ .id = .STRING }, "*background:\t#222222");

    return root_window;
}

pub fn run(self: *Self) !void {
    if (!self.private_listener) std.log.defaultLog(.info, .default, "Phoenix is now running at {s}. You can connect to it by setting the DISPLAY environment variable to :4, for example \"DISPLAY=:4 glxgears\"", .{unix_domain_socket_path});

    self.running = true;

    const cursor_pos = self.display.get_cursor_position();
    self.cursor_x = cursor_pos[0];
    self.cursor_y = cursor_pos[1];

    while (self.running) {
        const num_events = phx.os.epoll_wait(self.epoll_fd, &self.epoll_events, -1);
        for (0..num_events) |event_index| {
            const epoll_event = &self.epoll_events[event_index];

            if (epoll_event.data.fd == self.event_fd) {
                if (epoll_event.events & std.os.linux.EPOLL.IN != 0) {
                    var buf: [@sizeOf(u64)]u8 = undefined;
                    _ = phx.os.read(self.event_fd, &buf) catch unreachable;

                    self.handle_messages();
                }
            } else if (epoll_event.data.fd == self.signal_fd) {
                if (epoll_event.events & std.os.linux.EPOLL.IN != 0) {
                    std.log.info("Received shutdown signal, stopping " ++ vendor, .{});
                    self.running = false;
                }
            } else if (epoll_event.data.fd == self.listen_socket) {
                phx.os.accept_pending_connections(self.listen_socket, self, on_client_accepted) catch |err| {
                    std.log.err("Connection from client failed, error: {s}", .{@errorName(err)});
                };
            } else if (epoll_event.events & std.os.linux.EPOLL.IN != 0) {
                const client = self.client_manager.get_client_by_fd(epoll_event.data.fd) orelse {
                    std.log.err("Got input data from an unknown client: {d}", .{epoll_event.data.fd});
                    continue;
                };

                if (!self.service_client_input(client))
                    continue;
            }
            // A deferred read must not prevent queued replies from draining.
            if (epoll_event.events & std.os.linux.EPOLL.OUT != 0 and
                epoll_event.data.fd != self.listen_socket and
                epoll_event.data.fd != self.signal_fd and
                epoll_event.data.fd != self.event_fd)
            {
                var client = self.client_manager.get_client_by_fd(epoll_event.data.fd) orelse {
                    std.log.err("Output data is ready for an unknown client: {d}", .{epoll_event.data.fd});
                    continue;
                };

                client.flush_write_buffer() catch |err| {
                    std.log.err("Failed to write data to client: {d}, disconnecting client. Error: {s}", .{ client.socket, @errorName(err) });
                    _ = remove_client(self, client.socket);
                    continue;
                };
            }

            if (epoll_event.events & (std.os.linux.EPOLL.RDHUP | std.os.linux.EPOLL.HUP) != 0) {
                if (epoll_event.data.fd == self.signal_fd or epoll_event.data.fd == self.event_fd) {
                    // What? how is this possible?
                } else if (epoll_event.data.fd == self.listen_socket) {
                    std.log.err("Server socket failed (HUP), closing " ++ vendor, .{});
                    self.running = false;
                    break;
                } else {
                    std.log.info("Client disconnected: {d}", .{epoll_event.data.fd});
                    _ = remove_client(self, epoll_event.data.fd);
                    continue;
                }
            }

            if (!self.display.is_running()) {
                std.log.info("Server: display closed, shutting down the server...", .{});
                self.running = false;
                break;
            }
        }
        if (self.running) self.resume_deferred_input();
    }
}

pub fn grab_server(self: *Self, client: *phx.Client) void {
    // X11 server grabs are not recursive. A second GrabServer by the
    // owner has no effect; a single UngrabServer releases the grab.
    if (self.server_grab_owner == null) self.server_grab_owner = client;
}

pub fn ungrab_server(self: *Self, client: *phx.Client) void {
    if (self.server_grab_owner == client) self.server_grab_owner = null;
}

fn service_client_input(self: *Self, client: *phx.Client) bool {
    if (self.server_grab_owner) |owner| {
        if (owner != client) {
            // Do not drain the peer socket while grabbed: kernel backpressure
            // avoids overflowing the bounded client request buffer. EPOLLET
            // requires an explicit retry when the grab is released.
            client.input_deferred = true;
            self.deferred_client_input = true;
            return true;
        }
    }
    client.input_deferred = false;
    client.read_client_data_to_buffer() catch |err| {
        std.log.err("Failed to add data to client buffer, disconnecting client. Error: {s}", .{@errorName(err)});
        _ = remove_client(self, client.socket);
        return false;
    };
    return process_all_client_requests(self, client);
}

fn resume_deferred_input(self: *Self) void {
    if (!self.deferred_client_input or self.server_grab_owner != null) return;
    self.deferred_client_input = false;
    for (0..self.client_manager.clients.len) |i| {
        const client = self.client_manager.clients[i] orelse continue;
        if (!client.input_deferred) continue;
        // A resumed client can acquire a new grab. Leave all other deferred
        // requests pending until that client releases it or disconnects.
        if (self.server_grab_owner != null) {
            self.deferred_client_input = true;
            return;
        }
        _ = self.service_client_input(client);
    }
}

fn on_client_accepted(self: *Self, client_socket: std.posix.socket_t) void {
    std.log.info("Client connected: {d}, waiting for client connection setup", .{client_socket});

    _ = self.add_client(client_socket) catch |err| {
        std.log.err("Failed to add client: {d}, disconnecting client. Error: {s}", .{ client_socket, @errorName(err) });
    };
}

/// Takes ownership of |socket|, it's closed on failure
fn add_client(self: *Self, socket: std.posix.socket_t) !*phx.Client {
    var socket_owned = true;
    errdefer if (socket_owned) phx.os.close(socket);

    try phx.os.set_non_blocking(socket);

    const resource_id_base = self.resource_id_base_manager.get_next_free() orelse {
        std.log.warn("All resources id bases are exhausted, no more clients can be accepted", .{});
        return error.ResourceIdBasesExhaused;
    };
    errdefer self.resource_id_base_manager.free(resource_id_base);

    var new_client_epoll_event = std.os.linux.epoll_event{
        .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.OUT | std.os.linux.EPOLL.RDHUP | std.os.linux.EPOLL.ET,
        .data = .{ .fd = socket },
    };
    try phx.os.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_ADD, socket, &new_client_epoll_event);
    errdefer phx.os.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, socket, null) catch {};

    var client = phx.Client.init(socket, resource_id_base, self, new_client_epoll_event.events, self.allocator);
    socket_owned = false;
    errdefer client.deinit();

    return self.client_manager.add_client(client);
}

fn remove_client(self: *Self, client_fd: std.posix.socket_t) bool {
    phx.os.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_DEL, client_fd, null) catch |err| {
        std.log.err("Epoll del failed for client: {d}. Error: {s}", .{ client_fd, @errorName(err) });
    };

    if (self.client_manager.get_client_by_fd(client_fd)) |client| {
        self.ungrab_server(client);
        self.resource_id_base_manager.free(client.resource_id_base);
        _ = self.client_manager.remove_client(client_fd);
        return true;
    }

    return false;
}

pub fn set_client_muted(self: *Self, client: *phx.Client, muted: bool, read_write: struct { read: bool, write: bool }) void {
    var epoll_event = std.os.linux.epoll_event{
        .events = client.poll_flags,
        .data = .{ .fd = client.socket },
    };

    if (muted) {
        if (read_write.read)
            epoll_event.events &= ~std.os.linux.EPOLL.IN;

        if (read_write.write)
            epoll_event.events &= ~std.os.linux.EPOLL.OUT;
    } else {
        if (read_write.read)
            epoll_event.events |= std.os.linux.EPOLL.IN;

        if (read_write.write)
            epoll_event.events |= std.os.linux.EPOLL.OUT;
    }

    try phx.os.epoll_ctl(self.epoll_fd, std.os.linux.EPOLL.CTL_MOD, client.socket, &epoll_event);
    client.poll_flags = epoll_event.events;
}

fn process_all_client_requests(self: *Self, client: *phx.Client) bool {
    while (true) {
        switch (client.state) {
            .connecting => {
                const one_request_handled = phx.ConnectionSetup.handle_connection_setup_request(self, client, self.root_window, self.allocator) catch |err| {
                    std.log.err("Client connection setup failed: {d}, disconnecting client. Error: {s}", .{ client.socket, @errorName(err) });
                    _ = remove_client(self, client.socket);
                    return false;
                };

                if (one_request_handled) {
                    client.state = .connected;
                } else {
                    return true;
                }
            },
            .connected => {
                const one_request_handled = handle_client_request(self, client) catch |err| {
                    std.log.err("Client request handling failed: {d}, disconnecting client. Error: {s}", .{ client.socket, @errorName(err) });
                    _ = remove_client(self, client.socket);
                    return false;
                };

                if (!one_request_handled)
                    return true;
            },
        }
    }
}

/// Returns true if there was enough data from the client to handle the request
fn handle_client_request(self: *Self, client: *phx.Client) !bool {
    // TODO: Byteswap
    const request_header = client.peek_read_buffer(phx.request.RequestHeader) orelse return false;
    const request_length = request_header.get_length_in_bytes();
    std.log.info("Got client data. Opcode: {d}:{d}, length: {d}, num bytes available to read: {d}", .{ request_header.major_opcode, request_header.minor_opcode, request_length, client.read_buffer_data_size() });
    if (client.read_buffer_data_size() < request_length)
        return false;

    var request_context = phx.RequestContext{
        .allocator = self.allocator,
        .client = client,
        .server = self,
        .header = &request_header,
        .sequence_number = client.next_sequence_number(),
    };

    client.last_error_value = 0;

    const bytes_available_to_read_before = client.read_buffer_data_size();

    if (request_header.major_opcode >= 1 and request_header.major_opcode <= phx.opcode.core_opcode_max) {
        phx.core.handle_request(&request_context) catch |err| switch (err) {
            error.PropertyTypeMismatch => try request_context.client.write_error(&request_context, .match, 0),
            error.OutOfMemory, error.WriteFailed, error.ReadFailed, error.TooManyReplyFds => try request_context.client.write_error(&request_context, .alloc, 0),
            error.EndOfStream,
            error.RequestBadLength,
            error.RequestDataNotAvailableYet,
            error.InvalidRequestLength,
            => try request_context.client.write_error(&request_context, .length, 0),
            error.InvalidEnumTag => try request_context.client.write_error(&request_context, .value, 0), // TODO: Return the correct value
            error.ResourceNotOwnedByClient => try request_context.client.write_error(&request_context, .id_choice, client.last_error_value),
            error.ResourceAlreadyExists => try request_context.client.write_error(&request_context, .id_choice, client.last_error_value),
        };
    } else if (request_header.major_opcode >= phx.opcode.extension_opcode_min and request_header.major_opcode <= phx.opcode.extension_opcode_max) {
        phx.extension.handle_request(&request_context) catch |err| switch (err) {
            error.OutOfMemory => try request_context.client.write_error(&request_context, .alloc, 0),
            error.EndOfStream,
            error.RequestBadLength,
            error.RequestDataNotAvailableYet,
            error.InvalidRequestLength,
            => try request_context.client.write_error(&request_context, .length, 0),
            error.InvalidEnumTag => try request_context.client.write_error(&request_context, .value, 0), // TODO: Return the correct value
            error.ResourceNotOwnedByClient => try request_context.client.write_error(&request_context, .id_choice, client.last_error_value),
            error.ResourceAlreadyExists => try request_context.client.write_error(&request_context, .id_choice, client.last_error_value),
            else => {
                std.log.err("TODO: phx.extension.handle_request: Handle error better: {s}", .{@errorName(err)});
                try request_context.client.write_error(&request_context, .alloc, 0);
            },
        };
    } else {
        std.log.err(
            "Received invalid request from client (major opcode {d}). Sequence number: {d}, header: {f}",
            .{ request_header.major_opcode, request_context.sequence_number, x11.stringify_fmt(request_header) },
        );
        try request_context.client.write_error(&request_context, .request, 0);
    }

    const bytes_available_to_read_after = client.read_buffer_data_size();
    std.debug.assert(bytes_available_to_read_after <= bytes_available_to_read_before);
    // TODO: If this isn't equal to request_header_length then return Length error. For now we skip those bytes
    const bytes_read = bytes_available_to_read_before - bytes_available_to_read_after;
    if (bytes_read > request_length) {
        // TODO: Output error to client
        std.log.err("Handler read more bytes than request header! expected to read {d} bytes, actually read {d} bytes", .{ request_length, bytes_read });
    } else if (bytes_read < request_length) {
        // TODO: Output error to client, once all requests have a handler
        std.log.info("Handler read {d} bytes which is less than request header length {d}, skipping the extra bytes", .{ bytes_read, request_length });
        client.skip_read_bytes(request_length - bytes_read);
    }

    //try client.flush_write_buffer();
    return true;
}

pub fn get_resource_owner(self: *Self, resource_id: x11.ResourceId) ?*phx.Client {
    return self.client_manager.get_resource_owner(resource_id);
}

pub fn remove_resource(self: *Self, resource_id: x11.ResourceId) void {
    self.client_manager.remove_resource(resource_id);
}

// TODO: Consistent names for resource get
pub fn get_visual_by_id(self: *Self, visual_id: x11.VisualId) ?*const phx.Visual {
    if (self.experimental_extensions and visual_id == screen_argb_visual.id) return &screen_argb_visual;
    if (visual_id == screen_true_color_visual.id) {
        return &screen_true_color_visual;
    } else {
        return null;
    }
}

pub fn get_region(self: *Self, region_id: phx.Xfixes.RegionId) ?*phx.Xfixes.Region {
    return self.client_manager.get_resource_of_type(region_id.to_id(), .region);
}

pub fn get_window(self: *Self, window_id: x11.WindowId) ?*phx.Window {
    if (self.composite_overlay) |overlay| if (overlay.id == window_id) return overlay;
    return if (self.client_manager.get_resource_of_type(window_id.to_id(), .window)) |window| window.* else null;
}

pub fn get_pixmap(self: *Self, pixmap_id: x11.PixmapId) ?*phx.Pixmap {
    return if (self.client_manager.get_resource_of_type(pixmap_id.to_id(), .pixmap)) |pixmap| pixmap.* else null;
}

pub fn get_drawable(self: *Self, drawable_id: x11.DrawableId) ?phx.Drawable {
    if (self.composite_overlay) |overlay| if (@backingInt(overlay.id) == @backingInt(drawable_id)) return phx.Drawable.init_window(overlay);
    const resource = self.client_manager.get_resource(drawable_id.to_id()) orelse return null;
    return switch (resource.*) {
        .window => |window| phx.Drawable.init_window(window),
        .pixmap => |pixmap| phx.Drawable.init_pixmap(pixmap),
        else => null,
    };
}

pub fn get_glx_drawable(self: *Self, drawable_id: phx.Glx.DrawableId) ?phx.GlxDrawable {
    if (self.composite_overlay) |overlay| if (@backingInt(overlay.id) == @backingInt(drawable_id)) return phx.GlxDrawable.init_window(overlay);
    const resource = self.client_manager.get_resource(drawable_id.to_id()) orelse return null;
    return switch (resource.*) {
        .window => |window| phx.GlxDrawable.init_window(window),
        .glx_pixmap => |drawable| drawable,
        .glx_window => |alias| alias.resolve(self),
        else => null,
    };
}

pub fn get_fence(self: *Self, fence_id: phx.Sync.FenceId) ?*phx.Fence {
    return if (self.client_manager.get_resource_of_type(fence_id.to_id(), .fence)) |slot| slot.* else null;
}

pub fn get_colormap(self: *Self, colormap_id: x11.ColormapId) ?*phx.Colormap {
    return self.client_manager.get_resource_of_type(colormap_id.to_id(), .colormap);
}

pub fn get_glx_context(self: *Self, glx_context_id: phx.Glx.ContextId) ?*phx.GlxContext {
    return self.client_manager.get_resource_of_type(glx_context_id.to_id(), .glx_context);
}

pub fn get_shm_segment(self: *Self, shm_seg_id: phx.MitShm.SegId) ?*phx.ShmSegment {
    return self.client_manager.get_resource_of_type(shm_seg_id.to_id(), .shm_segment);
}

pub fn get_counter(self: *Self, counter_id: phx.Sync.CounterId) ?*phx.Counter {
    return self.client_manager.get_resource_of_type(counter_id.to_id(), .counter);
}

pub fn get_picture(self: *Self, picture_id: phx.Render.PictureId) ?*phx.Picture {
    return self.client_manager.get_resource_of_type(picture_id.to_id(), .picture);
}

pub fn get_cursor(self: *Self, cursor_id: x11.CursorId) ?*phx.Cursor {
    return self.client_manager.get_resource_of_type(cursor_id.to_id(), .cursor);
}

pub fn get_graphics_context(self: *Self, gc_id: x11.GContextId) ?*phx.GraphicsContext {
    return self.client_manager.get_resource_of_type(gc_id.to_id(), .graphics_context);
}

pub fn get_glyph_set(self: *Self, glyph_set_id: phx.Render.GlyphSetId) ?*phx.GlyphSet {
    return self.client_manager.get_resource_of_type(glyph_set_id.to_id(), .glyph_set);
}

pub fn xfixes_select_selection_input(
    self: *Self,
    client: *phx.Client,
    window: *phx.Window,
    selection: x11.AtomId,
    mask: phx.Xfixes.SelectionEventMask,
) !void {
    for (self.xfixes_selection_subscriptions.items, 0..) |*sub, i| {
        if (sub.client == client and sub.window == window and sub.selection == selection) {
            if (mask.to_int() == 0) {
                _ = self.xfixes_selection_subscriptions.swapRemove(i);
            } else {
                sub.mask = mask;
            }
            return;
        }
    }

    if (mask.to_int() == 0) return;

    try self.xfixes_selection_subscriptions.append(self.allocator, .{
        .client = client,
        .window = window,
        .selection = selection,
        .mask = mask,
    });
}

pub fn xfixes_remove_subscriptions_for_client(self: *Self, client: *const phx.Client) void {
    var i: usize = 0;
    while (i < self.xfixes_selection_subscriptions.items.len) {
        if (self.xfixes_selection_subscriptions.items[i].client == client) {
            _ = self.xfixes_selection_subscriptions.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

pub fn xfixes_remove_subscriptions_for_window(self: *Self, window: *const phx.Window) void {
    var i: usize = 0;
    while (i < self.xfixes_selection_subscriptions.items.len) {
        if (self.xfixes_selection_subscriptions.items[i].window == window) {
            _ = self.xfixes_selection_subscriptions.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

pub fn xfixes_notify_selection(
    self: *Self,
    subtype: phx.event.XFixesSelectionEventSubtype,
    selection: x11.AtomId,
    owner: x11.WindowId,
    timestamp: x11.Timestamp,
    selection_timestamp: x11.Timestamp,
) void {
    for (self.xfixes_selection_subscriptions.items) |*sub| {
        if (sub.selection != selection) continue;
        const enabled = switch (subtype) {
            .set_selection_owner => sub.mask.set_selection_owner,
            .selection_window_destroy => sub.mask.selection_window_destroy,
            .selection_client_close => sub.mask.selection_client_close,
        };
        if (!enabled) continue;

        var ev = phx.event.XFixesSelectionNotifyEvent{
            .subtype = subtype,
            .window = sub.window.id,
            .owner = owner,
            .selection = selection,
            .timestamp = timestamp,
            .selection_timestamp = selection_timestamp,
        };
        sub.client.write_event_static_size(&ev) catch |err| {
            std.log.err("xfixes_notify_selection: failed to write event to client: {s}", .{@errorName(err)});
        };
    }
}

fn swap_message_lists(self: *Self) void {
    const tmp = self.messages;
    self.messages = self.messages_back;
    self.messages_back = tmp;
}

fn handle_messages(self: *Self) void {
    self.messages_mutex.lockUncancelable(self.io);
    self.swap_message_lists();
    self.messages_mutex.unlock(self.io);
    defer self.messages_back.clearRetainingCapacity();

    for (self.messages_back.items) |*message| {
        switch (message.*) {
            .shutdown => self.running = false,
            .vsync_finished => |vsync_finished| {
                _ = vsync_finished;
                // TODO: trigger PresentCompleteNotify or whatever
            },
            .mouse_move => |*mouse_move| self.handle_mouse_move(mouse_move),
            .mouse_click => |*mouse_click| self.handle_mouse_click(mouse_click),
            .key => |*key| self.handle_key(key),
            .present_msc_finished => |finished| {
                if (self.get_window(finished.window_id)) |window| {
                    if (window.generation == finished.window_generation)
                        phx.Present.send_msc_notify(window, finished.serial, finished.actual_msc, finished.actual_ust);
                }
            },
            .present_pixmap_finished => |*finished| {
                const op = &finished.operation;
                if (self.get_window(op.window_id)) |window| {
                    if (window.generation == op.window_generation) {
                        phx.Present.send_complete_notify(self, op.window_id, op.serial, op.actual_msc, op.actual_ust, op.copied);
                        if (op.copied) phx.Damage.report_full(self, phx.Drawable.init_window(window));
                    }
                }
                phx.Present.send_complete_notify_for_notifies(self, op.notifies, op.actual_msc, op.actual_ust, op.copied);
                phx.Present.retire(self, op);
                op.unref();
            },
            .put_image_finished => |*put_image_finished| {
                if (put_image_finished.operation.send_event) {
                    if (self.get_resource_owner(put_image_finished.operation.shm_segment.id.to_id())) |client| {
                        var mit_shm_put_image_completion_event = phx.MitShm.Event.PutImageCompletion{
                            .drawable = put_image_finished.operation.drawable.get_id(),
                            .shmseg = put_image_finished.operation.shm_segment.id,
                            .offset = put_image_finished.operation.offset,
                        };
                        client.write_event_static_size(&mit_shm_put_image_completion_event) catch |err| {
                            std.log.err("Server.handle_messages: failed to write MitShmPutImageCompletion event to client, error: {s}", .{@errorName(err)});
                        };
                    }
                }
                put_image_finished.operation.unref();
            },
            .present_pixmap_canceled => |*present_pixmap_canceled| {
                phx.Present.retire(self, &present_pixmap_canceled.operation);
                present_pixmap_canceled.operation.unref();
            },
            .put_image_canceled => |*put_image_canceled| {
                // TODO: trigger event?
                put_image_canceled.operation.unref();
            },
            .copy_area_finished => |*copy_area_finished| {
                // TODO: trigger GraphicsExposure / NoExposure event
                copy_area_finished.operation.unref(self.allocator);
            },
            .copy_area_canceled => |*copy_area_canceled| {
                copy_area_canceled.operation.unref(self.allocator);
            },
            .composite_finished => |*composite_finished| {
                composite_finished.operation.unref(self.allocator);
            },
            .composite_canceled => |*composite_canceled| {
                composite_canceled.operation.unref(self.allocator);
            },
            .fill_rectangles_finished => |*fill_rectangles_finished| {
                fill_rectangles_finished.operation.unref(self.allocator);
            },
            .fill_rectangles_canceled => |*fill_rectangles_canceled| {
                fill_rectangles_canceled.operation.unref(self.allocator);
            },
            .trapezoids_finished => |*trapezoids_finished| {
                trapezoids_finished.operation.unref(self.allocator);
            },
            .trapezoids_canceled => |*trapezoids_canceled| {
                trapezoids_canceled.operation.unref(self.allocator);
            },
            .composite_glyphs_finished => |*composite_glyphs_finished| {
                composite_glyphs_finished.operation.unref(self.allocator);
            },
            .composite_glyphs_canceled => |*composite_glyphs_canceled| {
                composite_glyphs_canceled.operation.unref(self.allocator);
            },
        }
    }
}

fn cleanup_messages_resources(self: *Self) void {
    for (self.messages.items) |*message| {
        cleanup_message_resources(message, self.allocator);
    }
}

fn cleanup_message_resources(message: *Message, allocator: std.mem.Allocator) void {
    switch (message.*) {
        .shutdown, .vsync_finished, .mouse_move, .mouse_click, .key, .present_msc_finished => {},
        .present_pixmap_finished => |*present_pixmap_finished| present_pixmap_finished.operation.unref(),
        .put_image_finished => |*put_image_finished| put_image_finished.operation.unref(),
        .present_pixmap_canceled => |*present_pixmap_canceled| present_pixmap_canceled.operation.unref(),
        .put_image_canceled => |*put_image_canceled| put_image_canceled.operation.unref(),
        .copy_area_finished => |*copy_area_finished| copy_area_finished.operation.unref(allocator),
        .copy_area_canceled => |*copy_area_canceled| copy_area_canceled.operation.unref(allocator),
        .composite_finished => |*composite_finished| composite_finished.operation.unref(allocator),
        .composite_canceled => |*composite_canceled| composite_canceled.operation.unref(allocator),
        .fill_rectangles_finished => |*fill_rectangles_finished| fill_rectangles_finished.operation.unref(allocator),
        .fill_rectangles_canceled => |*fill_rectangles_canceled| fill_rectangles_canceled.operation.unref(allocator),
        .trapezoids_finished => |*trapezoids_finished| trapezoids_finished.operation.unref(allocator),
        .trapezoids_canceled => |*trapezoids_canceled| trapezoids_canceled.operation.unref(allocator),
        .composite_glyphs_finished => |*composite_glyphs_finished| composite_glyphs_finished.operation.unref(allocator),
        .composite_glyphs_canceled => |*composite_glyphs_canceled| composite_glyphs_canceled.operation.unref(allocator),
    }
}

pub const PointerEvent = struct {
    event: phx.event.Event,
    pos: @Vector(2, i32),
};

pub const PointerGrab = struct {
    client: *phx.Client,
    window: *phx.Window,
    mask: phx.core.EventMask,
    owner_events: bool,
    automatic: bool = false,
    synchronous: bool = false,
    frozen: bool = false,
    replay: ?PointerEvent = null,
};

pub const PassivePointerGrab = struct {
    grab: PointerGrab,
    button: u8,
    modifiers: u16,
};

pub fn pointer_time_valid(self: *Self, time: x11.Timestamp) bool {
    if (time == .current_time) return true;
    const now = self.get_timestamp_milliseconds().to_int();
    if (@as(i32, @bitCast(time.to_int() -% now)) > 0) return false;
    return self.last_pointer_grab_time == .current_time or
        @as(i32, @bitCast(time.to_int() -% self.last_pointer_grab_time.to_int())) >= 0;
}

pub fn start_pointer_grab(self: *Self, grab: PointerGrab, time: x11.Timestamp) void {
    self.pointer_grab = grab;
    self.last_pointer_grab_time = if (time == .current_time) self.get_timestamp_milliseconds() else time;
}

pub fn remove_pointer_client(self: *Self, client: *phx.Client) void {
    var i = self.passive_pointer_grabs.items.len;
    while (i != 0) {
        i -= 1;
        if (self.passive_pointer_grabs.items[i].grab.client == client) _ = self.passive_pointer_grabs.swapRemove(i);
    }
    if (self.pointer_grab) |g| if (g.client == client) {
        self.pointer_grab = null;
        self.pointer_pending.clearRetainingCapacity();
    };
}

pub fn remove_pointer_window(self: *Self, window: *phx.Window) void {
    var i = self.passive_pointer_grabs.items.len;
    while (i != 0) {
        i -= 1;
        if (self.passive_pointer_grabs.items[i].grab.window == window) _ = self.passive_pointer_grabs.swapRemove(i);
    }
    if (self.pointer_grab) |g| if (g.window == window) {
        self.pointer_grab = null;
        self.pointer_pending.clearRetainingCapacity();
    };
}

pub fn release_unviewable_pointer_grab(self: *Self) void {
    if (self.pointer_grab) |g| if (g.window.get_map_state() != .viewable) {
        self.pointer_grab = null;
        self.pointer_pending.clearRetainingCapacity();
    };
}

pub fn drain_pointer_events(self: *Self) void {
    while (self.pointer_pending.items.len != 0) {
        if (self.pointer_grab) |g| if (g.frozen) return;
        var queued = self.pointer_pending.orderedRemove(0);
        var rel: @Vector(2, i32) = undefined;
        const source = phx.Window.get_window_at_position(self.root_window, queued.pos, &rel);
        self.dispatch_pointer_event(source, &queued.event, queued.pos, true);
    }
}

pub fn release_pointer_grab(self: *Self) void {
    self.pointer_grab = null;
    self.drain_pointer_events();
}

pub fn allow_pointer_events(self: *Self, client: *phx.Client, mode: u8, time: x11.Timestamp) void {
    if (!self.pointer_time_valid(time)) return;
    const grab = self.pointer_grab orelse return;
    if (grab.client != client) return;
    switch (mode) {
        0 => { // AsyncPointer
            self.pointer_grab.?.frozen = false;
            self.pointer_grab.?.synchronous = false;
            self.pointer_grab.?.replay = null;
        },
        1 => { // SyncPointer: thaw until the next delivered button event.
            self.pointer_grab.?.frozen = false;
            self.pointer_grab.?.synchronous = true;
            self.pointer_grab.?.replay = null;
        },
        2 => { // ReplayPointer: deliver the triggering press normally.
            if (!grab.frozen) return;
            var replay = grab.replay orelse return;
            self.pointer_grab = null;
            var rel: @Vector(2, i32) = undefined;
            const source = phx.Window.get_window_at_position(self.root_window, replay.pos, &rel);
            self.dispatch_pointer_event(source, &replay.event, replay.pos, false);
        },
        else => return,
    }
    self.drain_pointer_events();
}

fn match_passive_pointer_grab(self: *Self, source: *phx.Window, event: *const phx.event.Event) ?PointerGrab {
    if (event.any.code != .button_press) return null;
    const button = @backingInt(event.button_press.button);
    const mods = @as(u16, @bitCast(event.button_press.state)) & 0xff;
    if (@as(u16, @bitCast(event.button_press.state)) & 0x1f00 != 0) return null;
    var match: ?PointerGrab = null;
    var current: ?*phx.Window = source;
    // Ancestors closest to the root take precedence for passive grabs.
    while (current) |w| : (current = w.parent) {
        for (self.passive_pointer_grabs.items) |entry| {
            if (entry.grab.window == w and (entry.button == 0 or entry.button == button) and
                (entry.modifiers == 0x8000 or entry.modifiers == mods)) {
                match = entry.grab;
                break;
            }
        }
    }
    return match;
}

fn dispatch_pointer_event(self: *Self, source: *phx.Window, event: *phx.event.Event, pos: @Vector(2, i32), allow_passive: bool) void {
    if (self.pointer_grab) |g| {
        if (g.frozen) {
            // Bound the queue and coalesce motion, but never discard a release.
            const items = self.pointer_pending.items;
            if (event.any.code == .motion_notify and items.len != 0 and items[items.len - 1].event.any.code == .motion_notify) {
                items[items.len - 1] = .{ .event = event.*, .pos = pos };
                return;
            }
            if (items.len < 1024) {
                if (self.pointer_pending.append(self.allocator, .{ .event = event.*, .pos = pos })) |_| {
                    return;
                } else |_| {}
            }
            // Avoid permanently freezing the pointer on resource exhaustion.
            self.pointer_grab = null;
            self.drain_pointer_events();
            if (self.pointer_grab != null) {
                self.pointer_grab = null;
                self.pointer_pending.clearRetainingCapacity();
            }
        }
    }
    if (self.pointer_grab == null and allow_passive) {
        if (self.match_passive_pointer_grab(source, event)) |grab| self.start_pointer_grab(grab, event.button_press.time);
    }
    if (self.pointer_grab) |grab| {
        const original = event.*;
        var delivered = false;
        if (grab.owner_events) delivered = source.dispatch_device_event_filtered(event, pos, grab.client) != null;
        if (!delivered and phx.Window.core_event_mask_matches_event_code(grab.mask, original.any.code, &original)) {
            event.* = original;
            var child: x11.WindowId = .none;
            var current: ?*phx.Window = source;
            while (current) |w| : (current = w.parent) {
                if (w.parent == grab.window) { child = w.id; break; }
            }
            const abs = grab.window.get_absolute_position();
            phx.Window.set_device_event_target(event, grab.window.id, child, @intCast(pos[0] - abs[0]), @intCast(pos[1] - abs[1]));
            grab.client.write_event(event) catch |err| std.log.err("Pointer grab event delivery: {s}", .{@errorName(err)});
            delivered = true;
        }
        if (grab.automatic and original.any.code == .button_release) {
            const button = @backingInt(original.button_release.button);
            var held = @as(u16, @bitCast(original.button_release.state)) & 0x1f00;
            if (button >= 1 and button <= 5) held &= ~(@as(u16, 1) << @as(u4, @intCast(button + 7)));
            if (held == 0) {
                self.pointer_grab = null;
                return;
            }
        }
        if (delivered and grab.synchronous and (original.any.code == .button_press or original.any.code == .button_release)) {
            self.pointer_grab.?.frozen = true;
            if (original.any.code == .button_press) self.pointer_grab.?.replay = .{ .event = original, .pos = pos };
        }
        return;
    }
    const pressed = event.any.code == .button_press;
    const time = if (pressed) event.button_press.time else x11.Timestamp.current_time;
    if (source.dispatch_device_event_filtered(event, pos, null)) |recipient| {
        if (pressed) self.start_pointer_grab(.{
            .client = recipient.client, .window = recipient.window, .mask = recipient.mask,
            .owner_events = recipient.mask.owner_grab_button, .automatic = true,
        }, time);
    }
}

fn handle_mouse_move(self: *Self, mouse_move: *MouseMoveMessage) void {
    if (mouse_move.host_state) |state| self.current_key_but_mask = state;
    if (mouse_move.real_event) {
        self.cursor_x = mouse_move.x;
        self.cursor_y = mouse_move.y;
    }

    const current_server_time = self.get_timestamp_milliseconds();
    const cursor_pos_root = @Vector(2, i32){ mouse_move.x, mouse_move.y };
    var cursor_pos_relative_to_window = @Vector(2, i32){ 0, 0 };
    // XXX: Optimize this. Maybe we dont want to do this on every mouse move. Also update cursor window when a window moves
    const cursor_window = phx.Window.get_window_at_position(self.root_window, cursor_pos_root, &cursor_pos_relative_to_window);

    if (self.current_cursor_window != cursor_window) {
        phx.Window.dispatch_crossing(self.current_cursor_window, cursor_window, current_server_time, cursor_pos_root, self.current_key_but_mask, self.root_window.id);
        self.current_cursor_window = cursor_window;
    }

    // var event_window = switch (self.input_focus.focus) {
    //     .none => return,
    //     .pointer_root => self.root_window,
    //     .window => |window| window,
    // };

    // const event_window_pos_abs = event_window.get_absolute_position();
    // cursor_pos_relative_to_window = cursor_pos_root - event_window_pos_abs;

    var motion_notify_event = phx.event.Event{
        .motion_notify = .{
            .detail = .normal, // XXX: Respect pointer motion hint
            .time = current_server_time,
            .root_window = self.root_window.id,
            .event = cursor_window.id,
            .child_window = .none, // XXX: Is there any case where we dont want this to be .none?
            .root_x = @intCast(cursor_pos_root[0]),
            .root_y = @intCast(cursor_pos_root[1]),
            .event_x = @intCast(cursor_pos_relative_to_window[0]),
            .event_y = @intCast(cursor_pos_relative_to_window[1]),
            .state = self.current_key_but_mask,
            .same_screen = true,
        },
    };
    self.dispatch_pointer_event(cursor_window, &motion_notify_event, cursor_pos_root, true);
}

fn handle_mouse_click(self: *Self, mouse_click: *MouseClickMessage) void {
    if (mouse_click.host_state) |state| self.current_key_but_mask = state;
    if (mouse_click.real_event) {
        self.cursor_x = mouse_click.x;
        self.cursor_y = mouse_click.y;
    }

    const current_server_time = self.get_timestamp_milliseconds();
    const cursor_pos_root = @Vector(2, i32){ mouse_click.x, mouse_click.y };
    var cursor_pos_relative_to_window = @Vector(2, i32){ 0, 0 };
    const cursor_window = phx.Window.get_window_at_position(self.root_window, cursor_pos_root, &cursor_pos_relative_to_window);

    if (self.current_cursor_window != cursor_window) {
        phx.Window.dispatch_crossing(self.current_cursor_window, cursor_window, current_server_time, cursor_pos_root, self.current_key_but_mask, self.root_window.id);
        self.current_cursor_window = cursor_window;
    }

    const state_before = self.current_key_but_mask;

    switch (mouse_click.button) {
        .any => {},
        .left => self.current_key_but_mask.button1 = mouse_click.state == .press,
        .middle => self.current_key_but_mask.button2 = mouse_click.state == .press,
        .right => self.current_key_but_mask.button3 = mouse_click.state == .press,
        .scroll_up => self.current_key_but_mask.button4 = mouse_click.state == .press,
        .scroll_down => self.current_key_but_mask.button5 = mouse_click.state == .press,
        .navigate_back => {},
        .navigate_forward => {},
    }

    if (mouse_click.button == .left and mouse_click.state == .press) {
        const prev_focus = self.input_focus.focus;

        const prev_window = switch (prev_focus) {
            .none => null,
            .pointer_root => self.root_window,
            .window => |window| window,
        };

        if (prev_window != cursor_window) {
            self.input_focus.focus = .{ .window = cursor_window };
            self.input_focus.revert_to = .pointer_root;
            phx.Window.on_input_focus_changed(self, prev_focus, self.input_focus.focus);
            self.input_focus.last_focus_change_time = current_server_time;
        }
    }

    // var event_window = switch (self.input_focus.focus) {
    //     .none => return,
    //     .pointer_root => self.root_window,
    //     .window => |window| window,
    // };

    // const event_window_pos_abs = event_window.get_absolute_position();
    // cursor_pos_relative_to_window = cursor_pos_root - event_window_pos_abs;

    const button_event = phx.event.ButtonPressEvent{
        .code = if (mouse_click.state == .press) .button_press else .button_release,
        .button = mouse_click.button,
        .time = current_server_time,
        .root_window = self.root_window.id,
        .event = cursor_window.id,
        .child_window = .none, // XXX: Is there any case where we dont want this to be .none?
        .root_x = @intCast(cursor_pos_root[0]),
        .root_y = @intCast(cursor_pos_root[1]),
        .event_x = @intCast(cursor_pos_relative_to_window[0]),
        .event_y = @intCast(cursor_pos_relative_to_window[1]),
        .state = state_before,
        .same_screen = true,
    };

    switch (mouse_click.state) {
        .press => {
            var button_press_event = phx.event.Event{ .button_press = button_event };
            self.dispatch_pointer_event(cursor_window, &button_press_event, cursor_pos_root, true);
        },
        .release => {
            var button_release_event = phx.event.Event{ .button_release = std.mem.bytesToValue(phx.event.ButtonReleaseEvent, std.mem.asBytes(&button_event)) };
            self.dispatch_pointer_event(cursor_window, &button_release_event, cursor_pos_root, true);
        },
    }
}

fn handle_key(self: *Self, key: *KeyMessage) void {
    if (key.host_state) |state| self.current_key_but_mask = state;
    const state_before = self.current_key_but_mask;
    const current_server_time = self.get_timestamp_milliseconds();
    const cursor_pos_root = @Vector(2, i32){ key.x, key.y };
    //var cursor_pos_relative_to_window = @Vector(2, i32){ 0, 0 };
    //var cursor_window = phx.Window.get_window_at_position(self.root_window, cursor_pos_root, &cursor_pos_relative_to_window);

    var event_window = switch (self.input_focus.focus) {
        .none => return,
        .pointer_root => self.root_window,
        .window => |window| window,
    };

    const event_window_pos_abs = event_window.get_absolute_position();
    const cursor_pos_relative_to_window = cursor_pos_root - event_window_pos_abs;

    const prev_capslock_pressed = self.keys_pressed.capslock;
    const prev_numlock_pressed = self.keys_pressed.numlock;

    switch (self.input.x11_keycode_to_keysym(key.keycode)) {
        phx.KeySyms.XKB_KEY_Shift_L => self.keys_pressed.lshift = key.state == .press,
        phx.KeySyms.XKB_KEY_Shift_R => self.keys_pressed.rshift = key.state == .press,
        phx.KeySyms.XKB_KEY_Control_L => self.keys_pressed.lctrl = key.state == .press,
        phx.KeySyms.XKB_KEY_Control_R => self.keys_pressed.rctrl = key.state == .press,
        phx.KeySyms.XKB_KEY_Alt_L => self.keys_pressed.lalt = key.state == .press,
        phx.KeySyms.XKB_KEY_Alt_R => self.keys_pressed.ralt = key.state == .press,
        phx.KeySyms.XKB_KEY_Meta_L => self.keys_pressed.lmeta = key.state == .press,
        phx.KeySyms.XKB_KEY_Meta_R => self.keys_pressed.rmeta = key.state == .press,
        phx.KeySyms.XKB_KEY_ISO_Level3_Shift => self.current_key_but_mask.mod5 = key.state == .press,
        phx.KeySyms.XKB_KEY_Caps_Lock => self.keys_pressed.capslock = key.state == .press,
        phx.KeySyms.XKB_KEY_Num_Lock => self.keys_pressed.numlock = key.state == .press,
        else => {},
    }

    self.current_key_but_mask.shift = self.keys_pressed.lshift or self.keys_pressed.rshift;
    self.current_key_but_mask.control = self.keys_pressed.lctrl or self.keys_pressed.rctrl;
    self.current_key_but_mask.mod1 = self.keys_pressed.lalt or self.keys_pressed.ralt;
    self.current_key_but_mask.mod4 = self.keys_pressed.lmeta or self.keys_pressed.rmeta;

    if (self.keys_pressed.capslock and !prev_capslock_pressed)
        self.current_key_but_mask.lock = !self.current_key_but_mask.lock;

    if (self.keys_pressed.numlock and !prev_numlock_pressed)
        self.current_key_but_mask.mod2 = !self.current_key_but_mask.mod2;

    const key_event = phx.event.KeyPressEvent{
        .code = if (key.state == .press) .key_press else .key_release,
        .keycode = key.keycode,
        .time = current_server_time,
        .root_window = self.root_window.id,
        .event = event_window.id,
        .child_window = .none, // XXX: Is there any case where we dont want this to be .none?
        .root_x = @intCast(cursor_pos_root[0]),
        .root_y = @intCast(cursor_pos_root[1]),
        .event_x = @intCast(cursor_pos_relative_to_window[0]),
        .event_y = @intCast(cursor_pos_relative_to_window[1]),
        .state = state_before,
        .same_screen = true,
    };

    switch (key.state) {
        .press => {
            var key_press_event = phx.event.Event{ .key_press = key_event };
            event_window.dispatch_device_event(&key_press_event, cursor_pos_root);
        },
        .release => {
            var key_release_event = phx.event.Event{ .key_release = std.mem.bytesToValue(phx.event.KeyReleaseEvent, std.mem.asBytes(&key_event)) };
            event_window.dispatch_device_event(&key_release_event, cursor_pos_root);
        },
    }
}

/// Thread-safe
pub fn append_message(self: *Self, message: *const Message) !void {
    if (self.shutting_down.load(.acquire)) {
        cleanup_message_resources(@constCast(message), self.allocator);
        return;
    }

    self.messages_mutex.lockUncancelable(self.io);
    defer self.messages_mutex.unlock(self.io);

    try self.messages.append(self.allocator, message.*);
    if (self.messages.items.len == 1) {
        const value: u64 = 1;
        _ = phx.os.write(self.event_fd, std.mem.bytesAsSlice(u8, std.mem.asBytes(&value))) catch unreachable;
    }
}

pub fn append_shm_segment(self: *Self, shm_segment: *const phx.ShmSegment) !void {
    try self.all_shm_segments.append(self.allocator, shm_segment.*);
}

pub fn get_shm_segment_by_shmid(self: *Self, shmid: c_int) ?*phx.ShmSegment {
    for (self.all_shm_segments.items) |*shm_segment| {
        if (shm_segment.shmid == shmid)
            return shm_segment;
    }
    return null;
}

pub fn remove_shm_segment_by_id(self: *Self, seg_id: phx.MitShm.SegId) void {
    for (self.all_shm_segments.items, 0..) |*shm_segment, i| {
        if (shm_segment.id == seg_id) {
            _ = self.all_shm_segments.swapRemove(i);
            return;
        }
    }
}

const KeysPressed = struct {
    lshift: bool = false,
    rshift: bool = false,
    lctrl: bool = false,
    rctrl: bool = false,
    lalt: bool = false,
    ralt: bool = false,
    lmeta: bool = false,
    rmeta: bool = false,
    capslock: bool = false,
    numlock: bool = false,
};

pub const Message = union(enum) {
    shutdown: void,
    vsync_finished: VsyncFinishedMessage,
    mouse_move: MouseMoveMessage,
    mouse_click: MouseClickMessage,
    key: KeyMessage,
    present_pixmap_finished: PresentPixmapFinishedMessage,
    present_msc_finished: phx.Graphics.PresentMscOperation,
    put_image_finished: PutImageFinishedMessage,
    present_pixmap_canceled: PresentPixmapCanceledMessage,
    put_image_canceled: PutImageCanceledMessage,
    copy_area_finished: CopyAreaFinishedMessage,
    copy_area_canceled: CopyAreaCanceledMessage,
    composite_finished: CompositeFinishedMessage,
    composite_canceled: CompositeCanceledMessage,
    fill_rectangles_finished: FillRectanglesFinishedMessage,
    fill_rectangles_canceled: FillRectanglesCanceledMessage,
    trapezoids_finished: TrapezoidsFinishedMessage,
    trapezoids_canceled: TrapezoidsCanceledMessage,
    composite_glyphs_finished: CompositeGlyphsFinishedMessage,
    composite_glyphs_canceled: CompositeGlyphsCanceledMessage,
};

pub const VsyncFinishedMessage = struct {
    timestamp_sec: f64,
};

pub const MouseMoveMessage = struct {
    host_state: ?phx.event.KeyButMask = null,
    x: i32,
    y: i32,
    real_event: bool,
};

pub const MouseClickMessage = struct {
    host_state: ?phx.event.KeyButMask = null,
    x: i32,
    y: i32,
    button: phx.event.Button,
    state: PressState,
    real_event: bool,
};

pub const KeyMessage = struct {
    host_state: ?phx.event.KeyButMask = null,
    x: i32,
    y: i32,
    keycode: x11.KeyCode,
    state: PressState,
    real_event: bool,
};

pub const PressState = enum {
    press,
    release,
};

pub const PresentPixmapFinishedMessage = struct {
    operation: phx.Graphics.PresentPixmapOperation,
};

pub const PutImageFinishedMessage = struct {
    operation: phx.Graphics.PutImageOperation,
};

pub const PresentPixmapCanceledMessage = struct {
    operation: phx.Graphics.PresentPixmapOperation,
};

pub const PutImageCanceledMessage = struct {
    operation: phx.Graphics.PutImageOperation,
};

pub const CopyAreaFinishedMessage = struct {
    operation: phx.Graphics.CopyAreaOperation,
};

pub const CopyAreaCanceledMessage = struct {
    operation: phx.Graphics.CopyAreaOperation,
};

pub const CompositeFinishedMessage = struct {
    operation: phx.Graphics.CompositeOperation,
};

pub const CompositeCanceledMessage = struct {
    operation: phx.Graphics.CompositeOperation,
};

pub const FillRectanglesFinishedMessage = struct {
    operation: phx.Graphics.FillRectanglesOperation,
};

pub const FillRectanglesCanceledMessage = struct {
    operation: phx.Graphics.FillRectanglesOperation,
};

pub const TrapezoidsFinishedMessage = struct {
    operation: phx.Graphics.TrapezoidsOperation,
};

pub const TrapezoidsCanceledMessage = struct {
    operation: phx.Graphics.TrapezoidsOperation,
};

pub const CompositeGlyphsFinishedMessage = struct {
    operation: phx.Graphics.CompositeGlyphsOperation,
};

pub const CompositeGlyphsCanceledMessage = struct {
    operation: phx.Graphics.CompositeGlyphsOperation,
};
