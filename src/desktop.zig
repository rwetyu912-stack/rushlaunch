const std = @import("std");
const c = @import("c");
const fsutil = @import("fsutil.zig");
const types = @import("types.zig");
const App = types.App;
const Category = types.Category;

const Locale = struct {
    lang_buf: [32]u8 = undefined,
    lang_len: usize = 0,
    country_buf: [16]u8 = undefined,
    country_len: usize = 0,

    fn lang(self: *const Locale) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }
    fn country(self: *const Locale) []const u8 {
        return self.country_buf[0..self.country_len];
    }
};

fn currentLocale() Locale {
    var loc = Locale{};
    const raw = fsutil.getenv("LC_ALL") orelse fsutil.getenv("LC_MESSAGES") orelse fsutil.getenv("LANG") orelse return loc;
    var tag = raw;
    if (std.mem.indexOfAny(u8, tag, ".@")) |i| tag = tag[0..i];
    const sep = std.mem.indexOfAny(u8, tag, "_-");
    const lang_part = if (sep) |i| tag[0..i] else tag;
    if (std.mem.eql(u8, lang_part, "C") or std.mem.eql(u8, lang_part, "POSIX")) return loc;
    if (lang_part.len > 0 and lang_part.len <= loc.lang_buf.len) {
        for (lang_part, 0..) |ch, i| loc.lang_buf[i] = std.ascii.toLower(ch);
        loc.lang_len = lang_part.len;
    }
    if (sep) |i| {
        var country_part = tag[i + 1 ..];
        if (std.mem.indexOfAny(u8, country_part, "@")) |j| country_part = country_part[0..j];
        if (country_part.len > 0 and country_part.len <= loc.country_buf.len) {
            for (country_part, 0..) |ch, k| loc.country_buf[k] = std.ascii.toUpper(ch);
            loc.country_len = country_part.len;
        }
    }
    return loc;
}

fn localeRank(key: []const u8, loc: *const Locale) u8 {
    if (loc.lang_len == 0) return 0;
    var base = key;
    var country: []const u8 = "";
    if (std.mem.indexOfAny(u8, base, "@")) |i| base = base[0..i];
    if (std.mem.indexOfAny(u8, base, "_-")) |i| {
        country = base[i + 1 ..];
        base = base[0..i];
    }
    if (base.len != loc.lang_len) return 0;
    for (base, loc.lang()) |a, b| {
        if (std.ascii.toLower(a) != b) return 0;
    }
    if (country.len == 0) return 1;
    if (country.len == loc.country_len) {
        var same = true;
        for (country, loc.country()) |a, b| {
            if (std.ascii.toUpper(a) != b) same = false;
        }
        if (same) return 3;
    }
    return 0;
}

fn appendUnescaped(list: *std.ArrayList(u8), alloc: std.mem.Allocator, val: []const u8) !void {
    var i: usize = 0;
    while (i < val.len) : (i += 1) {
        const ch = val[i];
        if (ch == '\\' and i + 1 < val.len) {
            i += 1;
            const esc = switch (val[i]) {
                's' => ' ',
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                else => val[i],
            };
            try list.append(alloc, esc);
        } else {
            try list.append(alloc, ch);
        }
    }
}

fn dupeFold(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, src.len);
    for (src, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out;
}

fn pickStrings(alloc: std.mem.Allocator, localized: *std.ArrayList(u8), base: *std.ArrayList(u8)) ![]u8 {
    const src = if (localized.items.len > 0) localized.items else base.items;
    return alloc.dupe(u8, src);
}

fn listContainsToken(list: []const u8, token: []const u8, sep: u8) bool {
    var it = std.mem.splitScalar(u8, list, sep);
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, t, token)) return true;
    }
    return false;
}

fn currentDesktopInList(list: []const u8, xdg_current: []const u8) bool {
    var it = std.mem.splitScalar(u8, xdg_current, ':');
    while (it.next()) |desktop| {
        if (desktop.len > 0 and listContainsToken(list, desktop, ';')) return true;
    }
    return false;
}

