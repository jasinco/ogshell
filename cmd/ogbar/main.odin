// ogbar — a status bar with the features of ashell, built on ../../shell.
//
// ~/.config/ogbar/config.dln sets the colours and display options.
//   config.odin    the defaults (they mirror ~/.config/ashell)
//   config_file.odin  reads, prints and reloads config.dln
//   bar.odin       the modules drawn in the bar
//   menus.odin     the menus they open (system info, calendar/weather, tray,
//                  media, notifications, updates)
//   settings.odin  the settings panel (audio, network, bluetooth, power, ...)
//   overlays.odin  OSD and notification toasts
//   extras.odin    updates, custom modules, time formatting
// `ogbar msg launcher [folder [query]]` opens ../../launcher.
//
// IPC, like ashell's: ogbar msg toggle-visibility | volume-up | volume-down |
// volume-toggle-mute | microphone-up | microphone-down |
// microphone-toggle-mute | brightness-up | brightness-down |
// toggle-airplane-mode | toggle-idle-inhibitor | launcher | outputs | reload
package ogbar

import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:text/regex"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import mu "vendor:microui"

import "../../launcher"
import "../../shell"
import "../../shell/audio"
import "../../shell/bluetooth"
import "../../shell/mpris"
import "../../shell/network"
import "../../shell/niri"
import "../../shell/notifd"
import "../../shell/power"
import "../../shell/privacy"
import "../../shell/sysinfo"
import "../../shell/tray"
import "../../shell/weather"

App :: struct {
	bars:        [dynamic]^Bar,
	hidden:      bool,

	bold, big, small, huge: mu.Font,

	// tempo
	zones:       [dynamic]^datetime.TZ_Region, // nil entry = UTC fallback
	zone_names:  [dynamic]string,
	zone_idx:    int,
	format_idx:  int,
	cal_offset:  int,

	// the open menu (one at a time)
	menu:        ^shell.Window,
	menu_kind:   Menu_Kind,
	menu_bar:    ^Bar,
	menu_x:      i32,
	menu_h:      i32,
	menu_measured: bool, // menu_h is real, not the first guess
	tray_key:    string, // the tray item whose menu is open
	tray_stack:  [dynamic]i32, // submenu path

	idle_inhibit: bool,
	tray_block:  [dynamic]regex.Regular_Expression,
	ws_scroll:   i32,
	notif_ok:    bool, // we are the notification daemon
}
app: App

Bar :: struct {
	win:     ^shell.Window,
	output:  ^shell.Output,
	anchors: [Menu_Kind]i32, // x of the module that opens each menu
}

// `-define:OGBAR_TRACK=true`: count every allocation; print the live total
// every 10 s and, at exit, bad frees and what is still allocated.
TRACK :: #config(OGBAR_TRACK, false)
when TRACK {
	track: mem.Tracking_Allocator
}

main :: proc() {
	when TRACK {
		mem.tracking_allocator_init(&track, context.allocator)
		context.allocator = mem.tracking_allocator(&track)
	}
	when DEMO do demo_config()
	if len(os.args) < 2 || os.args[1] != "msg" do config_load()
	if len(os.args) >= 2 && os.args[1] == "--print-config" {
		fmt.print(config_print(config, theme))
		return
	}
	code := shell.run({
		app_id         = "ogbar",
		font           = config.font,
		font_size      = config.font_size,
		setup          = setup,
		output_added   = output_added,
		output_removed = output_removed,
		ipc            = ipc,
	})
	when TRACK do if len(os.args) < 2 {
		for b in track.bad_free_array do fmt.eprintfln("track: bad free of %p at %v", b.memory, b.location)
		fmt.eprintfln("track: %d allocations still live at exit (%d bytes)", len(track.allocation_map), track.current_memory_allocated)
		// the biggest holders, by where they were allocated
		Site :: struct {n, bytes: int}
		sites: map[string]Site
		context.allocator = track.backing
		for _, e in track.allocation_map {
			k := fmt.aprint(e.location)
			s := sites[k]
			sites[k] = {s.n + 1, s.bytes + e.size}
		}
		for k, s in sites do fmt.eprintfln("track: %6d x %8d bytes  %s", s.n, s.bytes, k)
	}
	// os.exit skips atexit handlers, and with them LeakSanitizer's report
	when .Address in ODIN_SANITIZER_FLAGS do libc.exit(i32(code))
	else do os.exit(code)
}

