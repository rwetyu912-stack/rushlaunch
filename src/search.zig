const std = @import("std");
const types = @import("types.zig");
const App = types.App;
const Result = types.Result;

pub const Query = struct {
    tokens: [8][]const u8 = undefined,
    len: usize = 0,
};

pub fn foldAscii(out: []u8, input: []const u8) []const u8 {
    const n = @min(out.len, input.len);
    for (input[0..n], 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out[0..n];
}

pub fn parseQuery(folded: []const u8) Query {
    var q = Query{};
    var it = std.mem.tokenizeAny(u8, folded, " \t\r\n");
    while (it.next()) |tok| {
        if (q.len >= q.tokens.len) break;
        q.tokens[q.len] = tok;
        q.len += 1;
    }
    return q;
}

pub const Scored = struct {
    score: f32,
    mask: u64 = 0,
};

fn isBoundary(text: []const u8, idx: usize) bool {
    if (idx == 0) return true;
    return switch (text[idx - 1]) {
        ' ', '-', '_', '.', '/', ':', '(', '[' => true,
        else => false,
    };
}

const Match = struct {
    score: f32,
    mask: u64,
};

fn lowMask(n: usize) u64 {
    if (n >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(n)) - 1;
}

fn fuzzySubseq(token: []const u8, text: []const u8, weight: f32, base_mask: usize) ?Match {
    if (token.len < 2 or text.len < token.len) return null;
    var score: f32 = weight + 520.0;
    var mask: u64 = 0;
    var pos: usize = 0;
    var prev: ?usize = null;
    for (token) |ch| {
        const found_rel = std.mem.indexOfScalarPos(u8, text, pos, ch) orelse return null;
        if (prev) |p| {
            if (found_rel == p + 1) {
                score += 30.0;
            } else {
                const gap: f32 = @floatFromInt(found_rel - p - 1);
                score -= @min(80.0, gap * 11.0);
            }
        }
        if (isBoundary(text, found_rel)) score += 38.0;
        const bit = base_mask + found_rel;
        if (bit < 64) mask |= @as(u64, 1) << @intCast(bit);
        prev = found_rel;
        pos = found_rel + 1;
    }
    score -= @as(f32, @floatFromInt(prev.?)) * 1.5;
    return .{ .score = score, .mask = mask };
}

fn isWordDelim(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', ';', ',', '/', '(', ')', '[', ']', ':', '.', '-', '_', '\n' => true,
        else => false,
    };
}

/// Fuzzy fallback limited to a single word, so long comments/category word
/// lists don't produce accidental cross-word subsequence hits.
fn fuzzyMatchWords(token: []const u8, text: []const u8, weight: f32) ?Match {
    if (token.len < 2) return null;
    var best: ?Match = null;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and isWordDelim(text[i])) i += 1;
        const start = i;
        while (i < text.len and !isWordDelim(text[i])) i += 1;
        if (i == start) break;
        if (i - start < token.len) continue;
        if (fuzzySubseq(token, text[start..i], weight, start)) |m| {
            if (best == null or m.score > best.?.score) best = m;
        }
    }
    return best;
}

fn matchToken(token: []const u8, text: []const u8, weight: f32, allow_cross_word_fuzzy: bool) ?Match {
    if (token.len == 0) return null;
    if (text.len < token.len) return null;
    const highlight_len = @min(text.len, 64);

    if (std.mem.eql(u8, token, text)) {
        return .{ .score = weight + 1700.0, .mask = lowMask(highlight_len) };
    }
    if (std.mem.startsWith(u8, text, token)) {
        const ratio: f32 = @as(f32, @floatFromInt(token.len)) / @as(f32, @floatFromInt(text.len));
        return .{ .score = weight + 1200.0 + ratio * 130.0, .mask = lowMask(token.len) };
    }
    if (std.mem.indexOf(u8, text, token)) |idx| {
        const start_f: f32 = @floatFromInt(idx);
        var score = weight + 700.0 - @min(60.0, start_f * 2.0);
        score += if (isBoundary(text, idx)) 200.0 else 0.0;
        const end = idx + token.len;
        const mask: u64 = if (idx < 64) lowMask(@min(end, 64) - idx) << @intCast(idx) else 0;
        return .{ .score = score, .mask = mask };
    }

    if (allow_cross_word_fuzzy) return fuzzySubseq(token, text, weight, 0);
    return fuzzyMatchWords(token, text, weight);
}

pub fn usageBoost(app: *const App, now: i64) f32 {
    if (app.use_count == 0) return 0.0;
    const count: f32 = @floatFromInt(app.use_count);
    const count_term = @min(350.0, @log(1.0 + count) * 95.0);
    var recency: f32 = 0.0;
    if (app.last_used > 0 and now > 0) {
        const age_sec: f32 = @floatFromInt(@max(@as(i64, 0), now - app.last_used));
        const age_days = age_sec / 86400.0;
        recency = 140.0 / (1.0 + age_days / 7.0);
    }
    return count_term + recency;
}

const category_words = blk: {
    var words: [@typeInfo(types.Category).@"enum".field_names.len][]const u8 = undefined;
    for (@typeInfo(types.Category).@"enum".field_names, 0..) |f, i| {
        _ = f;
        words[i] = types.categorySearchWords(@enumFromInt(i));
    }
    break :blk words;
};

