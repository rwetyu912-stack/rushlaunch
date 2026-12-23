const std = @import("std");
const fsutil = @import("fsutil.zig");

pub const Palette = struct {
    background: u32 = 0xFF202030,
    text: u32 = 0xFFA6ADC8,
    message: u32 = 0xFF8E94AD,
    prompt: u32 = 0xFFE8C07D,
    placeholder: u32 = 0xFF6E7389,
    input: u32 = 0xFFCDD6F4,
    match_color: u32 = 0xFFE8C07D,
    selection: u32 = 0xFF46485A,
    selection_text: u32 = 0xFFCDD6F4,
    selection_match: u32 = 0xFFE8C07D,
    counter: u32 = 0xFF8E94AD,
    border: u32 = 0xFF46485A,
};

pub const Config = struct {
    prompt_buf: [96]u8 = undefined,
    prompt_len: usize = 0,
    placeholder_buf: [160]u8 = undefined,
    placeholder_len: usize = 0,
    font_buf: [192]u8 = undefined,
    font_len: usize = 0,
    terminal_buf: [384]u8 = undefined,
    terminal_len: usize = 0,

    width_chars: u32 = 40,
    lines: u32 = 10,
    horizontal_pad: i32 = 16,
    vertical_pad: i32 = 10,
    inner_pad: i32 = 4,
    border_width: i32 = 0,
    radius: i32 = 14,
    selection_radius: i32 = 8,

    icons_enabled: bool = true,
    categories_enabled: bool = true,
    show_comments: bool = true,
    palette: Palette = .{},

    pub fn prompt(self: *const Config) []const u8 {
        return self.prompt_buf[0..self.prompt_len];
    }
    pub fn placeholder(self: *const Config) []const u8 {
        return self.placeholder_buf[0..self.placeholder_len];
    }
    pub fn font(self: *const Config) []const u8 {
        return self.font_buf[0..self.font_len];
    }
    pub fn terminal(self: *const Config) []const u8 {
        return self.terminal_buf[0..self.terminal_len];
    }

    fn setBuf(buf: []u8, len: *usize, value: []const u8) void {
        const n = @min(buf.len, value.len);
        @memcpy(buf[0..n], value[0..n]);
        len.* = n;
    }

    pub fn initDefault() Config {
        var cfg = Config{};
        setBuf(&cfg.prompt_buf, &cfg.prompt_len, ">");
        setBuf(&cfg.placeholder_buf, &cfg.placeholder_len, "Cari aplikasi...");
        setBuf(&cfg.font_buf, &cfg.font_len, "JetBrainsMono Nerd Font Mono 12");
        setBuf(&cfg.terminal_buf, &cfg.terminal_len, "foot -e {cmd}");
        return cfg;
    }

    pub fn load(alloc: std.mem.Allocator) Config {
        var cfg = initDefault();
        const home = fsutil.getenv("HOME") orelse "/home";
        const config_home = fsutil.getenv("XDG_CONFIG_HOME") orelse blk: {
            break :blk std.fmt.allocPrint(alloc, "{s}/.config", .{home}) catch return cfg;
        };
        defer if (fsutil.getenv("XDG_CONFIG_HOME") == null) alloc.free(config_home);

        const fuzzel_path = std.fs.path.join(alloc, &.{ config_home, "fuzzel", "fuzzel.ini" }) catch return cfg;
        defer alloc.free(fuzzel_path);
        cfg.applyFile(alloc, fuzzel_path);

        const own_path = std.fs.path.join(alloc, &.{ config_home, "rushlaunch", "config.ini" }) catch return cfg;
        defer alloc.free(own_path);
        cfg.applyFile(alloc, own_path);
        return cfg;
    }

    fn applyFile(self: *Config, alloc: std.mem.Allocator, path: []const u8) void {
        const data = fsutil.readFileAlloc(alloc, path, 256 * 1024) catch return;
        defer alloc.free(data);
        self.applyIni(data);
    }

    pub fn applyIni(self: *Config, data: []const u8) void {
        var section: enum { none, main, colors, border, ui, behavior } = .none;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') {
                const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
                const name = std.mem.trim(u8, line[1..end], " \t");
                section = if (std.mem.eql(u8, name, "main")) .main else if (std.mem.eql(u8, name, "colors")) .colors else if (std.mem.eql(u8, name, "border")) .border else if (std.mem.eql(u8, name, "ui")) .ui else if (std.mem.eql(u8, name, "behavior")) .behavior else .none;
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (val.len == 0) continue;

            switch (section) {
                .main => {
                    if (std.mem.eql(u8, key, "font")) {
                        var tmp: [192]u8 = undefined;
                        const pango_font = fuzzelFontToPango(&tmp, val);
                        setBuf(&self.font_buf, &self.font_len, pango_font);
                    } else if (std.mem.eql(u8, key, "prompt")) {
                        setBuf(&self.prompt_buf, &self.prompt_len, val);
                    } else if (std.mem.eql(u8, key, "placeholder")) {
                        setBuf(&self.placeholder_buf, &self.placeholder_len, val);
                    } else if (std.mem.eql(u8, key, "terminal")) {
                        setBuf(&self.terminal_buf, &self.terminal_len, val);
                    } else if (std.mem.eql(u8, key, "width")) {
                        self.width_chars = parseU32(val, self.width_chars, 20, 160);
                    } else if (std.mem.eql(u8, key, "lines")) {
                        self.lines = parseU32(val, self.lines, 1, 30);
                    } else if (std.mem.eql(u8, key, "horizontal-pad")) {
                        self.horizontal_pad = parseI32(val, self.horizontal_pad, 0, 96);
                    } else if (std.mem.eql(u8, key, "vertical-pad")) {
                        self.vertical_pad = parseI32(val, self.vertical_pad, 0, 96);
                    } else if (std.mem.eql(u8, key, "inner-pad")) {
                        self.inner_pad = parseI32(val, self.inner_pad, 0, 48);
                    } else if (std.mem.eql(u8, key, "icons-enabled")) {
                        self.icons_enabled = parseBool(val, self.icons_enabled);
                    } else if (std.mem.eql(u8, key, "show-comments")) {
                        self.show_comments = parseBool(val, self.show_comments);
                    } else if (std.mem.eql(u8, key, "categories-enabled")) {
                        self.categories_enabled = parseBool(val, self.categories_enabled);
                    }
                },
                .colors => {
                    const color = parseColor(val) orelse continue;
                    if (std.mem.eql(u8, key, "background")) self.palette.background = color else if (std.mem.eql(u8, key, "text")) self.palette.text = color else if (std.mem.eql(u8, key, "message")) self.palette.message = color else if (std.mem.eql(u8, key, "prompt")) self.palette.prompt = color else if (std.mem.eql(u8, key, "placeholder")) self.palette.placeholder = color else if (std.mem.eql(u8, key, "input")) self.palette.input = color else if (std.mem.eql(u8, key, "match")) self.palette.match_color = color else if (std.mem.eql(u8, key, "selection")) self.palette.selection = color else if (std.mem.eql(u8, key, "selection-text")) self.palette.selection_text = color else if (std.mem.eql(u8, key, "selection-match")) self.palette.selection_match = color else if (std.mem.eql(u8, key, "counter")) self.palette.counter = color else if (std.mem.eql(u8, key, "border")) self.palette.border = color;
                },
                .border, .ui => {
                    if (std.mem.eql(u8, key, "width") and section == .border) {
                        self.border_width = parseI32(val, self.border_width, 0, 16);
                    } else if (std.mem.eql(u8, key, "radius")) {
                        self.radius = parseI32(val, self.radius, 0, 48);
                    } else if (std.mem.eql(u8, key, "selection-radius")) {
                        self.selection_radius = parseI32(val, self.selection_radius, 0, 32);
                    } else if (std.mem.eql(u8, key, "show-comments")) {
                        self.show_comments = parseBool(val, self.show_comments);
                    }
                },
                .behavior => {
                    if (std.mem.eql(u8, key, "categories-enabled")) self.categories_enabled = parseBool(val, self.categories_enabled) else if (std.mem.eql(u8, key, "show-comments")) self.show_comments = parseBool(val, self.show_comments) else if (std.mem.eql(u8, key, "icons-enabled")) self.icons_enabled = parseBool(val, self.icons_enabled);
                },
                .none => {},
            }
        }
    }
};

