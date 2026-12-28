const std = @import("std");

pub fn help(io: std.Io, args: []const []const u8, text: []const u8) !bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) break;
    } else if (args.len != 0) return false;
    try std.Io.File.stdout().writeStreamingAll(io, text);
    return true;
}

pub const Diagnostic = struct {
    tool: []const u8,
    option: []const u8 = "",
    value: []const u8 = "",
    path: ?[]const u8 = null,

    pub fn argument(args: []const []const u8, i: *usize) ![]const u8 {
        i.* += 1;
        if (i.* == args.len) return error.MissingArgument;
        const value = args[i.*];
        if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingArgument;
        return value;
    }

    pub fn number(self: *Diagnostic, comptime T: type, option: []const u8, value: []const u8) !T {
        self.option = option;
        self.value = value;
        return std.fmt.parseUnsigned(T, value, 0) catch return error.InvalidNumber;
    }

    fn fail(self: Diagnostic, comptime fmt: []const u8, args: anytype) u8 {
        std.debug.print("{s}: error: " ++ fmt ++ "\n", .{self.tool} ++ args);
        return 1;
    }

    pub fn report(self: Diagnostic, err: anyerror) u8 {
        return switch (err) {
            error.MissingInput => self.fail("missing input file", .{}),
            error.MultipleInputs => self.fail("unexpected second input file '{s}'", .{self.value}),
            error.UnknownOption => self.fail("unknown option '{s}'", .{self.option}),
            error.DuplicateOption => self.fail("option '{s}' specified more than once", .{self.option}),
            error.MissingArgument => self.fail("missing value for '{s}'", .{self.option}),
            error.MissingEntry => self.fail("missing required option '--entry'", .{}),
            error.MissingOutput => self.fail("missing required option '--output'", .{}),
            error.MissingProgramBase => self.fail("missing required option '--pm-base'", .{}),
            error.MissingDataBase => self.fail("missing required option '--dm-base'", .{}),
            error.InvalidNumber => self.fail("invalid value '{s}' for '{s}'; expected {s}", .{ self.value, self.option, expected(self.option) }),
            error.InvalidProcessor => self.fail("invalid processor '{s}'; expected an ID from 0 to 6", .{self.value}),
            error.InvalidRange => self.fail("expected 0 <= --start < --end <= 0x1000000", .{}),
            error.InvalidOutputExtension => self.fail("output file '{s}' must end in .elf or .bin", .{self.value}),
            error.ProcessorRequiresLoader => self.fail("'--processor' requires a PROM loader, but '{s}' is an ELF file", .{self.path.?}),
            error.ProcessorNotFound => self.fail("processor {s} is absent from '{s}'", .{ self.value, self.path.? }),
            error.UnknownEntry => self.fail("entry symbol '{s}' is not exported by the input objects", .{self.value}),
            error.NullDataBase => self.fail("'--dm-base' must be nonzero for objects with data", .{}),
            error.OutputIsInput => self.fail("output '{s}' would overwrite an input file", .{self.path.?}),
            else => {
                var buf: [256]u8 = undefined;
                const reason = describe(err, &buf);
                if (self.path) |path| return self.fail("'{s}': {s}", .{ path, reason });
                return self.fail("{s}", .{reason});
            },
        };
    }
};

fn expected(option: []const u8) []const u8 {
    if (std.mem.eql(u8, option, "--processor")) return "an ID from 0 to 6";
    if (std.mem.eql(u8, option, "--dm-base")) return "a word address from 0 to 0x3fffffff";
    if (std.mem.eql(u8, option, "--end")) return "a word address from 1 to 0x1000000";
    return "a word address from 0 to 0xffffff";
}

fn describe(err: anyerror, buf: []u8) []const u8 {
    switch (err) {
        error.FileNotFound => return "file not found",
        error.AccessDenied, error.PermissionDenied => return "permission denied",
        error.IsDir => return "expected a file, found a directory",
        error.InvalidElf => return "expected a little-endian SHARC ELF32 executable",
        error.TruncatedElf => return "truncated ELF file",
        error.InvalidSharcObject => return "expected a relocatable SHARC ELF32 object",
        error.InvalidHalfword => return "expected a SHARC ELF executable or PROM loader (Intel HEX or hexadecimal halfwords)",
        error.TruncatedDirectory => return "incomplete PROM loader directory",
        error.EmptyLoader => return "empty input file",
        error.NoProgram => return "no executable program segments",
        error.UndefinedSymbol => return "undefined symbol; include the object that exports it",
        error.DuplicateExport => return "multiple input objects export the same symbol",
        else => {},
    }
    const name = @errorName(err);
    var len: usize = 0;
    for (name, 0..) |c, i| {
        if (len + 2 > buf.len) return name;
        if (i != 0 and std.ascii.isUpper(c) and std.ascii.isLower(name[i - 1])) {
            buf[len] = ' ';
            len += 1;
        }
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    return buf[0..len];
}