track_report :: proc() {
	when TRACK {
		shell.timer_start(10 * time.Second, proc(t: ^shell.Timer) {
			fmt.eprintfln("track: live %d allocations, %d bytes; bad frees %d", len(track.allocation_map), track.current_memory_allocated, len(track.bad_free_array))
			for b in track.bad_free_array do fmt.eprintfln("track: bad free at %v", b.location)
			clear(&track.bad_free_array)
		})
	}
}

uses :: proc(kind: Module) -> bool {
	for section in ([3][]Slot{config.left, config.center, config.right}) {
		for slot in section do for m in slot do if m.kind == kind do return true
	}
	return false
}

uses_indicator :: proc(i: Settings_Indicator) -> bool {
	for x in config.settings_indicators do if x == i do return true
	return false
}

setup :: proc() {
	track_report()
	apply_look()
	config_watch()

	for name in config.timezones {
		tz, _ := timezone.region_load(name if name != "" else "local")
		append(&app.zones, tz)
		append(&app.zone_names, name if name != "" else "Local")
	}
	if len(app.zones) == 0 {
		tz, _ := timezone.region_load("local")
		append(&app.zones, tz)
		append(&app.zone_names, "Local")
	}
	for p in config.tray_blocklist {
		if re, err := regex.create(p); err == nil do append(&app.tray_block, re)
		else do fmt.eprintfln("ogbar: bad tray_blocklist regex %q", p)
	}

	niri.start()
	start_services()
	customs_start()

	// the clock ticks on the second
	shell.timer_start(time.Second, proc(t: ^shell.Timer) {shell.redraw_all()}, align = true)
}

// Fonts, colours and sizes that are not read from config and theme at each
// frame. Again after a reload.
apply_look :: proc() {
	base := strings.split(config.font, ",", context.temp_allocator)[0]
	bold := fmt.tprintf("%s:weight=bold", base)
	shell.font_set(shell.default_font(), config.font, config.font_size)
	shell.font_put(&app.bold,  bold, config.font_size)
	shell.font_put(&app.big,   bold, config.font_size + 3)
	shell.font_put(&app.huge,  config.font, config.font_size * 2.2)
	shell.font_put(&app.small, config.font, config.font_size - 2)

	shell.set_animation_scale(config.animation)
	launcher.init({
		font      = config.font,
		font_size = config.font_size + 1,
		backdrop  = backdrop(),
		theme     = launcher.Theme {
			bg = with_alpha(theme.bg, config.menu_opacity), field = theme.neutral, selected = theme.strong,
			text = theme.text, dim = theme.dim, accent = theme.primary, error = theme.danger,
		},
	})
	if shell.set_icon_theme(config.icon_theme) do tray.reload_icons()
	tray.set_symbolic_color(theme.text)
	for b in app.bars {
		b.win.background = with_alpha(theme.bg, config.bar_opacity)
		b.win.widget_radius = config.radius
	}
}

// Starts what the configured modules need and is not running yet. A service
// whose module is gone keeps running until ogbar restarts.
start_services :: proc() {
	Service :: enum {Sysinfo, Panel, Bluetooth, Privacy, Tray, Media, Notifications, Updates}
	@(static) started: bit_set[Service]
	need :: proc(s: Service, wanted: bool) -> bool {
		if !wanted || s in started do return false
		started += {s}
		return true
	}
	if need(.Sysinfo, uses(.SystemInfo)) {
		sysinfo.start(time.Duration(config.sysinfo_interval) * time.Second, config.disk_mounts, config.temp_sensor)
	}
	panel := uses(.Settings) || uses(.Privacy)
	if need(.Panel, panel) {
		audio.start()
		network.start(network_changed)
		power.start()
	}
	if need(.Bluetooth, panel && uses_indicator(.Bluetooth)) do bluetooth.start()
	if need(.Privacy, uses(.Privacy)) do privacy.start()
	if need(.Tray, uses(.Tray)) do tray.start()
	if need(.Media, uses(.MediaPlayer)) do mpris.start()
	if need(.Notifications, uses(.Notifications)) {
		app.notif_ok = notifd.start(on_notification)
		if !app.notif_ok do fmt.eprintln("ogbar: another notification daemon is running; Notifications only shows that")
	}
	if need(.Updates, uses(.Updates)) do updates_start()
	start_weather()
}

