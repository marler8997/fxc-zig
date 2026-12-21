pub fn build(b: *std.Build) void {
    const channel = b.option([]const u8, "channel", "The msvcup channel to get the Windows SDK from, e.g. vs18-stable");
    const sdk_version = b.option([]const u8, "sdk_version", "The version of the Windows SDK to get fxc from, e.g. 10.0.28000.6");
    const lock_file = b.option(std.Build.LazyPath, "lock_file", "The msvcup lock file for that SDK");

    const tools: Tools = .{
        .msvcup = b.dependency("msvcup", .{ .target = b.graph.host, .optimize = .ReleaseSafe }).artifact("msvcup"),
        .paths = b.addExecutable(.{
            .name = "paths",
            .root_module = b.createModule(.{ .root_source_file = b.path("src/paths.zig"), .target = b.graph.host }),
        }),
        // If wibo hasn't been downloaded yet, lazyDependency returns null. Zig then downloads it and
        // runs this build script again.
        .wibo = if (onWindows(b)) null else if (b.lazyDependency("wibo", .{
            .target = b.resolveTargetQuery(switch (b.graph.host.result.os.tag) {
                .macos => .{ .cpu_arch = .x86_64, .os_tag = .macos },
                else => .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl },
            }),
            .optimize = .ReleaseFast,
        })) |wibo| wibo.namedLazyPath("wibo") else return,
    };

    b.installArtifact(addFxc(b, tools, if (channel != null and sdk_version != null and lock_file != null)
        installSdk(b, tools, .{ .channel = channel.?, .version = sdk_version.?, .lock_file = lock_file.? })
    else blk: {
        const fail = b.addWriteFiles();
        fail.step.dependOn(&b.addFail("fxc needs the options channel, sdk_version and lock_file").step);
        break :blk fail.getDirectory();
    }));

    const test_step = b.step("test", "Run the tests with every SDK in test/sdk");
    for ([_]struct { []const u8, []const u8 }{
        .{ "vs17-release", "10.0.19041.4" },
        .{ "vs17-release", "10.0.22621.7" },
        .{ "vs17-release", "10.0.26100.15" },
        .{ "vs18-stable", "10.0.26100.18" },
        .{ "vs18-stable", "10.0.28000.6" },
    }) |s| {
        const bin = installSdk(b, tools, .{
            .channel = s[0],
            .version = s[1],
            .lock_file = b.path(b.fmt("test/sdk/{s}.lock", .{s[1]})),
        });
        addTests(b, test_step, s[1], addFxc(b, tools, bin), if (onWindows(b)) bin.path(b, "fxc.exe") else null);
    }
}

const Tools = struct {
    msvcup: *std.Build.Step.Compile,
    paths: *std.Build.Step.Compile,
    wibo: ?std.Build.LazyPath,
};

const Sdk = struct { channel: []const u8, version: []const u8, lock_file: std.Build.LazyPath };

/// Returns the directory that contains the SDK's 32-bit d3dcompiler_47.dll and fxc.exe.
fn installSdk(b: *std.Build, tools: Tools, sdk: Sdk) std.Build.LazyPath {
    const run = b.addRunArtifact(tools.msvcup);
    run.addArgs(&.{ "install", "--manifest-update-off", "--channel", sdk.channel, "--lock-file" });
    run.addFileArg(sdk.lock_file);
    run.addArg("--add-recipes");
    run.addFileArg(b.path("fxc.recipes"));
    run.addArg("--no-builtin-recipes");
    const dir = run.addOutputDirectoryArg("sdk");
    run.addArg(b.fmt("fxc-{s}", .{sdk.version}));
    // wibo only runs 32-bit programs. Windows uses the 32-bit DLL too, so that every host runs the
    // same compiler.
    // The last number in the version is always 0 in the SDK's directory names.
    return dir.path(b, b.fmt("Windows Kits/10/bin/{s}.0/x86", .{std.fs.path.stem(sdk.version)}));
}

