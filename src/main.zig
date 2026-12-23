const std = @import("std");
const c = @import("c");
const config_mod = @import("config.zig");
const model = @import("model.zig");
const ui = @import("ui.zig");
const wayland = @import("wayland.zig");
const types = @import("types.zig");
const search = @import("search.zig");
const desktop = @import("desktop.zig");
const fsutil = @import("fsutil.zig");

const version = "0.1.0";

fn writeFd(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeFd(1, msg);
}

fn errOut(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeFd(2, msg);
}

fn printHelp() void {
    out(
        \\rushlaunch {s} — launcher Wayland dengan kategori + fuzzy search
        \\
        \\Pemakaian: rushlaunch [opsi]
        \\  --list         Tampilkan kategori & aplikasi yang terdeteksi
        \\  --bench        Ukur kecepatan scan + pencarian
        \\  --category X   Mulai di kategori tertentu (all/favorites/development/...)
        \\  --debug        Log debug ke stderr
        \\  --version      Versi
        \\  --help         Bantuan ini
        \\
    , .{version});
}

fn runBench(alloc: std.mem.Allocator, cfg: config_mod.Config, query: ?[]const u8) !void {
    const t_scan0 = model.monoNs();
    const apps = try desktop.discover(alloc);
    defer {
        for (apps) |*a| a.deinit(alloc);
        alloc.free(apps);
    }
    const t_scan = model.monoNs() - t_scan0;

    var state = try model.State.init(alloc, cfg);
    defer state.deinit();
    if (query != null) _ = state.clearQuery();
    const t_search_samples: usize = 50;
    var total_ns: u64 = 0;
    var best_ns: u64 = std.math.maxInt(u64);
    var last_count: usize = 0;
    var i: usize = 0;
    while (i < t_search_samples) : (i += 1) {
        const t0 = model.monoNs();
        state.refreshResults();
        const dt = model.monoNs() - t0;
        total_ns += dt;
        if (dt < best_ns) best_ns = dt;
        last_count = state.visible.items.len;
    }
    const avg_us = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(t_search_samples)) / 1000.0;
    out("apps: {d} terdeteksi\n", .{apps.len});
    out("scan .desktop: {d:.2} ms\n", .{@as(f64, @floatFromInt(t_scan)) / 1_000_000.0});
    out("search (empty query, {d} run): rata-rata {d:.2} us, tercepat {d:.2} us, hasil {d}\n", .{
        t_search_samples,
        avg_us,
        @as(f64, @floatFromInt(best_ns)) / 1000.0,
        last_count,
    });

    // Also benchmark several typical queries.
    const queries = [_][]const u8{ "fi", "fire", "term", "edit", "web", "sys" };
    for (queries) |q| {
        _ = state.clearQuery();
        _ = state.insertText(q);
        const t0 = model.monoNs();
        var r: usize = 0;
        while (r < t_search_samples) : (r += 1) state.refreshResults();
        const dt = model.monoNs() - t0;
        out("query \"{s}\": {d:.2} us/run, hasil {d}\n", .{ q, @as(f64, @floatFromInt(dt)) / @as(f64, @floatFromInt(t_search_samples)) / 1000.0, state.visible.items.len });
    }
}

fn runList(alloc: std.mem.Allocator, cfg: config_mod.Config, initial_cat: ?types.Category, query: ?[]const u8) !void {
    var state = try model.State.init(alloc, cfg);
    defer state.deinit();
    if (initial_cat) |cat| {
        for (state.categories[0..state.cat_count], 0..) |cand, idx| {
            if (cand == cat) {
                _ = state.setCategoryIndex(idx);
                break;
            }
        }
    }
    if (query) |q| {
        _ = state.insertText(q);
    }
    out("Kategori aktif: {s} ({d} total)\n", .{ types.categoryLabel(state.category), state.apps.len });
    var first = true;
    for (state.categories[0..state.cat_count]) |cat| {
        if (!first) writeFd(1, "  ");
        first = false;
        out("{s}({d})", .{ types.categoryLabel(cat), state.categoryCount(cat) });
    }
    writeFd(1, "\n\n");
    for (state.visible.items) |res| {
        const app = &state.apps[res.app_index];
        out("{s:<24} [{s}] {s}  score={d:.1}\n", .{ app.name, types.categoryLabel(app.group), app.id, res.score });
    }
    out("\n{d} aplikasi tampil\n", .{state.visible.items.len});
}

fn printVersion() void {
    out("rushlaunch {s}\n", .{version});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var show_help = false;
    var show_version = false;
    var list_mode = false;
    var bench_mode = false;
    var debug = false;
    var initial_cat: ?types.Category = null;
    var bench_query: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            show_help = true;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            show_version = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            list_mode = true;
        } else if (std.mem.eql(u8, arg, "--bench")) {
            bench_mode = true;
        } else if (std.mem.eql(u8, arg, "--debug")) {
            debug = true;
        } else if (std.mem.eql(u8, arg, "--category") or std.mem.eql(u8, arg, "-c")) {
            if (i + 1 < args.len) {
                i += 1;
                initial_cat = types.categoryFromSlug(args[i]) orelse {
                    errOut("rushlaunch: kategori tidak dikenal: {s}\n", .{args[i]});
                    std.process.exit(2);
                };
            }
        } else if (std.mem.startsWith(u8, arg, "--category=")) {
            const slug = arg["--category=".len..];
            initial_cat = types.categoryFromSlug(slug) orelse {
                errOut("rushlaunch: kategori tidak dikenal: {s}\n", .{slug});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--query=")) {
            bench_query = arg["--query=".len..];
        } else {
            errOut("rushlaunch: argumen tidak dikenal: {s}\n", .{arg});
            std.process.exit(2);
        }
    }

    if (show_help) {
        printHelp();
        return;
    }
    if (show_version) {
        printVersion();
        return;
    }

    const cfg = config_mod.Config.load(alloc);

    if (bench_mode) {
        try runBench(alloc, cfg, bench_query);
        return;
    }
    if (list_mode) {
        try runList(alloc, cfg, initial_cat, bench_query);
        return;
    }

    var state = try model.State.init(alloc, cfg);
    defer state.deinit();
    if (initial_cat) |cat| {
        for (state.categories[0..state.cat_count], 0..) |cand, idx| {
            if (cand == cat) {
                _ = state.setCategoryIndex(idx);
                break;
            }
        }
    }

    if (bench_query) |q| _ = state.insertText(q);

    var renderer = try ui.Renderer.init(alloc, cfg, state.categories[0..state.cat_count]);
    defer renderer.deinit();

    wayland.run(alloc, &state, &renderer, debug) catch |err| {
        if (debug) {
            errOut("rushlaunch: error: {s}\n", .{@errorName(err)});
        } else {
            errOut("rushlaunch: gagal jalan ({s})\n", .{@errorName(err)});
        }
        std.process.exit(1);
    };
}

test {
    _ = config_mod;
    _ = fsutil;
    _ = search;
    _ = types;
    _ = desktop;
    _ = model;
    _ = ui;
}
