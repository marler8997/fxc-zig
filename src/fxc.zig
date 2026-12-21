//! A replacement for Microsoft's fxc.exe. Like fxc.exe, it compiles shaders by calling
//! d3dcompiler_47.dll.
//!
//! On Linux and macOS this runs under wibo, which only implements part of the Windows API. To stay
//! within that part, this has no C runtime and doesn't use Zig's startup code.

const usage =
    \\usage: fxc -T PROFILE -Fo OUT [OPTIONS] SOURCE
    \\
    \\  -T PROFILE   target profile, e.g. cs_5_0
    \\  -Fo OUT      output file
    \\  -E NAME      entry point (default: main)
    \\  -I DIR       add a directory to search for included files
    \\  -D NAME[=TEXT]  define a macro (default TEXT: 1)
    \\  -MF OUT      write a depfile, which lists the source file and every included file
    \\
    \\  -Od          disable optimization
    \\  -O0 -O1 -O2 -O3  optimization level (default: 1)
    \\  -WX          treat warnings as errors
    \\  -Vd          disable validation
    \\  -Zi          include debug information
    \\  -Zpr -Zpc    pack matrices in row-major or column-major order
    \\  -Gpp         force partial precision
    \\  -Gfa -Gfp    avoid or prefer flow control
    \\  -Ges -Gec    enable strict mode or backwards compatibility mode
    \\  -Gis         force IEEE strictness
    \\  -res_may_alias  -all_resources_bound  -enable_unbounded_descriptor_tables
    \\
    \\The space between an option and its value is optional, e.g. -Tcs_5_0
    \\
;

pub export fn wWinMainCRTStartup() callconv(.winapi) noreturn {
    main() catch |err| switch (err) {
        error.OutOfMemory => errExit("out of memory", .{}),
    };
    ExitProcess(0);
}

