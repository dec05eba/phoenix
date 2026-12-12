//! Banded rectangle algebra for XFixes and Damage. Coordinates are clipped to
//! the signed 16-bit X region domain; intermediate arithmetic is 32-bit.
const std = @import("std");
const Rect = @import("../phoenix.zig").Render.Rectangle;
const Allocator = std.mem.Allocator;
pub const Operation = enum { union_, intersect, subtract };
const min_coord: i32 = -32768;
const max_coord: i32 = 32767;
const Box = struct { x1: i32, y1: i32, x2: i32, y2: i32 };
const Edge = struct { x: i32, a: i32 = 0, b: i32 = 0 };

fn box(r: Rect) Box {
    return .{ .x1 = r.x, .y1 = r.y, .x2 = @min(max_coord, @as(i32, r.x) + r.width), .y2 = @min(max_coord, @as(i32, r.y) + r.height) };
}
fn rect(b: Box) Rect {
    return .{ .x = @intCast(b.x1), .y = @intCast(b.y1), .width = @intCast(b.x2 - b.x1), .height = @intCast(b.y2 - b.y1) };
}
fn less(_: void, a: i32, b: i32) bool { return a < b; }
fn edge_less(_: void, a: Edge, b: Edge) bool { return a.x < b.x; }
fn selected(op: Operation, a: i32, b: i32) bool {
    return switch (op) { .union_ => a > 0 or b > 0, .intersect => a > 0 and b > 0, .subtract => a > 0 and b == 0 };
}

/// Canonical non-overlapping, y-x banded output. Limit work and output for
/// untrusted requests; callers must leave their original region intact on error.
pub fn combine(allocator: Allocator, a: []const Rect, b: []const Rect, op: Operation) ![]Rect {
    const n = a.len + b.len;
    if (n == 0) return allocator.alloc(Rect, 0);
    if (n > 32768) return error.OutOfMemory;
    var ys: std.ArrayList(i32) = .empty;
    defer ys.deinit(allocator);
    for ([_][]const Rect{ a, b }) |rs| for (rs) |r| {
        const q = box(r);
        if (q.x1 >= q.x2 or q.y1 >= q.y2) continue;
        try ys.append(allocator, q.y1);
        try ys.append(allocator, q.y2);
    };
    std.mem.sort(i32, ys.items, {}, less);
    var unique: usize = 0;
    for (ys.items) |y| {
        if (unique == 0 or ys.items[unique - 1] != y) {
            ys.items[unique] = y;
            unique += 1;
        }
    }
    if (unique < 2) return allocator.alloc(Rect, 0);
    if (unique * n > 8_000_000) return error.OutOfMemory;
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(allocator);
    var out: std.ArrayList(Rect) = .empty;
    errdefer out.deinit(allocator);
    var previous_start: usize = 0;
    var previous_len: usize = 0;
    for (0..unique - 1) |i| {
        const y1 = ys.items[i];
        const y2 = ys.items[i + 1];
        edges.clearRetainingCapacity();
        for ([_][]const Rect{ a, b }, 0..) |rs, source| for (rs) |r| {
            const q = box(r);
            if (q.x1 >= q.x2 or q.y1 > y1 or q.y2 < y2) continue;
            try edges.append(allocator, .{ .x = q.x1, .a = if (source == 0) 1 else 0, .b = if (source == 1) 1 else 0 });
            try edges.append(allocator, .{ .x = q.x2, .a = if (source == 0) -1 else 0, .b = if (source == 1) -1 else 0 });
        };
        std.mem.sort(Edge, edges.items, {}, edge_less);
        const start = out.items.len;
        var ca: i32 = 0;
        var cb: i32 = 0;
        var left: i32 = 0;
        var j: usize = 0;
        while (j < edges.items.len) {
            const x = edges.items[j].x;
            const was = selected(op, ca, cb);
            while (j < edges.items.len and edges.items[j].x == x) : (j += 1) {
                ca += edges.items[j].a;
                cb += edges.items[j].b;
            }
            const now = selected(op, ca, cb);
            if (!was and now) left = x;
            if (was and !now) {
                if (out.items.len >= 32768) return error.OutOfMemory;
                try out.append(allocator, rect(.{ .x1 = left, .x2 = x, .y1 = y1, .y2 = y2 }));
            }
        }
        const len = out.items.len - start;
        var merge = len != 0 and len == previous_len;
        if (merge) for (0..len) |k| {
            const p = out.items[previous_start + k];
            const q = out.items[start + k];
            if (p.x != q.x or p.width != q.width or @as(i32, p.y) + p.height != y1) { merge = false; break; }
        };
        if (merge) {
            for (out.items[previous_start..previous_start + len]) |*p| p.height = @intCast(y2 - @as(i32, p.y));
            out.items.len = start;
        } else {
            previous_start = start;
            previous_len = len;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn extents(rs: []const Rect) Rect {
    if (rs.len == 0) return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    var bounds = box(rs[0]);
    for (rs[1..]) |r| {
        const q = box(r);
        bounds.x1 = @min(bounds.x1, q.x1); bounds.y1 = @min(bounds.y1, q.y1);
        bounds.x2 = @max(bounds.x2, q.x2); bounds.y2 = @max(bounds.y2, q.y2);
    }
    return rect(bounds);
}
pub fn translated(allocator: Allocator, rs: []const Rect, dx: i16, dy: i16) ![]Rect {
    var temp: std.ArrayList(Rect) = .empty;
    defer temp.deinit(allocator);
    for (rs) |r| {
        var q = box(r);
        q.x1 = std.math.clamp(q.x1 + dx, min_coord, max_coord);
        q.x2 = std.math.clamp(q.x2 + dx, min_coord, max_coord);
        q.y1 = std.math.clamp(q.y1 + dy, min_coord, max_coord);
        q.y2 = std.math.clamp(q.y2 + dy, min_coord, max_coord);
        if (q.x1 < q.x2 and q.y1 < q.y2) try temp.append(allocator, rect(q));
    }
    return combine(allocator, temp.items, &.{}, .union_);
}

test "region boolean operations and band merging" {
    const a = [_]Rect{.{ .x = 0, .y = 0, .width = 10, .height = 10 }};
    const b = [_]Rect{.{ .x = 5, .y = 0, .width = 10, .height = 10 }};
    const alloc = std.testing.allocator;
    const u = try combine(alloc, &a, &b, .union_); defer alloc.free(u);
    try std.testing.expectEqualSlices(Rect, &.{.{ .x = 0, .y = 0, .width = 15, .height = 10 }}, u);
    const i = try combine(alloc, &a, &b, .intersect); defer alloc.free(i);
    try std.testing.expectEqualSlices(Rect, &.{.{ .x = 5, .y = 0, .width = 5, .height = 10 }}, i);
    const d = try combine(alloc, &a, &b, .subtract); defer alloc.free(d);
    try std.testing.expectEqualSlices(Rect, &.{.{ .x = 0, .y = 0, .width = 5, .height = 10 }}, d);
}
