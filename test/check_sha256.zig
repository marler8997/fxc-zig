//! usage: check_sha256 FILE SHA256
//!
//! Fails if FILE doesn't have the given hash.

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const arena = arena_instance.allocator();
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ, .argv0 = .init(init.args) });
    var args = try init.args.iterateAllocator(arena);
    _ = args.skip();
    const path = args.next() orelse errExit("usage: check_sha256 FILE SHA256", .{});
    const expected = args.next() orelse errExit("usage: check_sha256 FILE SHA256", .{});
    const data = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, arena, .unlimited) catch |e| errExit("read file '{s}' failed with {t}", .{ path, e });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &actual, expected)) errExit("'{s}' ({} bytes) has sha256 {s}, expected {s}", .{ path, data.len, &actual, expected });
}

fn errExit(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("check_sha256: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const std = @import("std");
