// ogbar — a minimal Wayland status bar, CPU-rendered.
//
// No SDL, EGL or GPU: we draw into a shared-memory buffer (wl_shm) and hand it to the
// compositor. Text is rasterised with stb_truetype; everything else is
// plain pixel loops. Fractional scaling uses wp_fractional_scale_v1 +
// wp_viewporter, so text is sharp at 1.5x and so on.
package ogbar

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import stbtt "vendor:stb/truetype"

import wl "deps/odin-wayland"
import wp "deps/odin-wayland/wp"
import wlr "protocols/wlr"
import wpfs "protocols/wpfs"

BAR_HEIGHT :: 28 // logical px
FONT_PX    :: 16 // logical px, before scaling
FONT_PATH  :: "/usr/share/fonts/noto/NotoSansMono-Bold.ttf"
PAD        :: 10

Color :: [4]u8 // r, g, b, a (straight alpha)
BG     :: Color{0x1e, 0x1e, 0x2e, 0xe6}
FG     :: Color{0xcd, 0xd6, 0xf4, 0xff}
ACCENT :: Color{0x89, 0xb4, 0xfa, 0xff}
WARN   :: Color{0xf3, 0x8b, 0xa8, 0xff}

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

Buffer :: struct {
	wl_buf:  ^wl.buffer,
	pixels:  []u32, // ARGB8888, premultiplied, mmapped memfd
	w, h:    i32,
	busy:    bool, // compositor still reading it
}

Glyph :: struct {
	bitmap:     []u8,
	w, h:       i32,
	xoff, yoff: i32,
	advance:    f32,
}

State :: struct {
	display:       ^wl.display,
	compositor:    ^wl.compositor,
	shm:           ^wl.shm,
	layer_shell:   ^wlr.layer_shell_v1,
	viewporter:    ^wp.viewporter,
	frac_mgr:      ^wpfs.fractional_scale_manager_v1,

	surface:       ^wl.surface,
	layer_surface: ^wlr.layer_surface_v1,
	viewport:      ^wp.viewport,
	frac:          ^wpfs.fractional_scale_v1,

	width, height: i32, // logical, from configure
	scale120:      u32, // scale * 120, from preferred_scale
	configured:    bool,
	closed:        bool,
	dirty:         bool,

	buffers:       [2]Buffer,

	font:          stbtt.fontinfo,
	font_data:     []u8,
	font_scale:    f32, // stb scale factor for the current pixel size
	ascent:        f32, // in pixels
	descent:       f32,
	glyph_px:      f32, // pixel size the cache was built for
	glyphs:        map[rune]Glyph,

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
	case wlr.layer_shell_v1_interface.name:
		st.layer_shell = cast(^wlr.layer_shell_v1)wl.registry_bind(reg, name, &wlr.layer_shell_v1_interface, min(version, 4))
	case wp.viewporter_interface.name:
		st.viewporter = cast(^wp.viewporter)wl.registry_bind(reg, name, &wp.viewporter_interface, 1)
	case wpfs.fractional_scale_manager_v1_interface.name:
		st.frac_mgr = cast(^wpfs.fractional_scale_manager_v1)wl.registry_bind(reg, name, &wpfs.fractional_scale_manager_v1_interface, 1)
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
// Pixels
// ---------------------------------------------------------------------------

Canvas :: struct {
	px:   []u32,
	w, h: i32,
}

premul :: proc(col: Color) -> u32 {
	a := u32(col.a)
	r := u32(col.r) * a / 255
	g := u32(col.g) * a / 255
	b := u32(col.b) * a / 255
	return a << 24 | r << 16 | g << 8 | b
}

fill_rect :: proc(cv: Canvas, x, y, w, h: i32, col: Color) {
	p := premul(col)
	x0, y0 := max(x, 0), max(y, 0)
	x1, y1 := min(x + w, cv.w), min(y + h, cv.h)
	for yy in y0 ..< y1 {
		row := cv.px[yy * cv.w:]
		for xx in x0 ..< x1 do row[xx] = p
	}
}

// Blend `col` onto dst with coverage `cov` (0..255), premultiplied "over".
blend :: #force_inline proc(dst: u32, col: Color, cov: u32) -> u32 {
	sa := u32(col.a) * cov / 255
	inv := 255 - sa
	ch :: #force_inline proc(d, s, sa, inv: u32) -> u32 {return (s * sa + d * inv) / 255}
	a := sa + ((dst >> 24) & 0xff) * inv / 255
	r := ch((dst >> 16) & 0xff, u32(col.r), sa, inv)
	g := ch((dst >> 8) & 0xff, u32(col.g), sa, inv)
	b := ch(dst & 0xff, u32(col.b), sa, inv)
	return a << 24 | r << 16 | g << 8 | b
}

// ---------------------------------------------------------------------------
// Text (stb_truetype + glyph cache)
// ---------------------------------------------------------------------------

font_load :: proc() -> bool {
	data, err := os.read_entire_file(FONT_PATH, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read font:", FONT_PATH)
		return false
	}
	st.font_data = data
	if !stbtt.InitFont(&st.font, raw_data(data), 0) {
		fmt.eprintln("stbtt_InitFont failed")
		return false
	}
	return true
}

// (Re)build metrics for a pixel size; drops the glyph cache if it changed.
font_set_px :: proc(px: f32) {
	if px == st.glyph_px do return
	for _, g in st.glyphs do delete(g.bitmap)
	clear(&st.glyphs)
	st.glyph_px = px
	st.font_scale = stbtt.ScaleForPixelHeight(&st.font, px)
	asc, desc, gap: c.int
	stbtt.GetFontVMetrics(&st.font, &asc, &desc, &gap)
	st.ascent = f32(asc) * st.font_scale
	st.descent = f32(desc) * st.font_scale
}

