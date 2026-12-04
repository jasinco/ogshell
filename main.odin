// ogbar — a minimal Wayland status bar, CPU-rendered with ThorVG + microui.
//
// - Wayland: odin-wayland + generated wlr-layer-shell, fractional-scale and
//   cursor-shape bindings. Pixels live in double-buffered wl_shm buffers.
// - UI: microui (vendor:microui) runs the immediate-mode widgets in *logical*
//   pixels and handles hover and clicks from wl_pointer.
// - Rendering: microui's command list is turned into a ThorVG scene (shapes,
//   text, clip scenes) under a root scene scaled to the output, and ThorVG's
//   software canvas rasterises it straight into the shm buffer (ARGB8888
//   premultiplied == wl_shm ARGB8888), so it is crisp at fractional scales.
package ogbar

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import mu "vendor:microui"

import tvg "bindings/thorvg"
import wl "deps/odin-wayland"
import wp "deps/odin-wayland/wp"
import wlr "protocols/wlr"
import wpcs "protocols/wpcs"
import wpfs "protocols/wpfs"

BAR_HEIGHT :: 28 // logical px
FONT_SIZE  :: 13 // logical px
FONT_PATH  :: "/usr/share/fonts/noto/NotoSans-Medium.ttf"
PAD        :: 8
RADIUS     :: 6 // button corner radius

BG     :: mu.Color{0x1e, 0x1e, 0x2e, 0xe6}
FG     :: mu.Color{0xcd, 0xd6, 0xf4, 0xff}
DIM    :: mu.Color{0x93, 0x99, 0xb2, 0xff}
ACCENT :: mu.Color{0x89, 0xb4, 0xfa, 0xff}
WARN   :: mu.Color{0xf3, 0x8b, 0xa8, 0xff}

BTN_LEFT   :: 0x110 // linux/input-event-codes.h
BTN_RIGHT  :: 0x111
BTN_MIDDLE :: 0x112

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

Buffer :: struct {
	wl_buf: ^wl.buffer,
	pixels: []u32, // ARGB8888 premultiplied, mmapped memfd
	w, h:   i32,
	busy:   bool,  // compositor still reading it
}

Pointer_Event :: struct {
	kind:   enum { Move, Down, Up },
	x, y:   i32,
	button: mu.Mouse,
}

State :: struct {
	display:       ^wl.display,
	compositor:    ^wl.compositor,
	shm:           ^wl.shm,
	seat:          ^wl.seat,
	layer_shell:   ^wlr.layer_shell_v1,
	viewporter:    ^wp.viewporter,
	frac_mgr:      ^wpfs.fractional_scale_manager_v1,
	cursor_mgr:    ^wpcs.cursor_shape_manager_v1,

	surface:       ^wl.surface,
	layer_surface: ^wlr.layer_surface_v1,
	viewport:      ^wp.viewport,
	frac:          ^wpfs.fractional_scale_v1,
	pointer:       ^wl.pointer,
	cursor_dev:    ^wpcs.cursor_shape_device_v1,
	enter_serial:  u32,
	cursor_shape:  wpcs.cursor_shape_device_v1_shape,

	width, height: i32, // logical, from configure
	scale120:      u32, // scale * 120, from preferred_scale
	configured:    bool,
	closed:        bool,
	dirty:         bool,
	settle:        bool, // one extra frame after input, so microui hover catches up

	buffers:       [2]Buffer,

	// pointer events collected between wl_pointer.frame events
	mouse_x, mouse_y: i32,
	pending:       [dynamic]Pointer_Event,

	// microui + ThorVG
	ui:            mu.Context,
	canvas:        tvg.Canvas,
	measurer:      tvg.Paint,  // text object used only for measuring, never drawn
	metrics:       tvg.Text_Metrics,

	// app state
	show_date:     bool,
	tz:            ^datetime.TZ_Region,
}

st: State
g_ctx: runtime.Context

// ---------------------------------------------------------------------------
// Wayland listeners
// ---------------------------------------------------------------------------

