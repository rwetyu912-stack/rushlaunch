const std = @import("std");
const c = @import("c");
const fsutil = @import("fsutil.zig");
const types = @import("types.zig");
const desktop = @import("desktop.zig");
const search = @import("search.zig");
const config_mod = @import("config.zig");

const App = types.App;
const Category = types.Category;
const Result = types.Result;
const Config = config_mod.Config;

pub const query_max = 256;

pub fn nowEpoch() i64 {
    return @intCast(c.time(null));
}

pub fn monoNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

pub const State = struct {
    alloc: std.mem.Allocator,
    cfg: Config,
    apps: []App = &.{},
    visible: std.ArrayList(Result) = .empty,
    categories: [12]Category = undefined,
    cat_count: usize = 0,
    category: Category = .all,

    query_buf: [query_max]u8 = undefined,
    query_len: usize = 0,
    cursor: usize = 0,

    selected: usize = 0,
    view_start: usize = 0,
    hover_chip: ?usize = null,
    hover_row: ?usize = null,

    pending_launch: ?usize = null,
    last_search_ns: u64 = 0,

    pub fn init(alloc: std.mem.Allocator, cfg: Config) !State {
        var self = State{ .alloc = alloc, .cfg = cfg };
        self.apps = try desktop.discover(alloc);
        self.loadFavorites();
        self.loadUsage();
        self.buildCategories();
        self.refreshResults();
        return self;
    }

    pub fn deinit(self: *State) void {
        for (self.apps) |*a| a.deinit(self.alloc);
        self.alloc.free(self.apps);
        self.visible.deinit(self.alloc);
        self.apps = &.{};
    }

    pub fn query(self: *const State) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn buildCategories(self: *State) void {
        self.cat_count = 0;
        self.categories[self.cat_count] = .all;
        self.cat_count += 1;
        self.categories[self.cat_count] = .favorites;
        self.cat_count += 1;
        for (types.group_order) |g| {
            var found = false;
            for (self.apps) |app| {
                if (app.group == g) {
                    found = true;
                    break;
                }
            }
            if (found) {
                self.categories[self.cat_count] = g;
                self.cat_count += 1;
            }
        }
    }

    pub fn categoryCount(self: *const State, cat: Category) usize {
        var n: usize = 0;
        for (self.apps) |app| {
            if (cat == .all) {
                n += 1;
            } else if (cat == .favorites) {
                if (app.favorite) n += 1;
            } else if (app.group == cat) {
                n += 1;
            }
        }
        return n;
    }

    pub fn activeCategoryIndex(self: *const State) usize {
        for (self.categories[0..self.cat_count], 0..) |cat, i| {
            if (cat == self.category) return i;
        }
        return 0;
    }

    fn matchesCategory(self: *const State, app: *const App, cat: Category) bool {
        _ = self;
        return switch (cat) {
            .all => true,
            .favorites => app.favorite,
            else => app.group == cat,
        };
    }

    pub fn refreshResults(self: *State) void {
        const t0 = monoNs();
        var fold_buf: [query_max]u8 = undefined;
        const folded = search.foldAscii(&fold_buf, self.query());
        const q = search.parseQuery(folded);
        const now = nowEpoch();
        self.visible.clearRetainingCapacity();
        for (self.apps, 0..) |*app, i| {
            if (!self.matchesCategory(app, self.category)) continue;
            if (search.scoreApp(app, &q, now)) |sc| {
                self.visible.append(self.alloc, .{ .app_index = i, .score = sc.score, .mask = sc.mask }) catch {};
            }
        }
        std.mem.sort(Result, self.visible.items, {}, search.resultLessThan);
        if (self.visible.items.len == 0) {
            self.selected = 0;
        } else if (self.selected >= self.visible.items.len) {
            self.selected = self.visible.items.len - 1;
        }
        self.view_start = 0;
        self.ensureVisible();
        self.last_search_ns = monoNs() - t0;
    }

    pub fn ensureVisible(self: *State) void {
        const rows: usize = @intCast(@max(@as(i32, 1), self.cfg.lines));
        if (self.visible.items.len == 0) {
            self.view_start = 0;
            return;
        }
        if (self.selected < self.view_start) self.view_start = self.selected;
        if (self.selected >= self.view_start + rows) self.view_start = self.selected - rows + 1;
        const max_start = if (self.visible.items.len > rows) self.visible.items.len - rows else 0;
        if (self.view_start > max_start) self.view_start = max_start;
    }

    pub fn moveSelection(self: *State, delta: i32) bool {
        if (self.visible.items.len == 0) return false;
        const old = self.selected;
        const cur: i64 = @intCast(self.selected);
        const max_i: i64 = @intCast(self.visible.items.len - 1);
        self.selected = @intCast(std.math.clamp(cur + delta, 0, max_i));
        self.ensureVisible();
        return self.selected != old;
    }

    pub fn selectRow(self: *State, row: usize) bool {
        if (row >= self.cfg.lines) return false;
        const idx = self.view_start + row;
        if (idx >= self.visible.items.len) return false;
        self.hover_row = row;
        if (self.selected == idx) return false;
        self.selected = idx;
        self.ensureVisible();
        return true;
    }

    pub fn activateSelected(self: *State) void {
        if (self.visible.items.len == 0) return;
        self.pending_launch = self.visible.items[self.selected].app_index;
    }

    pub fn takePendingLaunch(self: *State) ?usize {
        const idx = self.pending_launch orelse return null;
        self.pending_launch = null;
        return idx;
    }

    pub fn recordLaunch(self: *State, app_index: usize) void {
        if (app_index >= self.apps.len) return;
        const app = &self.apps[app_index];
        if (app.use_count < std.math.maxInt(u32)) app.use_count += 1;
        app.last_used = nowEpoch();
        self.saveUsage();
    }

    pub fn toggleFavoriteSelected(self: *State) bool {
        if (self.visible.items.len == 0) return false;
        const app_index = self.visible.items[self.selected].app_index;
        self.apps[app_index].favorite = !self.apps[app_index].favorite;
        self.saveFavorites();
        self.refreshResults();
        return true;
    }

    pub fn setCategoryIndex(self: *State, idx: usize) bool {
        if (idx >= self.cat_count) return false;
        if (self.categories[idx] == self.category) return false;
        self.category = self.categories[idx];
        self.selected = 0;
        self.view_start = 0;
        self.hover_chip = idx;
        self.refreshResults();
        return true;
    }

    pub fn cycleCategory(self: *State, step: i32) bool {
        if (self.cat_count == 0) return false;
        const cur: i64 = @intCast(self.activeCategoryIndex());
        const count: i64 = @intCast(self.cat_count);
        const next_i = @mod(cur + step, count);
        return self.setCategoryIndex(@intCast(next_i));
    }

    pub fn setHoverChip(self: *State, idx: ?usize) bool {
        if (self.hover_chip == idx) return false;
        self.hover_chip = idx;
        return true;
    }

    pub fn setHoverRow(self: *State, row: ?usize) bool {
        if (self.hover_row == row) return false;
        self.hover_row = row;
        return true;
    }

    pub fn insertText(self: *State, text: []const u8) bool {
        if (text.len == 0 or self.query_len + text.len > query_max) return false;
        var rest_len = self.query_len - self.cursor;
        if (rest_len > 0) {
            // Copy backwards to allow overlap.
            var i = rest_len;
            while (i > 0) {
                i -= 1;
                self.query_buf[self.cursor + text.len + i] = self.query_buf[self.cursor + i];
            }
        }
        @memcpy(self.query_buf[self.cursor .. self.cursor + text.len], text);
        self.query_len += text.len;
        self.cursor += text.len;
        rest_len = 0;
        self.selected = 0;
        self.view_start = 0;
        self.refreshResults();
        return true;
    }

    fn prevCodepoint(self: *const State, pos: usize) usize {
        if (pos == 0) return 0;
        var p = pos - 1;
        while (p > 0 and (self.query_buf[p] & 0xC0) == 0x80) p -= 1;
        return p;
    }

    fn nextCodepoint(self: *const State, pos: usize) usize {
        if (pos >= self.query_len) return self.query_len;
        var p = pos + 1;
        while (p < self.query_len and (self.query_buf[p] & 0xC0) == 0x80) p += 1;
        return p;
    }

    pub fn backspace(self: *State) bool {
        if (self.cursor == 0) return false;
        const start = self.prevCodepoint(self.cursor);
        const n = self.cursor - start;
        const tail = self.query_len - self.cursor;
        if (tail > 0) std.mem.copyForwards(u8, self.query_buf[start .. start + tail], self.query_buf[self.cursor .. self.query_len]);
        self.query_len -= n;
        self.cursor = start;
        self.selected = 0;
        self.view_start = 0;
        self.refreshResults();
        return true;
    }

    pub fn deleteForward(self: *State) bool {
        if (self.cursor >= self.query_len) return false;
        const end = self.nextCodepoint(self.cursor);
        const n = end - self.cursor;
        const tail = self.query_len - end;
        if (tail > 0) std.mem.copyForwards(u8, self.query_buf[self.cursor .. self.cursor + tail], self.query_buf[end..self.query_len]);
        self.query_len -= n;
        self.selected = 0;
        self.view_start = 0;
        self.refreshResults();
        return true;
    }

    pub fn deleteWordBack(self: *State) bool {
        if (self.cursor == 0) return false;
        var start = self.cursor;
        while (start > 0 and self.query_buf[start - 1] == ' ') start -= 1;
        while (start > 0 and self.query_buf[start - 1] != ' ') start -= 1;
        const n = self.cursor - start;
        const tail = self.query_len - self.cursor;
        if (tail > 0) std.mem.copyForwards(u8, self.query_buf[start .. start + tail], self.query_buf[self.cursor .. self.query_len]);
        self.query_len -= n;
        self.cursor = start;
        self.selected = 0;
        self.view_start = 0;
        self.refreshResults();
        return true;
    }

    pub fn killToEnd(self: *State) bool {
        if (self.cursor >= self.query_len) return false;
        self.query_len = self.cursor;
        self.selected = 0;
        self.view_start = 0;
        self.refreshResults();
        return true;
    }

    pub fn clearQuery(self: *State) bool {
        if (self.query_len == 0) return false;
        self.query_len = 0;
        self.cursor = 0;
        self.selected = 0;
        self.view_start = 0;
        self.refreshResults();
        return true;
    }

    pub fn cursorLeft(self: *State) bool {
        if (self.cursor == 0) return false;
        self.cursor = self.prevCodepoint(self.cursor);
        return true;
    }

    pub fn cursorRight(self: *State) bool {
        if (self.cursor >= self.query_len) return false;
        self.cursor = self.nextCodepoint(self.cursor);
        return true;
    }

    pub fn cursorHome(self: *State) bool {
        if (self.cursor == 0) return false;
        self.cursor = 0;
        return true;
    }

    pub fn cursorEnd(self: *State) bool {
        if (self.cursor == self.query_len) return false;
        self.cursor = self.query_len;
        return true;
    }

    pub fn favoritesPath(self: *const State) ![]u8 {
        const alloc = self.alloc;
        const home = fsutil.getenv("HOME") orelse "/home";
        if (fsutil.getenv("XDG_CONFIG_HOME")) |cfg_home| {
            return std.fs.path.join(alloc, &.{ cfg_home, "rushlaunch", "favorites" });
        }
        return std.fmt.allocPrint(alloc, "{s}/.config/rushlaunch/favorites", .{home});
    }

    pub fn usagePath(self: *const State) ![]u8 {
        const alloc = self.alloc;
        const home = fsutil.getenv("HOME") orelse "/home";
        if (fsutil.getenv("XDG_CACHE_HOME")) |cache_home| {
            return std.fs.path.join(alloc, &.{ cache_home, "rushlaunch", "usage.tsv" });
        }
        return std.fmt.allocPrint(alloc, "{s}/.cache/rushlaunch/usage.tsv", .{home});
    }

    pub fn loadFavorites(self: *State) void {
        const path = self.favoritesPath() catch return;
        defer self.alloc.free(path);
        const data = fsutil.readFileAlloc(self.alloc, path, 512 * 1024) catch return;
        defer self.alloc.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const id = std.mem.trim(u8, raw, " \t\r");
            if (id.len == 0) continue;
            for (self.apps) |*app| {
                if (std.mem.eql(u8, app.id, id)) app.favorite = true;
            }
        }
    }

    pub fn saveFavorites(self: *State) void {
        const path = self.favoritesPath() catch return;
        defer self.alloc.free(path);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        for (self.apps) |app| {
            if (!app.favorite) continue;
            buf.appendSlice(self.alloc, app.id) catch return;
            buf.append(self.alloc, '\n') catch return;
        }
        fsutil.writeFileAtomic(path, buf.items) catch {};
    }

    pub fn loadUsage(self: *State) void {
        const path = self.usagePath() catch return;
        defer self.alloc.free(path);
        const data = fsutil.readFileAlloc(self.alloc, path, 1024 * 1024) catch return;
        defer self.alloc.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            var cols = std.mem.splitScalar(u8, line, '\t');
            const id = cols.next() orelse continue;
            const count_s = cols.next() orelse continue;
            const last_s = cols.next() orelse "0";
            const count = std.fmt.parseInt(u32, count_s, 10) catch continue;
            const last = std.fmt.parseInt(i64, last_s, 10) catch 0;
            for (self.apps) |*app| {
                if (std.mem.eql(u8, app.id, id)) {
                    app.use_count = count;
                    app.last_used = last;
                }
            }
        }
    }

    pub fn saveUsage(self: *State) void {
        const path = self.usagePath() catch return;
        defer self.alloc.free(path);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        for (self.apps) |app| {
            if (app.use_count == 0) continue;
            const line = std.fmt.allocPrint(self.alloc, "{s}\t{d}\t{d}\n", .{ app.id, app.use_count, app.last_used }) catch return;
            defer self.alloc.free(line);
            buf.appendSlice(self.alloc, line) catch return;
        }
        fsutil.writeFileAtomic(path, buf.items) catch {};
    }
};