fn tryExecExists(try_exec: []const u8) bool {
    if (try_exec.len == 0) return true;
    if (std.mem.indexOfScalar(u8, try_exec, '/') != null) {
        var b: [fsutil.max_path]u8 = undefined;
        const z = fsutil.toZ(&b, try_exec) orelse return false;
        return c.access(z, c.X_OK) == 0;
    }
    const path_env = fsutil.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var b: [fsutil.max_path]u8 = undefined;
        const full = std.fmt.bufPrint(&b, "{s}/{s}", .{ dir, try_exec }) catch continue;
        const z = fsutil.toZ(&b, full) orelse continue;
        if (c.access(z, c.X_OK) == 0) return true;
    }
    return false;
}

/// Parse one .desktop file's [Desktop Entry] group. Returns null for entries
/// that should not be shown in the launcher.
pub fn parseDesktopEntry(alloc: std.mem.Allocator, id: []const u8, data: []const u8, xdg_current: []const u8) !?App {
    var name_base: std.ArrayList(u8) = .empty;
    var name_loc: std.ArrayList(u8) = .empty;
    var generic_base: std.ArrayList(u8) = .empty;
    var generic_loc: std.ArrayList(u8) = .empty;
    var comment_base: std.ArrayList(u8) = .empty;
    var comment_loc: std.ArrayList(u8) = .empty;
    var keywords_base: std.ArrayList(u8) = .empty;
    var keywords_loc: std.ArrayList(u8) = .empty;
    var exec_buf: std.ArrayList(u8) = .empty;
    var icon_buf: std.ArrayList(u8) = .empty;
    var path_buf: std.ArrayList(u8) = .empty;
    var categories_buf: std.ArrayList(u8) = .empty;
    var only_show: std.ArrayList(u8) = .empty;
    var not_show: std.ArrayList(u8) = .empty;
    var try_exec_buf: std.ArrayList(u8) = .empty;
    defer name_base.deinit(alloc);
    defer name_loc.deinit(alloc);
    defer generic_base.deinit(alloc);
    defer generic_loc.deinit(alloc);
    defer comment_base.deinit(alloc);
    defer comment_loc.deinit(alloc);
    defer keywords_base.deinit(alloc);
    defer keywords_loc.deinit(alloc);
    defer exec_buf.deinit(alloc);
    defer icon_buf.deinit(alloc);
    defer path_buf.deinit(alloc);
    defer categories_buf.deinit(alloc);
    defer only_show.deinit(alloc);
    defer not_show.deinit(alloc);
    defer try_exec_buf.deinit(alloc);

    var name_rank: u8 = 0;
    var generic_rank: u8 = 0;
    var comment_rank: u8 = 0;
    var keywords_rank: u8 = 0;
    var type_ok = false;
    var no_display = false;
    var hidden = false;
    var terminal = false;

    const loc = currentLocale();
    var in_entry = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len == 0) continue;

        if (std.mem.eql(u8, key, "Type")) {
            type_ok = std.mem.eql(u8, val, "Application");
        } else if (std.mem.eql(u8, key, "Name")) {
            name_base.clearRetainingCapacity();
            try appendUnescaped(&name_base, alloc, val);
        } else if (std.mem.eql(u8, key, "GenericName")) {
            generic_base.clearRetainingCapacity();
            try appendUnescaped(&generic_base, alloc, val);
        } else if (std.mem.eql(u8, key, "Comment")) {
            comment_base.clearRetainingCapacity();
            try appendUnescaped(&comment_base, alloc, val);
        } else if (std.mem.eql(u8, key, "Keywords")) {
            keywords_base.clearRetainingCapacity();
            try appendUnescaped(&keywords_base, alloc, val);
        } else if (std.mem.eql(u8, key, "Exec")) {
            exec_buf.clearRetainingCapacity();
            try exec_buf.appendSlice(alloc, val);
        } else if (std.mem.eql(u8, key, "Icon")) {
            icon_buf.clearRetainingCapacity();
            try icon_buf.appendSlice(alloc, val);
        } else if (std.mem.eql(u8, key, "Path")) {
            path_buf.clearRetainingCapacity();
            try appendUnescaped(&path_buf, alloc, val);
        } else if (std.mem.eql(u8, key, "Categories")) {
            categories_buf.clearRetainingCapacity();
            try categories_buf.appendSlice(alloc, val);
        } else if (std.mem.eql(u8, key, "OnlyShowIn")) {
            only_show.clearRetainingCapacity();
            try only_show.appendSlice(alloc, val);
        } else if (std.mem.eql(u8, key, "NotShowIn")) {
            not_show.clearRetainingCapacity();
            try not_show.appendSlice(alloc, val);
        } else if (std.mem.eql(u8, key, "TryExec")) {
            try_exec_buf.clearRetainingCapacity();
            try try_exec_buf.appendSlice(alloc, val);
        } else if (std.mem.eql(u8, key, "NoDisplay")) {
            no_display = std.mem.eql(u8, val, "true");
        } else if (std.mem.eql(u8, key, "Hidden")) {
            hidden = std.mem.eql(u8, val, "true");
        } else if (std.mem.eql(u8, key, "Terminal")) {
            terminal = std.mem.eql(u8, val, "true");
        } else if (std.mem.startsWith(u8, key, "Name[")) {
            const rank = localeRank(key[5 .. key.len - 1], &loc);
            if (rank > name_rank) {
                name_rank = rank;
                name_loc.clearRetainingCapacity();
                try appendUnescaped(&name_loc, alloc, val);
            }
        } else if (std.mem.startsWith(u8, key, "GenericName[")) {
            const rank = localeRank(key[12 .. key.len - 1], &loc);
            if (rank > generic_rank) {
                generic_rank = rank;
                generic_loc.clearRetainingCapacity();
                try appendUnescaped(&generic_loc, alloc, val);
            }
        } else if (std.mem.startsWith(u8, key, "Comment[")) {
            const rank = localeRank(key[8 .. key.len - 1], &loc);
            if (rank > comment_rank) {
                comment_rank = rank;
                comment_loc.clearRetainingCapacity();
                try appendUnescaped(&comment_loc, alloc, val);
            }
        } else if (std.mem.startsWith(u8, key, "Keywords[")) {
            const rank = localeRank(key[9 .. key.len - 1], &loc);
            if (rank > keywords_rank) {
                keywords_rank = rank;
                keywords_loc.clearRetainingCapacity();
                try appendUnescaped(&keywords_loc, alloc, val);
            }
        }
    }

    if (!type_ok or no_display or hidden) return null;
    if (name_base.items.len == 0 and name_loc.items.len == 0) return null;
    if (exec_buf.items.len == 0) return null;
    if (only_show.items.len > 0 and !currentDesktopInList(only_show.items, xdg_current)) return null;
    if (not_show.items.len > 0 and currentDesktopInList(not_show.items, xdg_current)) return null;
    if (!tryExecExists(try_exec_buf.items)) return null;

    const name = try pickStrings(alloc, &name_loc, &name_base);
    errdefer alloc.free(name);
    const generic = try pickStrings(alloc, &generic_loc, &generic_base);
    errdefer alloc.free(generic);
    const comment = try pickStrings(alloc, &comment_loc, &comment_base);
    errdefer alloc.free(comment);
    const keywords = try pickStrings(alloc, &keywords_loc, &keywords_base);
    defer alloc.free(keywords);
    const icon = try alloc.dupe(u8, icon_buf.items);
    errdefer alloc.free(icon);
    const exec = try alloc.dupe(u8, exec_buf.items);
    errdefer alloc.free(exec);
    const workdir = try alloc.dupe(u8, path_buf.items);
    errdefer alloc.free(workdir);
    const id_copy = try alloc.dupe(u8, id);
    errdefer alloc.free(id_copy);

    const name_fold = try dupeFold(alloc, name);
    errdefer alloc.free(name_fold);
    const generic_fold = try dupeFold(alloc, generic);
    errdefer alloc.free(generic_fold);
    const comment_fold = try dupeFold(alloc, comment);
    errdefer alloc.free(comment_fold);
    const id_fold = try dupeFold(alloc, id);
    errdefer alloc.free(id_fold);

    var kw_all: std.ArrayList(u8) = .empty;
    defer kw_all.deinit(alloc);
    try kw_all.appendSlice(alloc, keywords);
    if (categories_buf.items.len > 0) {
        try kw_all.append(alloc, ' ');
        for (categories_buf.items) |ch| try kw_all.append(alloc, if (ch == ';') ' ' else ch);
    }
    const keywords_fold = try dupeFold(alloc, kw_all.items);
    errdefer alloc.free(keywords_fold);

    const group = types.groupFromDesktopCategories(categories_buf.items);
    return App{
        .id = id_copy,
        .id_fold = id_fold,
        .name = name,
        .name_fold = name_fold,
        .generic = generic,
        .generic_fold = generic_fold,
        .comment = comment,
        .comment_fold = comment_fold,
        .keywords_fold = keywords_fold,
        .icon = icon,
        .exec = exec,
        .workdir = workdir,
        .terminal = terminal,
        .group = group,
    };
}

