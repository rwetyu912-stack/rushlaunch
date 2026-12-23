const std = @import("std");
const c = @import("c");
const model = @import("model.zig");
const ui = @import("ui.zig");
const desktop = @import("desktop.zig");

const State = model.State;
const Renderer = ui.Renderer;

const ShmBuf = struct {
    buf: ?*c.wl_buffer = null,
    data: ?[*]u8 = null,
    size: usize = 0,
    busy: bool = false,
    owner: ?*Ctx = null,
};

const Ctx = struct {
    alloc: std.mem.Allocator,
    state: *State,
    renderer: *Renderer,
    debug: bool,

    display: ?*c.wl_display = null,
    registry: ?*c.wl_registry = null,
    compositor: ?*c.wl_compositor = null,
    shm: ?*c.wl_shm = null,
    layer_shell: ?*c.zwlr_layer_shell_v1 = null,
    seat: ?*c.wl_seat = null,
    surface: ?*c.wl_surface = null,
    layer_surface: ?*c.zwlr_layer_surface_v1 = null,
    keyboard: ?*c.wl_keyboard = null,
    pointer: ?*c.wl_pointer = null,

    xkb_ctx: ?*c.xkb_context = null,
    xkb_keymap: ?*c.xkb_keymap = null,
    xkb_state: ?*c.xkb_state = null,

    bufs: [3]ShmBuf = @splat(.{}),
    configured: bool = false,
    running: bool = true,
    pending_render: bool = false,
    surface_w: u32 = 0,
    surface_h: u32 = 0,
    pointer_x: f64 = 0,
    pointer_y: f64 = 0,
    hover_chip: ?usize = null,
    hover_row: ?usize = null,

    fn dbg(self: *Ctx, comptime fmt: []const u8, args: anytype) void {
        if (!self.debug) return;
        var buf: [1024]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "rushlaunch: " ++ fmt ++ "\n", args) catch return;
        _ = c.write(2, msg.ptr, msg.len);
    }

    fn destroyBuffers(self: *Ctx) void {
        for (&self.bufs) |*b| {
            if (b.buf) |buf| c.wl_buffer_destroy(buf);
            if (b.data) |d| _ = c.munmap(d, b.size);
            b.* = .{ .owner = self };
        }
    }

    fn ensureBuffers(self: *Ctx) bool {
        if (self.surface_w == 0 or self.surface_h == 0) return false;
        const w = self.surface_w;
        const h = self.surface_h;
        const size: usize = @as(usize, w) * @as(usize, h) * 4;
        if (self.bufs[0].buf != null and self.bufs[0].size == size) return true;

        self.destroyBuffers();
        const stride: i32 = @intCast(w * 4);
        const shm = self.shm orelse return false;
        for (&self.bufs) |*b| {
            b.* = .{ .owner = self };
            const fd = c.memfd_create("rushlaunch-shm", c.MFD_CLOEXEC);
            if (fd < 0) return false;
            if (c.ftruncate(fd, @intCast(size)) < 0) {
                _ = c.close(fd);
                return false;
            }
            const raw = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
            const raw_addr: usize = if (raw) |p| @intFromPtr(p) else std.math.maxInt(usize);
            if (raw_addr == std.math.maxInt(usize)) {
                _ = c.close(fd);
                return false;
            }
            const data: [*]u8 = @ptrCast(raw.?);
            const pool = c.wl_shm_create_pool(shm, fd, @intCast(size));
            if (pool == null) {
                _ = c.munmap(data, size);
                _ = c.close(fd);
                return false;
            }
            const buf = c.wl_shm_pool_create_buffer(pool, 0, @intCast(w), @intCast(h), stride, c.WL_SHM_FORMAT_ARGB8888);
            c.wl_shm_pool_destroy(pool);
            _ = c.close(fd);
            if (buf == null) {
                _ = c.munmap(data, size);
                return false;
            }
            _ = c.wl_buffer_add_listener(buf, &buffer_listener, b);
            b.buf = buf;
            b.data = data;
            b.size = size;
            b.busy = false;
        }
        return true;
    }

    fn renderNow(self: *Ctx) void {
        if (!self.configured or !self.running) return;
        if (!self.ensureBuffers()) return;
        const surface = self.surface orelse return;
        var chosen: ?*ShmBuf = null;
        for (&self.bufs) |*b| {
            if (!b.busy and b.buf != null) {
                chosen = b;
                break;
            }
        }
        const b = chosen orelse {
            self.pending_render = true;
            return;
        };
        const w: c_int = @intCast(self.surface_w);
        const h: c_int = @intCast(self.surface_h);
        const stride: c_int = w * 4;
        const surf = c.cairo_image_surface_create_for_data(b.data.?, c.CAIRO_FORMAT_ARGB32, w, h, stride) orelse {
            self.pending_render = true;
            return;
        };
        const cr = c.cairo_create(surf) orelse {
            c.cairo_surface_destroy(surf);
            self.pending_render = true;
            return;
        };
        self.renderer.render(self.state, cr);
        c.cairo_destroy(cr);
        c.cairo_surface_flush(surf);
        c.cairo_surface_destroy(surf);

        c.wl_surface_attach(surface, b.buf, 0, 0);
        c.wl_surface_damage(surface, 0, 0, w, h);
        c.wl_surface_commit(surface);
        b.busy = true;
    }

    fn launchIndex(self: *Ctx, app_index: usize) void {
        if (app_index >= self.state.apps.len) return;
        self.state.recordLaunch(app_index);
        desktop.launch(self.alloc, &self.state.apps[app_index], self.state.cfg.terminal()) catch |err| {
            self.dbg("gagal launch: {s}", .{@errorName(err)});
            return;
        };
        self.running = false;
    }

    fn finishAction(self: *Ctx) void {
        if (self.state.takePendingLaunch()) |idx| {
            self.launchIndex(idx);
        }
    }

    fn updateHover(self: *Ctx, px: i32, py: i32) void {
        const chip = self.renderer.chipAt(px, py);
        const row = if (chip == null) self.renderer.rowAt(px, py) else null;
        var changed = false;

        if (self.hover_chip != chip) {
            self.hover_chip = chip;
            changed = self.state.setHoverChip(chip) or changed;
        }
        if (self.hover_row != row) {
            self.hover_row = row;
            changed = self.state.setHoverRow(row) or changed;
        }
        if (row) |r| {
            changed = self.state.selectRow(r) or changed;
        }
        if (changed) self.renderNow();
    }

    fn handleKey(self: *Ctx, sym: c.xkb_keysym_t, text: []const u8, ctrl_in: bool, alt: bool, shift: bool, logo: bool) void {
        const st = self.state;
        const ctrl = ctrl_in;
        var changed = false;
        const plain = !ctrl and !alt and !logo;

        if (keyIs(sym, c.XKB_KEY_Escape) or (ctrl and (sym == 'c' or sym == 'q'))) {
            self.running = false;
            return;
        }
        if (keyIs(sym, c.XKB_KEY_Return) or keyIs(sym, c.XKB_KEY_KP_Enter)) {
            st.activateSelected();
            self.finishAction();
            if (!self.running) return;
            changed = true;
        } else if (keyIs(sym, c.XKB_KEY_Up) or (ctrl and sym == 'p')) {
            changed = st.moveSelection(-1);
        } else if (keyIs(sym, c.XKB_KEY_Down) or (ctrl and sym == 'n')) {
            changed = st.moveSelection(1);
        } else if (keyIs(sym, c.XKB_KEY_Page_Up)) {
            changed = st.moveSelection(-@as(i32, @intCast(@max(@as(u32, 1), st.cfg.lines - 1))));
        } else if (keyIs(sym, c.XKB_KEY_Page_Down)) {
            changed = st.moveSelection(@as(i32, @intCast(@max(@as(u32, 1), st.cfg.lines - 1))));
        } else if (keyIs(sym, c.XKB_KEY_Tab) or keyIs(sym, c.XKB_KEY_ISO_Left_Tab)) {
            if (!alt and !logo) {
                const reverse = shift or keyIs(sym, c.XKB_KEY_ISO_Left_Tab);
                changed = st.cycleCategory(if (reverse) -1 else 1);
            }
        } else if (ctrl and digitIndex(sym) != null) {
            changed = st.setCategoryIndex(digitIndex(sym).?);
        } else if (alt and !ctrl and !logo and digitIndex(sym) != null) {
            const row = st.view_start + digitIndex(sym).?;
            if (row < st.visible.items.len) {
                st.selected = row;
                st.ensureVisible();
                st.activateSelected();
                self.finishAction();
                if (!self.running) return;
                changed = true;
            }
        } else if (ctrl and sym == 'd') {
            changed = st.toggleFavoriteSelected();
        } else if (ctrl and sym == 'u') {
            changed = st.clearQuery();
        } else if (ctrl and sym == 'k') {
            changed = st.killToEnd();
        } else if (ctrl and sym == 'w') {
            changed = st.deleteWordBack();
        } else if (ctrl and sym == 'a') {
            changed = st.cursorHome();
        } else if (ctrl and sym == 'e') {
            changed = st.cursorEnd();
        } else if (keyIs(sym, c.XKB_KEY_BackSpace)) {
            changed = if (ctrl) st.deleteWordBack() else st.backspace();
        } else if (keyIs(sym, c.XKB_KEY_Delete)) {
            changed = st.deleteForward();
        } else if (keyIs(sym, c.XKB_KEY_Left)) {
            changed = st.cursorLeft();
        } else if (keyIs(sym, c.XKB_KEY_Right)) {
            changed = st.cursorRight();
        } else if (keyIs(sym, c.XKB_KEY_Home)) {
            changed = st.cursorHome();
        } else if (keyIs(sym, c.XKB_KEY_End)) {
            changed = st.cursorEnd();
        } else if (plain and text.len > 0 and text[0] >= 0x20 and text[0] != 0x7f) {
            changed = st.insertText(text);
        }

        if (changed and self.running) self.renderNow();
    }
};