registry_global :: proc "c" (data: rawptr, reg: ^wl.registry, name: u32, iface: cstring, version: u32) {
	switch iface {
	case wl.compositor_interface.name:
		st.compositor = cast(^wl.compositor)wl.registry_bind(reg, name, &wl.compositor_interface, min(version, 4))
	case wl.shm_interface.name:
		st.shm = cast(^wl.shm)wl.registry_bind(reg, name, &wl.shm_interface, 1)
	case wl.seat_interface.name:
		if st.seat == nil {
			// v5 is enough; every pointer event up to v5 has a handler below.
			st.seat = cast(^wl.seat)wl.registry_bind(reg, name, &wl.seat_interface, min(version, 5))
		}
	case wlr.layer_shell_v1_interface.name:
		st.layer_shell = cast(^wlr.layer_shell_v1)wl.registry_bind(reg, name, &wlr.layer_shell_v1_interface, min(version, 4))
	case wp.viewporter_interface.name:
		st.viewporter = cast(^wp.viewporter)wl.registry_bind(reg, name, &wp.viewporter_interface, 1)
	case wpfs.fractional_scale_manager_v1_interface.name:
		st.frac_mgr = cast(^wpfs.fractional_scale_manager_v1)wl.registry_bind(reg, name, &wpfs.fractional_scale_manager_v1_interface, 1)
	case wpcs.cursor_shape_manager_v1_interface.name:
		st.cursor_mgr = cast(^wpcs.cursor_shape_manager_v1)wl.registry_bind(reg, name, &wpcs.cursor_shape_manager_v1_interface, 1)
	}
}
registry_global_remove :: proc "c" (data: rawptr, reg: ^wl.registry, name: u32) {}
registry_listener := wl.registry_listener {
	global        = registry_global,
	global_remove = registry_global_remove,
}

layer_configure :: proc "c" (data: rawptr, ls: ^wlr.layer_surface_v1, serial, w, h: u32) {
	wlr.layer_surface_v1_ack_configure(ls, serial)
	if i32(w) != st.width || i32(h) != st.height {
		st.width, st.height = i32(w), i32(h)
		st.dirty = true
	}
	if !st.configured do st.dirty = true
	st.configured = true
}
layer_closed :: proc "c" (data: rawptr, ls: ^wlr.layer_surface_v1) {
	st.closed = true
}
layer_listener := wlr.layer_surface_v1_listener {
	configure = layer_configure,
	closed    = layer_closed,
}

preferred_scale :: proc "c" (data: rawptr, f: ^wpfs.fractional_scale_v1, scale: u32) {
	if scale != st.scale120 {
		st.scale120 = scale
		st.dirty = true
	}
}
frac_listener := wpfs.fractional_scale_v1_listener {
	preferred_scale = preferred_scale,
}

buffer_release :: proc "c" (data: rawptr, b: ^wl.buffer) {
	(cast(^Buffer)data).busy = false
}
buffer_listener := wl.buffer_listener {
	release = buffer_release,
}

// --- seat / pointer ---

seat_capabilities :: proc "c" (data: rawptr, seat: ^wl.seat, caps: wl.seat_capability) {
	has_pointer := i32(caps) & i32(wl.seat_capability.pointer) != 0
	if has_pointer && st.pointer == nil {
		st.pointer = wl.seat_get_pointer(seat)
		wl.pointer_add_listener(st.pointer, &pointer_listener, nil)
		if st.cursor_mgr != nil {
			st.cursor_dev = wpcs.cursor_shape_manager_v1_get_pointer(st.cursor_mgr, st.pointer)
		}
	} else if !has_pointer && st.pointer != nil {
		if st.cursor_dev != nil do wpcs.cursor_shape_device_v1_destroy(st.cursor_dev)
		wl.pointer_release(st.pointer)
		st.pointer, st.cursor_dev = nil, nil
	}
}
seat_name :: proc "c" (data: rawptr, seat: ^wl.seat, name: cstring) {}
seat_listener := wl.seat_listener {
	capabilities = seat_capabilities,
	name         = seat_name,
}

fixed_to_i32 :: proc "contextless" (f: wl.fixed_t) -> i32 {return i32(f) / 256}

push_pointer :: proc "contextless" (ev: Pointer_Event) {
	context = g_ctx
	append(&st.pending, ev)
}

set_cursor :: proc "contextless" (shape: wpcs.cursor_shape_device_v1_shape) {
	if st.cursor_dev == nil || st.enter_serial == 0 do return
	wpcs.cursor_shape_device_v1_set_shape(st.cursor_dev, st.enter_serial, shape)
	st.cursor_shape = shape
}

