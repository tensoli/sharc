const CodeGen = @import("CodeGen.zig");
const calls = @import("calls.zig");
const Error = @import("../../link.zig").Error;

const special = [_]u8{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x20, 0x7e, 0x7c };
const words: i32 = 16 + special.len;

pub fn wrap(cg: *CodeGen) Error!void {
    var body = cg.mir.instructions;
    defer body.deinit(cg.zcu.gpa);
    cg.mir.instructions = .empty;
    try calls.adjust(cg, -words);
    for (0..16) |i| try calls.stackAccess(cg, @intCast(i), @intCast(i + 1), true);
    for (special, 17..) |reg, slot| {
        try cg.emit(.{ .move = .{ .dst = 0, .src = reg } });
        try calls.stackAccess(cg, 0, @intCast(slot), true);
    }

    const start = cg.mir.instructions.items.len;
    for (cg.mir.calls.items) |*call| call.site += start;
    for (cg.mir.addresses.items) |*addr| addr.site += start;
    for (body.items) |inst| {
        if (inst == .ret) {
            const site = try cg.jump(.always);
            try cg.patchJump(site, start + body.items.len);
        } else try cg.emit(inst);
    }

    for (special, 17..) |reg, slot| {
        try calls.stackAccess(cg, 0, @intCast(slot), false);
        try cg.emit(.{ .move = .{ .dst = reg, .src = 0 } });
    }
    for (0..16) |i| try calls.stackAccess(cg, @intCast(i), @intCast(i + 1), false);
    try calls.adjust(cg, words);
    try cg.emit(.{ .ret = .{ .kind = .rti } });
}
