// ogbar — an example desktop shell built with ./shell (the toolkit) and
// ./shell/niri (niri's IPC as a service). This file is the "config":
//
//   - a bar on every output: niri workspaces (click, scroll), the focused
//     window's title, a clock (click: calendar popup, right-click: date),
//     load / memory / battery / keyboard layout
//   - a launcher overlay: `ogbar msg launcher` (bind it to a key in niri)
//   - `ogbar msg calendar` opens the calendar without a click
package ogbar

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import mu "vendor:microui"

import xkb "bindings/xkbcommon"
import "shell"
import "shell/niri"

BAR_HEIGHT :: 28
FONT       :: "Noto Sans:weight=medium"

BG      :: mu.Color{0x1e, 0x1e, 0x2e, 0xe6}
SURFACE :: mu.Color{0x24, 0x24, 0x3a, 0xf2}
FG      :: mu.Color{0xcd, 0xd6, 0xf4, 0xff}
DIM     :: mu.Color{0x93, 0x99, 0xb2, 0xff}
ACCENT  :: mu.Color{0x89, 0xb4, 0xfa, 0xff}
WARN    :: mu.Color{0xf3, 0x8b, 0xa8, 0xff}
HOVER   :: mu.Color{0x45, 0x47, 0x5a, 0xff}
ACTIVE  :: mu.Color{0x58, 0x5b, 0x70, 0xff}

App :: struct {
	tz:           ^datetime.TZ_Region,
	show_date:    bool,
	big:          mu.Font,

	// stats, refreshed every 2 s
	load:         string,
	mem:          f64, // used fraction
	bat:          int, // -1 = no battery
	charging:     bool,

	scroll_acc:   i32,

	calendar:     ^shell.Window,
	cal_closed:   time.Tick,
	cal_offset:   int, // months from now

	bars:         [dynamic]^Bar,

	launcher:     ^shell.Window,
	query:        [256]u8,
	query_len:    int,
	programs:     [dynamic]string, // executables in $PATH, sorted
	selected:     int,
}
app: App

// Per-bar state, in Window.user.
Bar :: struct {
	win:   ^shell.Window,
	clock: mu.Rect, // where the clock was drawn, to anchor the calendar
}

main :: proc() {
	os.exit(shell.run({
		app_id       = "ogbar",
		font         = FONT,
		font_size    = 13,
		setup        = setup,
		output_added = output_added,
		ipc          = ipc,
	}))
}

setup :: proc() {
	app.tz, _ = timezone.region_load("local")
	app.big = shell.font_create("Noto Sans:weight=bold", 15)
	niri.start()
	refresh_stats()
	shell.timer_start(time.Second, proc(t: ^shell.Timer) {shell.redraw_all()}, align = true)
	shell.timer_start(2 * time.Second, proc(t: ^shell.Timer) {refresh_stats(); shell.redraw_all()})
}

output_added :: proc(o: ^shell.Output) {
	bar := new(Bar)
	append(&app.bars, bar)
	bar.win = shell.window_open({
		namespace      = "ogbar",
		output         = o,
		layer          = .Top,
		anchor         = {.Top, .Left, .Right},
		height         = BAR_HEIGHT,
		exclusive_zone = BAR_HEIGHT,
		background     = BG,
		widget_radius  = 6,
		draw           = draw_bar,
		user           = bar,
		closed         = proc(w: ^shell.Window) {
			bar := cast(^Bar)w.user
			for b, i in app.bars do if b == bar {
				unordered_remove(&app.bars, i)
				break
			}
			free(bar)
		},
	})
}

ipc :: proc(args: []string) -> string {
	switch args[0] {
	case "launcher":
		toggle_launcher()
		return "ok"
	case "calendar":
		// on the bar of the focused output (niri), else the first bar
		if len(app.bars) == 0 do return "error: no bar"
		bar := app.bars[0]
		if fw := niri.focused_window(); fw != nil {
			for b in app.bars do if b.win.output.name == niri.window_output(fw) do bar = b
		}
		toggle_calendar(bar.win, bar.clock, grab = false)
		return "ok"
	case "outputs":
		b := strings.builder_make(context.temp_allocator)
		for o in shell.outputs() do fmt.sbprintfln(&b, "%s\t%dx%d\t%s", o.name, o.width, o.height, o.description)
		return strings.to_string(b)
	}
	return fmt.tprintf("error: unknown command %q (try: launcher, calendar, outputs, ping, quit)", args[0])
}