fn main() error{OutOfMemory}!void {
    // never freed because wibo doesn't implement NtFreeVirtualMemory
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const arena = arena_instance.allocator();

    var profile: ?[:0]const u8 = null;
    var out_path: ?[:0]const u8 = null;
    var depfile_path: ?[:0]const u8 = null;
    var source_path: ?[:0]const u8 = null;
    var entry: [:0]const u8 = "main";
    var macros: std.ArrayList(Macro) = .empty;
    var include_dirs: std.ArrayList([]const u8) = .empty;
    var flags: u32 = 0;
    var level: ?u32 = null;

    var args: std.process.Args.Iterator.Windows = try .init(arena, std.mem.span(GetCommandLineW()));
    _ = args.skip();
    while (args.next()) |arg| {
        if (arg.len == 0 or arg[0] != '-') {
            if (source_path) |first| errExit("more than one SOURCE: '{s}' and '{s}'", .{ first, arg });
            source_path = arg;
        } else if (flag_options.get(arg)) |flag| {
            flags |= flag;
        } else if (level_options.get(arg)) |bits| {
            if (level != null) errExit("more than one -O level", .{});
            level = bits;
        } else {
            const option, const value = valueOption(arg) orelse errExit("unknown option '{s}'\n\n{s}", .{ arg, usage });
            const v = if (value.len > 0) value else args.next() orelse errExit("option '{s}' needs a value", .{arg});
            switch (option) {
                .profile => profile = v,
                .out => out_path = v,
                .entry => entry = v,
                .depfile => depfile_path = v,
                .include_dir => try include_dirs.append(arena, v),
                .macro => try macros.append(arena, try .parse(arena, v)),
            }
        }
    }
    const source = source_path orelse errExit("missing SOURCE\n\n{s}", .{usage});
    const target = profile orelse errExit("missing -T PROFILE\n\n{s}", .{usage});
    const out = out_path orelse errExit("missing -Fo OUT\n\n{s}", .{usage});
    try macros.append(arena, .end);

    const dll = LoadLibraryW(std.unicode.wtf8ToWtf16LeStringLiteral(paths.dll)) orelse errExitFile("load", paths.dll);
    const d3dCompile: D3DCompile = @ptrCast(GetProcAddress(dll, "D3DCompile") orelse errExitFile("find D3DCompile in", paths.dll));

    var includer: Includer = .{ .arena = arena, .dirs = include_dirs.items, .source = .{
        .path = source,
        .data = try readFile(arena, source) orelse errExitFile("open", source),
    } };
    var code: ?*Blob = null;
    var messages: ?*Blob = null;
    const hr = d3dCompile(
        includer.source.data.ptr,
        includer.source.data.len,
        source,
        macros.items.ptr,
        &includer.interface,
        entry,
        target,
        flags | (level orelse 0),
        0,
        &code,
        &messages,
    );
    // on success, these are warnings
    if (messages) |m| {
        var stderr = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &.{});
        stderr.interface.writeAll(std.mem.trimEnd(u8, m.bytes(), "\x00")) catch std.debug.panic("write to stderr failed with {t}", .{stderr.err.?});
        stderr.flush() catch |e| std.debug.panic("write to stderr failed with {t}", .{e});
    }
    if (hr < 0) errExit("compiling '{s}' failed, hresult 0x{x}", .{ source, @as(u32, @bitCast(hr)) });

    {
        const file = createFile(out);
        const bytes = code.?.bytes();
        var len: u32 = 0;
        if (WriteFile(file.handle, bytes.ptr, @intCast(bytes.len), &len, null) == 0) errExitFile("write", out);
        if (len != bytes.len) errExit("wrote {} of the {} bytes of '{s}'", .{ len, bytes.len, out });
        if (CloseHandle(file.handle) == 0) errExitFile("close", out);
    }
    if (depfile_path) |path| {
        const file = createFile(path);
        var buf: [4096]u8 = undefined;
        var writer = file.writerStreaming(std.Options.debug_io, &buf);
        includer.writeDepfile(&writer.interface, out) catch |err| switch (err) {
            error.WriteFailed => errExit("write '{s}' failed with {t}", .{ path, writer.err.? }),
        };
        if (CloseHandle(file.handle) == 0) errExitFile("close", path);
    }
}

/// The values are the D3DCOMPILE_* flags in d3dcompiler.h.
const flag_options: std.StaticStringMap(u32) = .initComptime(.{
    .{ "-Zi", 1 << 0 },
    .{ "-Vd", 1 << 1 },
    .{ "-Od", 1 << 2 },
    .{ "-Zpr", 1 << 3 },
    .{ "-Zpc", 1 << 4 },
    .{ "-Gpp", 1 << 5 },
    .{ "-Gfa", 1 << 9 },
    .{ "-Gfp", 1 << 10 },
    .{ "-Ges", 1 << 11 },
    .{ "-Gec", 1 << 12 },
    .{ "-Gis", 1 << 13 },
    .{ "-WX", 1 << 18 },
    .{ "-res_may_alias", 1 << 19 },
    .{ "-enable_unbounded_descriptor_tables", 1 << 20 },
    .{ "-all_resources_bound", 1 << 21 },
});

const level_options: std.StaticStringMap(u32) = .initComptime(.{
    .{ "-O0", 1 << 14 },
    .{ "-O1", 0 },
    .{ "-O2", 3 << 14 },
    .{ "-O3", 1 << 15 },
});

const ValueOption = enum { profile, out, entry, depfile, include_dir, macro };

/// Splits `arg` into an option and its value. The value is empty if it's in the next argument.
fn valueOption(arg: [:0]const u8) ?struct { ValueOption, [:0]const u8 } {
    for ([_]struct { []const u8, ValueOption }{
        .{ "-T", .profile },  .{ "-Fo", .out },        .{ "-E", .entry },
        .{ "-MF", .depfile }, .{ "-I", .include_dir }, .{ "-D", .macro },
    }) |o| {
        if (std.mem.startsWith(u8, arg, o[0])) return .{ o[1], arg[o[0].len..] };
    }
    return null;
}