fn keyIs(sym: c.xkb_keysym_t, comptime code: c_int) bool {
    return sym == @as(c.xkb_keysym_t, @intCast(code));
}

fn digitIndex(sym: c.xkb_keysym_t) ?usize {
    if (sym >= '1' and sym <= '9') return @intCast(sym - '1');
    return null;
}

fn ctxFromData(data: ?*anyopaque) ?*Ctx {
    const p = data orelse return null;
    return @ptrCast(@alignCast(p));
}

// ── registry / seat ───────────────────────────────────────────────────────

fn registryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    const ctx = ctxFromData(data) orelse return;
    if (interface == null) return;
    const iface = std.mem.span(@as([*:0]const u8, @ptrCast(interface)));
    if (std.mem.eql(u8, iface, "wl_compositor")) {
        if (c.wl_registry_bind(reg, name, &c.wl_compositor_interface, @min(version, 4))) |raw| ctx.compositor = @ptrCast(@alignCast(raw));
    } else if (std.mem.eql(u8, iface, "wl_shm")) {
        if (c.wl_registry_bind(reg, name, &c.wl_shm_interface, 1)) |raw| ctx.shm = @ptrCast(@alignCast(raw));
    } else if (std.mem.eql(u8, iface, "zwlr_layer_shell_v1")) {
        if (c.wl_registry_bind(reg, name, &c.zwlr_layer_shell_v1_interface, @min(version, 4))) |raw| ctx.layer_shell = @ptrCast(@alignCast(raw));
    } else if (std.mem.eql(u8, iface, "wl_seat")) {
        if (c.wl_registry_bind(reg, name, &c.wl_seat_interface, @min(version, 5))) |raw| {
            const seat: *c.wl_seat = @ptrCast(@alignCast(raw));
            ctx.seat = seat;
            _ = c.wl_seat_add_listener(seat, &seat_listener, ctx);
        }
    }
}

