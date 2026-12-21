//! The `fxc` executable on Linux and macOS. It runs fxc.exe (built from fxc.zig) under wibo and
//! forwards its arguments.

pub fn main(init: std.process.Init.Minimal) void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ, .argv0 = .init(init.args) });
    const args = init.args.vector;
    const argv = std.heap.page_allocator.alloc([]const u8, args.len + 1) catch @panic("out of memory");
    argv[0] = paths.wibo;
    argv[1] = paths.fxc;
    for (argv[2..], args[1..]) |*to, from| to.* = std.mem.span(from);
    const err = std.process.replace(threaded.io(), .{ .argv = argv });
    std.debug.print("fxc: running '{s}' failed with {t}\n", .{ paths.wibo, err });
    std.process.exit(1);
}

const paths = @import("paths");
const std = @import("std");