pointer_enter :: proc "c" (data: rawptr, p: ^wl.pointer, serial: u32, s: ^wl.surface, x, y: wl.fixed_t) {
	st.enter_serial = serial
	set_cursor(.default)
	st.mouse_x, st.mouse_y = fixed_to_i32(x), fixed_to_i32(y)
	push_pointer({kind = .Move, x = st.mouse_x, y = st.mouse_y})
}
pointer_leave :: proc "c" (data: rawptr, p: ^wl.pointer, serial: u32, s: ^wl.surface) {
	st.enter_serial = 0
	// park the mouse off-surface so nothing stays hovered
	st.mouse_x, st.mouse_y = -1, -1
	push_pointer({kind = .Move, x = -1, y = -1})
}
pointer_motion :: proc "c" (data: rawptr, p: ^wl.pointer, time: u32, x, y: wl.fixed_t) {
	st.mouse_x, st.mouse_y = fixed_to_i32(x), fixed_to_i32(y)
	push_pointer({kind = .Move, x = st.mouse_x, y = st.mouse_y})
}
pointer_button :: proc "c" (data: rawptr, p: ^wl.pointer, serial, time, button: u32, state: wl.pointer_button_state) {
	btn: mu.Mouse
	switch button {
	case BTN_LEFT:   btn = .LEFT
	case BTN_RIGHT:  btn = .RIGHT
	case BTN_MIDDLE: btn = .MIDDLE
	case:            return
	}
	kind: type_of(Pointer_Event{}.kind) = .Down if state == .pressed else .Up
	push_pointer({kind = kind, x = st.mouse_x, y = st.mouse_y, button = btn})
}
pointer_frame :: proc "c" (data: rawptr, p: ^wl.pointer) {
	if len(st.pending) > 0 do st.dirty = true
}
pointer_axis :: proc "c" (data: rawptr, p: ^wl.pointer, time: u32, axis: wl.pointer_axis, value: wl.fixed_t) {}
pointer_axis_source :: proc "c" (data: rawptr, p: ^wl.pointer, src: wl.pointer_axis_source) {}
pointer_axis_stop :: proc "c" (data: rawptr, p: ^wl.pointer, time: u32, axis: wl.pointer_axis) {}
pointer_axis_discrete :: proc "c" (data: rawptr, p: ^wl.pointer, axis: wl.pointer_axis, discrete: i32) {}
pointer_axis_value120 :: proc "c" (data: rawptr, p: ^wl.pointer, axis: wl.pointer_axis, v: i32) {}
pointer_axis_relative_direction :: proc "c" (data: rawptr, p: ^wl.pointer, axis: wl.pointer_axis, d: wl.pointer_axis_relative_direction) {}
pointer_warp :: proc "c" (data: rawptr, p: ^wl.pointer, x, y: wl.fixed_t) {}
pointer_listener := wl.pointer_listener {
	enter                   = pointer_enter,
	leave                   = pointer_leave,
	motion                  = pointer_motion,
	button                  = pointer_button,
	axis                    = pointer_axis,
	frame                   = pointer_frame,
	axis_source             = pointer_axis_source,
	axis_stop               = pointer_axis_stop,
	axis_discrete           = pointer_axis_discrete,
	axis_value120           = pointer_axis_value120,
	axis_relative_direction = pointer_axis_relative_direction,
	warp                    = pointer_warp,
}

// ---------------------------------------------------------------------------
// Shared-memory buffers
// ---------------------------------------------------------------------------

buffer_destroy :: proc(b: ^Buffer) {
	if b.wl_buf != nil do wl.buffer_destroy(b.wl_buf)
	if b.pixels != nil do linux.munmap(raw_data(b.pixels), uint(len(b.pixels) * 4))
	b^ = {}
}

