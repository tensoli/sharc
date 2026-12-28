const std = @import("std");

pub fn build(b: *std.Build) void {
    const sharc = b.addModule("sharc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    const tests = b.addTest(.{ .root_module = sharc });
    inline for (.{ "sharc-sim", "sharc-ldr" }, .{ "src/sharc_sim.zig", "src/sharc_ldr.zig" }) |name, path| {
        const tool = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{ .target = b.graph.host, .root_source_file = b.path(path), .optimize = .ReleaseSafe }) });
        b.installArtifact(tool);
    }
    const run = b.addRunArtifact(tests);
    const suite = b.step("test", "Run toolchain tests");
    const library = b.step("test-library", "Test the library without the compiler");
    library.dependOn(&run.step);
    suite.dependOn(library);
    const linker = b.addExecutable(.{
        .name = "sharc-ld",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sharc_ld.zig"),
            .target = b.graph.host,
        }),
    });
    const link = b.addRunArtifact(linker);
    run.step.dependOn(&linker.step);
    link.addPassthruArgs();
    b.step("sharc-ld", "Link SHARC ELF objects into an executable or raw image").dependOn(&link.step);
    const install_ld = b.addInstallArtifact(linker, .{});
    const dis = b.addExecutable(.{
        .name = "sharc-dis",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sharc_dis.zig"),
            .target = b.graph.host,
        }),
    });
    const listing = b.addRunArtifact(dis);
    listing.addPassthruArgs();
    b.step("sharc-dis", "Disassemble a SHARC ELF executable").dependOn(&listing.step);
    b.installArtifact(dis);
    run.step.dependOn(&dis.step);
    @import("test/cli.zig").addTests(b, library, dis, linker);
    const make = b.addSystemCommand(&.{"sh"});
    make.addFileArg(b.path("compiler/build.sh"));
    const prefix = make.addOutputDirectoryArg("sharc");
    make.addArg(b.graph.zig_exe);
    make.addDirectoryArg(.cache_root);
    make.addDirectoryArg(b.addWriteFiles().addCopyDirectory(b.path("compiler"), "compiler", .{}));
    make.addFileArg(b.path("patches/zig-0.17.1.patch"));
    make.addFileArg(b.path("src/isa/instruction.zig"));
    make.addFileArg(b.path("src/elf/format.zig"));
    const compiler = prefix.path(b, "bin/sharc-zig");
    b.addNamedLazyPath("sharc-zig", compiler);
    const install = b.addInstallDirectory(.{ .source_dir = prefix, .install_dir = .lib, .install_subdir = "sharc" });
    const symlink = b.addSystemCommand(&.{ "ln", "-sf", "../lib/sharc/bin/sharc-zig" });
    symlink.addDirectoryArg(b.graph.path(.install_bin, "sharc-zig"));
    symlink.step.dependOn(&install.step);
    symlink.step.dependOn(&install_ld.step);
    b.getInstallStep().dependOn(&symlink.step);
    @import("test/sharc/build.zig").addTests(b, compiler, suite);
}