fn parseBool(val: []const u8, default: bool) bool {
    if (std.ascii.eqlIgnoreCase(val, "true") or std.ascii.eqlIgnoreCase(val, "yes") or std.mem.eql(u8, val, "1") or std.ascii.eqlIgnoreCase(val, "on")) return true;
    if (std.ascii.eqlIgnoreCase(val, "false") or std.ascii.eqlIgnoreCase(val, "no") or std.mem.eql(u8, val, "0") or std.ascii.eqlIgnoreCase(val, "off")) return false;
    return default;
}

fn parseU32(val: []const u8, default: u32, min_v: u32, max_v: u32) u32 {
    const n = std.fmt.parseInt(u32, val, 10) catch return default;
    return std.math.clamp(n, min_v, max_v);
}

fn parseI32(val: []const u8, default: i32, min_v: i32, max_v: i32) i32 {
    const n = std.fmt.parseInt(i32, val, 10) catch return default;
    return std.math.clamp(n, min_v, max_v);
}

pub fn parseColor(val: []const u8) ?u32 {
    if (val.len == 0 or val[0] != '#') return null;
    const hex = val[1..];
    if (hex.len != 6 and hex.len != 8) return null;
    var rgb: u32 = 0;
    for (hex[0..6]) |ch| {
        const d: u32 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return null,
        };
        rgb = (rgb << 4) | d;
    }
    var alpha: u32 = 0xFF;
    if (hex.len == 8) {
        alpha = 0;
        for (hex[6..8]) |ch| {
            const d: u32 = switch (ch) {
                '0'...'9' => ch - '0',
                'a'...'f' => ch - 'a' + 10,
                'A'...'F' => ch - 'A' + 10,
                else => return null,
            };
            alpha = (alpha << 4) | d;
        }
    }
    return (alpha << 24) | rgb;
}

