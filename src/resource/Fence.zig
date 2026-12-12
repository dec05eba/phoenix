const std = @import("std");
const phx = @import("../phoenix.zig");
const Self = @This();

id: phx.Sync.FenceId,
fence_fd: std.posix.fd_t,
shm_fence: *phx.xshmfence.xshmfence,
allocator: std.mem.Allocator,
refcount: phx.Refcount = .init(),
removed: std.atomic.Value(bool) = .init(false),

/// Takes ownership of fd only on success. A queue reference outlives the XID.
pub fn init_from_fd(id: phx.Sync.FenceId, fd: std.posix.fd_t, allocator: std.mem.Allocator) !*Self {
    // Reject undersized or non-regular descriptors before mmap. Imported
    // unsealed files must not be truncated by the sender while in use.
    var stat: phx.c.struct_stat = undefined;
    if (phx.c.fstat(fd, &stat) != 0 or stat.st_size < @sizeOf(phx.xshmfence.xshmfence) or
        (stat.st_mode & phx.c.S_IFMT) != phx.c.S_IFREG) return error.InvalidFenceFd;
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    self.* = .{ .id = id, .fence_fd = fd, .shm_fence = try phx.xshmfence.xshmfence.create_from_fd(fd), .allocator = allocator };
    return self;
}

pub fn create(id: phx.Sync.FenceId, allocator: std.mem.Allocator) !*Self {
    const fd = try std.posix.memfd_create("phoenix-fence", std.os.linux.MFD.CLOEXEC | std.os.linux.MFD.ALLOW_SEALING);
    errdefer phx.os.close(fd);
    try phx.os.ftruncate(fd, @sizeOf(phx.xshmfence.xshmfence));
    // Our own files can safely forbid resizing while still allowing writes.
    if (phx.c.fcntl(fd, phx.c.F_ADD_SEALS, @as(c_int, phx.c.F_SEAL_SHRINK | phx.c.F_SEAL_GROW | phx.c.F_SEAL_SEAL)) < 0) return error.FenceSealFailed;
    return init_from_fd(id, fd, allocator);
}

pub fn ref(self: *Self) void { self.refcount.ref(); }
pub fn unref(self: *Self) void {
    if (self.refcount.unref() != 0) return;
    self.shm_fence.destroy();
    phx.os.close(self.fence_fd);
    self.allocator.destroy(self);
}
pub fn deinit(self: *Self) void {
    self.removed.store(true, .release);
    self.unref();
}