fn appLessThan(_: void, a: App, b: App) bool {
    return std.mem.order(u8, a.name_fold, b.name_fold) == .lt;
}

/// Scan XDG application directories, honoring desktop-file precedence.
pub fn discover(alloc: std.mem.Allocator) ![]App {
    var dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (dirs.items) |d| alloc.free(d);
        dirs.deinit(alloc);
    }

    const home = fsutil.getenv("HOME") orelse "/home";
    if (fsutil.getenv("XDG_DATA_HOME")) |data_home| {
        try dirs.append(alloc, try std.fs.path.join(alloc, &.{ data_home, "applications" }));
    } else {
        try dirs.append(alloc, try std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home}));
    }
    try dirs.append(alloc, try std.fmt.allocPrint(alloc, "{s}/.local/share/flatpak/exports/share/applications", .{home}));

    const data_dirs = fsutil.getenv("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
    var it = std.mem.splitScalar(u8, data_dirs, ':');
    while (it.next()) |raw| {
        const d = std.mem.trim(u8, raw, " \t");
        if (d.len == 0) continue;
        try dirs.append(alloc, try std.fs.path.join(alloc, &.{ d, "applications" }));
    }
    try dirs.append(alloc, try alloc.dupe(u8, "/var/lib/flatpak/exports/share/applications"));
    try dirs.append(alloc, try alloc.dupe(u8, "/var/lib/snapd/desktop/applications"));

    const xdg_current = fsutil.getenv("XDG_CURRENT_DESKTOP") orelse "";

    var apps: std.ArrayList(App) = .empty;
    errdefer {
        for (apps.items) |*a| a.deinit(alloc);
        apps.deinit(alloc);
    }
    var seen = std.StringHashMap(void).init(alloc);
    defer {
        var kit = seen.keyIterator();
        while (kit.next()) |k| alloc.free(k.*);
        seen.deinit();
    }

    for (dirs.items) |dir| {
        const names = fsutil.listDir(alloc, dir) catch continue;
        defer fsutil.freeNames(alloc, names);
        for (names) |filename| {
            if (!std.mem.endsWith(u8, filename, ".desktop")) continue;
            if (seen.contains(filename)) continue;
            const key_dup = try alloc.dupe(u8, filename);
            try seen.put(key_dup, {});
            const path = try std.fs.path.join(alloc, &.{ dir, filename });
            defer alloc.free(path);
            const data = fsutil.readFileAlloc(alloc, path, 512 * 1024) catch continue;
            defer alloc.free(data);
            const parsed = try parseDesktopEntry(alloc, filename, data, xdg_current);
            if (parsed) |app| try apps.append(alloc, app);
        }
    }

    std.mem.sort(App, apps.items, {}, appLessThan);
    return apps.toOwnedSlice(alloc);
}

