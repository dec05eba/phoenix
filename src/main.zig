const std = @import("std");
const builtin = @import("builtin");
const phx = @import("phoenix.zig");

pub const std_options = std.Options{
    .log_level = if (builtin.mode == .debug) .debug else .warn,
};

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const mode = args.next() orelse if (@import("config").compiz) "--compiz" else "--native";
    if (std.mem.eql(u8, mode, "--compiz") or std.mem.eql(u8, mode, "--compiz-native") or std.mem.eql(u8, mode, "--ccsm")) {
        const exe = try std.process.executablePathAlloc(init.io, init.arena.allocator());
        return std.process.replace(init.io, .{ .argv = &.{ "python3", "-I", "-c", @embedFile("compiz.py"), exe, mode } });
    }
    const private_experimental = std.mem.eql(u8, mode, "--private-listener-experimental");
    const nested = private_experimental or std.mem.eql(u8, mode, "--private-listener");
    const experimental = private_experimental or std.mem.eql(u8, mode, "--native-experimental");
    if (!nested and !experimental and !std.mem.eql(u8, mode, "--native")) {
        std.debug.print("Usage: phoenix [--native | --native-experimental | --compiz | --compiz-native | --ccsm]\n", .{});
        return;
    }
    var server = try phx.Server.create(init.gpa, init.io, nested);
    defer server.destroy();
    server.experimental_extensions = experimental;
    return server.run();
}

test "all tests" {
    std.testing.refAllDecls(phx);
}