pub fn scoreApp(app: *const App, q: *const Query, now: i64) ?Scored {
    const usage = usageBoost(app, now);
    if (q.len == 0) {
        const fav_bonus: f32 = if (app.favorite) 1_000_000.0 else 0.0;
        return .{ .score = fav_bonus + usage };
    }

    var total: f32 = 0.0;
    var name_mask: u64 = 0;
    for (q.tokens[0..q.len]) |tok| {
        var best: f32 = -1.0e30;
        if (matchToken(tok, app.name_fold, 1600.0, true)) |m| {
            if (m.score > best) best = m.score;
            name_mask |= m.mask;
        }
        if (matchToken(tok, app.keywords_fold, 600.0, false)) |m| {
            if (m.score > best) best = m.score;
        }
        if (matchToken(tok, app.generic_fold, 450.0, false)) |m| {
            if (m.score > best) best = m.score;
        }
        if (matchToken(tok, app.comment_fold, 350.0, false)) |m| {
            if (m.score > best) best = m.score;
        }
        if (matchToken(tok, app.id_fold, 160.0, false)) |m| {
            if (m.score > best) best = m.score;
        }
        if (matchToken(tok, category_words[@intFromEnum(app.group)], 220.0, false)) |m| {
            if (m.score > best) best = m.score;
        }
        if (best < -1.0e20) return null;
        total += best;
    }

    if (app.favorite) total += 180.0;
    total += usage * 0.55;
    return .{ .score = total, .mask = name_mask };
}

pub fn resultLessThan(_: void, a: Result, b: Result) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.app_index < b.app_index;
}

fn testApp(name: []const u8, generic: []const u8, comment: []const u8, keywords: []const u8, group: types.Category) App {
    return .{
        .id = @constCast(name),
        .id_fold = @constCast(name),
        .name = @constCast(name),
        .name_fold = @constCast(name),
        .generic = @constCast(generic),
        .generic_fold = @constCast(generic),
        .comment = @constCast(comment),
        .comment_fold = @constCast(comment),
        .keywords_fold = @constCast(keywords),
        .icon = @constCast(""),
        .exec = @constCast(""),
        .workdir = @constCast(""),
        .group = group,
    };
}

test "prefix and substring ranking" {
    const apps = [_]App{
        testApp("librewolf", "web browser", "browse the world wide web", "internet www browser web explorer", .internet),
        testApp("foot", "terminal", "a wayland native terminal emulator", "shell prompt command commandline", .system),
        testApp("localsend", "an open source alternative to airdrop", "share files", "sharing lan files", .internet),
    };
    const q = parseQuery("lib");
    const s0 = scoreApp(&apps[0], &q, 0).?;
    try std.testing.expect(scoreApp(&apps[1], &q, 0) == null);
    try std.testing.expect(s0.mask == 0b111);

    const q_web = parseQuery("web");
    const sw = scoreApp(&apps[0], &q_web, 0).?;
    try std.testing.expect(sw.score > 1000.0);

    const q_fuzzy = parseQuery("lw");
    const sf = scoreApp(&apps[0], &q_fuzzy, 0).?;
    try std.testing.expect(sf.mask == ((@as(u64, 1) << 0) | (@as(u64, 1) << 5)));
}

test "multi token requires all tokens" {
    const apps = [_]App{
        testApp("foot", "terminal", "a wayland native terminal emulator", "shell prompt command commandline", .system),
        testApp("librewolf", "web browser", "browse the world wide web", "internet browser", .internet),
    };
    const q = parseQuery("foot terminal");
    try std.testing.expect(scoreApp(&apps[0], &q, 0) != null);
    try std.testing.expect(scoreApp(&apps[1], &q, 0) == null);
}

test "favorites and usage reorder empty query" {
    var a = testApp("alpha", "", "", "", .utilities);
    var b = testApp("beta", "", "", "", .utilities);
    var c = testApp("gamma", "", "", "", .utilities);
    b.favorite = true;
    c.use_count = 50;
    c.last_used = 1_000_000;
    const now: i64 = 1_000_000 + 3600;
    const q = parseQuery("");
    const sa = scoreApp(&a, &q, now).?;
    const sb = scoreApp(&b, &q, now).?;
    const sc = scoreApp(&c, &q, now).?;
    try std.testing.expect(sb.score > sc.score);
    try std.testing.expect(sc.score > sa.score);

    var list = [_]Result{
        .{ .app_index = 0, .score = sa.score },
        .{ .app_index = 1, .score = sb.score },
        .{ .app_index = 2, .score = sc.score },
    };
    std.mem.sort(Result, &list, {}, resultLessThan);
    try std.testing.expectEqual(@as(usize, 1), list[0].app_index);
    try std.testing.expectEqual(@as(usize, 2), list[1].app_index);
    try std.testing.expectEqual(@as(usize, 0), list[2].app_index);
}

test "exact name beats keyword match" {
    const exact = testApp("web", "", "", "", .internet);
    const keyword = testApp("librewolf", "browser", "", "web internet", .internet);
    const q = parseQuery("web");
    const a = scoreApp(&exact, &q, 0).?;
    const b = scoreApp(&keyword, &q, 0).?;
    try std.testing.expect(a.score > b.score);
}