/// Resolve an app icon to a file path, cached on the App. Returns null when no
/// icon file can be found (the UI then draws a category glyph fallback).
pub fn resolveIcon(alloc: std.mem.Allocator, app: *App) ?[]const u8 {
    if (app.icon_checked) return app.icon_path;
    app.icon_checked = true;

    if (app.icon.len > 0 and app.icon[0] == '/') {
        if (fsutil.fileExists(app.icon)) {
            app.icon_path = alloc.dupe(u8, app.icon) catch null;
            return app.icon_path;
        }
    }

    const themes = [_][]const u8{ "Papirus", "hicolor", "Papirus-Dark", "Adwaita", "breeze", "Papirus-Light", "default" };
    const sizes = [_][]const u8{ "64x64", "48x48", "128x128", "32x32", "256x256", "scalable", "24x24", "512x512", "96x96", "72x72" };
    const exts = [_][]const u8{ ".svg", ".png" };

    const home = fsutil.getenv("HOME") orelse "/home";
    const data_home = fsutil.getenv("XDG_DATA_HOME");
    var roots_buf: [8][]u8 = undefined;
    var roots_len: usize = 0;
    defer for (roots_buf[0..roots_len]) |r| alloc.free(r);

    if (data_home) |dh| {
        if (std.fmt.allocPrint(alloc, "{s}/icons", .{dh})) |p| {
            roots_buf[roots_len] = p;
            roots_len += 1;
        } else |_| {}
    } else {
        if (std.fmt.allocPrint(alloc, "{s}/.local/share/icons", .{home})) |p| {
            roots_buf[roots_len] = p;
            roots_len += 1;
        } else |_| {}
    }
    if (std.fmt.allocPrint(alloc, "{s}/.icons", .{home})) |p| {
        if (roots_len < roots_buf.len) {
            roots_buf[roots_len] = p;
            roots_len += 1;
        } else alloc.free(p);
    } else |_| {}
    const data_dirs = fsutil.getenv("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
    var dit = std.mem.splitScalar(u8, data_dirs, ':');
    while (dit.next()) |raw| {
        const d = std.mem.trim(u8, raw, " \t");
        if (d.len == 0 or roots_len >= roots_buf.len) continue;
        if (std.fmt.allocPrint(alloc, "{s}/icons", .{d})) |p| {
            roots_buf[roots_len] = p;
            roots_len += 1;
        } else |_| {}
    }

    const fallback_cat = switch (app.group) {
        .development => "applications-development",
        .graphics => "applications-graphics",
        .internet => "applications-internet",
        .multimedia => "applications-multimedia",
        .office => "applications-office",
        .games => "applications-games",
        .system => "applications-system",
        .utilities => "applications-utilities",
        .education => "applications-education",
        .settings => "preferences-system",
        else => "application-x-executable",
    };
    var names_buf: [2][]const u8 = .{ app.icon, "" };
    var names_len: usize = if (app.icon.len > 0) 1 else 0;
    names_buf[names_len] = fallback_cat;
    names_len += 1;

    var path_buf: [fsutil.max_path]u8 = undefined;
    for (names_buf[0..names_len]) |icon| {
        if (icon.len == 0) continue;
        if (icon[0] == '/') {
            if (fsutil.fileExists(icon)) {
                app.icon_path = alloc.dupe(u8, icon) catch null;
                return app.icon_path;
            }
            continue;
        }
        for (roots_buf[0..roots_len]) |root| {
            if (!fsutil.dirExists(root)) continue;
            for (themes) |theme| {
                for (sizes) |size| {
                    if (std.mem.endsWith(u8, icon, ".svg") or std.mem.endsWith(u8, icon, ".png") or std.mem.endsWith(u8, icon, ".xpm")) {
                        const p = std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}/apps/{s}", .{ root, theme, size, icon }) catch continue;
                        if (fsutil.fileExists(p)) {
                            app.icon_path = alloc.dupe(u8, p) catch null;
                            return app.icon_path;
                        }
                    } else {
                        for (exts) |ext| {
                            const p = std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}/apps/{s}{s}", .{ root, theme, size, icon, ext }) catch continue;
                            if (fsutil.fileExists(p)) {
                                app.icon_path = alloc.dupe(u8, p) catch null;
                                return app.icon_path;
                            }
                        }
                    }
                }
            }
        }
        if (std.fmt.bufPrint(&path_buf, "/usr/share/pixmaps/{s}.png", .{icon})) |p| {
            if (fsutil.fileExists(p)) {
                app.icon_path = alloc.dupe(u8, p) catch null;
                return app.icon_path;
            }
        } else |_| {}
        if (std.fmt.bufPrint(&path_buf, "/usr/share/pixmaps/{s}.svg", .{icon})) |p| {
            if (fsutil.fileExists(p)) {
                app.icon_path = alloc.dupe(u8, p) catch null;
                return app.icon_path;
            }
        } else |_| {}
    }
    return null;
}