test "query editing and cursor utf8" {
    const alloc = std.testing.allocator;
    var state = State{ .alloc = alloc, .cfg = Config.initDefault() };
    defer state.visible.deinit(alloc);
    try std.testing.expect(state.insertText("abc"));
    try std.testing.expectEqualStrings("abc", state.query());
    try std.testing.expect(state.cursorLeft());
    try std.testing.expect(state.insertText("é"));
    try std.testing.expectEqualStrings("abéc", state.query());
    try std.testing.expectEqual(@as(usize, 4), state.cursor);
    try std.testing.expect(state.backspace());
    try std.testing.expectEqualStrings("abc", state.query());
    try std.testing.expect(state.cursorLeft());
    try std.testing.expect(state.deleteForward());
    try std.testing.expectEqualStrings("ac", state.query());
    try std.testing.expect(state.clearQuery());
    try std.testing.expectEqualStrings("", state.query());
}

test "category cycling wraps" {
    const alloc = std.testing.allocator;
    var state = State{ .alloc = alloc, .cfg = Config.initDefault() };
    defer state.visible.deinit(alloc);
    state.categories[0] = .all;
    state.categories[1] = .internet;
    state.categories[2] = .system;
    state.cat_count = 3;
    state.category = .all;
    try std.testing.expect(state.cycleCategory(1));
    try std.testing.expectEqual(Category.internet, state.category);
    try std.testing.expect(state.cycleCategory(-1));
    try std.testing.expectEqual(Category.all, state.category);
    try std.testing.expect(state.cycleCategory(-1));
    try std.testing.expectEqual(Category.system, state.category);
}
