//! Opt-in XI2 virtual master pointer/keyboard. No raw hardware input,
//! hierarchy changes, grabs, or touch are advertised as implemented.
const std = @import("std");
const phx = @import("../../../phoenix.zig");
const x11 = phx.x11;
const Ctx = phx.RequestContext;
const opcode: u8 = @backingInt(phx.opcode.Major.xinput);
const pointer: u16 = 2;
const keyboard: u16 = 3;
const none: x11.ResourceId = @fromBackingInt(0);
// DeviceChanged/HierarchyChanged can be selected but the virtual hierarchy is static.
const supported_mask: u32 = 0x1fe | (1 << 11);

fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, x11.native_endian);
}
fn get(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], x11.native_endian);
}
fn reply(ctx: *Ctx, bytes: []u8) !void {
    bytes[0] = 1;
    bytes[1] = ctx.header.minor_opcode;
    put(u32, bytes, 4, @intCast((bytes.len - 32) / 4));
    try ctx.client.write_raw_reply_bytes(bytes, ctx.sequence_number);
}
fn valid_device(d: u16) bool { return d <= keyboard; }
fn window(ctx: *Ctx, id: u32) ?*phx.Window { return ctx.server.get_window(@fromBackingInt(id)); }
fn fp(v: i32) i32 { return @as(i32, @intCast(@min(@max(v, -32768), 32767))) * 65536; }
fn state_bits(state: phx.event.KeyButMask) u16 { return @bitCast(state); }
fn buttons(state: u16) u32 { return (@as(u32, state) >> 7) & 0x3e; }
fn mods(bytes: []u8, offset: usize, state: u16) void {
    // Core events supply only effective state; distinguish Caps/Num lock approximately.
    const effective: u32 = state & 0xff;
    put(u32, bytes, offset, effective & ~@as(u32, 0x12));
    put(u32, bytes, offset + 8, effective & 0x12);
    put(u32, bytes, offset + 12, effective);
}

pub fn handle_request(ctx: *Ctx) !void {
    const b = try ctx.client.read_raw_request(ctx.allocator, ctx.header.get_length_in_bytes());
    defer ctx.allocator.free(b);
    var rep: [32]u8 = @splat(0);
    switch (ctx.header.minor_opcode) {
        1 => { // XI1 GetExtensionVersion, used by libXi during discovery.
            if (b.len < 8 or b.len != 8 + ((@as(usize, get(u16,b,4)) + 3) & ~@as(usize,3))) return ctx.client.write_error(ctx,.length,0);
            put(u16,&rep,8,2); rep[12] = 1;
            try reply(ctx,&rep);
        },
        47 => { // XIQueryVersion
            if (b.len != 8) return ctx.client.write_error(ctx,.length,0);
            if (get(u16,b,4) < 2) return ctx.client.write_error(ctx,.value,get(u16,b,4));
            put(u16,&rep,8,2);
            try reply(ctx,&rep);
        },
        48 => { // XIQueryDevice
            if (b.len != 8) return ctx.client.write_error(ctx,.length,0);
            const d = get(u16,b,4);
            if (!valid_device(d)) return ctx.client.write_error(ctx,.xinput_device,d);
            try query_device(ctx,d);
        },
        46 => try select_events(ctx,b),
        60 => { // XIGetSelectedEvents
            if (b.len != 8) return ctx.client.write_error(ctx,.length,0);
            const id = get(u32,b,4);
            const w = window(ctx,id) orelse return ctx.client.write_error(ctx,.window,id);
            var out: [64]u8 = @splat(0);
            var end: usize = 32;
            var count: u16 = 0;
            if (w.get_extension_event_listener_index(ctx.client,none,.xinput)) |i| {
                for (w.extension_event_listeners.items[i].xi_masks,0..) |mask,dev| {
                    if (mask == 0) continue;
                    put(u16,&out,end,@intCast(dev)); put(u16,&out,end+2,1); put(u32,&out,end+4,mask);
                    end += 8; count += 1;
                }
            }
            put(u16,&out,8,count); try reply(ctx,out[0..end]);
        },
        45 => { // XIGetClientPointer: one fixed virtual master pair.
            if (b.len != 8) return ctx.client.write_error(ctx,.length,0);
            const id = get(u32,b,4);
            if (id != 0 and window(ctx,id) == null) return ctx.client.write_error(ctx,.window,id);
            rep[8] = 1; put(u16,&rep,10,pointer); try reply(ctx,&rep);
        },
        40 => { // XIQueryPointer
            if (b.len != 12) return ctx.client.write_error(ctx,.length,0);
            const id = get(u32,b,4); const dev = get(u16,b,8);
            const w = window(ctx,id) orelse return ctx.client.write_error(ctx,.window,id);
            if (dev != pointer) return ctx.client.write_error(ctx,.xinput_device,dev);
            var out: [60]u8 = @splat(0);
            const pos = @Vector(2,i32){ctx.server.cursor_x,ctx.server.cursor_y};
            const abs = w.get_absolute_position();
            var rel: @Vector(2,i32) = @splat(0);
            var hit = phx.Window.get_window_at_position(ctx.server.root_window,pos,&rel);
            var child: x11.WindowId = .none;
            while (hit != w) {
                const parent = hit.parent orelse break;
                if (parent == w) { child = hit.id; break; }
                hit = parent;
            }
            put(u32,&out,8,@backingInt(ctx.server.root_window.id)); put(u32,&out,12,@backingInt(child));
            put(i32,&out,16,fp(pos[0])); put(i32,&out,20,fp(pos[1]));
            put(i32,&out,24,fp(pos[0]-abs[0])); put(i32,&out,28,fp(pos[1]-abs[1]));
            out[32] = 1; put(u16,&out,34,1);
            const state = state_bits(ctx.server.current_key_but_mask);
            mods(&out,36,state); put(u32,&out,56,buttons(state));
            try reply(ctx,&out);
        },
        else => try ctx.client.write_error(ctx,.implementation,0),
    }
}