fn registryGlobalRemove(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32) callconv(.c) void {
    _ = data;
    _ = reg;
    _ = name;
}

const registry_listener = c.wl_registry_listener{
    .global = registryGlobal,
    .global_remove = registryGlobalRemove,
};

fn seatCapabilities(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
    const ctx = ctxFromData(data) orelse return;
    if ((caps & @as(u32, @intCast(c.WL_SEAT_CAPABILITY_KEYBOARD))) != 0 and ctx.keyboard == null) {
        const kb = c.wl_seat_get_keyboard(seat);
        if (kb) |k| {
            ctx.keyboard = k;
            _ = c.wl_keyboard_add_listener(k, &keyboard_listener, ctx);
        }
    }
    if ((caps & @as(u32, @intCast(c.WL_SEAT_CAPABILITY_POINTER))) != 0 and ctx.pointer == null) {
        const ptr = c.wl_seat_get_pointer(seat);
        if (ptr) |p| {
            ctx.pointer = p;
            _ = c.wl_pointer_add_listener(p, &pointer_listener, ctx);
        }
    }
}

fn seatName(data: ?*anyopaque, seat: ?*c.wl_seat, name: [*c]const u8) callconv(.c) void {
    _ = data;
    _ = seat;
    _ = name;
}

const seat_listener = c.wl_seat_listener{
    .capabilities = seatCapabilities,
    .name = seatName,
};