style :: proc(ctx: ^mu.Context) {
	ctx.style.padding = 8
	ctx.style.colors[.TEXT]         = FG
	ctx.style.colors[.BORDER]       = {}
	ctx.style.colors[.BUTTON]       = {}
	ctx.style.colors[.BUTTON_HOVER] = HOVER
	ctx.style.colors[.BUTTON_FOCUS] = ACTIVE
	ctx.style.colors[.BASE]         = {0x18, 0x18, 0x25, 0xff}
	ctx.style.colors[.BASE_HOVER]   = {0x1c, 0x1c, 0x2c, 0xff}
	ctx.style.colors[.BASE_FOCUS]   = {0x1c, 0x1c, 0x2c, 0xff}
}

// ---------------------------------------------------------------------------
// Bar
// ---------------------------------------------------------------------------

draw_bar :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	full := mu.Rect{0, 0, w.size.x, w.size.y}
	mu.draw_rect(ctx, {0, full.h - 2, full.w, 2}, ACCENT)
	r := shell.row(ctx, {0, 0, full.w, full.h - 2})

	// left: workspaces of this output
	if niri.state.connected {
		start := r.left
		for ws in niri.workspaces_on(w.output.name) {
			name := ws.name if ws.name != "" else fmt.tprint(ws.idx)
			col := WARN if ws.is_urgent else FG if ws.is_active else DIM
			if .LEFT in shell.row_button(&r, .Left, name, col, id = fmt.tprintf("ws%d", ws.id), active = ws.is_active) {
				niri.focus_workspace(ws.id)
			}
		}
		span := mu.Rect{start, 0, r.left - start, full.h}
		if shell.hovered(ctx, span) && ctx.scroll_delta.y != 0 {
			app.scroll_acc += ctx.scroll_delta.y
			if app.scroll_acc >= 10 do niri.focus_workspace_down()
			if app.scroll_acc <= -10 do niri.focus_workspace_up()
			if abs(app.scroll_acc) >= 10 do app.scroll_acc = 0
		}
	} else {
		shell.row_label(&r, .Left, "ogbar", ACCENT)
	}

	// right, laid out right-to-left
	if app.bat >= 0 {
		shell.row_label(&r, .Right, fmt.tprintf("bat %s%d%%", "+" if app.charging else "", app.bat), WARN if app.bat < 20 && !app.charging else FG)
	}
	shell.row_label(&r, .Right, fmt.tprintf("mem %.0f%%", app.mem * 100), WARN if app.mem > 0.9 else FG)
	shell.row_label(&r, .Right, app.load, DIM)
	if len(niri.state.keyboard_layouts) > 1 do shell.row_label(&r, .Right, layout_short(niri.keyboard_layout()), DIM)

	// centre: the clock
	clock := clock_text()
	cw := shell.text_width(clock) + 16
	cr := shell.center(full, cw, full.h - 8)
	clicks := shell.button(ctx, cr, clock, FG, id = "clock", active = app.calendar != nil)
	(cast(^Bar)w.user).clock = cr
	if .LEFT in clicks do toggle_calendar(w, cr)
	if .RIGHT in clicks do app.show_date = !app.show_date

	// between workspaces and clock: the focused window's title, if it is here
	fw := niri.focused_window()
	if fw != nil && niri.window_output(fw) == w.output.name {
		rem := shell.row_remaining(&r)
		rem.w = min(rem.w, cr.x - 8 - rem.x)
		if rem.w > 40 do shell.label(ctx, {rem.x + 8, rem.y, rem.w - 8, rem.h}, fw.title, DIM, opt = {})
	}
}

layout_short :: proc(name: string) -> string {
	// "English (US)" -> "en"
	if len(name) >= 2 do return strings.to_lower(name[:2], context.temp_allocator)
	return name
}

// ---------------------------------------------------------------------------
// Calendar popup
// ---------------------------------------------------------------------------