// Tells the weather about a new connection, but not about every signal strength.
network_changed :: proc() {
	@(static) last: string
	shell.redraw_all()
	n := &network.state
	if n.connecting do return
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, n.wifi_ssid, n.wired)
	for v in n.vpns do if v.active do fmt.sbprint(&b, " vpn", v.name)
	now := strings.to_string(b)
	if now == last do return
	first := last == ""
	delete(last)
	last = strings.clone(now)
	if !first do weather.relocate()
}

// Unlike the others, this follows every change of its settings.
start_weather :: proc() {
	@(static) running: string // what for
	loc, has_loc := config.weather_location.?
	unit: weather.Unit = .Fahrenheit if config.fahrenheit else .Celsius
	want := ""
	if uses(.Tempo) && (config.weather_cwa != "" || has_loc) do want = fmt.tprintf("%s %v %v", config.weather_cwa, loc, unit)
	// a reload also tries again: the key may be there now
	if want == running && (want == "" || weather.state.ok) do return
	delete(running)
	running = strings.clone(want)
	switch {
	case want == "":               weather.stop()
	case config.weather_cwa != "": weather.start_cwa(config.weather_cwa, cwa_key_file(), unit, config.wind_unit)
	case:                          weather.start(loc, unit, config.wind_unit)
	}
}

// ---------------------------------------------------------------------------
// Bars
// ---------------------------------------------------------------------------

wants_output :: proc(o: ^shell.Output) -> bool {
	switch config.outputs {
	case .All:    return true
	case .Active: return len(app.bars) == 0
	case .Targets:
		for t in config.targets do if t == o.name do return true
		return false
	}
	return true
}

output_added :: proc(o: ^shell.Output) {
	if !app.hidden && wants_output(o) do bar_open(o)
}

output_removed :: proc(o: ^shell.Output) {
	if app.menu != nil && app.menu_bar != nil && app.menu_bar.output == o do shell.window_close(app.menu)
	// with outputs = .Active, the bar moves to a remaining output
	shell.later(0, proc(_: rawptr) {
		if app.hidden || len(app.bars) > 0 do return
		for o in shell.outputs() do if wants_output(o) do bar_open(o)
	})
}

bar_open :: proc(o: ^shell.Output) {
	bar := new(Bar)
	bar.output = o
	append(&app.bars, bar)
	bottom := config.position == .Bottom
	layer: shell.Layer
	switch config.layer {
	case .Background: layer = .Background
	case .Bottom:     layer = .Bottom
	case .Top:        layer = .Top
	case .Overlay:    layer = .Overlay
	}
	bar.win = shell.window_open({
		namespace      = "ogbar",
		output         = o,
		layer          = layer,
		anchor         = {.Bottom if bottom else .Top, .Left, .Right},
		height         = config.height,
		exclusive_zone = config.height,
		background     = with_alpha(theme.bg, config.bar_opacity),
		widget_radius  = config.radius,
		draw           = draw_bar,
		user           = bar,
		closed         = proc(w: ^shell.Window) {
			bar := cast(^Bar)w.user
			for b, i in app.bars do if b == bar {
				ordered_remove(&app.bars, i)
				break
			}
			if app.menu_bar == bar do app.menu_bar = nil
			free(bar)
			// the idle inhibitor went with its surface: move it to another bar
			if app.idle_inhibit && len(app.bars) > 0 do shell.window_set_idle_inhibit(app.bars[0].win, true)
		},
	})
	// the idle inhibitor lives on a bar surface
	if app.idle_inhibit && len(app.bars) == 1 do shell.window_set_idle_inhibit(bar.win, true)
}