/// Opens included files. Like fxc.exe, it searches the directory of the file with the #include, then
/// each -I directory in order.
///
/// The DLL has a default implementation (D3D_COMPILE_STANDARD_FILE_INCLUDE), but it doesn't support
/// -I or report which files it opened, which -MF needs.
const Includer = struct {
    interface: Interface = .{ .vtable = &.{ .open = open, .close = close } },
    arena: std.mem.Allocator,
    dirs: []const []const u8,
    source: File,
    included: std.ArrayList(File) = .empty,

    const File = struct { path: []const u8, data: []const u8 };

    /// ID3DInclude
    const Interface = extern struct {
        vtable: *const extern struct {
            open: *const fn (*Interface, kind: u32, name: [*:0]const u8, parent: ?[*]const u8, data: *[*]const u8, len: *u32) callconv(.winapi) i32,
            close: *const fn (*Interface, data: [*]const u8) callconv(.winapi) i32,
        },
    };

    fn open(interface: *Interface, _: u32, name_ptr: [*:0]const u8, parent: ?[*]const u8, data: *[*]const u8, len: *u32) callconv(.winapi) i32 {
        const includer: *Includer = @fieldParentPtr("interface", interface);
        const file = includer.find(std.mem.span(name_ptr), parent) catch |err| switch (err) {
            error.OutOfMemory => errExit("out of memory", .{}),
        } orelse return e_fail; // the compiler prints an error with the file name and line
        data.* = file.data.ptr;
        len.* = @intCast(file.data.len);
        return 0;
    }

    /// Does nothing, because `find` and `depfile` still need the file.
    fn close(_: *Interface, _: [*]const u8) callconv(.winapi) i32 {
        return 0;
    }

    fn find(includer: *Includer, name: []const u8, parent: ?[*]const u8) error{OutOfMemory}!?File {
        const from = if (parent) |p| for (includer.included.items) |f| {
            if (f.data.ptr == p) break f;
        } else unreachable else includer.source;
        const file = try includer.load(std.fs.path.dirname(from.path), name) orelse for (includer.dirs) |dir| {
            if (try includer.load(dir, name)) |f| break f;
        } else return null;
        if (options.under_wibo) checkCase(from.path, file.path, name);
        return file;
    }

    /// Fails if the case of `name` doesn't match the file on disk. wibo ignores case when it opens a
    /// file, so the shader would compile, but the depfile would contain a path that doesn't exist.
    /// zig build would then fail with an error that doesn't include the path.
    fn checkCase(from: []const u8, path: []const u8, name: []const u8) void {
        var end: usize = 0;
        while (end < path.len) {
            const start = end;
            end = std.mem.indexOfAnyPos(u8, path, start, "/\\") orelse path.len;
            const component = path[start..end];
            if (component.len > 0 and !std.mem.eql(u8, component, ".") and !std.mem.eql(u8, component, "..")) {
                var path_buf: PathBuf = undefined;
                var found: WIN32_FIND_DATAW = undefined;
                const find_handle = FindFirstFileW(utf16(&path_buf, path[0..end]), &found);
                if (find_handle == invalid_handle) errExitFile("find", path[0..end]);
                if (FindClose(find_handle) == 0) errExitFile("close the search for", path[0..end]);
                var actual_buf: [found.cFileName.len * 3]u8 = undefined;
                const actual = actual_buf[0..std.unicode.wtf16LeToWtf8(&actual_buf, std.mem.sliceTo(&found.cFileName, 0))];
                if (!std.mem.eql(u8, component, actual)) errExit("'{s}' includes '{s}', but '{s}' is named '{s}' on disk", .{ from, name, component, actual });
            }
            end += 1;
        }
    }

    fn load(includer: *Includer, dir: ?[]const u8, name: []const u8) error{OutOfMemory}!?File {
        const path = if (dir == null or std.fs.path.isAbsolute(name))
            try includer.arena.dupe(u8, name)
        else
            try std.mem.concat(includer.arena, u8, &.{ dir.?, "/", name });
        for (includer.included.items) |f| {
            if (std.mem.eql(u8, f.path, path)) {
                includer.arena.free(path);
                return f;
            }
        }
        const file: File = .{ .path = path, .data = try readFile(includer.arena, path) orelse switch (GetLastError()) {
            error_file_not_found, error_path_not_found => {
                includer.arena.free(path);
                return null;
            },
            else => errExitFile("open", path),
        } };
        try includer.included.append(includer.arena, file);
        return file;
    }

    fn writeDepfile(includer: *const Includer, w: *std.Io.Writer, out: []const u8) error{WriteFailed}!void {
        try writeDepfilePath(w, .target, out);
        try w.writeAll(": \\\n  ");
        try writeDepfilePath(w, .prerequisite, includer.source.path);
        for (includer.included.items) |f| {
            try w.writeAll(" \\\n  ");
            try writeDepfilePath(w, .prerequisite, f.path);
        }
        try w.writeByte('\n');
        try w.flush();
    }
};