fn query_device(ctx: *Ctx, dev: u16) !void {
    var out: [1300]u8 = @splat(0);
    var end: usize = 32;
    var count: u16 = 0;
    for ([_]u16{pointer,keyboard}) |d| {
        if (dev > 1 and dev != d) continue;
        const name: []const u8 = if (d == pointer) "Phoenix virtual pointer" else "Phoenix virtual keyboard";
        put(u16,&out,end,d); put(u16,&out,end+2,if (d == pointer) 1 else 2);
        put(u16,&out,end+4,if (d == pointer) keyboard else pointer);
        put(u16,&out,end+6,if (d == pointer) 3 else 1); put(u16,&out,end+8,@intCast(name.len)); out[end+10] = 1;
        end += 12; @memcpy(out[end..][0..name.len],name); end += (name.len+3)&~@as(usize,3);
        if (d == pointer) {
            // Button class, nine buttons, unnamed labels (None).
            put(u16,&out,end,1); put(u16,&out,end+2,12); put(u16,&out,end+4,d); put(u16,&out,end+6,9);
            put(u32,&out,end+8,buttons(state_bits(ctx.server.current_key_but_mask))); end += 48;
            const g = ctx.server.root_window.attributes.geometry;
            for (0..2) |axis| {
                // Two absolute screen-coordinate axes (no raw hardware delta).
                put(u16,&out,end,2); put(u16,&out,end+2,11); put(u16,&out,end+4,d);
                put(u16,&out,end+6,@intCast(axis));
                const size: i32 = @intCast(if (axis == 0) g.width else g.height);
                put(i32,&out,end+20,@max(0,size-1));
                put(i32,&out,end+28,if (axis == 0) ctx.server.cursor_x else ctx.server.cursor_y);
                out[end+40] = 1; end += 44;
            }
        } else {
            put(u16,&out,end,0); put(u16,&out,end+2,250); put(u16,&out,end+4,d); put(u16,&out,end+6,248);
            end += 8;
            for (8..256) |key| { put(u32,&out,end,@intCast(key)); end += 4; }
        }
        count += 1;
    }
    put(u16,&out,8,count); try reply(ctx,out[0..end]);
}

fn select_events(ctx: *Ctx,b: []const u8) !void {
    if (b.len < 12) return ctx.client.write_error(ctx,.length,0);
    const id = get(u32,b,4); const w = window(ctx,id) orelse return ctx.client.write_error(ctx,.window,id);
    var masks: [4]u32 = @splat(0);
    const index = w.get_extension_event_listener_index(ctx.client,none,.xinput);
    if (index) |i| masks = w.extension_event_listeners.items[i].xi_masks;
    var off: usize = 12;
    for (0..get(u16,b,8)) |_| {
        if (off+4 > b.len) return ctx.client.write_error(ctx,.length,0);
        const dev = get(u16,b,off); const words: usize = get(u16,b,off+2);
        off += 4;
        if (words > (b.len-off)/4) return ctx.client.write_error(ctx,.length,0);
        if (!valid_device(dev)) return ctx.client.write_error(ctx,.xinput_device,dev);
        const mask = if (words == 0) 0 else get(u32,b,off);
        if (mask & ~supported_mask != 0) return ctx.client.write_error(ctx,.value,mask);
        if (words > 1) {
            for (b[off+4..off+words*4]) |v| {
                if (v != 0) return ctx.client.write_error(ctx,.value,v);
            }
        }
        masks[dev] = mask; off += words*4;
    }
    if (off != b.len) return ctx.client.write_error(ctx,.length,0);
    if ((masks[0]|masks[1]|masks[2]|masks[3]) == 0) {
        w.remove_extension_event_listener(ctx.client,none,.xinput); return;
    }
    if (index == null) try w.add_extension_event_listener(ctx.client,none,.xinput,1);
    w.extension_event_listeners.items[w.get_extension_event_listener_index(ctx.client,none,.xinput).?].xi_masks = masks;
}
fn device(code: phx.event.EventCode) u16 { return if (code == .key_press or code == .key_release) keyboard else pointer; }
fn mask_matches(masks: [4]u32,code: phx.event.EventCode) bool {
    const c = @backingInt(code);
    if (c < 2 or c > 8) return false;
    return ((masks[0]|masks[1]|masks[device(code)]) & (@as(u32,1)<<@as(u5,@intCast(c)))) != 0;
}
pub fn selected(w: *phx.Window,client: *phx.Client,code: phx.event.EventCode) bool {
    const i = w.get_extension_event_listener_index(client,none,.xinput) orelse return false;
    return mask_matches(w.extension_event_listeners.items[i].xi_masks,code);
}