// ── keyboard ──────────────────────────────────────────────────────────────

fn keyboardKeymap(data: ?*anyopaque, kb: ?*c.wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    _ = kb;
    const ctx = ctxFromData(data) orelse return;
    if (format != @as(u32, @intCast(c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1)) or size == 0) {
        _ = c.close(fd);
        return;
    }
    const raw = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    const raw_addr: usize = if (raw) |p| @intFromPtr(p) else std.math.maxInt(usize);
    _ = c.close(fd);
    if (raw_addr == std.math.maxInt(usize)) return;

    const xkb = ctx.xkb_ctx orelse {
        _ = c.munmap(raw, size);
        return;
    };
    const keymap = c.xkb_keymap_new_from_string(xkb, @ptrCast(raw.?), @intCast(c.XKB_KEYMAP_FORMAT_TEXT_V1), @intCast(c.XKB_KEYMAP_COMPILE_NO_FLAGS));
    _ = c.munmap(raw, size);
    if (keymap == null) return;
    const state = c.xkb_state_new(keymap);
    if (state == null) {
        c.xkb_keymap_unref(keymap);
        return;
    }
    if (ctx.xkb_state) |old| c.xkb_state_unref(old);
    if (ctx.xkb_keymap) |old| c.xkb_keymap_unref(old);
    ctx.xkb_keymap = keymap;
    ctx.xkb_state = state;
}

fn keyboardEnter(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, surface: ?*c.wl_surface, keys: [*c]c.wl_array) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = serial;
    _ = surface;
    _ = keys;
}

fn keyboardLeave(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, surface: ?*c.wl_surface) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = serial;
    _ = surface;
}

fn keyboardKey(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, time: u32, key: u32, state: u32) callconv(.c) void {
    _ = kb;
    _ = serial;
    _ = time;
    const ctx = ctxFromData(data) orelse return;
    if (state != @as(u32, @intCast(c.WL_KEYBOARD_KEY_STATE_PRESSED))) return;
    const xkb_state = ctx.xkb_state orelse return;
    const keycode: c.xkb_keycode_t = key + 8;
    const sym = c.xkb_state_key_get_one_sym(xkb_state, keycode);
    const ctrl = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_CTRL, @intCast(c.XKB_STATE_MODS_EFFECTIVE)) > 0;
    const alt = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_ALT, @intCast(c.XKB_STATE_MODS_EFFECTIVE)) > 0;
    const shift = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_SHIFT, @intCast(c.XKB_STATE_MODS_EFFECTIVE)) > 0;
    const logo = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_LOGO, @intCast(c.XKB_STATE_MODS_EFFECTIVE)) > 0;

    var buf: [32]u8 = undefined;
    const n = c.xkb_state_key_get_utf8(xkb_state, keycode, &buf, buf.len);
    const text: []const u8 = if (n > 0) buf[0..@min(buf.len, @as(usize, @intCast(n)))] else "";
    ctx.handleKey(sym, text, ctrl, alt, shift, logo);
}