/// Writes `path` as an absolute path. Zig resolves relative paths in a depfile from its own working
/// directory, which can be different from ours.
fn writeDepfilePath(w: *std.Io.Writer, kind: enum { target, prerequisite }, path: []const u8) error{WriteFailed}!void {
    var path_buf: PathBuf = undefined;
    var full_buf: PathBuf = undefined;
    const len = GetFullPathNameW(utf16(&path_buf, path), full_buf.len, &full_buf, null);
    if (len == 0) errExitFile("get the full path of", path);
    if (len >= full_buf.len) errExit("the full path of '{s}' needs {} characters, the limit is {}", .{ path, len, full_buf.len });
    var full: []const u16 = full_buf[0..len];
    if (options.under_wibo) {
        // wibo maps / to Z:\
        if (!std.mem.startsWith(u16, full, std.unicode.wtf8ToWtf16LeStringLiteral("Z:\\")))
            errExit("wibo gave '{s}' the full path '{f}', not one on Z:", .{ path, std.unicode.fmtUtf16Le(full) });
        full = full["Z:".len..];
    }
    var it: std.unicode.Wtf16LeIterator = .init(full);
    while (it.nextCodepoint()) |wide| {
        const c = if (options.under_wibo and wide == '\\') '/' else wide;
        switch (c) {
            ' ' => try w.writeByte('\\'),
            // zig only unescapes these in the target
            '#' => if (kind == .target) try w.writeByte('\\'),
            '$' => if (kind == .target) try w.writeByte('$'),
            else => {},
        }
        var utf8: [4]u8 = undefined;
        try w.writeAll(utf8[0 .. std.unicode.wtf8Encode(c, &utf8) catch unreachable]);
    }
}

/// Windows' longest path.
const PathBuf = [std.os.windows.PATH_MAX_WIDE:0]u16;

fn utf16(buf: *PathBuf, path: []const u8) [:0]const u16 {
    const len = std.unicode.calcWtf16LeLen(path) catch errExit("the path '{s}' isn't UTF-8", .{path});
    if (len > buf.len) errExit("the path '{s}' has {} characters, the limit is {}", .{ path, len, buf.len });
    buf[std.unicode.wtf8ToWtf16Le(buf, path) catch unreachable] = 0;
    return buf[0..len :0];
}

/// Returns null if the file can't be opened. Call GetLastError for the reason.
fn readFile(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    var path_buf: PathBuf = undefined;
    const file = CreateFileW(utf16(&path_buf, path), generic_read, file_share_read, null, open_existing, file_attribute_normal, null);
    if (file == invalid_handle) return null;
    var size: i64 = undefined;
    if (GetFileSizeEx(file, &size) == 0) errExitFile("get the size of", path);
    // Allocate at least 1 byte so that every file has a unique address. `Includer.find` uses the
    // address to identify the file.
    const data = try arena.alloc(u8, @intCast(@max(size, 1)));
    var len: u32 = 0;
    if (ReadFile(file, data.ptr, @intCast(size), &len, null) == 0) errExitFile("read", path);
    if (len != size) errExit("read {} of the {} bytes of '{s}'", .{ len, size, path });
    if (CloseHandle(file) == 0) errExitFile("close", path);
    return data[0..len];
}