buffer_create :: proc(b: ^Buffer, w, h: i32) -> bool {
	stride := w * 4
	size := int(stride * h)

	fd, err := linux.memfd_create("ogbar-shm", {.CLOEXEC, .ALLOW_SEALING})
	if err != nil do return false
	defer linux.close(fd) // the pool keeps its own reference
	if linux.ftruncate(fd, i64(size)) != nil do return false

	ptr, merr := linux.mmap(0, uint(size), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if merr != nil do return false

	pool := wl.shm_create_pool(st.shm, i32(fd), i32(size))
	b.wl_buf = wl.shm_pool_create_buffer(pool, 0, w, h, stride, .argb8888)
	wl.shm_pool_destroy(pool)
	wl.buffer_add_listener(b.wl_buf, &buffer_listener, b)

	b.pixels = (cast([^]u32)ptr)[:w * h]
	b.w, b.h = w, h
	return true
}

// Returns a free buffer of the requested size, or nil if both are in use.
get_buffer :: proc(w, h: i32) -> ^Buffer {
	for &b in st.buffers {
		if b.busy do continue
		if b.wl_buf == nil || b.w != w || b.h != h {
			buffer_destroy(&b)
			if !buffer_create(&b, w, h) do return nil
		}
		return &b
	}
	return nil
}

// ---------------------------------------------------------------------------
// Fonts (ThorVG) — also microui's text_width / text_height callbacks
// ---------------------------------------------------------------------------

// ThorVG registers a loaded font under its file name without the extension.
FONT_NAME :: "NotoSans-Medium"

new_text :: proc(s: cstring) -> tvg.Paint {
	t := tvg.text_new()
	tvg.text_set_font(t, FONT_NAME)
	tvg.text_set_size(t, tvg.px_to_pt(FONT_SIZE)) // sizes are in points
	tvg.text_set_text(t, s)
	return t
}

font_load :: proc() -> bool {
	if r := tvg.font_load(FONT_PATH); r != .SUCCESS {
		fmt.eprintfln("cannot load font %s (thorvg %v)", FONT_PATH, r)
		return false
	}
	st.measurer = new_text("")
	if r := tvg.text_get_text_metrics(st.measurer, &st.metrics); r != .SUCCESS {
		fmt.eprintfln("font %q not usable (thorvg %v)", FONT_NAME, r)
		return false
	}
	return true
}

// Sum of glyph advances (logical px). ThorVG has no kerning/shaping API to
// query, and this matches how it lays the text out.
measure :: proc(s: string) -> f32 {
	if len(s) == 0 do return 0
	cs := strings.clone_to_cstring(s, context.temp_allocator)
	w: f32
	ch := cs
	for (cast([^]u8)ch)[0] != 0 {
		gm: tvg.Glyph_Metrics
		next: cstring
		if tvg.text_get_glyph_metrics(st.measurer, ch, &gm, &next) != .SUCCESS || next == nil do break
		w += gm.advance
		ch = next
	}
	return w
}

mu_text_width :: proc(font: mu.Font, s: string) -> i32 {
	return i32(math.ceil(measure(s)))
}

mu_text_height :: proc(font: mu.Font) -> i32 {
	return i32(math.ceil(st.metrics.ascent - st.metrics.descent)) // descent is negative
}

// ---------------------------------------------------------------------------
// Status modules
// ---------------------------------------------------------------------------

read_file :: proc(path: string, allocator := context.temp_allocator) -> string {
	data, err := os.read_entire_file(path, allocator)
	if err != nil do return ""
	return strings.trim_space(string(data))
}

clock_text :: proc() -> string {
	now := time.now()
	if st.tz != nil {
		dt, _ := time.time_to_datetime(now)
		l, _ := timezone.datetime_to_tz(dt, st.tz)
		if st.show_date {
			return fmt.tprintf("%04d-%02d-%02d  %02d:%02d:%02d", l.year, l.month, l.day, l.hour, l.minute, l.second)
		}
		return fmt.tprintf("%02d:%02d:%02d", l.hour, l.minute, l.second)
	}
	h, m, s := time.clock_from_time(now)
	return fmt.tprintf("%02d:%02d:%02d UTC", h, m, s)
}

load_text :: proc() -> string {
	fields := strings.fields(read_file("/proc/loadavg"), context.temp_allocator)
	if len(fields) < 1 do return ""
	return fmt.tprintf("load %s", fields[0])
}

mem_text :: proc() -> (string, f64) {
	total, avail: f64
	meminfo := read_file("/proc/meminfo")
	for line in strings.split_lines_iterator(&meminfo) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 2 do continue
		v, _ := strconv.parse_f64(f[1])
		switch f[0] {
		case "MemTotal:":     total = v
		case "MemAvailable:": avail = v
		}
	}
	if total == 0 do return "", 0
	used := (total - avail) / total
	return fmt.tprintf("mem %.0f%%", used * 100), used
}

