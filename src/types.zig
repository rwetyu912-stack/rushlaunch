const std = @import("std");

pub const Category = enum(u8) {
    all,
    favorites,
    development,
    graphics,
    internet,
    multimedia,
    office,
    games,
    system,
    utilities,
    education,
    settings,
};

pub const group_order = [_]Category{
    .development, .graphics, .internet, .multimedia, .office,
    .games,       .system,   .utilities, .education, .settings,
};

pub fn categoryLabel(cat: Category) []const u8 {
    return switch (cat) {
        .all => "Semua",
        .favorites => "Favorit",
        .development => "Dev",
        .graphics => "Grafis",
        .internet => "Internet",
        .multimedia => "Media",
        .office => "Kantor",
        .games => "Game",
        .system => "Sistem",
        .utilities => "Utilitas",
        .education => "Edukasi",
        .settings => "Atur",
    };
}

/// Extra words (English + Indonesian) used for matching, including category search.
pub fn categorySearchWords(cat: Category) []const u8 {
    return switch (cat) {
        .all => "all semua",
        .favorites => "favorite favourite favorit starred pinned",
        .development => "development dev programming pemrograman",
        .graphics => "graphics grafis design desain",
        .internet => "internet network jaringan",
        .multimedia => "multimedia media audio video",
        .office => "office kantor",
        .games => "game games permainan",
        .system => "system sistem",
        .utilities => "utility utilities utilitas",
        .education => "education edukasi",
        .settings => "settings pengaturan atur",
    };
}

pub fn categoryGlyph(cat: Category) []const u8 {
    return switch (cat) {
        .all => "\u{f00a}",
        .favorites => "\u{f005}",
        .development => "\u{f121}",
        .graphics => "\u{f03e}",
        .internet => "\u{f0ac}",
        .multimedia => "\u{f008}",
        .office => "\u{f0f6}",
        .games => "\u{f11b}",
        .system => "\u{f013}",
        .utilities => "\u{f0ad}",
        .education => "\u{f02d}",
        .settings => "\u{f1de}",
    };
}

pub fn categoryFromSlug(slug: []const u8) ?Category {
    inline for (@typeInfo(Category).@"enum".field_names, 0..) |name, idx| {
        if (std.ascii.eqlIgnoreCase(slug, name)) return @enumFromInt(idx);
    }
    const aliases = [_]struct { slug: []const u8, cat: Category }{
        .{ .slug = "semua", .cat = .all },
        .{ .slug = "all", .cat = .all },
        .{ .slug = "favorit", .cat = .favorites },
        .{ .slug = "fav", .cat = .favorites },
        .{ .slug = "dev", .cat = .development },
        .{ .slug = "grafis", .cat = .graphics },
        .{ .slug = "media", .cat = .multimedia },
        .{ .slug = "kantor", .cat = .office },
        .{ .slug = "sistem", .cat = .system },
        .{ .slug = "utilitas", .cat = .utilities },
        .{ .slug = "edukasi", .cat = .education },
        .{ .slug = "atur", .cat = .settings },
        .{ .slug = "settings", .cat = .settings },
    };
    for (aliases) |a| {
        if (std.ascii.eqlIgnoreCase(slug, a.slug)) return a.cat;
    }
    return null;
}

pub fn groupFromDesktopCategories(raw: []const u8) Category {
    var has_dev = false;
    var has_graphics = false;
    var has_internet = false;
    var has_multimedia = false;
    var has_office = false;
    var has_games = false;
    var has_system = false;
    var has_utilities = false;
    var has_education = false;
    var has_settings = false;

    var it = std.mem.splitScalar(u8, raw, ';');
    while (it.next()) |tok_raw| {
        const tok = std.mem.trim(u8, tok_raw, " \t");
        if (std.mem.eql(u8, tok, "Development")) has_dev = true else if (std.mem.eql(u8, tok, "Graphics")) has_graphics = true else if (std.mem.eql(u8, tok, "Network")) has_internet = true else if (std.mem.eql(u8, tok, "AudioVideo") or std.mem.eql(u8, tok, "Audio") or std.mem.eql(u8, tok, "Video") or std.mem.eql(u8, tok, "Player") or std.mem.eql(u8, tok, "Recorder")) has_multimedia = true else if (std.mem.eql(u8, tok, "Office")) has_office = true else if (std.mem.eql(u8, tok, "Game")) has_games = true else if (std.mem.eql(u8, tok, "System")) has_system = true else if (std.mem.eql(u8, tok, "Utility")) has_utilities = true else if (std.mem.eql(u8, tok, "Education") or std.mem.eql(u8, tok, "Science")) has_education = true else if (std.mem.eql(u8, tok, "Settings")) has_settings = true;
    }

    if (has_games) return .games;
    if (has_dev) return .development;
    if (has_graphics) return .graphics;
    if (has_internet) return .internet;
    if (has_multimedia) return .multimedia;
    if (has_office) return .office;
    if (has_education) return .education;
    if (has_settings) return .settings;
    if (has_system) return .system;
    if (has_utilities) return .utilities;
    return .utilities;
}

pub const App = struct {
    id: []u8,
    id_fold: []u8,
    name: []u8,
    name_fold: []u8,
    generic: []u8,
    generic_fold: []u8,
    comment: []u8,
    comment_fold: []u8,
    keywords_fold: []u8,
    icon: []u8,
    icon_path: ?[]u8 = null,
    icon_checked: bool = false,
    exec: []u8,
    workdir: []u8,
    terminal: bool = false,
    group: Category = .utilities,
    favorite: bool = false,
    use_count: u32 = 0,
    last_used: i64 = 0,

    pub fn deinit(self: *App, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.id_fold);
        alloc.free(self.name);
        alloc.free(self.name_fold);
        alloc.free(self.generic);
        alloc.free(self.generic_fold);
        alloc.free(self.comment);
        alloc.free(self.comment_fold);
        alloc.free(self.keywords_fold);
        alloc.free(self.icon);
        if (self.icon_path) |p| alloc.free(p);
        alloc.free(self.exec);
        alloc.free(self.workdir);
    }
};

pub const Result = struct {
    app_index: usize,
    score: f32,
    mask: u64 = 0,
};

test "groups map to one primary category" {
    try std.testing.expectEqual(Category.system, groupFromDesktopCategories("System;TerminalEmulator;"));
    try std.testing.expectEqual(Category.internet, groupFromDesktopCategories("Network;WebBrowser;"));
    try std.testing.expectEqual(Category.development, groupFromDesktopCategories("Graphics;Development;"));
    try std.testing.expectEqual(Category.multimedia, groupFromDesktopCategories("AudioVideo;"));
    try std.testing.expectEqual(Category.games, groupFromDesktopCategories("Game;ActionGame;"));
    try std.testing.expectEqual(Category.utilities, groupFromDesktopCategories(""));
}
