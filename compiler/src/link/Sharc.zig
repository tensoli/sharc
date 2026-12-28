const std = @import("std");
const Compilation = @import("../Compilation.zig");
const InternPool = @import("../InternPool.zig");
const Zcu = @import("../Zcu.zig");
const codegen = @import("../codegen.zig");
const link = @import("../link.zig");
const Sharc = @This();
const Mir = @import("../codegen/sharc/CodeGen.zig").Mir;
const Nav = InternPool.Nav.Index;
const Value = @import("../Value.zig");
const Object = @import("Sharc/Object.zig");

base: link.File,
functions: std.array_hash_map.Auto(Nav, Mir) = .empty,
exports: std.array_hash_map.Auto(InternPool.NullTerminatedString, Nav) = .empty,
entry_name: ?[]const u8,
global_base: ?u64,

pub const open = createEmpty;

pub fn createEmpty(
    arena: std.mem.Allocator,
    comp: *Compilation,
    emit: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Sharc {
    const self = try arena.create(Sharc);
    self.* = .{ .entry_name = if (options.entry == .named) options.entry.named else null, .global_base = options.global_base, .base = .{
        .tag = .sharc,
        .comp = comp,
        .emit = emit,
        .gc_sections = false,
        .print_gc_sections = false,
        .stack_size = 0,
        .allow_shlib_undefined = false,
        .file = try emit.root_dir.handle.createFile(comp.io, emit.sub_path, .{ .read = true }),
        .build_id = options.build_id,
    } };
    return self;
}

pub fn deinit(self: *Sharc) void {
    const gpa = self.base.comp.gpa;
    for (self.functions.values()) |*mir| mir.deinit(gpa);
    self.functions.deinit(gpa);
    self.exports.deinit(gpa);
}

pub fn updateFunc(self: *Sharc, pt: Zcu.PerThread, index: InternPool.Index, mir: *codegen.AnyMir) !void {
    const owner = pt.zcu.funcInfo(index).owner_nav;
    const entry = try self.functions.getOrPut(pt.zcu.gpa, owner);
    if (entry.found_existing) entry.value_ptr.deinit(pt.zcu.gpa);
    entry.value_ptr.* = mir.sharc;
    mir.sharc = .{};
}

pub fn updateNav(_: *Sharc, _: Zcu.PerThread, _: InternPool.Nav.Index) !void {}

pub fn updateLineNumber(_: *Sharc, _: Zcu.PerThread, _: InternPool.TrackedInst.Index, _: u32) !void {}

pub fn deleteExport(self: *Sharc, _: Zcu.Exported, name: InternPool.NullTerminatedString) void {
    _ = self.exports.swapRemove(name);
}

pub fn updateExports(self: *Sharc, pt: Zcu.PerThread, indices: []const Zcu.Export.Index) !void {
    for (indices) |index| {
        const exp = index.ptr(pt.zcu);
        const func = switch (exp.exported) {
            .nav => |nav| pt.zcu.navValue(nav).getFunction(pt.zcu),
            .uav => null,
        } orelse return self.base.comp.link_diags.fail("SHARC requires function exports", .{});
        const entry = try self.exports.getOrPut(pt.zcu.gpa, exp.opts.name);
        if (entry.found_existing and entry.value_ptr.* != func.owner_nav)
            return self.base.comp.link_diags.fail("duplicate SHARC export '{s}'", .{exp.opts.name.toSlice(&pt.zcu.intern_pool)});
        entry.value_ptr.* = func.owner_nav;
    }
}

const Export = struct {
    name: []const u8,
    nav: Nav,
    first: bool,

    fn before(_: void, a: Export, b: Export) bool {
        if (a.first != b.first) return a.first;
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

fn orderedExports(self: *Sharc, arena: std.mem.Allocator) link.Error![]Export {
    const comp = self.base.comp;
    if (self.exports.count() == 0)
        return comp.link_diags.fail("SHARC requires at least one exported function", .{});
    const result = try arena.alloc(Export, self.exports.count());
    for (result, self.exports.keys(), self.exports.values()) |*exp, key, nav| {
        const name = key.toSlice(&comp.zcu.?.intern_pool);
        if (comp.zcu.?.getTarget().ofmt == .raw and result.len > 1 and !std.unicode.utf8ValidateSlice(name))
            return comp.link_diags.fail("SHARC export map requires UTF-8 symbol names", .{});
        exp.* = .{ .name = name, .nav = nav, .first = if (self.entry_name) |entry| std.mem.eql(u8, entry, name) else false };
    }
    std.mem.sort(Export, result, {}, Export.before);
    if (self.entry_name != null and !result[0].first)
        return comp.link_diags.fail("unknown SHARC entry '{s}'", .{self.entry_name.?});
    return result;
}

fn writeSidecar(self: *Sharc, arena: std.mem.Allocator, suffix: []const u8, data: []const u8) link.Error!void {
    const emit = self.base.emit;
    const comp = self.base.comp;
    const path = try std.fmt.allocPrint(arena, "{s}{s}", .{ emit.sub_path, suffix });
    emit.root_dir.handle.writeFile(comp.io, .{ .sub_path = path, .data = data }) catch |err|
        return comp.link_diags.fail("writing SHARC file '{s}' failed: {t}", .{ path, err });
}

pub fn loadInput(self: *Sharc, _: link.Input) !void {
    return self.base.comp.link_diags.fail("SHARC build-obj does not support object inputs", .{});
}

const Image = struct {
    bytes: std.ArrayList(u8) = .empty,
    symbols: std.array_hash_map.Auto(Mir.Symbol, u32) = .empty,

    fn address(image: *Image, self: *Sharc, arena: std.mem.Allocator, symbol: Mir.Symbol) link.Error!u32 {
        const comp = self.base.comp;
        const relocatable = comp.zcu.?.getTarget().ofmt == .elf;
        const base = if (relocatable) 0 else self.global_base orelse return comp.link_diags.fail("SHARC data requires --global-base=<byte address>", .{});
        if ((!relocatable and base == 0) or base > 0xffffffff or base % 4 != 0)
            return comp.link_diags.fail("SHARC requires a nonzero four-byte aligned 32-bit global base", .{});
        const entry = try image.symbols.getOrPut(arena, symbol);
        if (entry.found_existing) return entry.value_ptr.*;
        const zcu = comp.zcu.?;
        const value = switch (symbol) {
            .nav => |nav| blk: {
                const resolved = zcu.intern_pool.getNav(nav).resolved.?;
                if (resolved.@"threadlocal" or (resolved.@"align".toByteUnits() orelse 4) > 4)
                    return comp.link_diags.fail("SHARC data requires non-threadlocal globals with at most four-byte alignment", .{});
                break :blk zcu.navValue(nav);
            },
            .constant => |idx| Value.fromInterned(idx),
        };
        if (value.toIntern() == .none or zcu.intern_pool.indexToKey(value.toIntern()) == .@"extern")
            return comp.link_diags.fail("SHARC requires a global definition", .{});
        const ty = value.typeOf(zcu);
        switch (ty.zigTypeTag(zcu)) {
            .int, .float, .array, .@"struct" => {},
            else => return comp.link_diags.fail("unsupported SHARC global type", .{}),
        }
        const size = ty.abiSize(zcu);
        const start = base + image.bytes.items.len;
        if (size == 0 or size % 4 != 0 or ty.abiAlignment(zcu).toByteUnits().? != 4)
            return comp.link_diags.fail("SHARC globals require four-byte word layout", .{});
        if (size > 0x100000000 - start or (relocatable and size + start > 0xffffffff))
            return comp.link_diags.fail("SHARC data exceeds 32-bit byte addressing", .{});
        const bytes = try image.bytes.addManyAsSlice(arena, @intCast(size));
        if (relocatable and symbol == .nav and !zcu.intern_pool.getNav(symbol.nav).resolved.?.@"const" and value.isUndef(zcu)) {
            entry.value_ptr.* = @intCast(start);
            return entry.value_ptr.*;
        }
        value.writeToMemory(zcu, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return comp.link_diags.fail("unsupported SHARC initializer: {t}", .{err}),
        };
        entry.value_ptr.* = @intCast(start);
        return entry.value_ptr.*;
    }
};

const Starts = std.array_hash_map.Auto(Nav, usize);

fn emitObject(
    self: *Sharc,
    arena: std.mem.Allocator,
    exports: []const Export,
    starts: *const Starts,
    exported_count: usize,
    text: []const u8,
    image: *const Image,
    imports: []const Nav,
) link.Error![]const u8 {
    const comp = self.base.comp;
    const ip = &comp.zcu.?.intern_pool;
    var obj = try Object.init(arena);
    const locations = try arena.alloc(Object.Location, starts.count());
    for (starts.keys(), starts.values(), locations, 0..) |nav, pc, *location, i| {
        const decl = ip.getNav(nav).resolved.?;
        const name = decl.@"linksection".toSlice(ip) orelse ".text";
        const code = if (name[0] == '.') std.meta.stringToEnum(Object.Code, name[1..]) else null;
        const section = code orelse return comp.link_diags.fail("unsupported SHARC code section '{s}'", .{name});
        if (section == .@"vectors.sport1" or section == .@"vectors.irq2") {
            const ty = @import("../Type.zig").fromInterned(decl.type);
            if (i >= exported_count or comp.zcu.?.typeToFunc(ty).?.cc != .sharc_interrupt)
                return comp.link_diags.fail("SHARC vector section '{s}' requires an exported sharc_interrupt handler", .{name});
        }
        const size = self.functions.get(nav).?.instructions.items.len * 6;
        location.* = try obj.addCode(section, text[pc * 6 ..][0..size]);
    }
    var functions: std.array_hash_map.Auto(Nav, u24) = .empty;
    for (starts.keys()[exported_count..], locations[exported_count..]) |nav, location| {
        const name = ip.getNav(nav).fqn.toSlice(ip);
        const index = try obj.function(name, location, self.functions.get(nav).?.instructions.items.len, .LOCAL);
        try functions.put(arena, nav, index);
    }
    const data_start = obj.symbolCount();
    for (image.symbols.keys(), image.symbols.values(), 0..) |symbol, offset, i| {
        const end = if (i + 1 < image.symbols.count()) image.symbols.values()[i + 1] else image.bytes.items.len;
        const name = switch (symbol) {
            .nav => |nav| ip.getNav(nav).fqn.toSlice(ip),
            .constant => "",
        };
        const immutable = switch (symbol) {
            .nav => |nav| ip.getNav(nav).resolved.?.@"const",
            .constant => true,
        };
        const uninitialized = symbol == .nav and !immutable and comp.zcu.?.navValue(symbol.nav).isUndef(comp.zcu.?);
        try obj.data(name, image.bytes.items[offset..end], immutable, uninitialized);
    }
    obj.first_global = obj.symbolCount();
    for (exports) |exp| {
        const index = try obj.function(exp.name, locations[starts.getIndex(exp.nav).?], self.functions.get(exp.nav).?.instructions.items.len, .GLOBAL);
        try functions.put(arena, exp.nav, index);
    }
    for (imports) |nav| {
        const index = try obj.function(ip.getNav(nav).name.toSlice(ip), null, 0, .GLOBAL);
        try functions.put(arena, nav, index);
    }
    for (starts.keys(), locations) |nav, location| {
        const mir = self.functions.get(nav).?;
        for (mir.addresses.items) |addr| {
            const index = data_start + image.symbols.getIndex(addr.symbol).?;
            try obj.relocate(location, addr.site, @intCast(index), .dm32, @bitCast(addr.offset));
        }
        for (mir.calls.items) |call|
            try obj.relocate(location, call.site, functions.get(call.target).?, .pcrel24, 0);
    }
    return obj.finish() catch |err| switch (err) {
        error.Overflow => comp.link_diags.fail("SHARC ELF object exceeds 32-bit file offsets", .{}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn flush(self: *Sharc, arena: std.mem.Allocator, _: Zcu.PerThread.Id, _: std.Progress.Node) link.Error!void {
    const comp = self.base.comp;
    const relocatable = comp.zcu.?.getTarget().ofmt == .elf;
    const exports = try self.orderedExports(arena);
    var starts: Starts = .empty;
    var imports: std.array_hash_map.Auto(Nav, void) = .empty;
    for (exports) |exp| {
        if (relocatable and !exp.first) {
            const ip = &comp.zcu.?.intern_pool;
            const name = ip.getNav(exp.nav).name;
            if (self.exports.get(name) == exp.nav and !std.mem.eql(u8, exp.name, name.toSlice(ip))) continue;
        }
        _ = try starts.getOrPut(arena, exp.nav);
    }
    const exported_count = starts.count();
    var words: usize = 0;
    var i: usize = 0;
    while (i < starts.count()) : (i += 1) {
        const mir = self.functions.get(starts.keys()[i]) orelse
            return comp.link_diags.fail("SHARC requires a definition for each reachable function", .{});
        starts.values()[i] = words;
        words += mir.instructions.items.len;
        if (words > 1 << 24) return comp.link_diags.fail("SHARC program exceeds 24-bit PM addressing", .{});
        for (mir.calls.items) |call| {
            if (relocatable and comp.zcu.?.intern_pool.getNav(call.target).resolved.?.is_extern_decl) {
                try imports.put(arena, call.target, {});
            } else _ = try starts.getOrPut(arena, call.target);
        }
    }

    const bytes = try arena.alloc(u8, words * 6);
    var image: Image = .{};
    for (starts.keys(), starts.values()) |nav, base| {
        const mir = self.functions.get(nav).?;
        for (mir.addresses.items) |addr| {
            const start = try image.address(self, arena, addr.symbol);
            if (!relocatable) mir.instructions.items[addr.site].immediate.value = start +% addr.offset;
        }
        for (mir.calls.items) |call| {
            if (relocatable) continue;
            const dst: i64 = @intCast(starts.get(call.target).?);
            const src: i64 = @intCast(base + call.site);
            mir.instructions.items[call.site].branch.target.relative = std.math.cast(i24, dst - src) orelse
                return comp.link_diags.fail("SHARC call exceeds signed 24-bit displacement", .{});
        }
        for (mir.instructions.items, base..) |inst, pc| {
            std.mem.writeInt(u48, bytes[pc * 6 ..][0..6], inst.encode(), .little);
        }
    }
    const output = if (relocatable) blk: {
        if (@as(u64, starts.count()) - exported_count + exports.len + imports.count() + image.symbols.count() > 0xffffff)
            return comp.link_diags.fail("SHARC ELF relocation symbol index exceeds 24 bits", .{});
        break :blk try self.emitObject(arena, exports, &starts, exported_count, bytes, &image, imports.keys());
    } else bytes;
    const file = self.base.file.?;
    file.writePositionalAll(comp.io, output, 0) catch |err|
        return comp.link_diags.fail("writing SHARC instructions failed: {t}", .{err});
    file.setLength(comp.io, output.len) catch |err|
        return comp.link_diags.fail("setting SHARC output size failed: {t}", .{err});
    if (relocatable) return;
    if (image.bytes.items.len != 0) try self.writeSidecar(arena, ".dm", image.bytes.items);
    if (exports.len > 1) {
        var map: std.ArrayList(u8) = .empty;
        for (exports) |exp| {
            const quoted = try std.json.Stringify.valueAlloc(arena, exp.name, .{});
            try map.print(arena, "{s}: {d}\n", .{ quoted, starts.get(exp.nav).? });
        }
        try self.writeSidecar(arena, ".map.yaml", map.items);
    }
}