battery_text :: proc() -> (string, int) {
	cap := read_file("/sys/class/power_supply/BAT0/capacity")
	if cap == "" do return "", 100
	pct, _ := strconv.parse_int(cap)
	status := read_file("/sys/class/power_supply/BAT0/status")
	icon := "+" if status == "Charging" else ""
	return fmt.tprintf("bat %s%d%%", icon, pct), pct
}

// ---------------------------------------------------------------------------
// UI (microui, logical pixels)
// ---------------------------------------------------------------------------

ui_init :: proc() {
	mu.init(&st.ui)
	st.ui.text_width = mu_text_width
	st.ui.text_height = mu_text_height
	s := &st.ui._style
	s.padding = PAD
	s.spacing = 4
	s.colors[.TEXT]         = FG
	s.colors[.BORDER]       = {} // no borders
	s.colors[.WINDOW_BG]    = {}
	s.colors[.BUTTON]       = {0, 0, 0, 0}
	s.colors[.BUTTON_HOVER] = {0x45, 0x47, 0x5a, 0xff}
	s.colors[.BUTTON_FOCUS] = {0x58, 0x5b, 0x70, 0xff}
}

// Label with its own colour at an absolute rect.
label_at :: proc(ctx: ^mu.Context, r: mu.Rect, text: string, col: mu.Color, opt: mu.Options = {}) {
	old := ctx.style.colors[.TEXT]
	ctx.style.colors[.TEXT] = col
	mu.layout_set_next(ctx, r, false)
	mu.draw_control_text(ctx, text, mu.layout_next(ctx), .TEXT, opt)
	ctx.style.colors[.TEXT] = old
}

// Button with its own text colour at an absolute rect.
button_at :: proc(ctx: ^mu.Context, r: mu.Rect, text: string, col: mu.Color) -> bool {
	old := ctx.style.colors[.TEXT]
	ctx.style.colors[.TEXT] = col
	mu.layout_set_next(ctx, r, false)
	res := mu.button(ctx, text)
	ctx.style.colors[.TEXT] = old
	return .SUBMIT in res
}

ui_frame :: proc() {
	ctx := &st.ui
	for ev in st.pending {
		switch ev.kind {
		case .Move: mu.input_mouse_move(ctx, ev.x, ev.y)
		case .Down: mu.input_mouse_down(ctx, ev.x, ev.y, ev.button)
		case .Up:   mu.input_mouse_up(ctx, ev.x, ev.y, ev.button)
		}
	}
	clear(&st.pending)

	w, h := st.width, st.height
	item_h := h - 6
	y := (h - item_h) / 2

	mu.begin(ctx)
	if mu.begin_window(ctx, "bar", {0, 0, w, h}, {.NO_TITLE, .NO_RESIZE, .NO_SCROLL, .NO_CLOSE, .NO_FRAME}) {
		// left
		name := "ogbar"
		bw := mu_text_width(nil, name) + PAD * 2
		label_at(ctx, {PAD / 2, y, bw, item_h}, name, ACCENT)

		// centre: clickable clock (toggles the date)
		clock := clock_text()
		cw := mu_text_width(nil, clock) + PAD * 2
		if button_at(ctx, {(w - cw) / 2, y, cw, item_h}, clock, FG) {
			st.show_date = !st.show_date
			st.dirty = true
		}

		// right, laid out right-to-left
		x := w - PAD / 2
		right :: proc(ctx: ^mu.Context, x: ^i32, y, h: i32, text: string, col: mu.Color) {
			if text == "" do return
			tw := mu_text_width(nil, text) + PAD * 2
			x^ -= tw
			label_at(ctx, {x^, y, tw, h}, text, col)
		}
		bat, pct := battery_text()
		right(ctx, &x, y, item_h, bat, WARN if pct < 20 else FG)
		mem, used := mem_text()
		right(ctx, &x, y, item_h, mem, WARN if used > 0.9 else FG)
		right(ctx, &x, y, item_h, load_text(), DIM)

		mu.end_window(ctx)
	}
	mu.end(ctx)

	// pointer shape: hand over anything clickable
	want: wpcs.cursor_shape_device_v1_shape = .pointer if ctx.hover_id != 0 else .default
	if want != st.cursor_shape do set_cursor(want)
}