pub const Argv = struct {
    items: [][]u8,

    pub fn deinit(self: *Argv, alloc: std.mem.Allocator) void {
        for (self.items) |a| alloc.free(a);
        alloc.free(self.items);
    }
};

fn expandFieldCodes(alloc: std.mem.Allocator, token: []const u8, app: *const App, out: *std.ArrayList([]u8)) !void {
    if (std.mem.eql(u8, token, "%i")) {
        if (app.icon.len > 0) {
            try out.append(alloc, try alloc.dupe(u8, "--icon"));
            try out.append(alloc, try alloc.dupe(u8, app.icon));
        }
        return;
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var i: usize = 0;
    while (i < token.len) {
        if (token[i] == '%' and i + 1 < token.len) {
            const code = token[i + 1];
            i += 2;
            switch (code) {
                '%' => try buf.append(alloc, '%'),
                'c' => try buf.appendSlice(alloc, app.name),
                'k' => try buf.appendSlice(alloc, app.id),
                'f', 'F', 'u', 'U', 'd', 'D', 'n', 'N', 'v', 'm', 'i' => {},
                else => {},
            }
        } else {
            try buf.append(alloc, token[i]);
            i += 1;
        }
    }
    if (buf.items.len > 0) try out.append(alloc, try buf.toOwnedSlice(alloc));
}

fn splitExecTokens(alloc: std.mem.Allocator, s: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |t| alloc.free(t);
        out.deinit(alloc);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(alloc);
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
            } else if (ch == '\\' and quote == '"' and i + 1 < s.len) {
                i += 1;
                try cur.append(alloc, s[i]);
            } else {
                try cur.append(alloc, ch);
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '\\' and i + 1 < s.len) {
            i += 1;
            try cur.append(alloc, s[i]);
        } else if (ch == ' ' or ch == '\t') {
            if (cur.items.len > 0) {
                try out.append(alloc, try cur.toOwnedSlice(alloc));
            }
        } else {
            try cur.append(alloc, ch);
        }
    }
    if (cur.items.len > 0) try out.append(alloc, try cur.toOwnedSlice(alloc));
    return out;
}

