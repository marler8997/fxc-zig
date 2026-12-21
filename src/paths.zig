//! usage: paths OUT [NAME DIR FILE]...
//!
//! Generates a Zig file that declares each NAME as the path DIR/FILE.

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ, .argv0 = .init(init.args) });
    const io = threaded.io();
    var args = try init.args.iterateAllocator(std.heap.page_allocator);
    _ = args.skip();
    const out_path = args.next().?;
    const file = std.Io.Dir.cwd().createFile(io, out_path, .{}) catch |e| {
        std.debug.print("paths: create file '{s}' failed with {t}\n", .{ out_path, e });
        std.process.exit(1);
    };
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    write(&writer.interface, &args) catch |err| switch (err) {
        error.WriteFailed => return writer.err.?,
    };
}

fn write(w: *std.Io.Writer, args: *std.process.Args.Iterator) error{WriteFailed}!void {
    while (args.next()) |name| {
        try w.print("pub const {s} = \"{f}{c}{f}\";\n", .{
            name, std.zig.fmtString(args.next().?), '/', std.zig.fmtString(args.next().?),
        });
    }
    try w.flush();
}

const std = @import("std");