// ---------------------------------------------------------------------------
// Render microui commands with ThorVG
// ---------------------------------------------------------------------------

rect_shape :: proc(x, y, w, h, r: f32, col: mu.Color) -> tvg.Paint {
	sh := tvg.shape_new()
	tvg.shape_append_rect(sh, x, y, w, h, r, r, true)
	tvg.shape_set_fill_color(sh, col.r, col.g, col.b, col.a)
	return sh
}

render :: proc(b: ^Buffer, scale: f32) {
	c := st.canvas
	tvg.canvas_remove(c, nil) // drop last frame's paints
	tvg.swcanvas_set_target(c, raw_data(b.pixels), u32(b.w), u32(b.w), u32(b.h), .ARGB8888)

	// Everything goes into a root scene in logical pixels, scaled to the buffer.
	root := tvg.scene_new()
	tvg.paint_scale(root, scale)
	tvg.canvas_add(c, root)

	w, h := f32(st.width), f32(st.height)
	tvg.scene_add(root, rect_shape(0, 0, w, h, 0, BG))
	tvg.scene_add(root, rect_shape(0, h - 2, w, 2, 0, ACCENT))

	// microui Clip commands start a new clipped sub-scene.
	group := root
	pcm: ^mu.Command
	for variant in mu.next_command_iterator(&st.ui, &pcm) {
		switch cmd in variant {
		case ^mu.Command_Clip:
			r := cmd.rect
			group = tvg.scene_new()
			tvg.paint_set_clip(group, rect_shape(f32(r.x), f32(r.y), f32(r.w), f32(r.h), 0, {0, 0, 0, 255}))
			tvg.scene_add(root, group)
		case ^mu.Command_Rect:
			// With NO_FRAME and no borders, the only rects are button frames.
			if cmd.color.a == 0 do continue
			r := cmd.rect
			tvg.scene_add(group, rect_shape(f32(r.x), f32(r.y), f32(r.w), f32(r.h), RADIUS, cmd.color))
		case ^mu.Command_Text:
			// ThorVG's text origin is the top of the line box, like microui's pos.
			t := new_text(strings.clone_to_cstring(cmd.str, context.temp_allocator))
			tvg.text_set_color(t, cmd.color.r, cmd.color.g, cmd.color.b)
			if cmd.color.a != 255 do tvg.paint_set_opacity(t, cmd.color.a)
			tvg.paint_translate(t, f32(cmd.pos.x), f32(cmd.pos.y))
			tvg.scene_add(group, t)
		case ^mu.Command_Icon, ^mu.Command_Jump:
		}
	}

	tvg.canvas_update(c)
	tvg.canvas_draw(c, true) // clear = buffers are reused
	tvg.canvas_sync(c)
}

// Draws and commits one frame. Returns false if no buffer was free
// (we stay dirty and retry when the compositor releases one).
draw :: proc() -> bool {
	scale := f32(st.scale120) / 120
	pw := i32(math.round(f32(st.width) * scale))
	ph := i32(math.round(f32(st.height) * scale))
	if pw <= 0 || ph <= 0 do return true

	b := get_buffer(pw, ph)
	if b == nil do return false

	had_input := len(st.pending) > 0
	ui_frame()
	render(b, scale)

	if st.viewport != nil do wp.viewport_set_destination(st.viewport, st.width, st.height)
	wl.surface_attach(st.surface, b.wl_buf, 0, 0)
	wl.surface_damage_buffer(st.surface, 0, 0, pw, ph)
	wl.surface_commit(st.surface)
	b.busy = true

	// microui resolves hover from the previous frame; draw once more after input.
	if had_input do st.settle = true
	return true
}

// ---------------------------------------------------------------------------
// Setup + loop
// ---------------------------------------------------------------------------

