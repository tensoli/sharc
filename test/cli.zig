const std = @import("std");
const Build = std.Build;
const Tool = Build.Step.Compile;

fn failure(b: *Build, suite: *Build.Step, tool: *Tool, args: []const []const u8, message: []const u8) void {
    const run = b.addRunArtifact(tool);
    run.addArgs(args);
    run.expectExitCode(1);
    run.expectStdOutEqual("");
    run.expectStdErrEqual(b.fmt("{s}: error: {s}\n", .{ tool.name, message }));
    suite.dependOn(&run.step);
}

pub fn addTests(b: *Build, suite: *Build.Step, dis: *Tool, ld: *Tool) void {
    for ([_]*Tool{ dis, ld }) |tool| {
        for ([_][]const []const u8{ &.{}, &.{"-h"}, &.{"--help"} }) |args| {
            const run = b.addRunArtifact(tool);
            run.addArgs(args);
            run.expectStdOutMatch(b.fmt("Usage: {s} [options]", .{tool.name}));
            run.expectStdOutMatch("-h, --help");
            run.expectStdErrEqual("");
            suite.dependOn(&run.step);
        }
        failure(b, suite, tool, &.{"--unknown"}, "unknown option '--unknown'");
    }
    failure(b, suite, dis, &.{ "--start", "15" }, "missing input file");
    failure(b, suite, dis, &.{ "app.elf", "--start", "--end", "5" }, "missing value for '--start'");
    failure(b, suite, dis, &.{ "app.ldr", "--processor", "7" }, "invalid processor '7'; expected an ID from 0 to 6");
    failure(b, suite, dis, &.{ "app.elf", "--start", "x" }, "invalid value 'x' for '--start'; expected a word address from 0 to 0xffffff");
    failure(b, suite, ld, &.{ "app.o", "--output" }, "missing value for '--output'");
    failure(b, suite, ld, &.{ "app.o", "--output", "app.elf" }, "missing required option '--entry'");
    failure(b, suite, ld, &.{ "app.o", "--entry", "start", "--entry", "other" }, "option '--entry' specified more than once");
}
