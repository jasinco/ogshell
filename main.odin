// ogbar — a minimal Wayland status bar.
//
// SDL3 owns the Wayland connection, the wl_surface and the renderer.
// odin-wayland (+ generated wlr-layer-shell bindings) gives that surface the
// zwlr_layer_surface_v1 role, so the compositor treats it as a panel docked
// to the top edge instead of a normal toplevel window.
package ogbar

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

import wl "deps/odin-wayland"
import wlr "protocols/wlr"

BAR_HEIGHT :: 28 // logical px
FONT_SIZE  :: 12 // pt, before HiDPI scaling
FONT_PATH  :: "/usr/share/fonts/noto/NotoSansMono-Bold.ttf"
PAD        :: 10

Color :: [4]u8
BG     :: Color{0x1e, 0x1e, 0x2e, 0xe6} // slightly transparent
FG     :: Color{0xcd, 0xd6, 0xf4, 0xff}
ACCENT :: Color{0x89, 0xb4, 0xfa, 0xff}
WARN   :: Color{0xf3, 0x8b, 0xa8, 0xff}

State :: struct {
	// Wayland side (borrowed from SDL)
	display:       ^wl.display,
	surface:       ^wl.surface,
	layer_shell:   ^wlr.layer_shell_v1,
	layer_surface: ^wlr.layer_surface_v1,
	configured:    bool,
	closed:        bool,
	width, height: i32, // logical size from the compositor

	// SDL side
	window:   ^sdl.Window,
	renderer: ^sdl.Renderer,
	engine:   ^ttf.TextEngine,
	font:     ^ttf.Font,
	text:     ^ttf.Text,
	scale:    f32,
	tz:       ^datetime.TZ_Region,
	dirty:    bool, // needs redraw
}

st: State
g_ctx: runtime.Context

// ---------------------------------------------------------------------------
// Wayland listeners
// ---------------------------------------------------------------------------

registry_global :: proc "c" (data: rawptr, reg: ^wl.registry, name: u32, iface: cstring, version: u32) {
	if iface == wlr.layer_shell_v1_interface.name {
		st.layer_shell = cast(^wlr.layer_shell_v1)wl.registry_bind(reg, name, &wlr.layer_shell_v1_interface, min(version, 4))
	}
}
registry_global_remove :: proc "c" (data: rawptr, reg: ^wl.registry, name: u32) {}
registry_listener := wl.registry_listener {
	global        = registry_global,
	global_remove = registry_global_remove,
}

layer_configure :: proc "c" (data: rawptr, ls: ^wlr.layer_surface_v1, serial, w, h: u32) {
	context = g_ctx
	wlr.layer_surface_v1_ack_configure(ls, serial)
	if i32(w) != st.width || i32(h) != st.height {
		st.width, st.height = i32(w), i32(h)
		// Custom-role windows: SDL learns the size only from us. This also
		// resizes the backing buffers / EGL window.
		sdl.SetWindowSize(st.window, st.width, st.height)
	}
	st.configured = true
	st.dirty = true
}
layer_closed :: proc "c" (data: rawptr, ls: ^wlr.layer_surface_v1) {
	st.closed = true
}
layer_listener := wlr.layer_surface_v1_listener {
	configure = layer_configure,
	closed    = layer_closed,
}

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