fn splitPlainTokens(alloc: std.mem.Allocator, s: []const u8) !std.ArrayList([]u8) {
    return splitExecTokens(alloc, s);
}

/// Build the final argv for launching an app, including field-code expansion
/// and terminal wrapping when Terminal=true.
pub fn buildArgv(alloc: std.mem.Allocator, app: *const App, terminal_tpl: []const u8) !Argv {
    var exec_tokens = try splitPlainTokens(alloc, app.exec);
    defer {
        for (exec_tokens.items) |t| alloc.free(t);
        exec_tokens.deinit(alloc);
    }
    var app_argv: std.ArrayList([]u8) = .empty;
    defer {
        for (app_argv.items) |a| alloc.free(a);
        app_argv.deinit(alloc);
    }
    for (exec_tokens.items) |tok| try expandFieldCodes(alloc, tok, app, &app_argv);
    if (app_argv.items.len == 0) return error.EmptyExec;

    if (!app.terminal) {
        return .{ .items = try app_argv.toOwnedSlice(alloc) };
    }

    var term_tokens = try splitPlainTokens(alloc, terminal_tpl);
    defer {
        for (term_tokens.items) |t| alloc.free(t);
        term_tokens.deinit(alloc);
    }
    var final: std.ArrayList([]u8) = .empty;
    errdefer {
        for (final.items) |a| alloc.free(a);
        final.deinit(alloc);
    }
    var substituted = false;
    for (term_tokens.items) |tok| {
        if (std.mem.eql(u8, tok, "{cmd}")) {
            substituted = true;
            for (app_argv.items) |a| try final.append(alloc, try alloc.dupe(u8, a));
        } else {
            try final.append(alloc, try alloc.dupe(u8, tok));
        }
    }
    if (!substituted) {
        for (app_argv.items) |a| try final.append(alloc, try alloc.dupe(u8, a));
    }
    return .{ .items = try final.toOwnedSlice(alloc) };
}

pub fn launch(alloc: std.mem.Allocator, app: *const App, terminal_tpl: []const u8) !void {
    var argv = try buildArgv(alloc, app, terminal_tpl);
    defer argv.deinit(alloc);

    var zlist: std.ArrayList(?[*:0]const u8) = .empty;
    var zowned: std.ArrayList([:0]u8) = .empty;
    defer {
        zlist.deinit(alloc);
        for (zowned.items) |z| alloc.free(z);
        zowned.deinit(alloc);
    }
    for (argv.items) |a| {
        const z = try alloc.allocSentinel(u8, a.len, 0);
        @memcpy(z, a);
        try zowned.append(alloc, z);
        try zlist.append(alloc, z.ptr);
    }
    try zlist.append(alloc, null);

    var wbuf: [fsutil.max_path]u8 = undefined;
    const workdir_z: ?[*:0]const u8 = if (app.workdir.len > 0) fsutil.toZ(&wbuf, app.workdir) else null;

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.setsid();
        if (workdir_z) |wz| _ = c.chdir(wz);
        const devnull = c.open("/dev/null", c.O_RDWR);
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
            if (devnull > 2) _ = c.close(devnull);
        }
        _ = c.execvp(zlist.items[0].?, @ptrCast(zlist.items.ptr));
        c._exit(127);
    }
}