set_visible :: proc(visible: bool) {
	if visible == !app.hidden do return
	app.hidden = !visible
	if app.hidden {
		if app.menu != nil do shell.window_close(app.menu, animated = false)
		for len(app.bars) > 0 do shell.window_close(app.bars[len(app.bars) - 1].win)
	} else {
		for o in shell.outputs() do if wants_output(o) do bar_open(o)
	}
}

set_idle_inhibit :: proc(on: bool) {
	if !shell.idle_inhibit_supported() || len(app.bars) == 0 do return
	app.idle_inhibit = on
	shell.window_set_idle_inhibit(app.bars[0].win, on)
	shell.redraw_all()
}

// ---------------------------------------------------------------------------
// IPC
// ---------------------------------------------------------------------------

ipc :: proc(args: []string) -> string {
	step := config.volume_step
	switch args[0] {
	case "toggle-visibility":
		set_visible(app.hidden)
	case "set-visibility":
		if len(args) < 2 do return "error: set-visibility true|false"
		set_visible(args[1] == "true")
	case "volume-up", "volume-down":
		audio.change_volume(.Sink, step if args[0] == "volume-up" else -step, config.max_volume)
		if audio.default_sink() != nil {
			audio.set_mute(.Sink, false)
			osd_volume(.Sink)
		}
	case "volume-toggle-mute":
		audio.toggle_mute(.Sink)
		osd_volume(.Sink)
	case "microphone-up", "microphone-down":
		audio.change_volume(.Source, step if args[0] == "microphone-up" else -step, 1)
		osd_volume(.Source)
	case "microphone-toggle-mute":
		audio.toggle_mute(.Source)
		osd_volume(.Source)
	case "brightness-up", "brightness-down":
		if !power.state.has_backlight do return "error: no backlight"
		power.change_brightness(0.05 if args[0] == "brightness-up" else -0.05)
		osd_show(ICON.brightness, power.state.brightness, "")
	case "toggle-airplane-mode":
		on := !network.state.airplane
		network.set_airplane(on)
		osd_show(ICON.airplane, -1, "Airplane mode on" if on else "Airplane mode off")
	case "toggle-idle-inhibitor":
		if !shell.idle_inhibit_supported() do return "error: the compositor has no idle-inhibit"
		set_idle_inhibit(!app.idle_inhibit)
		osd_show(ICON.coffee, -1, "Idle inhibitor on" if app.idle_inhibit else "Idle inhibitor off")
	case "menu":
		// open a menu without clicking: settings, sysinfo, tempo, media, notifications, updates
		if len(args) < 2 || len(app.bars) == 0 do return "error: menu settings|sysinfo|tempo|media|notifications|updates"
		k: Menu_Kind
		switch args[1] {
		case "settings":      k = .Settings
		case "sysinfo":       k = .SystemInfo
		case "tempo":         k = .Tempo
		case "media":         k = .Media
		case "notifications": k = .Notifications
		case "updates":       k = .Updates
		case: return fmt.tprintf("error: no menu %q", args[1])
		}
		bar := app.bars[0]
		menu_toggle(bar, k, bar.anchors[k] if bar.anchors[k] > 0 else bar.win.size.x / 2)
		if len(args) >= 3 && k == .Settings && app.menu != nil {
			switch args[2] {
			case "output":    settings.sub = .Sinks
			case "input":     settings.sub = .Sources
			case "wifi":      settings.sub = .Wifi
			case "bluetooth": settings.sub = .Bluetooth
			case "vpn":       settings.sub = .Vpn
			case "power":     settings.sub = .Power
			}
		}
	case "launcher":
		if !launcher.toggle(args[1] if len(args) > 1 else "", args[2] if len(args) > 2 else "") {
			return fmt.tprintf("error: no launcher folder %q", args[1])
		}
	case "reload":
		if problems := config_reload(); len(problems) > 0 {
			return fmt.tprintf("error: %s", strings.join(problems, "\n", context.temp_allocator))
		}
	case "outputs":
		b := strings.builder_make(context.temp_allocator)
		for o in shell.outputs() do fmt.sbprintfln(&b, "%s\t%dx%d\t%s", o.name, o.width, o.height, o.description)
		return strings.to_string(b)
	case:
		return fmt.tprintf("error: unknown command %q (try: toggle-visibility, set-visibility, volume-up, volume-down, volume-toggle-mute, microphone-up, microphone-down, microphone-toggle-mute, brightness-up, brightness-down, toggle-airplane-mode, toggle-idle-inhibitor, menu, launcher, outputs, reload, ping, quit)", args[0])
	}
	return "ok"
}

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