/// Returns the fxc that uses the d3dcompiler_47.dll in `sdk_bin`.
fn addFxc(b: *std.Build, tools: Tools, sdk_bin: std.Build.LazyPath) *std.Build.Step.Compile {
    const compiler = b.addExecutable(.{
        .name = "fxc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fxc.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .windows }),
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .imports = &.{.{
                .name = "paths",
                .module = pathsModule(b, tools, &.{.{ .name = "dll", .dir = sdk_bin, .file = "d3dcompiler_47.dll" }}),
            }},
        }),
    });
    compiler.subsystem = .console;
    compiler.entry = .{ .symbol_name = "wWinMainCRTStartup" };
    const options = b.addOptions();
    options.addOption(bool, "under_wibo", tools.wibo != null);
    compiler.root_module.addOptions("options", options);

    const wibo = tools.wibo orelse return compiler;
    return b.addExecutable(.{
        .name = "fxc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/launcher.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{
                .name = "paths",
                .module = pathsModule(b, tools, &.{
                    .{ .name = "wibo", .dir = wibo.dirname(), .file = "wibo" },
                    .{ .name = "fxc", .dir = compiler.getEmittedBinDirectory(), .file = "fxc.exe" },
                }),
            }},
        }),
    });
}

fn onWindows(b: *std.Build) bool {
    return b.graph.host.result.os.tag == .windows;
}

const NamedPath = struct { name: []const u8, dir: std.Build.LazyPath, file: []const u8 };

/// Returns a module that declares the absolute path of each file. The paths are absolute because fxc
/// can be run from any directory.
fn pathsModule(b: *std.Build, tools: Tools, named: []const NamedPath) *std.Build.Module {
    const run = b.addRunArtifact(tools.paths);
    const source = run.addOutputFileArg("paths.zig");
    for (named) |n| {
        run.addArg(n.name);
        // Pass the directory instead of the file. Zig includes a directory argument's absolute path
        // in the cache key, but not a file argument's. If we passed the file, moving a project along
        // with its cache would leave the old path in the generated module.
        run.addDirectoryArg2(n.dir, .{ .make_absolute = true });
        run.addArg(n.file);
    }
    return b.createModule(.{ .root_source_file = source });
}

const Case = struct { args: []const []const u8, sha256: []const u8 };

