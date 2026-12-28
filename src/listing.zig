const std = @import("std");
const Instruction = @import("isa/instruction.zig").Instruction;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const Segment = struct {
    base: u32,
    code: []const u8,

    fn before(_: void, a: Segment, b: Segment) bool {
        return a.base < b.base;
    }

    pub fn ordered(items: []Segment) ![]const Segment {
        if (items.len == 0) return error.NoProgram;
        std.mem.sort(Segment, items, {}, before);
        var end: usize = 0;
        for (items) |seg| {
            if (seg.base < end) return error.OverlappingProgramSegments;
            end = seg.base + seg.code.len / 6;
        }
        return items;
    }

    pub fn word(seg: Segment, pc: u32) u48 {
        return std.mem.readInt(u48, seg.code[(pc - seg.base) * 6 ..][0..6], .little);
    }
};

const Reference = struct {
    target: u32,
    source: u32,
    kind: enum { call, read, write, immediate },

    fn before(_: void, a: Reference, b: Reference) bool {
        if ((a.kind == .call) != (b.kind == .call)) return a.kind == .call;
        if (a.target != b.target) return a.target < b.target;
        return a.source < b.source;
    }
};

const Names = std.AutoHashMapUnmanaged(u32, []const u8);
pub const Index = struct {
    arena: Allocator,
    names: Names = .empty,
    data: Names = .empty,
    targets: std.AutoHashMapUnmanaged(u32, void) = .empty,
    refs: std.ArrayList(Reference) = .empty,
    heap: ?u32 = null,

    fn target(self: *Index, pc: u32, addr: u32, call: bool) !void {
        try self.targets.put(self.arena, addr, {});
        if (call) try self.refs.append(self.arena, .{ .target = addr, .source = pc, .kind = .call });
    }

    fn relative(pc: u32, off: i24) u32 {
        return (pc +% @as(u24, @bitCast(off))) & 0xffffff;
    }

    pub fn scan(self: *Index, segments: []const Segment) !void {
        for (segments) |seg| {
            const count = seg.code.len / 6;
            if (count >= 9 and seg.word(seg.base + 3) == 0x7365675f6865 and seg.word(seg.base + 4) == 0x6170ffffffff)
                self.heap = seg.base;
            for (0..count) |i| {
                const pc = seg.base + @as(u32, @intCast(i));
                if (self.isData(pc)) continue;
                const inst = Instruction.decode(seg.word(pc)) catch continue;
                switch (inst) {
                    .branch => |b| try self.target(pc, switch (b.target) {
                        .absolute => |a| a,
                        .relative => |o| relative(pc, o),
                    }, b.kind == .call),
                    .branch_compute => |b| if (b.target == .relative) try self.target(pc, relative(pc, b.target.relative), b.call),
                    .cjump => |a| try self.target(pc, a, true),
                    inline .conditional_loop, .counted_loop, .register_loop => |l| try self.target(pc, relative(pc, l.offset), false),
                    .direct => |a| if (a.space == .dm) try self.refs.append(self.arena, .{
                        .source = pc,
                        .target = a.address,
                        .kind = if (a.direction == .load) .read else .write,
                    }),
                    .immediate => |a| if (self.data.contains(a.value)) try self.refs.append(self.arena, .{ .source = pc, .target = a.value, .kind = .immediate }),
                    else => {},
                }
            }
        }
        std.mem.sort(Reference, self.refs.items, {}, Reference.before);
    }

    pub fn isData(self: *const Index, pc: u32) bool {
        const base = self.heap orelse return false;
        return pc >= base and pc < base + 9;
    }

    pub fn label(self: *const Index, out: *Writer, pc: u32) !void {
        if (self.names.get(pc)) |name| {
            try out.print("{s}:\n", .{name});
        } else if (self.targets.contains(pc)) try out.print("loc_{X:0>6}:\n", .{pc});
    }

    pub fn references(self: *const Index, out: *Writer) !void {
        var previous: ?Reference = null;
        for (self.refs.items) |ref| {
            const pm = ref.kind == .call;
            if (previous == null or previous.?.target != ref.target or (previous.?.kind == .call) != pm) {
                if (previous != null) try out.writeByte('\n');
                const name = if (pm) self.names.get(ref.target) else self.data.get(ref.target);
                try out.print("{s} {X:0>6} {s}", .{ if (pm) "PM" else "DM", ref.target, name orelse "" });
            }
            const prefix: []const u8 = switch (ref.kind) {
                .call => "",
                .read => "R",
                .write => "W",
                .immediate => "I",
            };
            try out.print(" {s}{X:0>6}", .{ prefix, ref.source });
            previous = ref;
        }
        if (previous != null) try out.writeByte('\n');
    }
};

test "direct call and data references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: Index = .{ .arena = arena.allocator() };
    var code: [18]u8 = undefined;
    for ([_]u48{ 0x06be00008102, 0x10020000c01f, 0x11020000c01f }, 0..) |v, i| std.mem.writeInt(u48, code[i * 6 ..][0..6], v, .little);
    try index.scan(&.{.{ .base = 0x8100, .code = &code }});
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    try index.label(&out, 0x8102);
    try index.references(&out);
    try std.testing.expectEqualStrings("loc_008102:\nPM 008102  008100\nDM 00C01F  R008101 W008102\n", out.buffered());
}
