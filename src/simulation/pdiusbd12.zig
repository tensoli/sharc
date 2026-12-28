const std = @import("std");
const Device = @This();
const Packet = struct {
    bytes: [66]u8 = @splat(0),
    full: bool = false,
    stalled: bool = false,
};
packets: [6]Packet = @splat(.{}),
selected: u8 = 0,
opcode: u8 = 0,
position: usize = 0,
pending: u8 = 0,
setup: bool = false,
connected: bool = false,
address: u8 = 0,
enabled: bool = false,

pub fn send(d: *Device, ep: u8, bytes: []const u8, setup: bool) !void {
    if (ep >= 6 or ep % 2 != 0 or bytes.len > if (ep == 4) @as(usize, 64) else 16) return error.InvalidPacket;
    const p = &d.packets[ep];
    if (setup) {
        d.packets[0] = .{};
        d.packets[1] = .{};
    }
    if (p.full or p.stalled) return error.EndpointBusy;
    p.bytes[1] = @intCast(bytes.len);
    @memcpy(p.bytes[2..][0..bytes.len], bytes);
    p.full = true;
    d.setup = setup;
    d.pending |= @as(u8, 1) << @intCast(ep);
}

pub fn receive(d: *Device, ep: u8, out: []u8) !usize {
    if (ep >= 6 or ep % 2 == 0) return error.InvalidEndpoint;
    const p = &d.packets[ep];
    if (p.stalled) return error.Stall;
    if (!p.full) return error.EmptyEndpoint;
    const n = p.bytes[1];
    if (n > 64 or n > out.len) return error.InvalidLength;
    @memcpy(out[0..n], p.bytes[2..][0..n]);
    p.full = false;
    d.pending |= @as(u8, 1) << @intCast(ep);
    return n;
}

pub fn access(d: *Device, command: bool, write: ?u32) !u8 {
    const p = &d.packets[d.selected];
    if (command) {
        d.opcode = @truncate(write orelse return error.InvalidPort);
        d.position = 0;
        switch (d.opcode) {
            0...5 => d.selected = d.opcode,
            0xf2 => p.full = false,
            0xfa => p.full = true,
            else => {},
        }
        return 0;
    }
    const i = d.position;
    d.position += 1;
    if (write) |value| {
        const v: u8 = @truncate(value);
        switch (d.opcode) {
            0xf0 => if (i < p.bytes.len) {
                p.bytes[i] = v;
            } else return error.InvalidPacket,
            0xf3 => if (i == 0) {
                d.connected = v & 16 != 0;
            },
            0xd0 => d.address = v & 127,
            0xd8 => d.enabled = v & 1 != 0,
            0x40...0x45 => d.packets[d.opcode - 0x40].stalled = v & 1 != 0,
            else => {},
        }
        return 0;
    }
    return switch (d.opcode) {
        0...5 => @as(u8, @intFromBool(p.full)) | (@as(u8, @intFromBool(p.stalled)) << 1),
        0x40...0x45 => blk: {
            const ep = d.opcode - 0x40;
            d.pending &= ~(@as(u8, 1) << @intCast(ep));
            break :blk if (ep == 0 and d.setup) 32 else 0;
        },
        0xf4 => if (i == 0) d.pending else 0,
        0xf0 => if (i < p.bytes.len) p.bytes[i] else return error.InvalidPacket,
        else => 0,
    };
}

test "setup status, FIFO and control IN completion" {
    var d: Device = .{};
    try d.send(0, &.{ 0x80, 6 }, true);
    _ = try d.access(true, 0x40);
    try std.testing.expectEqual(32, try d.access(false, null));
    try std.testing.expectEqual(0, d.pending);
    _ = try d.access(true, 1);
    _ = try d.access(true, 0xf0);
    for ([_]u8{ 0, 1, 42 }) |v| _ = try d.access(false, v);
    _ = try d.access(true, 0xfa);
    var result: [1]u8 = undefined;
    try std.testing.expectEqual(1, try d.receive(1, &result));
    try std.testing.expectEqual(42, result[0]);
    try std.testing.expectEqual(2, d.pending);
}