glyph_get :: proc(r: rune) -> ^Glyph {
	if g, ok := &st.glyphs[r]; ok do return g
	g: Glyph
	adv, lsb: c.int
	stbtt.GetCodepointHMetrics(&st.font, r, &adv, &lsb)
	g.advance = f32(adv) * st.font_scale
	x0, y0, x1, y1: c.int
	stbtt.GetCodepointBitmapBox(&st.font, r, st.font_scale, st.font_scale, &x0, &y0, &x1, &y1)
	g.w, g.h, g.xoff, g.yoff = x1 - x0, y1 - y0, x0, y0
	if g.w > 0 && g.h > 0 {
		g.bitmap = make([]u8, g.w * g.h)
		stbtt.MakeCodepointBitmap(&st.font, raw_data(g.bitmap), g.w, g.h, g.w, st.font_scale, st.font_scale, r)
	}
	st.glyphs[r] = g
	return &st.glyphs[r]
}

text_width :: proc(s: string) -> f32 {
	w: f32
	prev: rune = -1
	for r in s {
		if prev >= 0 do w += f32(stbtt.GetCodepointKernAdvance(&st.font, prev, r)) * st.font_scale
		w += glyph_get(r).advance
		prev = r
	}
	return w
}

draw_text :: proc(cv: Canvas, s: string, x: f32, col: Color) {
	// vertically centre the ascent..descent box
	baseline := i32(math.round((f32(cv.h) - (st.ascent - st.descent)) / 2 + st.ascent))
	pen := x
	prev: rune = -1
	for r in s {
		if prev >= 0 do pen += f32(stbtt.GetCodepointKernAdvance(&st.font, prev, r)) * st.font_scale
		g := glyph_get(r)
		gx := i32(math.round(pen)) + g.xoff
		gy := baseline + g.yoff
		for row in 0 ..< g.h {
			y := gy + row
			if y < 0 || y >= cv.h do continue
			src := g.bitmap[row * g.w:]
			dst := cv.px[y * cv.w:]
			for col_i in 0 ..< g.w {
				xx := gx + col_i
				if xx < 0 || xx >= cv.w do continue
				cov := u32(src[col_i])
				if cov == 0 do continue
				dst[xx] = blend(dst[xx], col, cov)
			}
		}
		pen += g.advance
		prev = r
	}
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
		local, _ := timezone.datetime_to_tz(dt, st.tz)
		return fmt.tprintf("%04d-%02d-%02d  %02d:%02d:%02d",
			local.year, local.month, local.day, local.hour, local.minute, local.second)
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
// Frame
// ---------------------------------------------------------------------------

// Draws and commits one frame. Returns false if no buffer was free
// (we stay dirty and retry when the compositor releases one).
draw :: proc() -> bool {
	scale := f32(st.scale120) / 120
	pw := i32(math.round(f32(st.width) * scale))
	ph := i32(math.round(f32(st.height) * scale))
	if pw <= 0 || ph <= 0 do return true

	b := get_buffer(pw, ph)
	if b == nil do return false
	cv := Canvas{b.pixels, pw, ph}

	font_set_px(math.round(FONT_PX * scale))
	pad := PAD * scale

	fill_rect(cv, 0, 0, pw, ph, BG)
	line := i32(math.round(2 * scale))
	fill_rect(cv, 0, ph - line, pw, line, ACCENT)

	draw_text(cv, "ogbar", pad, ACCENT)

	clock := clock_text()
	draw_text(cv, clock, (f32(pw) - text_width(clock)) / 2, FG)

	x := f32(pw) - pad
	right_item :: proc(cv: Canvas, x: ^f32, s: string, col: Color, pad: f32) {
		if s == "" do return
		x^ -= text_width(s)
		draw_text(cv, s, x^, col)
		x^ -= pad * 2
	}
	bat, pct := battery_text()
	right_item(cv, &x, bat, WARN if pct < 20 else FG, pad)
	mem, used := mem_text()
	right_item(cv, &x, mem, WARN if used > 0.9 else FG, pad)
	right_item(cv, &x, load_text(), FG, pad)

	// The buffer has pw x ph pixels; the viewport maps it onto the logical size.
	if st.viewport != nil {
		wp.viewport_set_destination(st.viewport, st.width, st.height)
	}
	wl.surface_attach(st.surface, b.wl_buf, 0, 0)
	wl.surface_damage_buffer(st.surface, 0, 0, pw, ph)
	wl.surface_commit(st.surface)
	b.busy = true
	return true
}

// ---------------------------------------------------------------------------
// Setup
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

	if !font_load() do return false
	st.tz, _ = timezone.region_load("local")

	st.surface = wl.compositor_create_surface(st.compositor)

	// Fractional scaling needs both protocols; without them we stay at 1x.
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

	// Initial empty commit -> configure (and usually preferred_scale).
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
	now := time.now()
	ns := uint(time.to_unix_nanoseconds(now) % 1e9)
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
		if st.dirty && st.configured {
			if draw() do st.dirty = false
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
		_, perr := linux.poll(fds[:], -1)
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

	wlr.layer_surface_v1_destroy(st.layer_surface)
	wl.surface_destroy(st.surface)
	wl.display_disconnect(st.display)
}