/// Options to compile test/shader.hlsl with, and the hash of the output from Microsoft's fxc.exe. Every
/// SDK we test produces the same output.
/// -Zi can't be tested this way because its output is different every time.
const cases = [_]Case{
    .{ .args = &.{ "-T", "cs_5_0" }, .sha256 = "fb86466c7835c1ee33cbf9c88404093699ec77b96d253fdf544971505dafb778" },
    .{ .args = &.{ "-T", "cs_5_0", "-Od" }, .sha256 = "a621dc1c60c5ac13ec65b66438abb300e122ced58d0a8718d705172427bed2d4" },
    .{ .args = &.{ "-T", "cs_5_0", "-O0" }, .sha256 = "9272b05bc81f52b363bf9e3c74c3a032f1be7ce7dbb2b11fb2411e2127ec0c6e" },
    .{ .args = &.{ "-T", "cs_5_0", "-O1" }, .sha256 = "fb86466c7835c1ee33cbf9c88404093699ec77b96d253fdf544971505dafb778" },
    .{ .args = &.{ "-T", "cs_5_0", "-O2" }, .sha256 = "55a5ea517df820c5ef54384d721149acdb58ca973c2aa7a350dcffd284431a3e" },
    .{ .args = &.{ "-T", "cs_5_0", "-O3" }, .sha256 = "5f4ddd752e5faf8ea3d146ebf835969d553b46e1b3b9d50ac21a9843a750f06b" },
    .{ .args = &.{ "-T", "cs_5_0", "-WX" }, .sha256 = "1ca7119b3614d42b63b2266f4a489ea990e820522aea24225d7dfe8679ef14bf" },
    .{ .args = &.{ "-T", "cs_5_0", "-Vd" }, .sha256 = "3414a50600da12ed6583590d27147daa20bc5656559e7398dc40bcb0dc1b5bbb" },
    .{ .args = &.{ "-T", "cs_5_0", "-Zpr" }, .sha256 = "835839640fd6602f47ea506323de2d835440670174fb9beb3320fd4fbb7c6046" },
    .{ .args = &.{ "-T", "cs_5_0", "-Zpc" }, .sha256 = "65b84e6e4b21af9591fe152afe22aeb880284d4aabe2aa4fddbd562b517f0d5a" },
    .{ .args = &.{ "-T", "cs_5_0", "-Gpp" }, .sha256 = "b4e1c22a30319307cb1515cc806c47deacf5daed9361d4ca8fc95cb21577785e" },
    .{ .args = &.{ "-T", "cs_5_0", "-Gfa" }, .sha256 = "7918a4b502a1537609313d7c652d2e9e2323e226aa1e44afa2fd459779312a5c" },
    .{ .args = &.{ "-T", "cs_5_0", "-Gfp" }, .sha256 = "19c5b379ebfd9837201cdfb977a639f3e806fb621dde036895e0852731e7a9f6" },
    .{ .args = &.{ "-T", "cs_5_0", "-Ges" }, .sha256 = "e8e7d2790775c2108f24262452a9c6234d64e10e657798ae9901043438204d57" },
    .{ .args = &.{ "-T", "cs_5_0", "-Gec" }, .sha256 = "bb1e095c76aa2b9fe8abf8151f4fe9ba49449cfe13a5c1f425bedae153c753e0" },
    .{ .args = &.{ "-T", "cs_5_0", "-Gis" }, .sha256 = "3aba1e639eba63b188f62d1da15756c6099c35266b869035e40fcdf60df17144" },
    .{ .args = &.{ "-T", "cs_5_0", "-res_may_alias" }, .sha256 = "7e84f938e1d886a605cfdad49c0a0725116cae51fb7aefd2faa1c44664e74775" },
    .{ .args = &.{ "-Tcs_5_1", "-all_resources_bound" }, .sha256 = "5352f3a084dd0df7248e7d64170193a2e87ebaa028ed01fcd82e30ac5ec18796" },
    .{ .args = &.{ "-Tcs_5_1", "-enable_unbounded_descriptor_tables" }, .sha256 = "1e50bc193caca151cb9e2f0e19e4b47887686a5189c5d3629f37d66d0e3f9874" },
};