fn createFile(path: []const u8) std.Io.File {
    var path_buf: PathBuf = undefined;
    const file = CreateFileW(utf16(&path_buf, path), generic_write, 0, null, create_always, file_attribute_normal, null);
    if (file == invalid_handle) errExitFile("create", path);
    return .{ .handle = file, .flags = .{ .nonblocking = false } };
}

fn errExitFile(what: []const u8, path: []const u8) noreturn {
    const e = GetLastError();
    errExit("{s} '{s}' failed, error={d}", .{ what, path, e });
}

fn errExit(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &buf);
    stderr.interface.print("fxc: " ++ fmt ++ "\n", args) catch std.debug.panic("write to stderr failed with {t}", .{stderr.err.?});
    stderr.flush() catch |e| std.debug.panic("write to stderr failed with {t}", .{e});
    ExitProcess(1);
}

/// D3D_SHADER_MACRO
const Macro = extern struct {
    name: ?[*:0]const u8,
    text: ?[*:0]const u8,

    const end: Macro = .{ .name = null, .text = null };

    fn parse(arena: std.mem.Allocator, arg: [:0]const u8) error{OutOfMemory}!Macro {
        const equals = std.mem.indexOfScalar(u8, arg, '=') orelse return .{ .name = arg, .text = "1" };
        return .{ .name = try arena.dupeSentinel(u8, arg[0..equals], 0), .text = arg[equals + 1 ..] };
    }
};
/// ID3DBlob
const Blob = extern struct {
    vtable: *const extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const anyopaque,
        GetBufferPointer: *const fn (*Blob) callconv(.winapi) [*]const u8,
        GetBufferSize: *const fn (*Blob) callconv(.winapi) usize,
    },
    fn bytes(blob: *Blob) []const u8 {
        return blob.vtable.GetBufferPointer(blob)[0..blob.vtable.GetBufferSize(blob)];
    }
};
const D3DCompile = *const fn (
    source: [*]const u8,
    source_len: usize,
    source_name: [*:0]const u8,
    macros: [*]const Macro,
    include: *Includer.Interface,
    entry: [*:0]const u8,
    target: [*:0]const u8,
    flags1: u32,
    flags2: u32,
    code: *?*Blob,
    messages: *?*Blob,
) callconv(.winapi) i32;

const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    dwReserved0: u32,
    dwReserved1: u32,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};

const HANDLE = std.os.windows.HANDLE;
const invalid_handle = std.os.windows.INVALID_HANDLE_VALUE;
const e_fail: i32 = @bitCast(@as(u32, 0x80004005));
const error_file_not_found = 2;
const error_path_not_found = 3;
const generic_read = 0x80000000;
const generic_write = 0x40000000;
const file_share_read = 1;
const create_always = 2;
const open_existing = 3;
const file_attribute_normal = 0x80;

extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) HANDLE;
extern "kernel32" fn GetFileSizeEx(file: HANDLE, size: *i64) callconv(.winapi) i32;
extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, buf_len: u32, buf: ?[*]u16, file_part: ?*?[*:0]u16) callconv(.winapi) u32;
extern "kernel32" fn FindFirstFileW(name: [*:0]const u16, data: *WIN32_FIND_DATAW) callconv(.winapi) HANDLE;
extern "kernel32" fn FindClose(find: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(file: HANDLE, buf: [*]const u8, len: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(file: HANDLE, buf: [*]u8, len: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;

const options = @import("options");
const paths = @import("paths");
const std = @import("std");