toggle_calendar :: proc(bar: ^shell.Window, anchor: mu.Rect, grab := true) {
	if app.calendar != nil {
		shell.window_close(app.calendar)
		return
	}
	// The click that dismissed the popup (outside its grab) can reach the
	// clock too; don't reopen it straight away.
	if time.tick_since(app.cal_closed) < 300 * time.Millisecond do return
	app.cal_offset = 0
	app.calendar = shell.popup_open(bar, anchor, {
		width = 252, height = 232,
		background = SURFACE, corner_radius = 10, widget_radius = 5,
		draw = draw_calendar,
		closed = proc(w: ^shell.Window) {
			app.calendar = nil
			app.cal_closed = time.tick_now()
		},
	}, grab = grab)
}

draw_calendar :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	now := local_now()
	y, m := int(now.year), int(now.month) + app.cal_offset
	for m < 1 {m += 12; y -= 1}
	for m > 12 {m -= 12; y += 1}

	PAD :: 10
	cols := (w.size.x - PAD * 2) / 7
	gx := PAD + (w.size.x - PAD * 2 - cols * 7) / 2

	// header: < Month Year >
	if .LEFT in shell.button(ctx, {PAD, 8, 28, 26}, "‹", FG, id = "prev") do app.cal_offset -= 1
	if .LEFT in shell.button(ctx, {w.size.x - PAD - 28, 8, 28, 26}, "›", FG, id = "next") do app.cal_offset += 1
	title := fmt.tprintf("%s %d", MONTHS[m - 1], y)
	if .LEFT in shell.button(ctx, {PAD + 32, 8, w.size.x - PAD * 2 - 64, 26}, title, FG, id = "title", font = app.big) do app.cal_offset = 0

	// weekday names, Monday first
	for name, i in ([]string{"Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"}) {
		shell.label(ctx, {gx + i32(i) * cols, 40, cols, 22}, name, WARN if i >= 5 else DIM)
	}

	first := (day_of_week(y, m, 1) + 6) % 7
	n := days_in_month(y, m)
	for d in 1 ..= n {
		cell := first + d - 1
		r := mu.Rect{gx + i32(cell % 7) * cols, 64 + i32(cell / 7) * 26, cols, 24}
		today := app.cal_offset == 0 && d == int(now.day)
		if today do mu.draw_rect(ctx, shell.center(r, 28, 22), ACCENT)
		shell.label(ctx, r, fmt.tprint(d), BG if today else FG)
	}
}

MONTHS := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}

// 0 = Sunday (Sakamoto)
day_of_week :: proc(y, m, d: int) -> int {
	t := [12]int{0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4}
	y := y if m >= 3 else y - 1
	return (y + y / 4 - y / 100 + y / 400 + t[m - 1] + d) % 7
}

days_in_month :: proc(y, m: int) -> int {
	if m == 2 do return 29 if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 else 28
	return 30 if m == 4 || m == 6 || m == 9 || m == 11 else 31
}

// ---------------------------------------------------------------------------
// Launcher overlay
// ---------------------------------------------------------------------------

LAUNCHER_ROWS :: 8

toggle_launcher :: proc() {
	if app.launcher != nil {
		shell.window_close(app.launcher)
		return
	}
	if len(app.programs) == 0 do scan_path()
	app.query_len, app.selected = 0, 0
	app.launcher = shell.window_open({
		namespace     = "ogbar-launcher",
		layer         = .Overlay,
		anchor        = {.Top},
		margin        = #partial [shell.Edge]i32{.Top = 180},
		width         = 520,
		height        = 52 + LAUNCHER_ROWS * 28 + 8,
		keyboard      = .Exclusive,
		background    = SURFACE,
		corner_radius = 12,
		widget_radius = 6,
		draw          = draw_launcher,
		key           = launcher_key,
		closed        = proc(w: ^shell.Window) {app.launcher = nil},
	})
}

matches :: proc() -> []string {
	q := string(app.query[:app.query_len])
	out := make([dynamic]string, context.temp_allocator)
	if q == "" do return out[:]
	for p in app.programs do if strings.has_prefix(p, q) {
		append(&out, p)
		if len(out) == LAUNCHER_ROWS do break
	}
	return out[:]
}

launch :: proc(cmdline: string) {
	if strings.trim_space(cmdline) == "" do return
	if niri.state.connected {
		niri.spawn("/bin/sh", "-c", cmdline) // niri parents it, not us
	} else {
		shell.exec_shell(cmdline)
	}
	shell.window_close(app.launcher)
}

