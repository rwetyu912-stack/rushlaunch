const std = @import("std");
const c = @import("c");
const fsutil = @import("fsutil.zig");
const types = @import("types.zig");
const config_mod = @import("config.zig");
const model = @import("model.zig");
const desktop = @import("desktop.zig");

const App = types.App;
const Category = types.Category;
const Config = config_mod.Config;
const State = model.State;

const PI = std.math.pi;

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return self.w > 0 and self.h > 0 and px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

pub const Metrics = struct {
    width: i32,
    height: i32,
    pad_x: i32,
    pad_y: i32,
    char_w: i32,
    font_h: i32,
    small_h: i32,
    search_y: i32,
    search_h: i32,
    chips_y: i32,
    chips_h: i32,
    list_y: i32,
    row_h: i32,
    list_h: i32,
    footer_y: i32,
    footer_h: i32,
    icon_size: i32,
};

pub const Layout = struct {
    metrics: Metrics,
    chips: [12]Rect = @splat(.{}),
    chip_count: usize = 0,
};

const TextSize = struct { w: i32, h: i32 };
const TextBox = struct { x: i32, y: i32, w: i32, h: i32 };

const TextStyle = struct {
    font: *c.PangoFontDescription,
    color: u32,
    max_w: i32 = 0,
    ellipsize: bool = false,
    bold: bool = false,
    mask: u64 = 0,
    mask_color: u32 = 0,
};