fn keyboardModifiers(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, mods_depressed: u32, mods_latched: u32, mods_locked: u32, group: u32) callconv(.c) void {
    _ = kb;
    _ = serial;
    const ctx = ctxFromData(data) orelse return;
    const xkb_state = ctx.xkb_state orelse return;
    _ = c.xkb_state_update_mask(xkb_state, mods_depressed, mods_latched, mods_locked, 0, 0, group);
}

fn keyboardRepeatInfo(data: ?*anyopaque, kb: ?*c.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = rate;
    _ = delay;
}

const keyboard_listener = c.wl_keyboard_listener{
    .keymap = keyboardKeymap,
    .enter = keyboardEnter,
    .leave = keyboardLeave,
    .key = keyboardKey,
    .modifiers = keyboardModifiers,
    .repeat_info = keyboardRepeatInfo,
};

// ── pointer ───────────────────────────────────────────────────────────────

fn pointerEnter(data: ?*anyopaque, ptr: ?*c.wl_pointer, serial: u32, surf: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    _ = ptr;
    _ = serial;
    _ = surf;
    const ctx = ctxFromData(data) orelse return;
    ctx.pointer_x = c.wl_fixed_to_double(sx);
    ctx.pointer_y = c.wl_fixed_to_double(sy);
    ctx.updateHover(@intFromFloat(ctx.pointer_x), @intFromFloat(ctx.pointer_y));
}

fn pointerLeave(data: ?*anyopaque, ptr: ?*c.wl_pointer, serial: u32, surf: ?*c.wl_surface) callconv(.c) void {
    _ = ptr;
    _ = serial;
    _ = surf;
    const ctx = ctxFromData(data) orelse return;
    var changed = false;
    if (ctx.hover_chip != null) {
        ctx.hover_chip = null;
        changed = ctx.state.setHoverChip(null) or changed;
    }
    if (ctx.hover_row != null) {
        ctx.hover_row = null;
        changed = ctx.state.setHoverRow(null) or changed;
    }
    if (changed) ctx.renderNow();
}

fn pointerMotion(data: ?*anyopaque, ptr: ?*c.wl_pointer, time: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    _ = ptr;
    _ = time;
    const ctx = ctxFromData(data) orelse return;
    ctx.pointer_x = c.wl_fixed_to_double(sx);
    ctx.pointer_y = c.wl_fixed_to_double(sy);
    const px: i32 = @intFromFloat(ctx.pointer_x);
    const py: i32 = @intFromFloat(ctx.pointer_y);
    if (px == @as(i32, @intFromFloat(ctx.pointer_x)) and py == @as(i32, @intFromFloat(ctx.pointer_y))) {
        ctx.updateHover(px, py);
    }
}

fn pointerButton(data: ?*anyopaque, ptr: ?*c.wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
    _ = ptr;
    _ = serial;
    _ = time;
    const ctx = ctxFromData(data) orelse return;
    if (state != @as(u32, @intCast(c.WL_POINTER_BUTTON_STATE_PRESSED))) return;
    const px: i32 = @intFromFloat(ctx.pointer_x);
    const py: i32 = @intFromFloat(ctx.pointer_y);

    if (button == @as(u32, @intCast(c.BTN_LEFT))) {
        if (ctx.renderer.chipAt(px, py)) |chip| {
            if (ctx.state.setCategoryIndex(chip)) ctx.renderNow();
            return;
        }
        if (ctx.renderer.rowAt(px, py)) |row| {
            _ = ctx.state.selectRow(row);
            ctx.state.activateSelected();
            ctx.finishAction();
            if (ctx.running) ctx.renderNow();
        }
    } else if (button == @as(u32, @intCast(c.BTN_RIGHT))) {
        if (ctx.renderer.rowAt(px, py)) |row| {
            _ = ctx.state.selectRow(row);
            if (ctx.state.toggleFavoriteSelected()) ctx.renderNow();
        }
    }
}