/// Convert fuzzel/fontconfig style "Family:size=12" to Pango "Family 12".
pub fn fuzzelFontToPango(out: []u8, input: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, input, ':') orelse {
        const n = @min(out.len, input.len);
        @memcpy(out[0..n], input[0..n]);
        return out[0..n];
    };
    const family = std.mem.trim(u8, input[0..colon], " \t");
    var size_pt: ?f32 = null;
    var it = std.mem.splitScalar(u8, input[colon + 1 ..], ':');
    while (it.next()) |part_raw| {
        const part = std.mem.trim(u8, part_raw, " \t");
        if (std.mem.startsWith(u8, part, "size=")) {
            size_pt = std.fmt.parseFloat(f32, part[5..]) catch null;
        } else if (std.mem.startsWith(u8, part, "pixelsize=")) {
            if (std.fmt.parseFloat(f32, part[10..])) |px| {
                size_pt = px * 0.75;
            } else |_| {}
        }
    }
    if (size_pt) |sz| {
        var num_buf: [24]u8 = undefined;
        const num = if (@abs(sz - @round(sz)) < 0.05)
            std.fmt.bufPrint(&num_buf, "{d}", .{@as(i32, @intFromFloat(@round(sz)))}) catch "12"
        else blk: {
            var tmp: [24]u8 = undefined;
            const raw = std.fmt.bufPrint(&tmp, "{d:.2}", .{sz}) catch break :blk "12";
            var end = raw.len;
            while (end > 0 and raw[end - 1] == '0') end -= 1;
            if (end > 0 and raw[end - 1] == '.') end -= 1;
            break :blk std.fmt.bufPrint(&num_buf, "{s}", .{raw[0..end]}) catch "12";
        };
        return std.fmt.bufPrint(out, "{s} {s}", .{ family, num }) catch input;
    }
    return std.fmt.bufPrint(out, "{s}", .{family}) catch input;
}

test "config parses fuzzel theme" {
    var cfg = Config.initDefault();
    cfg.applyIni(
        \\[main]
        \\font=JetBrainsMono Nerd Font Mono:size=12
        \\prompt=>
        \\placeholder=Cari aplikasi...
        \\width=40
        \\lines=10
        \\[colors]
        \\background=#202030ff
        \\prompt=#E8C07Dff
        \\selection=#46485Aff
        \\[border]
        \\width=0
        \\radius=0
    );
    try std.testing.expectEqualStrings("JetBrainsMono Nerd Font Mono 12", cfg.font());
    try std.testing.expectEqual(@as(u32, 40), cfg.width_chars);
    try std.testing.expectEqual(@as(u32, 0xFF202030), cfg.palette.background);
    try std.testing.expectEqual(@as(u32, 0xFFE8C07D), cfg.palette.prompt);
    try std.testing.expectEqual(@as(i32, 0), cfg.radius);
    try std.testing.expectEqual(@as(i32, 8), cfg.selection_radius);
}

test "color parsing 6 and 8 hex digits" {
    try std.testing.expectEqual(@as(?u32, 0xFFE8C07D), parseColor("#E8C07D"));
    try std.testing.expectEqual(@as(?u32, 0x80202030), parseColor("#20203080"));
    try std.testing.expectEqual(@as(?u32, null), parseColor("blue"));
}

test "font conversion pixelsize" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("JetBrainsMono Nerd Font Mono 13.5", fuzzelFontToPango(&buf, "JetBrainsMono Nerd Font Mono:pixelsize=18"));
}