test "parse desktop entry and skip NoDisplay/Hidden" {
    const alloc = std.testing.allocator;
    const sample =
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Foot
        \\Name[id]=Foot ID
        \\GenericName=Terminal
        \\Comment=A wayland native terminal emulator
        \\Exec=foot -e %f
        \\Icon=foot
        \\Terminal=true
        \\Categories=System;TerminalEmulator;
        \\Keywords=shell;prompt;command;
        \\NoDisplay=false
        \\
    ;
    const app_opt = try parseDesktopEntry(alloc, "foot.desktop", sample, "mango");
    try std.testing.expect(app_opt != null);
    var app = app_opt.?;
    defer app.deinit(alloc);
    try std.testing.expectEqualStrings("foot.desktop", app.id);
    try std.testing.expectEqualStrings("Foot", app.name);
    try std.testing.expectEqual(Category.system, app.group);
    try std.testing.expect(app.terminal);

    const hidden =
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Hidden
        \\Exec=hidden
        \\NoDisplay=true
        \\
    ;
    try std.testing.expect((try parseDesktopEntry(alloc, "hidden.desktop", hidden, "mango")) == null);

    const localized =
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Editor
        \\Name[id_ID]=Penyunting
        \\Exec=editor
        \\Categories=Development;
        \\
    ;
    var loc_app = (try parseDesktopEntry(alloc, "editor.desktop", localized, "mango")).?;
    defer loc_app.deinit(alloc);
    try std.testing.expectEqualStrings("editor.desktop", loc_app.id);
}

test "build argv expands field codes and wraps terminal apps" {
    const alloc = std.testing.allocator;
    var app = App{
        .id = try alloc.dupe(u8, "wolf.desktop"),
        .id_fold = try alloc.dupe(u8, "wolf.desktop"),
        .name = try alloc.dupe(u8, "LibreWolf"),
        .name_fold = try alloc.dupe(u8, "librewolf"),
        .generic = try alloc.dupe(u8, ""),
        .generic_fold = try alloc.dupe(u8, ""),
        .comment = try alloc.dupe(u8, ""),
        .comment_fold = try alloc.dupe(u8, ""),
        .keywords_fold = try alloc.dupe(u8, ""),
        .icon = try alloc.dupe(u8, "librewolf"),
        .exec = try alloc.dupe(u8, "/usr/lib/librewolf/librewolf --name \"My Wolf\" %u"),
        .workdir = try alloc.dupe(u8, ""),
        .group = .internet,
    };
    defer app.deinit(alloc);
    var argv = try buildArgv(alloc, &app, "foot -e {cmd}");
    defer argv.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), argv.items.len);
    try std.testing.expectEqualStrings("/usr/lib/librewolf/librewolf", argv.items[0]);
    try std.testing.expectEqualStrings("--name", argv.items[1]);
    try std.testing.expectEqualStrings("My Wolf", argv.items[2]);

    var term_app = App{
        .id = try alloc.dupe(u8, "htop.desktop"),
        .id_fold = try alloc.dupe(u8, "htop.desktop"),
        .name = try alloc.dupe(u8, "Htop"),
        .name_fold = try alloc.dupe(u8, "htop"),
        .generic = try alloc.dupe(u8, ""),
        .generic_fold = try alloc.dupe(u8, ""),
        .comment = try alloc.dupe(u8, ""),
        .comment_fold = try alloc.dupe(u8, ""),
        .keywords_fold = try alloc.dupe(u8, ""),
        .icon = try alloc.dupe(u8, "htop"),
        .exec = try alloc.dupe(u8, "htop %U"),
        .workdir = try alloc.dupe(u8, ""),
        .terminal = true,
        .group = .system,
    };
    defer term_app.deinit(alloc);
    var argv2 = try buildArgv(alloc, &term_app, "foot -e {cmd}");
    defer argv2.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), argv2.items.len);
    try std.testing.expectEqualStrings("foot", argv2.items[0]);
    try std.testing.expectEqualStrings("-e", argv2.items[1]);
    try std.testing.expectEqualStrings("htop", argv2.items[2]);
}