fn pointerAxis(data: ?*anyopaque, ptr: ?*c.wl_pointer, time: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
    _ = ptr;
    _ = time;
    const ctx = ctxFromData(data) orelse return;
    if (axis != @as(u32, @intCast(c.WL_POINTER_AXIS_VERTICAL_SCROLL))) return;
    const delta: i32 = if (value > 0) 1 else -1;
    if (ctx.state.moveSelection(delta)) ctx.renderNow();
}

fn pointerFrame(data: ?*anyopaque, ptr: ?*c.wl_pointer) callconv(.c) void {
    _ = data;
    _ = ptr;
}
fn pointerAxisSource(data: ?*anyopaque, ptr: ?*c.wl_pointer, source: u32) callconv(.c) void {
    _ = data;
    _ = ptr;
    _ = source;
}
fn pointerAxisStop(data: ?*anyopaque, ptr: ?*c.wl_pointer, time: u32, axis: u32) callconv(.c) void {
    _ = data;
    _ = ptr;
    _ = time;
    _ = axis;
}
fn pointerAxisDiscrete(data: ?*anyopaque, ptr: ?*c.wl_pointer, axis: u32, discrete: i32) callconv(.c) void {
    _ = data;
    _ = ptr;
    _ = axis;
    _ = discrete;
}
fn pointerAxisValue120(data: ?*anyopaque, ptr: ?*c.wl_pointer, axis: u32, value120: i32) callconv(.c) void {
    _ = data;
    _ = ptr;
    _ = axis;
    _ = value120;
}
fn pointerAxisRelativeDirection(data: ?*anyopaque, ptr: ?*c.wl_pointer, axis: u32, direction: u32) callconv(.c) void {
    _ = data;
    _ = ptr;
    _ = axis;
    _ = direction;
}
fn pointerWarp(data: ?*anyopaque, ptr: ?*c.wl_pointer, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    _ = data;
    _ = ptr;
    _ = sx;
    _ = sy;
}

const pointer_listener = c.wl_pointer_listener{
    .enter = pointerEnter,
    .leave = pointerLeave,
    .motion = pointerMotion,
    .button = pointerButton,
    .axis = pointerAxis,
    .frame = pointerFrame,
    .axis_source = pointerAxisSource,
    .axis_stop = pointerAxisStop,
    .axis_discrete = pointerAxisDiscrete,
    .axis_value120 = pointerAxisValue120,
    .axis_relative_direction = pointerAxisRelativeDirection,
    .warp = pointerWarp,
};

// ── layer surface / buffers ───────────────────────────────────────────────

fn layerConfigure(data: ?*anyopaque, layer: ?*c.zwlr_layer_surface_v1, serial: u32, width: u32, height: u32) callconv(.c) void {
    const ctx = ctxFromData(data) orelse return;
    c.zwlr_layer_surface_v1_ack_configure(layer, serial);
    ctx.surface_w = if (width > 0) width else @intCast(ctx.renderer.width());
    ctx.surface_h = if (height > 0) height else @intCast(ctx.renderer.height());
    ctx.configured = true;
    ctx.renderNow();
}

fn layerClosed(data: ?*anyopaque, layer: ?*c.zwlr_layer_surface_v1) callconv(.c) void {
    _ = layer;
    const ctx = ctxFromData(data) orelse return;
    ctx.running = false;
}

const layer_listener = c.zwlr_layer_surface_v1_listener{
    .configure = layerConfigure,
    .closed = layerClosed,
};

fn bufferRelease(data: ?*anyopaque, buf: ?*c.wl_buffer) callconv(.c) void {
    _ = buf;
    const b: *ShmBuf = @ptrCast(@alignCast(data orelse return));
    b.busy = false;
    if (b.owner) |ctx| {
        if (ctx.pending_render and ctx.configured and ctx.running) {
            ctx.pending_render = false;
            ctx.renderNow();
        }
    }
}