init :: proc() -> bool {
	sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "wayland")
	if !sdl.Init({.VIDEO}) {
		fmt.eprintln("SDL_Init:", sdl.GetError())
		return false
	}
	if !ttf.Init() {
		fmt.eprintln("TTF_Init:", sdl.GetError())
		return false
	}

	// 1. Create an SDL window whose wl_surface has *no* role yet.
	// The width is a placeholder; the compositor tells us the real one.
	props := sdl.CreateProperties()
	defer sdl.DestroyProperties(props)
	sdl.SetStringProperty(props, sdl.PROP_WINDOW_CREATE_TITLE_STRING, "ogbar")
	sdl.SetNumberProperty(props, sdl.PROP_WINDOW_CREATE_WIDTH_NUMBER, 800)
	sdl.SetNumberProperty(props, sdl.PROP_WINDOW_CREATE_HEIGHT_NUMBER, BAR_HEIGHT)
	sdl.SetBooleanProperty(props, sdl.PROP_WINDOW_CREATE_TRANSPARENT_BOOLEAN, true)
	sdl.SetBooleanProperty(props, sdl.PROP_WINDOW_CREATE_HIGH_PIXEL_DENSITY_BOOLEAN, true)
	sdl.SetBooleanProperty(props, sdl.PROP_WINDOW_CREATE_WAYLAND_SURFACE_ROLE_CUSTOM_BOOLEAN, true)
	st.window = sdl.CreateWindowWithProperties(props)
	if st.window == nil {
		fmt.eprintln("CreateWindow:", sdl.GetError())
		return false
	}

	// 2. Grab SDL's wl_display and wl_surface.
	st.display = cast(^wl.display)sdl.GetPointerProperty(sdl.GetGlobalProperties(), sdl.PROP_GLOBAL_VIDEO_WAYLAND_WL_DISPLAY_POINTER, nil)
	st.surface = cast(^wl.surface)sdl.GetPointerProperty(sdl.GetWindowProperties(st.window), sdl.PROP_WINDOW_WAYLAND_SURFACE_POINTER, nil)
	if st.display == nil || st.surface == nil {
		fmt.eprintln("not running on Wayland?")
		return false
	}

	// 3. Bind zwlr_layer_shell_v1 on SDL's connection.
	registry := wl.display_get_registry(st.display)
	wl.registry_add_listener(registry, &registry_listener, nil)
	wl.display_roundtrip(st.display)
	wl.registry_destroy(registry)
	if st.layer_shell == nil {
		fmt.eprintln("compositor does not support wlr-layer-shell")
		return false
	}

	// 4. Give the surface the layer-surface role: top edge, full width.
	st.layer_surface = wlr.layer_shell_v1_get_layer_surface(st.layer_shell, st.surface, nil, .top, "ogbar")
	anchor := i32(wlr.layer_surface_v1_anchor.top) | i32(wlr.layer_surface_v1_anchor.left) | i32(wlr.layer_surface_v1_anchor.right)
	wlr.layer_surface_v1_set_anchor(st.layer_surface, wlr.layer_surface_v1_anchor(anchor))
	wlr.layer_surface_v1_set_size(st.layer_surface, 0, BAR_HEIGHT) // 0 = stretch between anchors
	wlr.layer_surface_v1_set_exclusive_zone(st.layer_surface, BAR_HEIGHT) // push other windows down
	wlr.layer_surface_v1_set_keyboard_interactivity(st.layer_surface, .none)
	wlr.layer_surface_v1_add_listener(st.layer_surface, &layer_listener, nil)

	// 5. Initial empty commit -> compositor answers with configure.
	wl.surface_commit(st.surface)
	for !st.configured && !st.closed {
		if wl.display_roundtrip(st.display) < 0 do return false
	}
	sdl.ShowWindow(st.window)

	// 6. Create the renderer only now. The configure handler already called
	// SetWindowSize with the real width, so the first GL buffer is allocated
	// at the right size. If the renderer existed earlier, its first frames
	// would go into a buffer sized for the placeholder width (800 px) and the
	// compositor would stretch that across the whole bar.
	st.renderer = sdl.CreateRenderer(st.window, nil)
	if st.renderer == nil {
		fmt.eprintln("CreateRenderer:", sdl.GetError())
		return false
	}
	sdl.SetRenderVSync(st.renderer, 1)

	// 7. Text rendering, scaled for HiDPI.
	st.scale = sdl.GetWindowDisplayScale(st.window)
	if st.scale <= 0 do st.scale = 1
	st.engine = ttf.CreateRendererTextEngine(st.renderer)
	st.font = ttf.OpenFont(FONT_PATH, FONT_SIZE * st.scale)
	if st.font == nil {
		fmt.eprintln("OpenFont:", sdl.GetError())
		return false
	}
	st.text = ttf.CreateText(st.engine, st.font, nil, 0)
	st.tz, _ = timezone.region_load("local")
	return true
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
// Drawing
// ---------------------------------------------------------------------------

text_width :: proc(s: string) -> f32 {
	w, h: c.int
	ttf.GetStringSize(st.font, raw_data(s), len(s), &w, &h)
	return f32(w)
}

draw_text :: proc(s: string, x: f32, col: Color) {
	ttf.SetTextString(st.text, raw_data(s), len(s))
	ttf.SetTextColor(st.text, col.r, col.g, col.b, col.a)
	w, h: c.int
	ttf.GetTextSize(st.text, &w, &h)
	y := (f32(st.height) * st.scale - f32(h)) / 2
	ttf.DrawRendererText(st.text, x, y)
}

draw :: proc() {
	pw, ph: c.int
	sdl.GetCurrentRenderOutputSize(st.renderer, &pw, &ph)
	s := st.scale
	pad := PAD * s

	sdl.SetRenderDrawBlendMode(st.renderer, {})
	sdl.SetRenderDrawColor(st.renderer, BG.r, BG.g, BG.b, BG.a)
	sdl.RenderClear(st.renderer)

	// accent line along the bottom edge
	sdl.SetRenderDrawColor(st.renderer, ACCENT.r, ACCENT.g, ACCENT.b, ACCENT.a)
	sdl.RenderFillRect(st.renderer, &sdl.FRect{0, f32(ph) - 2 * s, f32(pw), 2 * s})

	// left
	draw_text("ogbar", pad, ACCENT)

	// center
	clock := clock_text()
	draw_text(clock, (f32(pw) - text_width(clock)) / 2, FG)

	// right, laid out right-to-left
	x := f32(pw) - pad
	right_item :: proc(x: ^f32, s: string, col: Color, pad: f32) {
		if s == "" do return
		x^ -= text_width(s)
		draw_text(s, x^, col)
		x^ -= pad * 2
	}
	bat, pct := battery_text()
	right_item(&x, bat, WARN if pct < 20 else FG, pad)
	mem, used := mem_text()
	right_item(&x, mem, WARN if used > 0.9 else FG, pad)
	right_item(&x, load_text(), FG, pad)

	sdl.RenderPresent(st.renderer)
}

// ---------------------------------------------------------------------------

main :: proc() {
	g_ctx = context
	if !init() do os.exit(1)
	defer {
		ttf.DestroyText(st.text)
		ttf.CloseFont(st.font)
		ttf.DestroyRendererTextEngine(st.engine)
		wlr.layer_surface_v1_destroy(st.layer_surface)
		wlr.layer_shell_v1_destroy(st.layer_shell)
		sdl.DestroyRenderer(st.renderer)
		sdl.DestroyWindow(st.window)
		ttf.Quit()
		sdl.Quit()
	}

	last := i64(-1)
	for !st.closed {
		// SDL's event pump also dispatches the Wayland queue, so our
		// layer-surface configure/closed listeners fire from in here.
		ev: sdl.Event
		if sdl.WaitEventTimeout(&ev, 250) {
			for {
				if ev.type == .QUIT do st.closed = true
				if !sdl.PollEvent(&ev) do break
			}
		}

		// redraw once per second, or after a configure/resize
		now := time.to_unix_seconds(time.now())
		if now != last || st.dirty {
			last, st.dirty = now, false
			draw()
		}
		free_all(context.temp_allocator)
	}
}