launcher_key :: proc(w: ^shell.Window, ev: shell.Key_Event) -> bool {
	if !ev.pressed do return false
	ms := matches()
	switch ev.sym {
	case xkb.KEY_Escape:
		shell.window_close(w)
		return true
	case xkb.KEY_Down:
		if len(ms) > 0 do app.selected = (app.selected + 1) % len(ms)
		return true
	case xkb.KEY_Up:
		if len(ms) > 0 do app.selected = (app.selected + len(ms) - 1) % len(ms)
		return true
	case xkb.KEY_Tab:
		if app.selected < len(ms) {
			app.query_len = copy(app.query[:], ms[app.selected])
			w.ui.textbox_state.selection = {app.query_len, app.query_len}
		}
		return true
	case xkb.KEY_Return, xkb.KEY_KP_Enter:
		q := string(app.query[:app.query_len])
		launch(ms[app.selected] if app.selected < len(ms) && !strings.contains(q, " ") else q)
		return true
	}
	return false
}

draw_launcher :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	ctx.style.colors[.TEXT] = FG

	// the text field always has focus
	id := mu.get_id(ctx, "query")
	mu.set_focus(ctx, id)
	before := app.query_len
	mu.textbox_raw(ctx, app.query[:], &app.query_len, id, {12, 12, w.size.x - 24, 32})
	if app.query_len != before do app.selected = 0
	if app.query_len == 0 do shell.label(ctx, {20, 12, 300, 32}, "Run a program…", DIM, opt = {})

	ms := matches()
	for p, i in ms {
		r := mu.Rect{12, 52 + i32(i) * 28, w.size.x - 24, 26}
		if .LEFT in shell.button(ctx, r, p, FG, id = fmt.tprintf("m%d", i), active = i == app.selected) {
			launch(p)
			return
		}
	}
	if len(ms) == 0 && app.query_len > 0 {
		shell.label(ctx, {20, 52, w.size.x - 40, 26}, "Enter runs it with /bin/sh", DIM, opt = {})
	}
}

scan_path :: proc() {
	path := os.get_env("PATH", context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for dir in strings.split_iterator(&path, ":") {
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do continue
		for fi in infos {
			if fi.type == .Directory || fi.name in seen do continue
			if .Execute_User not_in fi.mode && .Execute_Other not_in fi.mode do continue
			seen[fi.name] = true
			append(&app.programs, strings.clone(fi.name))
		}
	}
	slice.sort(app.programs[:])
}

// ---------------------------------------------------------------------------
// Stats and time
// ---------------------------------------------------------------------------

refresh_stats :: proc() {
	fields := strings.fields(shell.read_file("/proc/loadavg"), context.temp_allocator)
	delete(app.load)
	app.load = fmt.aprintf("load %s", fields[0] if len(fields) > 0 else "?")

	total, avail: f64
	meminfo := shell.read_file("/proc/meminfo")
	for line in strings.split_lines_iterator(&meminfo) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 2 do continue
		v, _ := strconv.parse_f64(f[1])
		switch f[0] {
		case "MemTotal:":     total = v
		case "MemAvailable:": avail = v
		}
	}
	app.mem = (total - avail) / total if total > 0 else 0

	cap := shell.read_file("/sys/class/power_supply/BAT0/capacity")
	app.bat = -1
	if cap != "" {
		app.bat, _ = strconv.parse_int(cap)
		app.charging = shell.read_file("/sys/class/power_supply/BAT0/status") == "Charging"
	}
}

local_now :: proc() -> datetime.DateTime {
	dt, _ := time.time_to_datetime(time.now())
	if app.tz != nil do dt, _ = timezone.datetime_to_tz(dt, app.tz)
	return dt
}

clock_text :: proc() -> string {
	l := local_now()
	if app.show_date {
		return fmt.tprintf("%s %d %s  %02d:%02d:%02d", WEEKDAYS[day_of_week(int(l.year), int(l.month), int(l.day))], l.day, MONTHS[l.month - 1][:3], l.hour, l.minute, l.second)
	}
	return fmt.tprintf("%02d:%02d:%02d", l.hour, l.minute, l.second)
}

WEEKDAYS := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