const buffer_listener = c.wl_buffer_listener{
    .release = bufferRelease,
};

// ── lifecycle ─────────────────────────────────────────────────────────────

pub fn run(alloc: std.mem.Allocator, state: *State, renderer: *Renderer, debug: bool) !void {
    const ctx = try alloc.create(Ctx);
    defer alloc.destroy(ctx);
    ctx.* = .{
        .alloc = alloc,
        .state = state,
        .renderer = renderer,
        .debug = debug,
    };
    for (&ctx.bufs) |*b| b.owner = ctx;

    ctx.display = c.wl_display_connect(null) orelse return error.WaylandConnectFailed;
    defer {
        if (ctx.display) |d| c.wl_display_disconnect(d);
    }

    ctx.xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbInitFailed;
    defer if (ctx.xkb_ctx) |x| c.xkb_context_unref(x);

    ctx.registry = c.wl_display_get_registry(ctx.display);
    if (ctx.registry == null) return error.RegistryFailed;
    defer if (ctx.registry) |r| c.wl_registry_destroy(r);
    _ = c.wl_registry_add_listener(ctx.registry, &registry_listener, ctx);
    if (c.wl_display_roundtrip(ctx.display) < 0) return error.WaylandRoundtripFailed;

    if (ctx.compositor == null) return error.NoWlCompositor;
    if (ctx.shm == null) return error.NoWlShm;
    if (ctx.layer_shell == null) return error.NoLayerShell;

    // Process initial seat capabilities.
    _ = c.wl_display_roundtrip(ctx.display);

    ctx.surface = c.wl_compositor_create_surface(ctx.compositor);
    if (ctx.surface == null) return error.SurfaceFailed;
    defer if (ctx.surface) |s| c.wl_surface_destroy(s);

    ctx.layer_surface = c.zwlr_layer_shell_v1_get_layer_surface(
        ctx.layer_shell,
        ctx.surface,
        null,
        @intCast(c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY),
        "rushlaunch",
    );
    if (ctx.layer_surface == null) return error.LayerSurfaceFailed;
    defer {
        if (ctx.layer_surface) |ls| c.zwlr_layer_surface_v1_destroy(ls);
        ctx.destroyBuffers();
        if (ctx.keyboard) |k| c.wl_keyboard_release(k);
        if (ctx.pointer) |p| c.wl_pointer_release(p);
        if (ctx.seat) |s| c.wl_seat_release(s);
        if (ctx.layer_shell) |ls| c.zwlr_layer_shell_v1_destroy(ls);
        if (ctx.compositor) |comp| c.wl_compositor_destroy(comp);
        if (ctx.shm) |shm| c.wl_shm_destroy(shm);
        if (ctx.xkb_state) |xs| c.xkb_state_unref(xs);
        if (ctx.xkb_keymap) |xk| c.xkb_keymap_unref(xk);
    }

    _ = c.zwlr_layer_surface_v1_add_listener(ctx.layer_surface, &layer_listener, ctx);
    c.zwlr_layer_surface_v1_set_size(ctx.layer_surface, @intCast(renderer.width()), @intCast(renderer.height()));
    c.zwlr_layer_surface_v1_set_anchor(
        ctx.layer_surface,
        @intCast(c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT),
    );
    c.zwlr_layer_surface_v1_set_exclusive_zone(ctx.layer_surface, 0);
    c.zwlr_layer_surface_v1_set_keyboard_interactivity(ctx.layer_surface, @intCast(c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE));
    c.wl_surface_commit(ctx.surface);

    // Debug state: draw everything once using the measurement context? No —
    // rendering happens on the first layer configure event.
    while (ctx.running) {
        const r = c.wl_display_dispatch(ctx.display);
        if (r < 0) {
            if (ctx.running) return error.WaylandDispatchFailed;
            break;
        }
    }
}