init :: proc() -> bool {
	st.display = wl.display_connect(nil)
	if st.display == nil {
		fmt.eprintln("cannot connect to Wayland display")
		return false
	}

	registry := wl.display_get_registry(st.display)
	wl.registry_add_listener(registry, &registry_listener, nil)
	wl.display_roundtrip(st.display)
	wl.registry_destroy(registry)
	if st.compositor == nil || st.shm == nil || st.layer_shell == nil {
		fmt.eprintln("missing wl_compositor, wl_shm or zwlr_layer_shell_v1")
		return false
	}
	if st.seat != nil do wl.seat_add_listener(st.seat, &seat_listener, nil)

	// 0 threads: render synchronously on this thread
	if tvg.engine_init(0) != .SUCCESS {
		fmt.eprintln("thorvg engine_init failed")
		return false
	}
	st.canvas = tvg.swcanvas_create(.DEFAULT)
	if !font_load() do return false
	ui_init()
	st.tz, _ = timezone.region_load("local")

	st.surface = wl.compositor_create_surface(st.compositor)

	st.scale120 = 120
	if st.viewporter != nil && st.frac_mgr != nil {
		st.viewport = wp.viewporter_get_viewport(st.viewporter, st.surface)
		st.frac = wpfs.fractional_scale_manager_v1_get_fractional_scale(st.frac_mgr, st.surface)
		wpfs.fractional_scale_v1_add_listener(st.frac, &frac_listener, nil)
	}

	st.layer_surface = wlr.layer_shell_v1_get_layer_surface(st.layer_shell, st.surface, nil, .top, "ogbar")
	anchor := i32(wlr.layer_surface_v1_anchor.top) | i32(wlr.layer_surface_v1_anchor.left) | i32(wlr.layer_surface_v1_anchor.right)
	wlr.layer_surface_v1_set_anchor(st.layer_surface, wlr.layer_surface_v1_anchor(anchor))
	wlr.layer_surface_v1_set_size(st.layer_surface, 0, BAR_HEIGHT)
	wlr.layer_surface_v1_set_exclusive_zone(st.layer_surface, BAR_HEIGHT)
	wlr.layer_surface_v1_set_keyboard_interactivity(st.layer_surface, .none)
	wlr.layer_surface_v1_add_listener(st.layer_surface, &layer_listener, nil)

	wl.surface_commit(st.surface)
	for !st.configured && !st.closed {
		if wl.display_roundtrip(st.display) < 0 do return false
	}
	return !st.closed
}

// A timerfd that fires on every wall-clock second boundary.
make_second_timer :: proc() -> linux.Fd {
	fd, err := linux.timerfd_create(.REALTIME, {.CLOEXEC, .NONBLOCK})
	if err != nil do return -1
	ns := uint(time.to_unix_nanoseconds(time.now()) % 1e9)
	spec := linux.ITimer_Spec {
		interval = {time_sec = 1},
		value    = {time_nsec = 1e9 - ns},
	}
	linux.timerfd_settime(fd, {}, &spec, nil)
	return fd
}

main :: proc() {
	g_ctx = context
	if !init() do os.exit(1)

	timer := make_second_timer()
	wl_fd := linux.Fd(wl.display_get_fd(st.display))

	for !st.closed {
		if st.settle && !st.dirty {
			st.settle = false
			st.dirty = true
		}
		if st.dirty && st.configured {
			st.dirty = false
			if !draw() do st.dirty = true
		}
		free_all(context.temp_allocator)

		// Standard libwayland read loop, multiplexed with the timer.
		for wl.display_prepare_read(st.display) != 0 {
			wl.display_dispatch_pending(st.display)
		}
		wl.display_flush(st.display)

		fds := [2]linux.Poll_Fd{
			{fd = wl_fd, events = {.IN}},
			{fd = timer, events = {.IN}},
		}
		// Don't block if a frame is pending and a buffer is free to draw it.
		// If both buffers are busy, block: wl_buffer.release wakes us.
		free_buf := !st.buffers[0].busy || !st.buffers[1].busy
		timeout: i32 = 0 if (st.settle || st.dirty) && free_buf else -1
		_, perr := linux.poll(fds[:], timeout)
		if perr != nil && perr != .EINTR {
			wl.display_cancel_read(st.display)
			break
		}

		if .IN in fds[0].revents {
			if wl.display_read_events(st.display) < 0 do break
		} else {
			wl.display_cancel_read(st.display)
		}
		if wl.display_dispatch_pending(st.display) < 0 do break

		if .IN in fds[1].revents {
			expirations: [8]u8
			linux.read(timer, expirations[:])
			st.dirty = true
		}
	}

	tvg.paint_rel(st.measurer)
	tvg.canvas_destroy(st.canvas)
	tvg.engine_term()
	wlr.layer_surface_v1_destroy(st.layer_surface)
	wl.surface_destroy(st.surface)
	wl.display_disconnect(st.display)
}