style :: proc(ctx: ^mu.Context) {
	ctx.style.padding = 6
	ctx.style.colors[.TEXT]         = theme.text
	ctx.style.colors[.BORDER]       = {}
	ctx.style.colors[.BUTTON]       = {}
	ctx.style.colors[.BUTTON_HOVER] = theme.strong
	ctx.style.colors[.BUTTON_FOCUS] = theme.stronger
	ctx.style.colors[.BASE]         = theme.weak
	ctx.style.colors[.BASE_HOVER]   = theme.neutral
	ctx.style.colors[.BASE_FOCUS]   = theme.neutral
}

// A control over r with a hover background; returns the buttons pressed on
// it this frame. No text: draw it yourself on top.
hit :: proc(ctx: ^mu.Context, r: mu.Rect, id: string, active := false, fill: mu.Color = {}) -> shell.Clicks {
	uid := mu.get_id(ctx, id)
	mu.update_control(ctx, uid, r, {})
	clicks: shell.Clicks
	if ctx.focus_id == uid && ctx.mouse_pressed_bits != {} do clicks = ctx.mouse_pressed_bits
	color := fill
	switch {
	case active:              color = fill if fill.a > 0 else theme.stronger
	case ctx.focus_id == uid: color = theme.stronger
	case ctx.hover_id == uid: color = theme.strong
	}
	color = shell.animate_color(ctx, uid, color, 110)
	if color.a > 0 do mu.draw_rect(ctx, r, color)
	return clicks
}

// Rate-limits a value sent to a slow sink (pactl, D-Bus) while a slider is dragged.
Throttle :: struct {
	last:    time.Tick,
	pending: bool,
	value:   f32,
	key:     string,
	send:    proc(key: string, v: f32),
}

throttle :: proc(t: ^Throttle, key: string, v: f32, send: proc(key: string, v: f32)) {
	t.value, t.send = v, send
	delete(t.key)
	t.key = strings.clone(key)
	if time.tick_since(t.last) >= 60 * time.Millisecond {
		t.last = time.tick_now()
		send(key, v)
		return
	}
	if t.pending do return
	t.pending = true
	shell.later(60 * time.Millisecond, proc(user: rawptr) {
		t := cast(^Throttle)user
		t.pending = false
		t.last = time.tick_now()
		t.send(t.key, t.value)
	}, t)
}

run_cmd :: proc(cmd: string) {
	if strings.trim_space(cmd) == "" do return
	if niri.state.connected {
		niri.spawn("/bin/sh", "-c", cmd) // niri parents it
	} else {
		shell.exec_shell(cmd)
	}
}

local_now :: proc() -> datetime.DateTime {
	dt, _ := time.time_to_datetime(time.now())
	tz := app.zones[app.zone_idx] if app.zone_idx < len(app.zones) else nil
	if tz != nil do dt, _ = timezone.datetime_to_tz(dt, tz)
	return dt
}

// A temperature in the configured unit.
temp_text :: proc(celsius: f32) -> string {
	if config.fahrenheit do return fmt.tprintf("%.0f°F", celsius * 9 / 5 + 32)
	return fmt.tprintf("%.0f°C", celsius)
}

duration_text :: proc(secs: i64) -> string {
	if secs <= 0 do return ""
	h, m := secs / 3600, secs % 3600 / 60
	if h > 0 do return fmt.tprintf("%dh %02dm", h, m)
	return fmt.tprintf("%dm", m)
}