pub fn dispatch(source: *phx.Window,ev: *phx.event.Event,root_pos: @Vector(2,i32)) void {
    const code = ev.any.code;
    var out: [104]u8 = @splat(0); // xXIDeviceEvent + button mask + optional axis values
    const motion = code == .motion_notify;
    const end: usize = if (motion) 104 else 84;
    out[0] = 35; out[1] = opcode; put(u32,&out,4,@intCast((end-32)/4));
    put(u16,&out,8,@backingInt(code)); put(u16,&out,10,device(code));
    switch (code) {
        inline .key_press,.key_release,.button_press,.button_release,.motion_notify => |tag| {
            const e = @field(ev,@tagName(tag));
            put(u32,&out,12,@backingInt(e.time));
            const detail: u32 = switch (tag) {
                .key_press,.key_release => @backingInt(e.keycode),
                .button_press,.button_release => @backingInt(e.button),
                else => 0,
            };
            put(u32,&out,16,detail); put(u32,&out,20,@backingInt(e.root_window));
            mods(&out,60,state_bits(e.state)); put(u32,&out,80,buttons(state_bits(e.state)));
        },
        else => return,
    }
    put(i32,&out,32,fp(root_pos[0])); put(i32,&out,36,fp(root_pos[1]));
    put(u16,&out,48,1); put(u16,&out,52,device(code));
    if (motion) {
        put(u16,&out,50,1); put(u32,&out,84,3);
        put(i32,&out,88,root_pos[0]); put(i32,&out,96,root_pos[1]);
    }
    var cur: ?*phx.Window = source;
    var child: x11.WindowId = .none;
    while (cur) |w| {
        const abs = w.get_absolute_position();
        put(u32,&out,24,@backingInt(w.id)); put(u32,&out,28,@backingInt(child));
        put(i32,&out,40,fp(root_pos[0]-abs[0])); put(i32,&out,44,fp(root_pos[1]-abs[1]));
        var delivered = false;
        for (w.extension_event_listeners.items) |l| {
            if (l.extension_major_opcode != .xinput or !mask_matches(l.xi_masks,code)) continue;
            l.client.write_raw_generic_event(out[0..end]) catch continue;
            delivered = true;
        }
        if (delivered) return;
        child = w.id; cur = w.parent;
    }
}
pub fn crossing(w: *phx.Window,ev: *phx.event.Event) void {
    var out: [76]u8 = @splat(0); // xXIEnterEvent (72) + mask
    out[0]=35; out[1]=opcode; put(u32,&out,4,11); put(u16,&out,8,@backingInt(ev.any.code));
    put(u16,&out,10,pointer); put(u16,&out,16,pointer);
    switch (ev.any.code) {
        inline .enter_notify,.leave_notify => |tag| {
            const e = @field(ev,@tagName(tag));
            put(u32,&out,12,@backingInt(e.time)); out[18]=@backingInt(e.mode); out[19]=@backingInt(e.detail);
            put(u32,&out,20,@backingInt(e.root_window)); put(u32,&out,24,@backingInt(e.event)); put(u32,&out,28,@backingInt(e.child_window));
            put(i32,&out,32,fp(e.root_x)); put(i32,&out,36,fp(e.root_y)); put(i32,&out,40,fp(e.event_x)); put(i32,&out,44,fp(e.event_y));
            out[48]=1; out[49]=@intFromBool(e.same_screen_focus.focus); put(u16,&out,50,1);
            mods(&out,52,state_bits(e.state)); put(u32,&out,72,buttons(state_bits(e.state)));
        },
        else => return,
    }
    for (w.extension_event_listeners.items) |l| {
        if (l.extension_major_opcode != .xinput or !mask_matches(l.xi_masks,ev.any.code)) continue;
        l.client.write_raw_generic_event(&out) catch continue;
    }
}
