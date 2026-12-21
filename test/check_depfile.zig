//! usage: check_depfile DEPFILE PATH...
//!
//! Fails unless DEPFILE lists exactly the given paths, in order.

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const arena = arena_instance.allocator();
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ, .argv0 = .init(init.args) });
    var args = try init.args.iterateAllocator(arena);
    _ = args.skip();
    const depfile = args.next() orelse errExit("usage: check_depfile DEPFILE PATH...", .{});
    const text = std.Io.Dir.cwd().readFileAlloc(threaded.io(), depfile, arena, .unlimited) catch |e| errExit("read file '{s}' failed with {t}", .{ depfile, e });

    var tokenizer: std.Build.Cache.DepTokenizer = .{ .bytes = text };
    while (tokenizer.next()) |token| {
        var buf: std.ArrayList(u8) = .empty;
        const path = switch (token) {
            .target, .target_must_resolve => continue,
            .prereq => |p| p,
            .prereq_must_resolve => blk: {
                try token.resolve(arena, &buf);
                break :blk buf.items;
            },
            else => errExit("'{s}' isn't a depfile:\n{s}", .{ depfile, text }),
        };
        const expected = args.next() orelse errExit("unexpected '{s}' in:\n{s}", .{ path, text });
        if (!std.mem.eql(u8, path, expected)) errExit("found '{s}', expected '{s}', in:\n{s}", .{ path, expected, text });
    }
    if (args.next()) |expected| errExit("no '{s}' in:\n{s}", .{ expected, text });
}

fn errExit(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("check_depfile: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const std = @import("std");
