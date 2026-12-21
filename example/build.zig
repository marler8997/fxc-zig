//! Compiles a shader with fxc and embeds it in a program.

pub fn build(b: *std.Build) void {
    const fxc = b.addRunArtifact(b.dependency("fxc", .{
        .channel = "vs18-stable",
        .sdk_version = "10.0.28000.6",
        .lock_file = b.path("fxc.lock"),
    }).artifact("fxc"));
    fxc.addArgs(&.{ "-T", "cs_5_0", "-O3" });
    // recompile when an included file changes
    fxc.addArg("-MF");
    _ = fxc.addDepFileOutputArg("shader.d");
    fxc.addArg("-Fo");
    const cso = fxc.addOutputFileArg("shader.cso");
    fxc.addFileArg(b.path("shader.hlsl"));

    const exe = b.addExecutable(.{
        .name = "example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("example.zig"),
            .target = b.graph.host,
        }),
    });
    exe.root_module.addAnonymousImport("shader.cso", .{ .root_source_file = cso });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run the program").dependOn(&run.step);
}

const std = @import("std");