pub const Renderer = struct {
    alloc: std.mem.Allocator,
    cfg: Config,
    font_base: *c.PangoFontDescription,
    font_small: *c.PangoFontDescription,
    font_chip: *c.PangoFontDescription,
    font_icon: *c.PangoFontDescription,
    measure_surface: *c.cairo_surface_t,
    measure_cr: *c.cairo_t,
    icons: std.StringHashMap(?*c.cairo_surface_t),
    layout: Layout,

    pub fn init(alloc: std.mem.Allocator, cfg: Config, cats: []const Category) !Renderer {
        var fbuf: [256]u8 = undefined;
        if (cfg.font().len >= fbuf.len) return error.FontNameTooLong;
        @memcpy(fbuf[0..cfg.font().len], cfg.font());
        fbuf[cfg.font().len] = 0;
        const base = c.pango_font_description_from_string(@ptrCast(&fbuf)) orelse return error.FontInitFailed;
        errdefer c.pango_font_description_free(base);

        var base_size = c.pango_font_description_get_size(base);
        if (base_size <= 0) {
            base_size = 12 * c.PANGO_SCALE;
            c.pango_font_description_set_size(base, base_size);
        }
        const base_abs = c.pango_font_description_get_size_is_absolute(base) != 0;

        const small = c.pango_font_description_copy(base) orelse return error.FontInitFailed;
        errdefer c.pango_font_description_free(small);
        const small_size: c_int = @intFromFloat(@as(f32, @floatFromInt(base_size)) * 0.86);
        if (base_abs) c.pango_font_description_set_absolute_size(small, small_size) else c.pango_font_description_set_size(small, small_size);

        const chip = c.pango_font_description_copy(small) orelse return error.FontInitFailed;
        errdefer c.pango_font_description_free(chip);
        c.pango_font_description_set_weight(chip, @intCast(c.PANGO_WEIGHT_MEDIUM));

        const icon = c.pango_font_description_copy(base) orelse return error.FontInitFailed;
        errdefer c.pango_font_description_free(icon);
        const icon_size: c_int = @intFromFloat(@as(f32, @floatFromInt(base_size)) * 1.55);
        if (base_abs) c.pango_font_description_set_absolute_size(icon, icon_size) else c.pango_font_description_set_size(icon, icon_size);

        const msurf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 8, 8) orelse return error.CairoInitFailed;
        errdefer c.cairo_surface_destroy(msurf);
        const mcr = c.cairo_create(msurf) orelse return error.CairoInitFailed;
        errdefer c.cairo_destroy(mcr);

        var self = Renderer{
            .alloc = alloc,
            .cfg = cfg,
            .font_base = base,
            .font_small = small,
            .font_chip = chip,
            .font_icon = icon,
            .measure_surface = msurf,
            .measure_cr = mcr,
            .icons = std.StringHashMap(?*c.cairo_surface_t).init(alloc),
            .layout = undefined,
        };
        self.layout = self.computeLayout(cats);
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        var it = self.icons.valueIterator();
        while (it.next()) |v| {
            if (v.*) |surf| c.cairo_surface_destroy(surf);
        }
        self.icons.deinit();
        c.cairo_destroy(self.measure_cr);
        c.cairo_surface_destroy(self.measure_surface);
        c.pango_font_description_free(self.font_base);
        c.pango_font_description_free(self.font_small);
        c.pango_font_description_free(self.font_chip);
        c.pango_font_description_free(self.font_icon);
    }

    fn measureText(self: *Renderer, cr: *c.cairo_t, text: []const u8, font: *c.PangoFontDescription) TextSize {
        _ = self;
        if (text.len == 0) return .{ .w = 0, .h = 0 };
        const layout = c.pango_cairo_create_layout(cr) orelse return .{ .w = 0, .h = 0 };
        defer c.g_object_unref(@ptrCast(layout));
        c.pango_layout_set_font_description(layout, font);
        c.pango_layout_set_text(layout, @ptrCast(text.ptr), @intCast(text.len));
        c.pango_layout_set_single_paragraph_mode(layout, 1);
        var ink: c.PangoRectangle = undefined;
        var logical: c.PangoRectangle = undefined;
        c.pango_layout_get_pixel_extents(layout, &ink, &logical);
        return .{ .w = @intCast(logical.width), .h = @intCast(logical.height) };
    }

    fn chipLabel(cat: Category, buf: []u8) []const u8 {
        if (cat == .favorites) {
            return std.fmt.bufPrint(buf, "\u{f005} {s}", .{types.categoryLabel(cat)}) catch types.categoryLabel(cat);
        }
        return std.fmt.bufPrint(buf, "{s}", .{types.categoryLabel(cat)}) catch types.categoryLabel(cat);
    }

    fn computeLayout(self: *Renderer, cats: []const Category) Layout {
        const font_h = @max(@as(i32, 16), self.measureText(self.measure_cr, "Ag", self.font_base).h);
        const small_h = @max(@as(i32, 13), self.measureText(self.measure_cr, "Ag", self.font_small).h);
        const char_w = @max(@as(i32, 6), @divTrunc(self.measureText(self.measure_cr, "MMMMMMMMMM", self.font_base).w, 10));

        const pad_x = @max(@as(i32, 12), self.cfg.horizontal_pad);
        const pad_y = @max(@as(i32, 8), self.cfg.vertical_pad);
        const min_w: i32 = if (self.cfg.categories_enabled) 720 else 560;
        const panel_w = std.math.clamp(@as(i32, @intCast(self.cfg.width_chars)) * char_w + 2 * pad_x, min_w, 1480);

        const search_h = font_h + 14;
        const chips_h: i32 = if (self.cfg.categories_enabled) small_h + 12 else 0;
        const icon_size: i32 = 30;
        const row_h: i32 = 46;
        const rows: i32 = @intCast(@max(@as(u32, 1), self.cfg.lines));
        const list_h = row_h * rows;
        const footer_h = small_h + 10;

        const search_y = pad_y;
        const chips_y = search_y + search_h + 7;
        const list_y = if (self.cfg.categories_enabled) chips_y + chips_h + 6 else search_y + search_h + 9;
        const footer_y = list_y + list_h + 5;
        const panel_h = footer_y + footer_h + pad_y - 4;

        const metrics = Metrics{
            .width = panel_w,
            .height = panel_h,
            .pad_x = pad_x,
            .pad_y = pad_y,
            .char_w = char_w,
            .font_h = font_h,
            .small_h = small_h,
            .search_y = search_y,
            .search_h = search_h,
            .chips_y = chips_y,
            .chips_h = chips_h,
            .list_y = list_y,
            .row_h = row_h,
            .list_h = list_h,
            .footer_y = footer_y,
            .footer_h = footer_h,
            .icon_size = icon_size,
        };

        var layout = Layout{ .metrics = metrics };
        if (!self.cfg.categories_enabled) return layout;

        const avail = panel_w - 2 * pad_x;
        var chip_pad: i32 = 9;
        var gap: i32 = 6;
        var total: i32 = 0;
        var label_buf: [64]u8 = undefined;
        for (cats, 0..) |cat, i| {
            const label = chipLabel(cat, &label_buf);
            total += self.measureText(self.measure_cr, label, self.font_chip).w + 2 * chip_pad;
            if (i + 1 < cats.len) total += gap;
        }
        if (total > avail) {
            chip_pad = 6;
            gap = 3;
            total = 0;
            for (cats, 0..) |cat, i| {
                const label = chipLabel(cat, &label_buf);
                total += self.measureText(self.measure_cr, label, self.font_chip).w + 2 * chip_pad;
                if (i + 1 < cats.len) total += gap;
            }
        }
        var x: i32 = pad_x;
        layout.chip_count = cats.len;
        for (cats, 0..) |cat, i| {
            const label = chipLabel(cat, &label_buf);
            const w: i32 = self.measureText(self.measure_cr, label, self.font_chip).w + 2 * chip_pad;
            if (x + w <= panel_w - pad_x) {
                layout.chips[i] = .{ .x = x, .y = chips_y, .w = w, .h = chips_h };
                x += w + gap;
            } else {
                layout.chips[i] = .{};
            }
        }
        return layout;
    }

    pub fn width(self: *const Renderer) i32 {
        return self.layout.metrics.width;
    }

    pub fn height(self: *const Renderer) i32 {
        return self.layout.metrics.height;
    }

    pub fn chipAt(self: *const Renderer, px: i32, py: i32) ?usize {
        for (self.layout.chips[0..self.layout.chip_count], 0..) |rect, i| {
            if (rect.contains(px, py)) return i;
        }
        return null;
    }

    pub fn rowAt(self: *const Renderer, px: i32, py: i32) ?usize {
        const m = self.layout.metrics;
        if (px < 0 or px >= m.width) return null;
        if (py < m.list_y or py >= m.list_y + m.list_h) return null;
        const row: usize = @intCast(@divTrunc(py - m.list_y, m.row_h));
        if (row >= self.cfg.lines) return null;
        return row;
    }

    // ── drawing primitives ────────────────────────────────────────────────

    fn setSource(cr: *c.cairo_t, argb: u32) void {
        const a: f64 = @as(f64, @floatFromInt((argb >> 24) & 0xFF)) / 255.0;
        const r: f64 = @as(f64, @floatFromInt((argb >> 16) & 0xFF)) / 255.0;
        const g: f64 = @as(f64, @floatFromInt((argb >> 8) & 0xFF)) / 255.0;
        const b: f64 = @as(f64, @floatFromInt(argb & 0xFF)) / 255.0;
        c.cairo_set_source_rgba(cr, r, g, b, a);
    }

    fn withAlpha(argb: u32, scale: f64) u32 {
        const a: u32 = (argb >> 24) & 0xFF;
        const na: u32 = @intFromFloat(@max(0.0, @min(255.0, @as(f64, @floatFromInt(a)) * scale)));
        return (na << 24) | (argb & 0x00FFFFFF);
    }

    fn roundedPath(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, radius: f64) void {
        const r = @max(0.0, @min(radius, @min(w, h) / 2.0));
        c.cairo_new_sub_path(cr);
        if (r <= 0.01) {
            c.cairo_rectangle(cr, x, y, w, h);
        } else {
            c.cairo_arc(cr, x + w - r, y + r, r, -PI / 2.0, 0.0);
            c.cairo_arc(cr, x + w - r, y + h - r, r, 0.0, PI / 2.0);
            c.cairo_arc(cr, x + r, y + h - r, r, PI / 2.0, PI);
            c.cairo_arc(cr, x + r, y + r, r, PI, 3.0 * PI / 2.0);
        }
        c.cairo_close_path(cr);
    }

    fn fillRound(cr: *c.cairo_t, x: i32, y: i32, w: i32, h: i32, radius: i32, argb: u32) void {
        if (w <= 0 or h <= 0) return;
        roundedPath(cr, @floatFromInt(x), @floatFromInt(y), @floatFromInt(w), @floatFromInt(h), @floatFromInt(radius));
        setSource(cr, argb);
        c.cairo_fill(cr);
    }

    fn fillRect(cr: *c.cairo_t, x: i32, y: i32, w: i32, h: i32, argb: u32) void {
        if (w <= 0 or h <= 0) return;
        c.cairo_rectangle(cr, @floatFromInt(x), @floatFromInt(y), @floatFromInt(w), @floatFromInt(h));
        setSource(cr, argb);
        c.cairo_fill(cr);
    }

    fn chan16(v: u32) u16 {
        return @intCast((v & 0xFF) * 257);
    }

    fn buildLayout(self: *Renderer, cr: *c.cairo_t, text: []const u8, style: TextStyle) ?*c.PangoLayout {
        _ = self;
        if (text.len == 0) return null;
        const layout = c.pango_cairo_create_layout(cr) orelse return null;
        c.pango_layout_set_font_description(layout, style.font);
        c.pango_layout_set_text(layout, @ptrCast(text.ptr), @intCast(text.len));
        c.pango_layout_set_single_paragraph_mode(layout, 1);
        if (style.max_w > 0) {
            c.pango_layout_set_width(layout, @intCast(style.max_w * c.PANGO_SCALE));
            if (style.ellipsize) c.pango_layout_set_ellipsize(layout, @intCast(c.PANGO_ELLIPSIZE_END));
        }

        if (style.bold or (style.mask != 0 and style.mask_color != 0)) {
            const attrs = c.pango_attr_list_new() orelse return layout;
            if (style.bold) {
                const wattr = c.pango_attr_weight_new(@intCast(c.PANGO_WEIGHT_SEMIBOLD));
                if (wattr != null) {
                    wattr.*.start_index = 0;
                    wattr.*.end_index = @intCast(text.len);
                    c.pango_attr_list_insert(attrs, wattr);
                }
            }
            if (style.mask != 0 and style.mask_color != 0) {
                const hr = chan16((style.mask_color >> 16) & 0xFF);
                const hg = chan16((style.mask_color >> 8) & 0xFF);
                const hb = chan16(style.mask_color & 0xFF);
                var i: usize = 0;
                const limit = @min(text.len, 64);
                while (i < limit) {
                    const is_hit = ((style.mask >> @intCast(i)) & 1) != 0;
                    if (!is_hit) {
                        i += 1;
                        continue;
                    }
                    const start = i;
                    while (i < limit and ((style.mask >> @intCast(i)) & 1) != 0) i += 1;
                    const fattr = c.pango_attr_foreground_new(hr, hg, hb);
                    if (fattr != null) {
                        fattr.*.start_index = @intCast(start);
                        fattr.*.end_index = @intCast(i);
                        c.pango_attr_list_insert(attrs, fattr);
                    }
                }
            }
            c.pango_layout_set_attributes(layout, attrs);
            c.pango_attr_list_unref(attrs);
        }
        return layout;
    }

    fn drawText(self: *Renderer, cr: *c.cairo_t, text: []const u8, x: i32, y: i32, style: TextStyle) TextBox {
        const layout = self.buildLayout(cr, text, style) orelse return .{ .x = x, .y = y, .w = 0, .h = 0 };
        defer c.g_object_unref(@ptrCast(layout));
        var ink: c.PangoRectangle = undefined;
        var logical: c.PangoRectangle = undefined;
        c.pango_layout_get_pixel_extents(layout, &ink, &logical);
        c.cairo_move_to(cr, @floatFromInt(x), @floatFromInt(y));
        setSource(cr, style.color);
        c.pango_cairo_show_layout(cr, layout);
        var w: i32 = @intCast(logical.width);
        if (style.max_w > 0 and w > style.max_w) w = style.max_w;
        return .{ .x = x, .y = y, .w = w, .h = @intCast(logical.height) };
    }

    fn drawCenteredText(self: *Renderer, cr: *c.cairo_t, text: []const u8, cx: i32, y: i32, style: TextStyle) TextBox {
        const sz = self.measureText(cr, text, style.font);
        return self.drawText(cr, text, cx - @divTrunc(sz.w, 2), y, style);
    }

    // ── icons ─────────────────────────────────────────────────────────────

    fn loadIconSurface(alloc: std.mem.Allocator, path: []const u8) ?*c.cairo_surface_t {
        _ = alloc;
        var pbuf: [fsutil.max_path]u8 = undefined;
        const pz = fsutil.toZ(&pbuf, path) orelse return null;
        if (std.mem.endsWith(u8, path, ".svg")) {
            const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 64, 64) orelse return null;
            const cr = c.cairo_create(surf) orelse {
                c.cairo_surface_destroy(surf);
                return null;
            };
            var err: [*c]c.GError = null;
            const handle = c.rsvg_handle_new_from_file(pz, &err) orelse {
                c.cairo_destroy(cr);
                c.cairo_surface_destroy(surf);
                return null;
            };
            var viewport = c.RsvgRectangle{ .x = 0, .y = 0, .width = 64, .height = 64 };
            const ok = c.rsvg_handle_render_document(handle, cr, &viewport, &err);
            c.g_object_unref(@ptrCast(handle));
            c.cairo_destroy(cr);
            if (ok == 0) {
                c.cairo_surface_destroy(surf);
                return null;
            }
            return surf;
        }
        if (std.mem.endsWith(u8, path, ".png")) {
            const surf = c.cairo_image_surface_create_from_png(pz) orelse return null;
            if (c.cairo_surface_status(surf) != c.CAIRO_STATUS_SUCCESS) {
                c.cairo_surface_destroy(surf);
                return null;
            }
            return surf;
        }
        return null;
    }

    fn iconSurface(self: *Renderer, path: []const u8) ?*c.cairo_surface_t {
        if (self.icons.get(path)) |entry| return entry;
        const surf = loadIconSurface(self.alloc, path);
        self.icons.put(path, surf) catch {};
        return surf;
    }

    fn drawIcon(self: *Renderer, cr: *c.cairo_t, app: *App, x: i32, y: i32, size: i32) void {
        if (desktop.resolveIcon(self.alloc, app)) |path| {
            if (self.iconSurface(path)) |surf| {
                const sw = c.cairo_image_surface_get_width(surf);
                const sh = c.cairo_image_surface_get_height(surf);
                if (sw > 0 and sh > 0) {
                    c.cairo_save(cr);
                    const radius: f64 = if (self.cfg.radius > 0) 7.0 else 0.0;
                    roundedPath(cr, @floatFromInt(x), @floatFromInt(y), @floatFromInt(size), @floatFromInt(size), radius);
                    c.cairo_clip(cr);
                    const scale = @min(@as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(sw)), @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(sh)));
                    const dw = @as(f64, @floatFromInt(sw)) * scale;
                    const dh = @as(f64, @floatFromInt(sh)) * scale;
                    c.cairo_translate(cr, @as(f64, @floatFromInt(x)) + (@as(f64, @floatFromInt(size)) - dw) / 2.0, @as(f64, @floatFromInt(y)) + (@as(f64, @floatFromInt(size)) - dh) / 2.0);
                    c.cairo_scale(cr, scale, scale);
                    c.cairo_set_source_surface(cr, surf, 0, 0);
                    if (c.cairo_get_source(cr)) |pat| c.cairo_pattern_set_filter(pat, c.CAIRO_FILTER_GOOD);
                    c.cairo_paint(cr);
                    c.cairo_restore(cr);
                    return;
                }
            }
        }
        // Fallback: category glyph tile.
        const radius: i32 = if (self.cfg.radius > 0) 7 else 0;
        fillRound(cr, x, y, size, size, radius, self.cfg.palette.selection);
        const glyph = types.categoryGlyph(app.group);
        const sz = self.measureText(cr, glyph, self.font_base);
        _ = self.drawText(cr, glyph, x + @divTrunc(size - sz.w, 2), y + @divTrunc(size - sz.h, 2), .{ .font = self.font_base, .color = self.cfg.palette.prompt });
    }

    // ── sections ──────────────────────────────────────────────────────────

    fn drawPanel(self: *Renderer, cr: *c.cairo_t) void {
        const m = self.layout.metrics;
        const w = @as(f64, @floatFromInt(m.width));
        const h = @as(f64, @floatFromInt(m.height));

        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

        roundedPath(cr, 0, 0, w, h, @floatFromInt(@max(0, self.cfg.radius)));
        setSource(cr, self.cfg.palette.background);
        c.cairo_fill(cr);

        if (self.cfg.border_width > 0) {
            const bw: f64 = @floatFromInt(self.cfg.border_width);
            const inset = bw / 2.0;
            const r = @max(0.0, @as(f64, @floatFromInt(self.cfg.radius)) - inset);
            roundedPath(cr, inset, inset, w - bw, h - bw, r);
            setSource(cr, self.cfg.palette.border);
            c.cairo_set_line_width(cr, bw);
            c.cairo_stroke(cr);
        }
    }

    fn drawSearch(self: *Renderer, cr: *c.cairo_t, state: *const State) void {
        const m = self.layout.metrics;
        const pal = self.cfg.palette;
        const query = state.query();

        var counter_buf: [32]u8 = undefined;
        const counter = if (state.visible.items.len > 0)
            std.fmt.bufPrint(&counter_buf, "{d}/{d}", .{ state.selected + 1, state.visible.items.len }) catch ""
        else
            "0/0";
        const counter_sz = self.measureText(cr, counter, self.font_small);
        const counter_x = m.width - m.pad_x - counter_sz.w;
        const counter_y = m.search_y + @divTrunc(m.search_h - counter_sz.h, 2);

        const prompt_text = self.cfg.prompt();
        const prompt_sz = self.measureText(cr, prompt_text, self.font_base);
        const prompt_y = m.search_y + @divTrunc(m.search_h - prompt_sz.h, 2);
        const prompt_box = self.drawText(cr, prompt_text, m.pad_x, prompt_y, .{ .font = self.font_base, .color = pal.prompt, .bold = true });

        const input_x = m.pad_x + prompt_box.w + 10;
        const input_right = counter_x - 14;
        const input_max = @max(@as(i32, 20), input_right - input_x);
        const input_y = m.search_y + @divTrunc(m.search_h - m.font_h, 2);

        if (query.len > 0) {
            _ = self.drawText(cr, query, input_x, input_y, .{
                .font = self.font_base,
                .color = pal.input,
                .max_w = input_max,
                .ellipsize = true,
            });
        } else {
            _ = self.drawText(cr, self.cfg.placeholder(), input_x, input_y, .{
                .font = self.font_base,
                .color = pal.placeholder,
                .max_w = input_max,
                .ellipsize = true,
            });
        }

        // Caret (static, no blink timer → zero idle redraws).
        const prefix = query[0..@min(state.cursor, query.len)];
        const prefix_w = self.measureText(cr, prefix, self.font_base).w;
        var caret_x = input_x + prefix_w;
        if (caret_x > input_right - 2) caret_x = input_right - 2;
        const caret_y = m.search_y + @divTrunc(m.search_h - m.font_h, 2) + 2;
        fillRound(cr, caret_x, caret_y, 2, @max(@as(i32, 8), m.font_h - 4), 1, pal.prompt);

        _ = self.drawText(cr, counter, counter_x, counter_y, .{ .font = self.font_small, .color = pal.counter });

        fillRect(cr, m.pad_x, m.search_y + m.search_h + 2, m.width - 2 * m.pad_x, 1, withAlpha(pal.border, 0.55));
    }

    fn drawChips(self: *Renderer, cr: *c.cairo_t, state: *const State) void {
        if (!self.cfg.categories_enabled) return;
        const pal = self.cfg.palette;
        var label_buf: [64]u8 = undefined;
        for (state.categories[0..state.cat_count], 0..) |cat, i| {
            const rect = self.layout.chips[i];
            if (rect.w <= 0) continue;
            const active = cat == state.category;
            const hovered = state.hover_chip != null and state.hover_chip.? == i;
            const radius: i32 = if (self.cfg.radius > 0) 7 else 0;
            if (active) {
                fillRound(cr, rect.x, rect.y, rect.w, rect.h, radius, pal.selection);
            } else if (hovered) {
                fillRound(cr, rect.x, rect.y, rect.w, rect.h, radius, withAlpha(pal.selection, 0.55));
            }
            const label = chipLabel(cat, &label_buf);
            const sz = self.measureText(cr, label, self.font_chip);
            const ty = rect.y + @divTrunc(rect.h - sz.h, 2);
            const color = if (active) pal.selection_match else if (hovered) pal.text else pal.message;
            _ = self.drawText(cr, label, rect.x + 9, ty, .{ .font = self.font_chip, .color = color });
        }
    }

    fn drawRow(self: *Renderer, cr: *c.cairo_t, state: *const State, app: *App, res: types.Result, row_y: i32, selected: bool) void {
        _ = state;
        const m = self.layout.metrics;
        const pal = self.cfg.palette;
        const sel_x: i32 = 6;
        const sel_w = m.width - 12;
        const sel_radius: i32 = if (self.cfg.radius > 0) @max(@as(i32, 0), self.cfg.selection_radius) else 0;

        if (selected) {
            fillRound(cr, sel_x, row_y + 2, sel_w, m.row_h - 4, sel_radius, pal.selection);
            if (sel_radius > 0) {
                fillRound(cr, sel_x + 5, row_y + 11, 3, m.row_h - 22, 1, pal.prompt);
            } else {
                fillRect(cr, sel_x, row_y + 8, 3, m.row_h - 16, pal.prompt);
            }
        }

        const icon_x = m.pad_x + 4;
        const icon_y = row_y + @divTrunc(m.row_h - m.icon_size, 2);
        if (self.cfg.icons_enabled) self.drawIcon(cr, app, icon_x, icon_y, m.icon_size);

        const text_x = if (self.cfg.icons_enabled) icon_x + m.icon_size + 12 else m.pad_x + 14;
        const inner_right = m.width - m.pad_x;
        const star_reserve: i32 = if (app.favorite) 24 else 0;
        const content_right = inner_right - star_reserve;

        const name_color = if (selected) pal.selection_text else pal.text;
        const match_color = if (selected) pal.selection_match else pal.match_color;

        var comment = app.comment;
        if (comment.len == 0) comment = app.generic;
        const natural = self.measureText(cr, app.name, self.font_base);
        const avail_name = content_right - text_x;
        var show_comment = self.cfg.show_comments and comment.len > 0 and avail_name > 260 and natural.w + 110 < avail_name;
        if (show_comment and avail_name - natural.w < 110) show_comment = false;

        var name_max = avail_name;
        if (show_comment) {
            const limit_for_name = @max(@as(i32, 130), @divTrunc(avail_name * 54, 100));
            if (natural.w > limit_for_name) {
                name_max = limit_for_name;
            } else {
                name_max = 0;
            }
        } else if (natural.w <= avail_name) {
            name_max = 0;
        }

        const name_y = row_y + @divTrunc(m.row_h - m.font_h, 2);
        const name_box = self.drawText(cr, app.name, text_x, name_y, .{
            .font = self.font_base,
            .color = name_color,
            .max_w = name_max,
            .ellipsize = true,
            .bold = selected,
            .mask = res.mask,
            .mask_color = match_color,
        });

        if (show_comment) {
            const dot_x = text_x + name_box.w + 10;
            const dot_color = if (selected) withAlpha(pal.selection_text, 0.6) else withAlpha(pal.message, 0.75);
            const dot_box = self.drawText(cr, "·", dot_x, name_y + 1, .{ .font = self.font_small, .color = dot_color });
            const comment_x = dot_box.x + @max(dot_box.w, 4) + 8;
            const comment_max = content_right - comment_x;
            if (comment_max > 24) {
                const comment_y = row_y + @divTrunc(m.row_h - m.small_h, 2) + 1;
                const comment_color = if (selected) withAlpha(pal.selection_text, 0.72) else pal.message;
                _ = self.drawText(cr, comment, comment_x, comment_y, .{
                    .font = self.font_small,
                    .color = comment_color,
                    .max_w = comment_max,
                    .ellipsize = true,
                });
            }
        }

        if (app.favorite) {
            const star = "\u{f005}";
            const star_sz = self.measureText(cr, star, self.font_small);
            const star_color = if (selected) pal.selection_match else pal.prompt;
            _ = self.drawText(cr, star, inner_right - star_sz.w, row_y + @divTrunc(m.row_h - star_sz.h, 2), .{ .font = self.font_small, .color = star_color });
        }
    }

    fn drawEmpty(self: *Renderer, cr: *c.cairo_t, state: *const State) void {
        const m = self.layout.metrics;
        const pal = self.cfg.palette;
        const cx = @divTrunc(m.width, 2);
        const cy = m.list_y + @divTrunc(m.list_h, 2);

        const glyph = if (state.category == .favorites) "\u{f005}" else "\u{f002}";
        const gsz = self.measureText(cr, glyph, self.font_icon);
        _ = self.drawText(cr, glyph, cx - @divTrunc(gsz.w, 2), cy - 62, .{ .font = self.font_icon, .color = withAlpha(pal.prompt, 0.8) });

        const title = if (state.category == .favorites and state.query().len == 0)
            "Belum ada favorit"
        else if (state.query().len > 0)
            "Nggak ada yang cocok"
        else
            "Kategori ini kosong";
        const subtitle = if (state.category == .favorites and state.query().len == 0)
            "Pilih aplikasi lalu tekan Ctrl+D buat pin di sini."
        else if (state.query().len > 0)
            "Coba kata kunci lain atau ganti kategori (Tab)."
        else
            "Tekan Tab buat lihat kategori lain.";

        _ = self.drawCenteredText(cr, title, cx, cy - 8, .{ .font = self.font_base, .color = pal.text, .bold = true });
        _ = self.drawCenteredText(cr, subtitle, cx, cy + 22, .{ .font = self.font_small, .color = pal.message });
    }

    fn drawList(self: *Renderer, cr: *c.cairo_t, state: *const State) void {
        const m = self.layout.metrics;
        if (state.visible.items.len == 0) {
            self.drawEmpty(cr, state);
            return;
        }
        const start = state.view_start;
        const end = @min(state.visible.items.len, start + @as(usize, @intCast(@max(@as(i32, 1), self.cfg.lines))));
        var vi = start;
        var row: usize = 0;
        while (vi < end) : ({
            vi += 1;
            row += 1;
        }) {
            const res = state.visible.items[vi];
            const app = &state.apps[res.app_index];
            const row_y = m.list_y + @as(i32, @intCast(row)) * m.row_h;
            self.drawRow(cr, state, app, res, row_y, vi == state.selected);
        }
    }

    fn drawFooter(self: *Renderer, cr: *c.cairo_t) void {
        const m = self.layout.metrics;
        const pal = self.cfg.palette;
        fillRect(cr, m.pad_x, m.footer_y - 4, m.width - 2 * m.pad_x, 1, withAlpha(pal.border, 0.45));
        const hints = "↑↓ pilih  ·  Enter buka  ·  Tab kategori  ·  Ctrl+D favorit  ·  Esc tutup";
        const h = self.measureText(cr, hints, self.font_small).h;
        const y = m.footer_y + @divTrunc(m.footer_h - h, 2);
        _ = self.drawText(cr, hints, m.pad_x, y, .{
            .font = self.font_small,
            .color = withAlpha(pal.counter, 0.9),
            .max_w = m.width - 2 * m.pad_x,
            .ellipsize = true,
        });
    }

    pub fn render(self: *Renderer, state: *const State, cr: *c.cairo_t) void {
        self.drawPanel(cr);
        self.drawSearch(cr, state);
        self.drawChips(cr, state);
        self.drawList(cr, state);
        self.drawFooter(cr);
    }
};
