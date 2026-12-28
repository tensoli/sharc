const std = @import("std");

pub fn addTests(b: *std.Build, compiler: std.Build.LazyPath, suite: *std.Build.Step) void {
    const step = b.step("test-sharc", "Compare native and emulated SHARC functions");
    const standalone = b.step("test-sharc-standalone", "Check SHARC code generation without the emulator");
    suite.dependOn(step);
    const forward = b.addSystemCommand(&.{
        "sh",            "-c",
        \\set -eu
        \\mkdir -p "$2"
        \\printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$@"' 'exit 37' > "$2/zig"
        \\chmod +x "$2/zig"
        \\PATH="$2" exec "$1" build install '-Dname=two words' -- --verbose
        ,
        "forward-build",
    });
    forward.addFileArg(compiler);
    _ = forward.addOutputDirectoryArg("host");
    forward.expectStdOutEqual("build\ninstall\n-Dname=two words\n--\n--verbose\n");
    forward.expectStdErrEqual("");
    forward.expectExitCode(37);
    standalone.dependOn(&forward.step);
    const missing = command(b, compiler);
    missing.addArg("build");
    missing.setEnvironmentVariable("PATH", "/nonexistent");
    missing.expectExitCode(1);
    missing.expectStdErrMatch("sharc-zig build requires standard Zig");
    standalone.dependOn(&missing.step);
    const linked = b.createModule(.{ .root_source_file = b.path("src/linker_test.zig"), .target = b.graph.host });
    for ([_][]const u8{ "caller", "callee" }) |name| {
        const run = command(b, compiler);
        run.addArg("build-obj");
        run.addFileArg(b.path(b.fmt("test/firmware/{s}.zig", .{name})));
        run.addArgs(&.{ "-target", "sharc-freestanding", "-ofmt=elf" });
        const file = b.fmt("{s}.o", .{name});
        linked.addAnonymousImport(file, .{ .root_source_file = run.addPrefixedOutputFileArg("-femit-bin=", file) });
    }
    suite.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = linked })).step);
    step.dependOn(standalone);
    const isa = b.path("src/isa/instruction.zig");
    const isa_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = isa, .target = b.graph.host }) });
    standalone.dependOn(&b.addRunArtifact(isa_tests).step);
    const fixtures = [_][]const u8{
        "shifts",     "signed_math",     "extend",            "unsigned_float", "unsigned_trunc", "divide",      "ratio",      "magnitude",
        "target",     "expression",      "branch",            "unsigned",       "loop",           "nested",      "memory",     "pointer",
        "advance",    "volatile",        "fixed",             "store",          "calls",          "recursive",   "call_store", "dot",
        "scale",      "order",           "truncate",          "range",          "stride",         "records",     "globals",    "table",
        "pressure",   "frame",           "scratch",           "decimate",       "stride3",        "system_bits", "delay",      "bulk",
        "quotient",   "quotient_live",   "fill",              "bit_fields",     "unsigned_order", "negate",      "permute",    "constant_arg",
        "intrinsics", "intrinsic_delay", "constant_dividend", "bindings",       "escaping",
    };
    const names = fixtures ++ [_][]const u8{ "api", "named", "shared", "transfer" };
    const options = b.addOptions();
    options.addOption([]const []const u8, "names", &names);
    for ([_][]const u8{ "Debug", "ReleaseSmall" }) |mode| {
        const checks = b.createModule(.{
            .root_source_file = b.path("test/sharc/standalone.zig"),
            .target = b.graph.host,
        });
        checks.addAnonymousImport("isa", .{ .root_source_file = isa });
        checks.addOptions("fixtures", options);
        for ([_][]const u8{ "shared", "table", "external", "api", "transfer", "alias", "sections" }) |name| {
            const run = command(b, compiler);
            run.setName(b.fmt("SHARC ELF {s} {s}", .{ mode, name }));
            run.addArg("build-obj");
            run.addFileArg(b.path(b.fmt("test/sharc/{s}.zig", .{name})));
            run.addArgs(&.{ "-target", "sharc-freestanding", "-ofmt=elf", b.fmt("-O{s}", .{mode}) });
            const file = b.fmt("{s}.o", .{name});
            checks.addAnonymousImport(file, .{ .root_source_file = run.addPrefixedOutputFileArg("-femit-bin=", file) });
        }
        const root = b.createModule(.{
            .root_source_file = b.path("src/compiler_test.zig"),
            .target = b.graph.host,
        });
        root.addAnonymousImport("native", .{ .root_source_file = b.path("test/sharc/native.zig") });
        for (names) |name| {
            const bin = if (std.mem.eql(u8, name, "target")) "add.bin" else b.fmt("{s}.bin", .{name});
            const named = std.mem.eql(u8, name, "named");
            const source = if (named) "api" else name;
            const shared = std.mem.eql(u8, name, "shared");
            const has_map = shared or std.mem.eql(u8, source, "api") or std.mem.eql(u8, name, "transfer");
            const has_dm = shared or std.mem.eql(u8, name, "globals") or std.mem.eql(u8, name, "table");
            const run = command(b, compiler);
            run.setName(b.fmt("SHARC {s} {s}", .{ mode, name }));
            run.addArg("build-obj");
            run.addFileArg(b.path(b.fmt("test/sharc/{s}.zig", .{source})));
            run.addArgs(&.{ "-target", "sharc-freestanding", "-mcpu=adsp21065l", "-fno-llvm", b.fmt("-O{s}", .{mode}) });
            if (named) run.addArg("-fentry=reset");
            const output = if (has_dm or has_map) blk: {
                if (has_dm) run.addArg("--global-base=4096");
                const dir = run.addOutputDirectoryArg2(name, .{ .prefix = "-femit-bin=", .suffix = b.fmt("/{s}", .{bin}) });
                if (has_dm) {
                    const dm = b.fmt("{s}.dm", .{bin});
                    for ([_]*std.Build.Module{ root, checks }) |module| module.addAnonymousImport(dm, .{ .root_source_file = dir.path(b, dm) });
                }
                if (has_map) {
                    const map = b.fmt("{s}.map.yaml", .{bin});
                    for ([_]*std.Build.Module{ root, checks }) |module| module.addAnonymousImport(map, .{ .root_source_file = dir.path(b, map) });
                }
                break :blk dir.path(b, bin);
            } else run.addPrefixedOutputFileArg("-femit-bin=", bin);
            root.addAnonymousImport(bin, .{ .root_source_file = output });
            checks.addAnonymousImport(bin, .{ .root_source_file = output });
        }
        const emitted = b.addTest(.{ .name = b.fmt("sharc-standalone-{s}", .{mode}), .root_module = checks });
        standalone.dependOn(&b.addRunArtifact(emitted).step);
        const tests = b.addTest(.{ .name = b.fmt("sharc-{s}", .{mode}), .root_module = root });
        step.dependOn(&b.addRunArtifact(tests).step);
    }
    const Failure = struct { source: []const u8, option: ?[]const u8 = null, diagnostic: []const u8 };
    for ([_]Failure{
        .{ .source = "api", .option = "-fentry=missing", .diagnostic = "unknown SHARC entry 'missing'" },
        .{ .source = "external", .diagnostic = "SHARC raw output cannot resolve external calls" },
        .{ .source = "invalid_asm", .diagnostic = "unsupported SHARC assembly" },
        .{ .source = "invalid_astat", .diagnostic = "SHARC ASTAT only supports FLAG0" },
        .{ .source = "table", .diagnostic = "SHARC data requires --global-base" },
        .{ .source = "table", .option = "--global-base=4097", .diagnostic = "nonzero four-byte aligned 32-bit global base" },
        .{ .source = "table", .option = "--global-base=4294967292", .diagnostic = "SHARC data exceeds 32-bit byte addressing" },
        .{ .source = "interrupt_arg", .diagnostic = "parameters are not allowed with 'sharc_interrupt'" },
        .{ .source = "interrupt_result", .diagnostic = "SHARC interrupt handler must return 'void'" },
    }) |case| {
        const run = command(b, compiler);
        run.setName(b.fmt("SHARC diagnostic: {s}", .{case.diagnostic}));
        run.addArg("build-obj");
        run.addFileArg(b.path(b.fmt("test/sharc/{s}.zig", .{case.source})));
        if (case.option) |option| run.addArg(option);
        run.addArgs(&.{ "-target", "sharc-freestanding" });
        _ = run.addPrefixedOutputFileArg("-femit-bin=", "invalid.bin");
        run.expectExitCode(1);
        run.expectStdErrMatch(case.diagnostic);
        standalone.dependOn(&run.step);
    }
}

fn command(b: *std.Build, compiler: std.Build.LazyPath) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, "sharc-zig");
    run.addFileArg(compiler);
    return run;
}
