const std = @import("std");
const c = @import("c");

pub const max_path = 4096;

pub fn getenv(name: [*:0]const u8) ?[]const u8 {
    const p = c.getenv(name) orelse return null;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(p)));
    if (s.len == 0) return null;
    return s;
}

pub fn toZ(buf: *[max_path]u8, s: []const u8) ?[*:0]const u8 {
    if (s.len >= buf.len) return null;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf);
}

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var pbuf: [max_path]u8 = undefined;
    const pz = toZ(&pbuf, path) orelse return error.NameTooLong;
    const f = c.fopen(pz, "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(f);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var tmp: [8192]u8 = undefined;
    while (true) {
        const n = c.fread(&tmp, 1, tmp.len, f);
        if (n > 0) {
            if (out.items.len + n > max_bytes) return error.FileTooBig;
            try out.appendSlice(alloc, tmp[0..n]);
        }
        if (n < tmp.len) break;
    }
    if (c.ferror(f) != 0) return error.ReadFailed;
    return out.toOwnedSlice(alloc);
}

pub fn makePath(path: []const u8) void {
    if (path.len == 0) return;
    var buf: [max_path]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (buf[i] == '/') {
            buf[i] = 0;
            _ = c.mkdir(@ptrCast(&buf), 0o755);
            buf[i] = '/';
        }
    }
    _ = c.mkdir(@ptrCast(&buf), 0o755);
}

pub fn writeFileAtomic(path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| makePath(dir);
    var tmp_buf: [max_path]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp.{d}", .{ path, c.getpid() }) catch return error.NameTooLong;
    var pbuf: [max_path]u8 = undefined;
    const pz = toZ(&pbuf, tmp_path) orelse return error.NameTooLong;
    const f = c.fopen(pz, "wb") orelse return error.OpenFailed;
    var ok = false;
    defer if (!ok) {
        _ = c.unlink(pz);
    };
    if (data.len > 0 and c.fwrite(data.ptr, 1, data.len, f) != data.len) {
        _ = c.fclose(f);
        return error.WriteFailed;
    }
    if (c.fclose(f) != 0) return error.WriteFailed;
    var old_buf: [max_path]u8 = undefined;
    const old_z = toZ(&old_buf, path) orelse return error.NameTooLong;
    if (c.rename(pz, old_z) != 0) return error.RenameFailed;
    ok = true;
}

pub const DirEntry = struct {
    name: []u8,
};

/// List directory entries except "." and "..". Caller owns each name and the slice.
pub fn listDir(alloc: std.mem.Allocator, path: []const u8) ![][]u8 {
    var pbuf: [max_path]u8 = undefined;
    const pz = toZ(&pbuf, path) orelse return error.NameTooLong;
    const dir = c.opendir(pz) orelse return error.OpenFailed;
    defer _ = c.closedir(dir);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }
    while (c.readdir(dir)) |ent| {
        const raw: [*:0]const u8 = @ptrCast(&ent.*.d_name);
        const name = std.mem.span(raw);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        try out.append(alloc, try alloc.dupe(u8, name));
    }
    return out.toOwnedSlice(alloc);
}

pub fn fileExists(path: []const u8) bool {
    var b: [max_path]u8 = undefined;
    const z = toZ(&b, path) orelse return false;
    return c.access(z, c.F_OK) == 0;
}

pub fn dirExists(path: []const u8) bool {
    var b: [max_path]u8 = undefined;
    const z = toZ(&b, path) orelse return false;
    var st: c.struct_stat = undefined;
    if (c.stat(z, &st) != 0) return false;
    return (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

pub fn freeNames(alloc: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| alloc.free(n);
    alloc.free(names);
}

test "toZ and write/read roundtrip" {
    const alloc = std.testing.allocator;
    const base = "/tmp/rushlaunch-fsutil-test";
    const path = base ++ "/sub/data.txt";
    try writeFileAtomic(path, "hello zig");
    const data = try readFileAlloc(alloc, path, 1024);
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello zig", data);
    const names = try listDir(alloc, base ++ "/sub");
    defer freeNames(alloc, names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("data.txt", names[0]);
}
