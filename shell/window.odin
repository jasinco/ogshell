package shell

import "core:fmt"
import "core:math"
import "core:os"
import "core:time"
import "core:strings"
import "core:sys/linux"
import textedit "core:text/edit"

import mu "vendor:microui"

import wl "../deps/odin-wayland"
import wp "../deps/odin-wayland/wp"
import xdg "../deps/odin-wayland/xdg"
import "../protocols/extlock"
import wlr "../protocols/wlr"
import wpfs "../protocols/wpfs"
import zwpii "../protocols/zwpii"

Layer :: enum {Background, Bottom, Top, Overlay}
Edge :: enum {Top, Bottom, Left, Right}
Edges :: bit_set[Edge]
Keyboard_Mode :: enum {
	None,      // never takes keyboard focus (bars)
	Exclusive, // takes it while mapped (launchers, lock screens)
	On_Demand, // gets it when clicked, like a normal window
}

// Where a popup goes relative to its anchor rect.
Placement :: enum {Below, Above, Right, Left}

// What a window looks like and does. Layer-shell fields are ignored for popups.
Window_Desc :: struct {
	// layer-shell
	namespace:      string,  // default: the app_id
	output:         ^Output, // nil: the compositor picks one
	layer:          Layer,
	anchor:         Edges,
	exclusive_zone: i32,     // >0 reserve space; 0 respect others'; -1 cover everything
	margin:         [Edge]i32,
	keyboard:       Keyboard_Mode,

	// against mistyping; all off by default
	key_debounce:   u32,  // ms: ignore a key pressed again this soon after its release (a bouncing switch)
	key_repeat_gap: u32,  // ms: at least about this long between repeats of a held key
	key_repeat_delay: u32, // ms: a held key starts repeating after this, if the compositor's delay is longer
	only_arrows_repeat: bool, // holding any other key acts once

	// size in logical px; 0 along an axis anchored on both sides = stretch
	width, height:  i32,

	// look
	background:     mu.Color,
	corner_radius:  f32, // background's
	widget_radius:  f32, // microui's rects (buttons, ...)

	// animation, in ms; 0 = none (anim.odin)
	enter_ms:       u32,    // fade in when opened
	exit_ms:        u32,    // fade out when closed (not popups). `closed` is still called at once.
	slide:          [2]i32, // logical px: where the contents start from while entering

	// behaviour. draw runs inside a microui root container covering the window.
	draw:           proc(w: ^Window, ctx: ^mu.Context),
	// Raw key hook, before microui sees the key. Return true to consume it.
	key:            proc(w: ^Window, ev: Key_Event) -> bool,
	// Called once when the window goes away, for any reason.
	closed:         proc(w: ^Window),
	user:           rawptr,
}