fn addTests(b: *std.Build, test_step: *std.Build.Step, sdk: []const u8, fxc: *std.Build.Step.Compile, microsoft: ?std.Build.LazyPath) void {
    const check_sha256 = b.addExecutable(.{
        .name = "check_sha256",
        .root_module = b.createModule(.{ .root_source_file = b.path("test/check_sha256.zig"), .target = b.graph.host }),
    });
    for (cases) |case| {
        const name = std.mem.join(b.allocator, " ", case.args) catch @panic("OOM");
        const run = b.addRunArtifact(fxc);
        run.setName(b.fmt("{s} fxc {s}", .{ sdk, name }));
        run.addArgs(case.args);
        run.addFileInput(b.path("test/shader.hlsli"));
        test_step.dependOn(checkCompile(b, check_sha256, run, "test/shader.hlsl", case.sha256));

        // on Windows, verify that the hashes match Microsoft's fxc.exe
        const exe = microsoft orelse continue;
        const run_microsoft = std.Build.Step.Run.create(b, b.fmt("{s} Microsoft's fxc {s}", .{ sdk, name }));
        run_microsoft.addFileArg(exe);
        run_microsoft.addArg("-nologo");
        run_microsoft.addArgs(case.args);
        run_microsoft.addFileInput(b.path("test/shader.hlsli"));
        _ = run_microsoft.captureStdOut(.{}); // discard its "compilation succeeded" message
        test_step.dependOn(checkCompile(b, check_sha256, run_microsoft, "test/shader.hlsl", case.sha256));
    }

    // test -I, -D, -E and -MF, with a working directory that isn't the build root
    {
        const run = b.addRunArtifact(fxc);
        run.setName(b.fmt("{s} fxc includes", .{sdk}));
        run.setCwd(b.path("src"));
        run.addArgs(&.{ "-T", "cs_5_0", "-E", "entry", "-D", "DEFINED", "-DTEXT=2 + 2" });
        run.addPrefixedDirectoryArg("-I", b.path("test/inc #$ dir"));
        run.addArg("-MF");
        const depfile = run.addDepFileOutputArg("includes.d");
        test_step.dependOn(checkCompile(b, check_sha256, run, "test/includes.hlsl", "f82b018e9b60036f2fc46157c9f92260ffbc3401b12417806e5957b3ce25389a"));

        const check = b.addRunArtifact(b.addExecutable(.{
            .name = "check_depfile",
            .root_module = b.createModule(.{ .root_source_file = b.path("test/check_depfile.zig"), .target = b.graph.host }),
        }));
        check.addFileArg(depfile);
        for ([_][]const u8{ "includes.hlsl", "dir/outer.hlsli", "dir/neighbor.hlsli", "inc #$ dir/found.hlsli" }) |name| {
            check.addFileArg2(b.path(b.fmt("test/{s}", .{name})), .{ .make_absolute = true });
        }
        check.expectExitCode(0);
        test_step.dependOn(&check.step);
    }

    // test that errors are printed and the exit code is 1
    for ([_]struct { args: []const []const u8, source: []const u8, stderr: []const u8, case_sensitive: bool = false }{
        .{ .args = &.{ "-T", "cs_5_0" }, .source = "test/error.hlsl", .stderr = "error X3004: undeclared identifier 'undeclared'" },
        .{ .args = &.{ "-T", "cs_5_0" }, .source = "test/includes.hlsl", .stderr = "error X1507: failed to open source file: 'found.hlsli'" },
        .{ .args = &.{ "-T", "cs_5_0", "-Qnope" }, .source = "test/shader.hlsl", .stderr = "fxc: unknown option '-Qnope'" },
        .{ .args = &.{ "-T", "cs_5_0", "-O1", "-O3" }, .source = "test/shader.hlsl", .stderr = "fxc: more than one -O level" },
        .{ .args = &.{}, .source = "test/shader.hlsl", .stderr = "fxc: missing -T PROFILE" },
        .{ .args = &.{ "-T", "cs_5_0" }, .source = "test/wrong_case.hlsl", .stderr = "includes 'dir/Neighbor.hlsli', but 'Neighbor.hlsli' is named 'neighbor.hlsli' on disk", .case_sensitive = true },
        .{ .args = &.{ "-T", "cs_5_0", "-Itest/Inc #$ dir" }, .source = "test/includes.hlsl", .stderr = "includes 'found.hlsli', but 'Inc #$ dir' is named 'inc #$ dir' on disk", .case_sensitive = true },
    }) |bad| {
        if (bad.case_sensitive and b.graph.host.result.os.tag != .linux) continue;
        const run = b.addRunArtifact(fxc);
        run.setName(b.fmt("{s} fxc expecting \"{s}\"", .{ sdk, bad.stderr }));
        run.addArgs(bad.args);
        run.addArg("-Fo");
        _ = run.addOutputFileArg("bad.cso");
        run.addFileArg(b.path(bad.source));
        run.expectStdErrMatch(bad.stderr);
        run.expectExitCode(1);
        test_step.dependOn(&run.step);
    }
}

fn checkCompile(b: *std.Build, check_sha256: *std.Build.Step.Compile, run: *std.Build.Step.Run, source: []const u8, sha256: []const u8) *std.Build.Step {
    run.addArg("-Fo");
    const cso = run.addOutputFileArg("shader.cso");
    run.addFileArg(b.path(source));
    const check = b.addRunArtifact(check_sha256);
    check.addFileArg(cso);
    check.addArg(sha256);
    check.expectExitCode(0);
    return &check.step;
}

const std = @import("std");