Window :: struct {
	using desc:    Window_Desc,
	size:          [2]i32, // current logical size, from configure
	scale:         f32,    // current output scale
	ui:            ^mu.Context,
	parent:        ^Window,
	popups:        [dynamic]^Window,

	kind:          enum {Layer, Popup, Lock},
	surface:       ^wl.surface,
	layer_surface: ^wlr.layer_surface_v1,
	xdg_surface:   ^xdg.surface,
	popup:         ^xdg.popup,
	lock_surface:  ^extlock.session_lock_surface_v1,
	viewport:      ^wp.viewport,
	frac:          ^wpfs.fractional_scale_v1,
	scale120:      u32,
	buffers:       [2]Buffer,
	events:        [dynamic]Input_Event,

	inhibitor:     ^zwpii.idle_inhibitor_v1,
	menu:          bool,    // opened with menu_open
	panel:         mu.Rect, // a menu's panel; clicks outside close it. A lock's drawing area.

	backdrop:      Backdrop,

	configured:    bool,
	dirty:         bool,
	settle:        bool, // one more frame after input: microui hover lags a frame
	dead:          bool, // closed, as far as the app is concerned

	// animation (anim.odin)
	anims:         map[mu.Id]Anim,
	fades:         [dynamic]Fade,
	ui_frames:     u32,
	animating:     bool,         // something moved in the last frame: draw another
	frame_cb:      ^wl.callback, // pending wl_surface.frame
	entered:       bool,
	enter_at:      time.Tick,    // first frame
	level:         f32,          // opacity of the last picture, while entering or exiting
	last:          ^Buffer,      // the last picture
	exiting:       bool,         // dead, but its last picture is fading out
	exit_at:       time.Tick,
	exit_level:    f32,
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

// Opens a layer-shell window (bar, panel, overlay, wallpaper, ...).
window_open :: proc(desc: Window_Desc) -> ^Window {
	w := window_new(desc)
	w.kind = .Layer

	ns := strings.clone_to_cstring(desc.namespace if desc.namespace != "" else S.cfg.app_id, context.temp_allocator)
	out: ^wl.output = desc.output.wl if desc.output != nil else nil
	w.layer_surface = wlr.layer_shell_v1_get_layer_surface(S.layer_shell, w.surface, out, layer_to_wlr(desc.layer), ns)
	wlr.layer_surface_v1_add_listener(w.layer_surface, &layer_listener, w)
	layer_apply(w)
	wl.surface_commit(w.surface)
	return w
}

// Re-applies layer, anchor, size, margins, exclusive zone and keyboard mode
// after you changed them on the window.
window_update :: proc(w: ^Window) {
	if w.dead do return
	switch w.kind {
	case .Layer:
		if wl.proxy_get_version(cast(^wl.proxy)w.layer_surface) >= 2 {
			wlr.layer_surface_v1_set_layer(w.layer_surface, layer_to_wlr(w.layer))
		}
		layer_apply(w)
		wl.surface_commit(w.surface)
	case .Popup, .Lock:
	}
	w.dirty = true
}

// Opens an xdg popup next to `anchor` (a rect in the parent's logical
// coordinates). With grab, the compositor closes it on a click outside;
// call it from a click handler so there is a recent input serial.
popup_open :: proc(parent: ^Window, anchor: mu.Rect, desc: Window_Desc, placement := Placement.Below, grab := true) -> ^Window {
	if S.wm_base == nil || parent == nil || parent.dead do return nil
	w := window_new(desc)
	w.kind = .Popup
	w.parent = parent
	w.output = parent.output
	append(&parent.popups, w)

	w.xdg_surface = xdg.wm_base_get_xdg_surface(S.wm_base, w.surface)
	xdg.surface_add_listener(w.xdg_surface, &xdg_surface_listener, w)

	pos := xdg.wm_base_create_positioner(S.wm_base)
	xdg.positioner_set_size(pos, max(desc.width, 1), max(desc.height, 1))
	xdg.positioner_set_anchor_rect(pos, anchor.x, anchor.y, max(anchor.w, 1), max(anchor.h, 1))
	switch placement {
	case .Below:
		xdg.positioner_set_anchor(pos, .bottom)
		xdg.positioner_set_gravity(pos, .bottom)
	case .Above:
		xdg.positioner_set_anchor(pos, .top)
		xdg.positioner_set_gravity(pos, .top)
	case .Right:
		xdg.positioner_set_anchor(pos, .right)
		xdg.positioner_set_gravity(pos, .right)
	case .Left:
		xdg.positioner_set_anchor(pos, .left)
		xdg.positioner_set_gravity(pos, .left)
	}
	adj := i32(xdg.positioner_constraint_adjustment.slide_x) | i32(xdg.positioner_constraint_adjustment.slide_y) | i32(xdg.positioner_constraint_adjustment.flip_x) | i32(xdg.positioner_constraint_adjustment.flip_y)
	xdg.positioner_set_constraint_adjustment(pos, xdg.positioner_constraint_adjustment(adj))

	if parent.kind == .Popup {
		w.popup = xdg.surface_get_popup(w.xdg_surface, parent.xdg_surface, pos)
	} else {
		w.popup = xdg.surface_get_popup(w.xdg_surface, nil, pos)
		wlr.layer_surface_v1_get_popup(parent.layer_surface, w.popup)
	}
	xdg.positioner_destroy(pos)
	xdg.popup_add_listener(w.popup, &popup_listener, w)
	if grab && S.seat.seat != nil && S.seat.last_serial != 0 {
		xdg.popup_grab(w.popup, S.seat.seat, S.seat.last_serial)
	}
	wl.surface_commit(w.surface)
	return w
}

// Closes a window (and its popups). Its `closed` callback runs now, and w must
// not be used after this iteration of the loop. With exit_ms, its last picture
// then fades out, unless animated = false.
window_close :: proc(w: ^Window, animated := true) {
	if w == nil do return
	if w.dead {
		exit_end(w) // closed again (by the compositor, or at exit): stop fading
		return
	}
	w.dead = true
	for len(w.popups) > 0 do window_close(w.popups[len(w.popups) - 1]) // removes itself from the list
	if w.parent != nil {
		for p, i in w.parent.popups do if p == w {
			ordered_remove(&w.parent.popups, i)
			break
		}
	}
	seat_forget(w)
	if w.closed != nil do w.closed(w)

	if w.inhibitor != nil do zwpii.idle_inhibitor_v1_destroy(w.inhibitor)
	w.inhibitor = nil
	if !animated || !exit_begin(w) do window_destroy_surface(w)
}

@(private)
window_destroy_surface :: proc(w: ^Window) {
	if w.frame_cb != nil do wl.callback_destroy(w.frame_cb)
	w.frame_cb, w.last = nil, nil
	if w.popup != nil do xdg.popup_destroy(w.popup)
	if w.xdg_surface != nil do xdg.surface_destroy(w.xdg_surface)
	if w.layer_surface != nil do wlr.layer_surface_v1_destroy(w.layer_surface)
	if w.lock_surface != nil do extlock.session_lock_surface_v1_destroy(w.lock_surface)
	w.lock_surface = nil
	if w.viewport != nil do wp.viewport_destroy(w.viewport)
	if w.frac != nil do wpfs.fractional_scale_v1_destroy(w.frac)
	wl.surface_destroy(w.surface)
	w.popup, w.xdg_surface, w.layer_surface, w.viewport, w.frac, w.surface = nil, nil, nil, nil, nil, nil
	for &b in w.buffers do buffer_destroy(&b)
}

window_redraw :: proc(w: ^Window) {
	if w != nil do w.dirty = true
}

// Runs the draw callback now for input that is still queued (nothing is
// rendered yet). A `key` hook sees a key before earlier typing has reached the
// widgets; call this first if the key acts on what was typed. Returns false
// if the window closed.
window_flush_input :: proc(w: ^Window) -> bool {
	if w.dead do return false
	if w.configured && len(w.events) > 0 {
		S.cur_scale120 = w.scale120
		ui_frame(w)
		w.dirty = true
	}
	return !w.dead
}

// Keeps the screen from blanking/locking while w is visible (idle-inhibit).
// Returns false if the compositor doesn't support it.
window_set_idle_inhibit :: proc(w: ^Window, on: bool) -> bool {
	if w == nil || w.dead || S.idle_mgr == nil do return false
	if on && w.inhibitor == nil {
		w.inhibitor = zwpii.idle_inhibit_manager_v1_create_inhibitor(S.idle_mgr, w.surface)
		wl.surface_commit(w.surface)
	} else if !on && w.inhibitor != nil {
		zwpii.idle_inhibitor_v1_destroy(w.inhibitor)
		w.inhibitor = nil
		wl.surface_commit(w.surface)
	}
	return true
}

idle_inhibit_supported :: proc() -> bool {return S.idle_mgr != nil}

// Opens a menu the way ashell does: an overlay over the whole output with a
// dimmed backdrop. Draw the panel with menu_panel; a click outside it, or
// Esc, closes the menu. Draw only inside the panel: the rest is not repainted
// every frame.
menu_open :: proc(output: ^Output, desc: Window_Desc, backdrop: u8 = 64) -> ^Window {
	d := desc
	d.output = output
	d.layer = .Overlay
	d.anchor = {.Top, .Bottom, .Left, .Right}
	d.exclusive_zone = -1
	d.width, d.height = 0, 0
	if d.keyboard == .None do d.keyboard = .On_Demand
	d.background = {0, 0, 0, backdrop}
	d.corner_radius = 0
	w := window_open(d)
	w.menu = true
	return w
}

// Shows a picture (PNG or SVG) behind a lock window, or a menu, instead of its
// plain background: scaled to cover it, with `dim` painted over. It is loaded
// at the next frame, once per window and size, not kept in memory full-size.
window_set_backdrop :: proc(w: ^Window, path: string, dim: mu.Color = {}) {
	delete(w.backdrop.path)
	w.backdrop.path = strings.clone(path)
	w.backdrop.dim = dim
	w.backdrop.w = 0
	w.dirty = true
}

// Places a menu's panel: `width` wide, `height` tall, horizontally centred
// on `x` (clamped to the screen), `y` from the top. Draws its background and
// remembers it for outside clicks. Returns the panel rect.
menu_panel :: proc(w: ^Window, ctx: ^mu.Context, x, y, width, height: i32, color: mu.Color, radius: f32 = 12) -> mu.Rect {
	margin :: 8
	px := clamp(x - width / 2, margin, max(w.size[0] - width - margin, margin))
	r := mu.Rect{px, y, width, height}
	w.panel = r
	set_radius(ctx, radius)
	mu.draw_rect(ctx, r, color)
	set_radius(ctx, -1)
	return r
}

// ---------------------------------------------------------------------------
// Internals
// ---------------------------------------------------------------------------

@(private)
window_new :: proc(desc: Window_Desc) -> ^Window {
	w := new(Window)
	w.desc = desc
	w.ui = new(mu.Context)
	mu_ctx_init(w.ui)
	// microui leaves this to us; typing in a text box records undo states
	textedit.init(&w.ui.textbox_state, context.allocator, context.allocator)
	w.surface = wl.compositor_create_surface(S.compositor)

	w.scale120 = 120
	if desc.output != nil do w.scale120 = u32(max(desc.output.scale, 1)) * 120
	w.scale = f32(w.scale120) / 120
	if S.viewporter != nil && S.frac_mgr != nil {
		w.viewport = wp.viewporter_get_viewport(S.viewporter, w.surface)
		w.frac = wpfs.fractional_scale_manager_v1_get_fractional_scale(S.frac_mgr, w.surface)
		wpfs.fractional_scale_v1_add_listener(w.frac, &frac_listener, w)
	}
	append(&S.windows, w)
	return w
}

@(private)
window_free :: proc(w: ^Window) {
	delete(w.popups)
	delete(w.events)
	delete(w.anims)
	delete(w.fades)
	delete(w.backdrop.pixels)
	delete(w.backdrop.path)
	textedit.destroy(&w.ui.textbox_state)
	free(w.ui)
	free(w)
}

@(private)
layer_to_wlr :: proc(l: Layer) -> wlr.layer_shell_v1_layer {
	switch l {
	case .Background: return .background
	case .Bottom:     return .bottom
	case .Top:        return .top
	case .Overlay:    return .overlay
	}
	return .top
}

@(private)
layer_apply :: proc(w: ^Window) {
	ls := w.layer_surface
	a: i32
	if .Top in w.anchor    do a |= i32(wlr.layer_surface_v1_anchor.top)
	if .Bottom in w.anchor do a |= i32(wlr.layer_surface_v1_anchor.bottom)
	if .Left in w.anchor   do a |= i32(wlr.layer_surface_v1_anchor.left)
	if .Right in w.anchor  do a |= i32(wlr.layer_surface_v1_anchor.right)
	wlr.layer_surface_v1_set_anchor(ls, wlr.layer_surface_v1_anchor(a))
	wlr.layer_surface_v1_set_size(ls, u32(max(w.width, 0)), u32(max(w.height, 0)))
	wlr.layer_surface_v1_set_exclusive_zone(ls, w.exclusive_zone)
	m := w.margin
	wlr.layer_surface_v1_set_margin(ls, m[.Top], m[.Right], m[.Bottom], m[.Left])
	kb: wlr.layer_surface_v1_keyboard_interactivity
	switch w.keyboard {
	case .None:      kb = .none
	case .Exclusive: kb = .exclusive
	case .On_Demand: kb = .on_demand if wl.proxy_get_version(cast(^wl.proxy)ls) >= 4 else .exclusive
	}
	wlr.layer_surface_v1_set_keyboard_interactivity(ls, kb)
}

@(private)
layer_configure :: proc "c" (data: rawptr, ls: ^wlr.layer_surface_v1, serial, width, height: u32) {
	w := cast(^Window)data
	wlr.layer_surface_v1_ack_configure(ls, serial)
	nw, nh := i32(width), i32(height)
	if nw == 0 do nw = w.width // compositor leaves the size to us
	if nh == 0 do nh = w.height
	w.size = {nw, nh}
	w.configured = true
	w.dirty = true
}
@(private)
layer_closed :: proc "c" (data: rawptr, ls: ^wlr.layer_surface_v1) {
	context = S.ctx
	window_close(cast(^Window)data)
}
@(private)
layer_listener := wlr.layer_surface_v1_listener {
	configure = layer_configure,
	closed    = layer_closed,
}

@(private)
xdg_surface_configure :: proc "c" (data: rawptr, xs: ^xdg.surface, serial: u32) {
	w := cast(^Window)data
	xdg.surface_ack_configure(xs, serial)
	w.configured = true
	w.dirty = true
}
@(private)
xdg_surface_listener := xdg.surface_listener {
	configure = xdg_surface_configure,
}

@(private)
popup_configure :: proc "c" (data: rawptr, p: ^xdg.popup, x, y, width, height: i32) {
	w := cast(^Window)data
	w.size = {width, height}
}
@(private)
popup_done :: proc "c" (data: rawptr, p: ^xdg.popup) {
	context = S.ctx
	window_close(cast(^Window)data)
}
@(private)
popup_repositioned :: proc "c" (data: rawptr, p: ^xdg.popup, token: u32) {}
@(private)
popup_listener := xdg.popup_listener {
	configure    = popup_configure,
	popup_done   = popup_done,
	repositioned = popup_repositioned,
}

@(private)
preferred_scale :: proc "c" (data: rawptr, f: ^wpfs.fractional_scale_v1, scale: u32) {
	w := cast(^Window)data
	if scale != w.scale120 {
		w.scale120 = scale
		w.scale = f32(scale) / 120
		w.dirty = true
	}
}
@(private)
frac_listener := wpfs.fractional_scale_v1_listener {
	preferred_scale = preferred_scale,
}

// Runs microui, renders and commits one frame. Returns false if no buffer
// was free (the window stays dirty and is retried on wl_buffer.release).
@(private)
window_draw :: proc(w: ^Window) -> bool {
	lw, lh := w.size[0], w.size[1]
	pw := i32(math.round(f32(lw) * w.scale))
	ph := i32(math.round(f32(lh) * w.scale))
	if pw <= 0 || ph <= 0 do return true

	b := buffer_get(w, pw, ph)
	if b == nil do return false
	S.cur_scale120 = w.scale120

	had_input := len(w.events) > 0
	t0 := time.tick_now()
	ui_frame(w)
	if w.dead do return true // draw callback closed it
	t1 := time.tick_now()

	if !w.entered do w.entered, w.enter_at = true, anim.now
	level := f32(1)
	if w.enter_ms > 0 {
		level = ease_out(anim_t(w.enter_at, anim.now, f32(w.enter_ms)))
		if level < 1 do w.animating = true
	}
	// a menu whose backdrop and panel stay put changed only inside the panel
	old_inner, old_backdrop := w.last.inner if w.last != nil else {}, w.last.backdrop if w.last != nil else 0
	same := w.panel.w > 0 && w.last != nil && w.last.w == pw && w.last.h == ph && w.level == level
	w.level = level
	render(w, b)
	damage := Px_Rect{0, 0, pw, ph}
	if same && b.inner == old_inner && b.backdrop == old_backdrop && b.inner != {} do damage = b.inner
	if profile.on {
		profile.frames += 1
		profile.ui += time.tick_diff(t0, t1)
		profile.render += time.tick_diff(t1, time.tick_now())
	}

	if w.viewport != nil {
		wp.viewport_set_destination(w.viewport, lw, lh)
	} else if w.scale120 % 120 == 0 {
		wl.surface_set_buffer_scale(w.surface, i32(w.scale120 / 120))
	}
	if w.animating do frame_request(w)
	window_commit(w, b, damage)

	if had_input do w.settle = true
	seat_update_cursor(w)
	return true
}

// For tests: write every frame to this file, e.g. where the compositor refuses
// screenshots because the session is locked. Only when built with it.
@(private) DUMP_FRAME :: #config(SHELL_DUMP_FRAME, "")

@(private)
window_commit :: proc(w: ^Window, b: ^Buffer, d: Px_Rect) {
	when DUMP_FRAME != "" { // as a PPM header and BGRX pixels
		_ = os.write_entire_file(DUMP_FRAME, fmt.tprintf("%d %d\n%s", b.w, b.h, string((cast([^]u8)raw_data(b.pixels))[:len(b.pixels) * 4])))
	}
	wl.surface_attach(w.surface, b.wl_buf, 0, 0)
	wl.surface_damage_buffer(w.surface, d.x0, d.y0, d.x1 - d.x0, d.y1 - d.y0)
	wl.surface_commit(w.surface)
	b.busy = true
	w.last = b
}

@(private)
ui_frame :: proc(w: ^Window) {
	ctx := w.ui
	anim.now, anim.win = time.tick_now(), w
	defer anim.win = nil
	w.animating = false
	w.ui_frames += 1
	clear(&w.fades)
	for &ev in w.events {
		switch ev.kind {
		case .Move:     mu.input_mouse_move(ctx, ev.x, ev.y)
		case .Down:     mu.input_mouse_down(ctx, ev.x, ev.y, ev.button)
		case .Up:       mu.input_mouse_up(ctx, ev.x, ev.y, ev.button)
		case .Scroll:   mu.input_scroll(ctx, ev.x, ev.y)
		case .Key_Down: mu.input_key_down(ctx, ev.key)
		case .Key_Up:   mu.input_key_up(ctx, ev.key)
		case .Text:     mu.input_text(ctx, string(ev.text[:ev.text_len]))
		}
	}
	clear(&w.events)

	pressed_outside := w.menu && ctx.mouse_pressed_bits != {} && w.panel.w > 0 && !rect_has(w.panel, ctx.mouse_pos)

	S.seat.text_input.field = {} // set by text_field
	mu.begin(ctx)
	opts := mu.Options{.NO_TITLE, .NO_RESIZE, .NO_SCROLL, .NO_CLOSE, .NO_FRAME}
	// keep the root filling the window when it is resized
	if cnt := mu.get_container(ctx, "##root"); cnt != nil do cnt.rect = {0, 0, w.size[0], w.size[1]}
	if mu.begin_window(ctx, "##root", {0, 0, w.size[0], w.size[1]}, opts) {
		if w.draw != nil do w.draw(w, ctx)
		mu.end_window(ctx)
	}
	mu.end(ctx)
	anim_sweep(w)
	if !w.dead do text_input_sync(w)
	if pressed_outside do window_close(w)
}

@(private)
rect_has :: proc(r: mu.Rect, p: mu.Vec2) -> bool {
	return p.x >= r.x && p.y >= r.y && p.x < r.x + r.w && p.y < r.y + r.h
}

// ---------------------------------------------------------------------------
// Shared-memory buffers
// ---------------------------------------------------------------------------

@(private)
Buffer :: struct {
	wl_buf: ^wl.buffer,
	pixels: []u32, // ARGB8888 premultiplied, mmapped memfd
	w, h:   i32,
	busy:   bool,  // compositor still reading it

	// for menus: the panel's pixels, and the colour everywhere else
	inner:    Px_Rect,
	outer:    u32,
	backdrop: u32, // the same for a picture: its generation
	reusable: bool, // the pixels outside `inner` are still `outer`
}

@(private)
buffer_release :: proc "c" (data: rawptr, b: ^wl.buffer) {
	(cast(^Buffer)data).busy = false
}
@(private)
buffer_listener := wl.buffer_listener {
	release = buffer_release,
}

@(private)
buffer_destroy :: proc(b: ^Buffer) {
	if b.wl_buf != nil do wl.buffer_destroy(b.wl_buf)
	if b.pixels != nil do linux.munmap(raw_data(b.pixels), uint(len(b.pixels) * 4))
	b^ = {}
}

@(private)
buffer_create :: proc(b: ^Buffer, w, h: i32) -> bool {
	stride := w * 4
	size := int(stride * h)
	fd, err := linux.memfd_create("shell-shm", {.CLOEXEC, .ALLOW_SEALING})
	if err != nil do return false
	defer linux.close(fd) // the pool keeps its own reference
	if linux.ftruncate(fd, i64(size)) != nil do return false
	ptr, merr := linux.mmap(0, uint(size), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if merr != nil do return false

	pool := wl.shm_create_pool(S.shm, i32(fd), i32(size))
	b.wl_buf = wl.shm_pool_create_buffer(pool, 0, w, h, stride, .argb8888)
	wl.shm_pool_destroy(pool)
	wl.buffer_add_listener(b.wl_buf, &buffer_listener, b)
	b.pixels = (cast([^]u32)ptr)[:w * h]
	b.w, b.h = w, h
	return true
}

// A free buffer of the requested size, or nil if both are in use.
@(private)
buffer_get :: proc(win: ^Window, w, h: i32) -> ^Buffer {
	for &b in win.buffers {
		if b.busy do continue
		if b.wl_buf == nil || b.w != w || b.h != h {
			buffer_destroy(&b)
			if !buffer_create(&b, w, h) do return nil
		}
		return &b
	}
	return nil
}

// SHELL_PROFILE=1: every 10 s, print how many frames were drawn and the time
// spent in the draw callbacks (ui) and in rendering.
@(private)
profile: struct {
	on:         bool,
	frames:     int,
	ui, render: time.Duration,
}

@(private)
profile_start :: proc() {
	if os.get_env("SHELL_PROFILE", context.temp_allocator) == "" do return
	profile.on = true
	timer_start(10 * time.Second, proc(t: ^Timer) {
		fmt.eprintfln("shell: %d frames in 10 s, ui %.1f ms, render %.1f ms (%.2f ms/frame)",
			profile.frames, time.duration_milliseconds(profile.ui), time.duration_milliseconds(profile.render),
			time.duration_milliseconds(profile.ui + profile.render) / f64(max(profile.frames, 1)))
		profile.frames, profile.ui, profile.render = 0, 0, 0
	})
}
