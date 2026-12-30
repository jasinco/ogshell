package ogbar

// Menus: a full-output overlay (dimmed, click outside or Esc closes) with a
// panel under the module that opened it. One menu at a time.

import "core:fmt"
import "core:strings"
import "core:time"

import mu "vendor:microui"

import xkb "../../bindings/xkbcommon"
import "../../shell"
import "../../shell/mpris"
import "../../shell/notifd"
import "../../shell/sysinfo"
import "../../shell/tray"
import "../../shell/weather"

Menu_Kind :: enum {None, Settings, SystemInfo, Tempo, Tray, Media, Notifications, Updates}

menu_width :: proc(k: Menu_Kind) -> i32 {
	switch k {
	case .Settings:      return 380
	case .SystemInfo:    return 300
	case .Tempo:         return 560 if weather.state.ok else 280
	case .Tray:          return 260
	case .Media:         return 360
	case .Notifications: return 380
	case .Updates:       return 340
	case .None:
	}
	return 300
}

menu_toggle :: proc(bar: ^Bar, kind: Menu_Kind, x: i32) {
	if app.menu != nil {
		same := app.menu_kind == kind
		shell.window_close(app.menu)
		if same do return
	}
	app.menu_kind = kind
	app.menu_bar = bar
	app.menu_x = x
	app.menu_h = 120 // first guess; the first frame measures the real one
	app.menu_measured = false
	if kind == .Settings do custom_buttons_refresh()
	app.menu = shell.menu_open(bar.output, {
		namespace     = "ogbar-menu",
		widget_radius = config.radius,
		enter_ms      = 140,
		exit_ms       = 110,
		slide         = {0, -10 if config.position == .Top else 10},
		draw          = draw_menu,
		key           = menu_key,
		closed        = proc(w: ^shell.Window) {
			app.menu = nil
			app.menu_kind = .None
			on_menu_closed()
			shell.redraw_all()
		},
	}, backdrop())
	shell.redraw_all()
}

menu_close :: proc() {
	if app.menu != nil do shell.window_close(app.menu)
}

on_menu_closed :: proc() {
	delete(app.tray_key)
	app.tray_key = ""
	clear(&app.tray_stack)
	settings_reset()
}

menu_key :: proc(w: ^shell.Window, ev: shell.Key_Event) -> bool {
	if !ev.pressed do return false
	if ev.sym == xkb.KEY_Return || ev.sym == xkb.KEY_KP_Enter {
		if app.menu_kind == .Settings do return settings_enter()
	}
	return false
}

MENU_PAD :: 12

// Vertical layout inside a menu panel.
Col :: struct {
	ctx:  ^mu.Context,
	x, w: i32,
	y:    i32,
	gap:  i32,
}

next :: proc(c: ^Col, h: i32) -> mu.Rect {
	r := mu.Rect{c.x, c.y, c.w, h}
	c.y += h + c.gap
	return r
}

draw_menu :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	bar_h := config.height
	pw := menu_width(app.menu_kind)
	// grows and shrinks with its contents, which are cut off at its edge
	ph := app.menu_h
	if app.menu_measured do ph = i32(shell.animate(ctx, "menu-height", f32(ph)) + 0.5)
	y := bar_h + 6 if config.position == .Top else w.size.y - bar_h - 6 - ph
	panel := shell.menu_panel(w, ctx, app.menu_x, y, pw, ph, with_alpha(theme.bg, config.menu_opacity), config.radius * 2)
	// a hairline border so the panel reads on light backgrounds
	c := Col{ctx = ctx, x = panel.x + MENU_PAD, w = panel.w - MENU_PAD * 2, y = panel.y + MENU_PAD, gap = 6}

	mu.push_clip_rect(ctx, panel)
	defer mu.pop_clip_rect(ctx)
	switch app.menu_kind {
	case .Settings:      draw_settings(&c, w)
	case .SystemInfo:    draw_sysinfo_menu(&c)
	case .Tempo:         draw_tempo_menu(&c)
	case .Tray:          draw_tray_menu(&c)
	case .Media:         draw_media_menu(&c)
	case .Notifications: draw_notifications_menu(&c)
	case .Updates:       draw_updates_menu(&c)
	case .None:
	}

	need := c.y - c.gap + MENU_PAD - panel.y
	app.menu_measured = true
	if need != app.menu_h {
		app.menu_h = need
		shell.window_redraw(w)
	}
}

// --- small building blocks ---

heading :: proc(c: ^Col, text: string) {
	shell.label(c.ctx, next(c, 22), text, theme.text, app.big, opt = {})
}

line :: proc(c: ^Col) {
	r := next(c, 1)
	mu.draw_rect(c.ctx, r, theme.strong)
}

// "label .......... value" on one row.
kv :: proc(c: ^Col, key, value: string, color := mu.Color{}) {
	r := next(c, 20)
	shell.label(c.ctx, r, key, theme.dim, opt = {})
	shell.label(c.ctx, r, value, color if color.a > 0 else theme.text, opt = {.ALIGN_RIGHT})
}

// A full-width button row: icon + text, optional right-aligned detail.
menu_row :: proc(c: ^Col, id, icon, text: string, detail := "", active := false, enabled := true, height: i32 = 30) -> shell.Clicks {
	r := next(c, height)
	clicks := hit(c.ctx, r, id, active, theme.neutral if active else {}) if enabled else {}
	x := r.x + 8
	if icon != "" {
		shell.label(c.ctx, {x, r.y, 22, r.h}, icon, theme.primary if active else theme.text)
		x += 26
	}
	shell.label(c.ctx, {x, r.y, r.w - (x - r.x) - 8, r.h}, shell.fit_text(text, r.w - (x - r.x) - 60, nil, .Middle), theme.text if enabled else theme.dim, opt = {})
	if detail != "" do shell.label(c.ctx, {r.x, r.y, r.w - 8, r.h}, detail, theme.dim, opt = {.ALIGN_RIGHT})
	return clicks
}

// Buttons spread across one row.
button_row :: proc(c: ^Col, labels: []string, ids: []string, height: i32 = 30) -> int {
	r := next(c, height)
	n := i32(len(labels))
	if n == 0 do return -1
	gap: i32 = 6
	bw := (r.w - gap * (n - 1)) / n
	clicked := -1
	for l, i in labels {
		br := mu.Rect{r.x + i32(i) * (bw + gap), r.y, bw, r.h}
		if .LEFT in hit(c.ctx, br, ids[i], fill = theme.neutral) do clicked = i
		shell.label(c.ctx, br, l, theme.text)
	}
	return clicked
}

// ---------------------------------------------------------------------------
// System info
// ---------------------------------------------------------------------------

draw_sysinfo_menu :: proc(c: ^Col) {
	st := &sysinfo.state
	heading(c, "System")
	bar :: proc(c: ^Col, icon, title, value: string, t: f32, warn, alert: f32) {
		r := next(c, 20)
		shell.label(c.ctx, r, fmt.tprintf("%s  %s", icon, title), theme.text, opt = {})
		shell.label(c.ctx, r, value, theme.dim, opt = {.ALIGN_RIGHT})
		shell.progress(c.ctx, next(c, 6), t / 100, theme.strong, level_color(t, warn, alert) if t >= warn else theme.primary)
		c.y += 4
	}
	cpu := st.cpu * 100
	freq := fmt.tprintf("%.0f%%  ·  %.2f GHz", cpu, st.cpu_ghz) if st.cpu_ghz > 0 else fmt.tprintf("%.0f%%", cpu)
	if len(st.cores) > 0 {
		r := next(c, 20)
		shell.label(c.ctx, r, fmt.tprintf("%s  CPU", ICON.cpu), theme.text, opt = {})
		shell.label(c.ctx, r, freq, theme.dim, opt = {.ALIGN_RIGHT})
		core_grid(c, st.cores[:])
		c.y += 4
	} else {
		bar(c, ICON.cpu, "CPU", freq, cpu, config.cpu_warn, config.cpu_alert)
	}
	bar(c, ICON.memory, "Memory", fmt.tprintf("%s / %s", bytes_text(st.mem_used), bytes_text(st.mem_total)), pct(st.mem_used, st.mem_total), config.mem_warn, config.mem_alert)
	if st.swap_total > 0 {
		bar(c, ICON.swap, "Swap", fmt.tprintf("%s / %s", bytes_text(st.swap_used), bytes_text(st.swap_total)), pct(st.swap_used, st.swap_total), config.mem_warn, config.mem_alert)
	}
	for d in st.disks {
		bar(c, ICON.disk, d.mount, fmt.tprintf("%s / %s", bytes_text(d.used), bytes_text(d.total)), pct(d.used, d.total), config.disk_warn, config.disk_alert)
	}
	if st.temp > 0 {
		kv(c, fmt.tprintf("%s  Temperature", ICON.thermometer), temp_text(st.temp), level_color(st.temp, config.temp_warn, config.temp_alert))
	}
	line(c)
	if st.iface != "" {
		kv(c, fmt.tprintf("%s  %s", ICON.ip, st.iface), st.ip if st.ip != "" else "no address")
		kv(c, fmt.tprintf("%s  Download", ICON.download), rate_text(st.rx_bps))
		kv(c, fmt.tprintf("%s  Upload", ICON.upload), rate_text(st.tx_bps))
	} else {
		kv(c, fmt.tprintf("%s  Network", ICON.ip), "offline")
	}
}

// One block per core, filling up from the bottom as the core gets busier.
core_grid :: proc(c: ^Col, cores: []sysinfo.Core) {
	GAP :: 4
	n := i32(len(cores))
	per_row: i32 = 10 if n <= 40 else 16
	rows := (n + per_row - 1) / per_row
	cols := (n + rows - 1) / rows // as even as possible: 12 cores are 2 x 6
	h := clamp((c.w - GAP * (cols - 1)) / cols, 12, 24)
	grid := next(c, rows * h + (rows - 1) * GAP)

	shell.set_radius(c.ctx, config.radius / 2)
	defer shell.set_radius(c.ctx, -1)
	for core, i in cores {
		col, row := i32(i) % cols, i32(i) / cols
		// from the edges, so that rounding leaves no gap at the right
		x0 := grid.x + col * (grid.w + GAP) / cols
		x1 := grid.x + (col + 1) * (grid.w + GAP) / cols - GAP
		r := mu.Rect{x0, grid.y + row * (h + GAP), x1 - x0, h}
		mu.draw_rect(c.ctx, r, theme.strong)

		v := core.usage * 100
		fill := level_color(v, config.cpu_warn, config.cpu_alert) if v >= config.cpu_warn else theme.primary
		fill = shell.animate_color(c.ctx, mu.get_id(c.ctx, fmt.tprintf("core-color%d", core.id)), fill)
		level := shell.animate(c.ctx, fmt.tprintf("core%d", core.id), core.usage)
		if fh := i32(level * f32(h) + 0.5); fh > 0 do mu.draw_rect(c.ctx, {r.x, r.y + h - fh, r.w, fh}, fill)
	}
}

bytes_text :: proc(b: u64) -> string {
	v, unit := sysinfo.format_bytes(f64(b))
	return fmt.tprintf("%.1f %s", v, unit)
}

// ---------------------------------------------------------------------------
// Tempo: calendar + weather
// ---------------------------------------------------------------------------

draw_tempo_menu :: proc(c: ^Col) {
	cal_w: i32 = 256
	top := c.y
	cal := Col{ctx = c.ctx, x = c.x, w = cal_w, y = c.y, gap = 4}
	draw_calendar(&cal)
	end := cal.y
	if weather.state.ok {
		wc := Col{ctx = c.ctx, x = c.x + cal_w + 16, w = c.w - cal_w - 16, y = top, gap = 4}
		mu.draw_rect(c.ctx, {wc.x - 9, top, 1, end - top - 4}, theme.strong)
		draw_weather(&wc)
		end = max(end, wc.y)
	}
	c.y = end
}

draw_calendar :: proc(c: ^Col) {
	now := local_now()
	y, m := int(now.year), int(now.month) + app.cal_offset
	for m < 1 {m += 12; y -= 1}
	for m > 12 {m -= 12; y += 1}

	hr := next(c, 28)
	if .LEFT in hit(c.ctx, {hr.x, hr.y, 28, hr.h}, "cal-prev") do app.cal_offset -= 1
	shell.label(c.ctx, {hr.x, hr.y, 28, hr.h}, ICON.chevron_left, theme.text)
	if .LEFT in hit(c.ctx, {hr.x + hr.w - 28, hr.y, 28, hr.h}, "cal-next") do app.cal_offset += 1
	shell.label(c.ctx, {hr.x + hr.w - 28, hr.y, 28, hr.h}, ICON.chevron_right, theme.text)
	tr := mu.Rect{hr.x + 32, hr.y, hr.w - 64, hr.h}
	if .LEFT in hit(c.ctx, tr, "cal-title") do app.cal_offset = 0
	shell.label(c.ctx, tr, fmt.tprintf("%s %d", MONTHS[m - 1], y), theme.text, app.big)

	cols := c.w / 7
	gx := c.x + (c.w - cols * 7) / 2
	wr := next(c, 20)
	for i in 0 ..< 7 {
		wd := (i + int(config.week_start)) % 7
		shell.label(c.ctx, {gx + i32(i) * cols, wr.y, cols, wr.h}, WEEKDAYS[wd][:2], theme.warning if wd == 0 || wd == 6 else theme.dim)
	}
	first := first_column(y, m, config.week_start)
	n := days_in_month(y, m)
	rows := (first + n + 6) / 7
	grid := next(c, i32(rows) * 28)
	for d in 1 ..= n {
		cell := first + d - 1
		r := mu.Rect{gx + i32(cell % 7) * cols, grid.y + i32(cell / 7) * 28, cols, 26}
		today := app.cal_offset == 0 && d == int(now.day)
		if today {
			shell.set_radius(c.ctx, min(config.radius * 3, 13))
			mu.draw_rect(c.ctx, shell.center(r, 30, 26), theme.primary)
			shell.set_radius(c.ctx, -1)
		}
		shell.label(c.ctx, r, fmt.tprint(d), theme.primary_text if today else theme.text)
	}
}

draw_weather :: proc(c: ^Col) {
	st := &weather.state
	cur := &st.current
	r := next(c, 52)
	shell.label(c.ctx, {r.x, r.y, 56, r.h}, weather_icon(cur.code, cur.is_day), theme.primary, app.huge)
	shell.label(c.ctx, {r.x + 60, r.y + 2, r.w - 60, 26}, fmt.tprintf("%.0f%s  %s", cur.temp, weather.unit_symbol(), weather.describe(cur.code)), theme.text, app.big, opt = {})
	shell.label(c.ctx, {r.x + 60, r.y + 26, r.w - 60, 22}, st.city if st.city != "" else "", theme.dim, opt = {})
	kv(c, "Feels like", fmt.tprintf("%.0f%s", cur.feels_like, weather.unit_symbol()))
	kv(c, fmt.tprintf("%s  Humidity", ICON.humidity), fmt.tprintf("%.0f%%", cur.humidity))
	kv(c, fmt.tprintf("%s  Wind", ICON.windy), fmt.tprintf("%.0f %s %s", cur.wind, weather.wind_symbol(), compass(cur.wind_dir)))
	line(c)

	// next hours, every 3rd
	hr := next(c, 70)
	n := 0
	for h, i in st.hourly {
		if i % 3 != 0 || n == 6 do continue
		cw := hr.w / 6
		cell := mu.Rect{hr.x + i32(n) * cw, hr.y, cw, hr.h}
		hh := h.at[11:13] if len(h.at) >= 13 else "--"
		shell.label(c.ctx, {cell.x, cell.y, cell.w, 16}, hh, theme.dim, app.small)
		shell.label(c.ctx, {cell.x, cell.y + 16, cell.w, 20}, weather_icon(h.code), theme.text)
		shell.label(c.ctx, {cell.x, cell.y + 36, cell.w, 18}, fmt.tprintf("%.0f°", h.temp), theme.text, app.small)
		rain_label(c, {cell.x, cell.y + 53, cell.w, 16}, h.rain)
		n += 1
	}
	line(c)
	for d, i in st.daily {
		r := next(c, 22)
		name := "Today" if i == 0 else weekday_of(d.date)
		shell.label(c.ctx, {r.x, r.y, 80, r.h}, name, theme.text, opt = {})
		shell.label(c.ctx, {r.x + 80, r.y, 24, r.h}, weather_icon(d.code), theme.text)
		rain_label(c, {r.x + 108, r.y, 48, r.h}, d.rain)
		shell.label(c.ctx, r, fmt.tprintf("%.0f° / %.0f°", d.t_min, d.t_max), theme.dim, opt = {.ALIGN_RIGHT})
	}
}

// The chance of rain; nothing if it isn't known.
rain_label :: proc(c: ^Col, r: mu.Rect, percent: f32) {
	if percent < 0 do return
	shell.label(c.ctx, r, fmt.tprintf("%.0f%%", percent), theme.primary if percent >= 30 else theme.dim, app.small)
}

compass :: proc(deg: f32) -> string {
	dirs := [8]string{"N", "NE", "E", "SE", "S", "SW", "W", "NW"}
	return dirs[int((deg + 22.5) / 45) % 8]
}

// "2026-12-29" -> "Tue"
weekday_of :: proc(date: string) -> string {
	if len(date) < 10 do return date
	y, m, d := atoi(date[0:4]), atoi(date[5:7]), atoi(date[8:10])
	return WEEKDAYS[day_of_week(y, m, d)]
}

atoi :: proc(s: string) -> int {
	n := 0
	for ch in s do if ch >= '0' && ch <= '9' do n = n * 10 + int(ch - '0')
	return n
}

MONTHS := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}
WEEKDAYS := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
WEEKDAYS_LONG := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}

// The calendar column, from 0, of a month's first day.
first_column :: proc(y, m: int, start: Weekday) -> int {
	return (day_of_week(y, m, 1) - int(start) + 7) % 7
}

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
// Tray menu (dbusmenu)
// ---------------------------------------------------------------------------

tray_menu_open :: proc(bar: ^Bar, it: ^tray.Item, x: i32) {
	if app.menu_kind == .Tray && app.tray_key == it.key {
		menu_close()
		return
	}
	menu_toggle(bar, .Tray, x)
	app.tray_key = strings.clone(it.key)
	tray.menu_load(it)
}

tray_item :: proc() -> ^tray.Item {
	for it in tray.state.items do if it.key == app.tray_key do return it
	return nil
}

draw_tray_menu :: proc(c: ^Col) {
	it := tray_item()
	if it == nil {
		menu_close()
		return
	}
	c.gap = 2
	// walk down the submenu path
	items := it.menu[:]
	for id in app.tray_stack {
		found := false
		for &m in items do if m.id == id {
			items = m.children[:]
			found = true
			break
		}
		if !found {
			clear(&app.tray_stack)
			items = it.menu[:]
			break
		}
	}
	if len(app.tray_stack) > 0 {
		if .LEFT in menu_row(c, "tray-back", ICON.chevron_left, "Back") do pop(&app.tray_stack)
		line(c)
	}
	if len(items) == 0 {
		menu_row(c, "tray-loading", "", "Loading…" if len(it.menu) == 0 else "Empty", enabled = false)
		return
	}
	for &m in items {
		if !m.visible do continue
		if m.separator {
			c.y += 2
			line(c)
			c.y += 2
			continue
		}
		icon := ""
		if m.toggle != .None do icon = ICON.check if m.checked else " "
		detail := ICON.chevron_right if len(m.children) > 0 else ""
		if .LEFT in menu_row(c, fmt.tprintf("tm%d", m.id), icon, m.label, detail, enabled = m.enabled, height = 28) {
			if len(m.children) > 0 {
				append(&app.tray_stack, m.id)
			} else {
				tray.menu_click(it, m.id)
				menu_close()
				return
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Media
// ---------------------------------------------------------------------------

media_vol: Throttle

draw_media_menu :: proc(c: ^Col) {
	if len(mpris.state.players) == 0 {
		menu_row(c, "media-none", ICON.music, "Nothing playing", enabled = false)
		return
	}
	for &p, i in mpris.state.players {
		if i > 0 do line(c)
		shell.label(c.ctx, next(c, 16), p.identity if p.identity != "" else p.bus_name, theme.dim, app.small, opt = {})
		shell.label(c.ctx, next(c, 22), shell.fit_text(p.title if p.title != "" else "—", c.w, app.big), theme.text, app.big, opt = {})
		sub := p.artist
		if p.album != "" do sub = fmt.tprintf("%s — %s", p.artist, p.album) if p.artist != "" else p.album
		if sub != "" do shell.label(c.ctx, next(c, 18), shell.fit_text(sub, c.w), theme.dim, opt = {})

		r := next(c, 36)
		bw: i32 = 44
		x := r.x + (r.w - bw * 3 - 16) / 2
		ids := [3]string{fmt.tprintf("mp-prev%d", i), fmt.tprintf("mp-play%d", i), fmt.tprintf("mp-next%d", i)}
		icons := [3]string{ICON.prev, ICON.pause if p.status == .Playing else ICON.play, ICON.next}
		for k in 0 ..< 3 {
			br := mu.Rect{x + i32(k) * (bw + 8), r.y, bw, r.h}
			enabled := (k == 0 && p.can_prev) || k == 1 || (k == 2 && p.can_next)
			if .LEFT in hit(c.ctx, br, ids[k], fill = theme.primary if k == 1 else theme.neutral) && enabled {
				switch k {
				case 0: mpris.previous(&p)
				case 1: mpris.play_pause(&p)
				case 2: mpris.next(&p)
				}
			}
			shell.label(c.ctx, br, icons[k], theme.primary_text if k == 1 else theme.text if enabled else theme.dim, app.big)
		}
		if p.volume >= 0 {
			vr := next(c, 24)
			shell.label(c.ctx, {vr.x, vr.y, 24, vr.h}, ICON.volume_high, theme.text)
			v := p.volume
			if shell.slider(c.ctx, {vr.x + 30, vr.y, vr.w - 30, vr.h}, &v, 0, 1, fmt.tprintf("mp-vol%d", i), theme.strong, theme.primary, 0.05) {
				p.volume = v
				throttle(&media_vol, p.bus_name, v, proc(key: string, v: f32) {
					for &q in mpris.state.players do if q.bus_name == key do mpris.set_volume(&q, v)
				})
			}
		}
		if p.can_raise {
			if .LEFT in menu_row(c, fmt.tprintf("mp-raise%d", i), ICON.chevron_up, fmt.tprintf("Show %s", p.identity), height = 28) {
				mpris.raise(&p)
				menu_close()
				return
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

draw_notifications_menu :: proc(c: ^Col) {
	hr := next(c, 26)
	shell.label(c.ctx, hr, "Notifications", theme.text, app.big, opt = {})
	if !app.notif_ok {
		menu_row(c, "nd-none", ICON.bell_off, "Another notification daemon is running", enabled = false)
		return
	}
	// header buttons: DND, clear all
	cr := mu.Rect{hr.x + hr.w - 80, hr.y, 80, hr.h}
	if len(notifd.state.items) > 0 {
		if .LEFT in hit(c.ctx, cr, "nd-clear", fill = theme.neutral) do notifd.clear_all()
		shell.label(c.ctx, cr, "Clear all", theme.text)
	}
	dr := mu.Rect{cr.x - 36, hr.y, 30, hr.h}
	if .LEFT in hit(c.ctx, dr, "nd-dnd", active = notifd.state.dnd, fill = theme.neutral) {
		notifd.state.dnd = !notifd.state.dnd
	}
	shell.label(c.ctx, dr, ICON.bell_off if notifd.state.dnd else ICON.bell, theme.warning if notifd.state.dnd else theme.text)

	if len(notifd.state.items) == 0 {
		menu_row(c, "nd-empty", ICON.check, "No notifications", enabled = false)
		return
	}
	shown := 0
	#reverse for n in notifd.state.items {
		if shown == 12 do break
		shown += 1
		if notification_card(c, n, "nc") do return
	}
	if len(notifd.state.items) > shown {
		shell.label(c.ctx, next(c, 18), fmt.tprintf("and %d more", len(notifd.state.items) - shown), theme.dim, app.small)
	}
}

// Text width inside a card of width w (icon, close button and label's padding
// excluded).
card_text_w :: proc(n: ^notifd.Notification, w: i32) -> i32 {
	return w - 8 - (40 if n.icon != 0 else 0) - 28 - 6
}

// The actions that get a button: all but "default", which is a click on the card.
card_actions :: proc(n: ^notifd.Notification) -> []notifd.Action {
	out := make([dynamic]notifd.Action, context.temp_allocator)
	for a in n.actions do if a.key != "default" do append(&out, a)
	return out[:]
}

card_height :: proc(n: ^notifd.Notification, w: i32) -> i32 {
	lines := len(wrap(n.body, card_text_w(n, w), 3))
	h := 24 + 20 * i32(lines) + (34 if len(card_actions(n)) > 0 else 0) + 8
	return max(h, 48 if n.icon != 0 else 0)
}

// One notification. Returns true when it was dismissed (lists changed).
notification_card :: proc(c: ^Col, n: ^notifd.Notification, prefix: string) -> bool {
	body_lines := wrap(n.body, card_text_w(n, c.w), 3)
	h := card_height(n, c.w)
	r := next(c, h)
	bg := theme.neutral if n.urgency != .Critical else mu.Color{theme.danger.r / 3, theme.danger.g / 3, theme.danger.b / 3, 255}
	clicks := hit(c.ctx, r, fmt.tprintf("%s%d", prefix, n.id), fill = bg)
	x := r.x + 8
	if n.icon != 0 {
		shell.image(c.ctx, {x, r.y + 8, 32, 32}, n.icon)
		x += 40
	}
	tw := r.x + r.w - x - 28
	at := ago(n.at)
	pad := c.ctx.style.padding // label's, on the side the text is aligned to
	title_w := tw - shell.text_width(at, app.small) - pad * 2 // up to the time, with a gap
	shell.label(c.ctx, {x, r.y + 4, title_w, 20}, shell.fit_text(n.summary, title_w - pad, app.bold), theme.text, app.bold, opt = {})
	shell.label(c.ctx, {x, r.y + 4, tw, 20}, at, theme.dim, app.small, opt = {.ALIGN_RIGHT})
	for l, i in body_lines {
		shell.label(c.ctx, {x, r.y + 24 + i32(i) * 20, tw, 20}, l, theme.dim, opt = {})
	}
	xr := mu.Rect{r.x + r.w - 26, r.y + 4, 22, 20}
	if .LEFT in hit(c.ctx, xr, fmt.tprintf("%sx%d", prefix, n.id)) {
		notifd.dismiss(n.id)
		return true
	}
	shell.label(c.ctx, xr, ICON.close, theme.dim)
	if actions := card_actions(n); len(actions) > 0 {
		ay := r.y + h - 34
		aw := (r.w - 16 - 6 * i32(len(actions) - 1)) / i32(len(actions))
		for a, i in actions {
			ar := mu.Rect{r.x + 8 + i32(i) * (aw + 6), ay, aw, 26}
			if .LEFT in hit(c.ctx, ar, fmt.tprintf("%sa%d-%d", prefix, n.id, i), fill = theme.strong) {
				notifd.invoke(n.id, a.key)
				return true
			}
			shell.label(c.ctx, ar, shell.fit_text(a.label, aw - 8), theme.text)
		}
	}
	if .LEFT in clicks {
		has_default := false
		for a in n.actions do if a.key == "default" do has_default = true
		if has_default do notifd.invoke(n.id, "default")
		else do notifd.dismiss(n.id)
		return true
	}
	return false
}

// Greedy word wrap into at most max_lines lines of max_w px.
wrap :: proc(s: string, max_w: i32, max_lines: int) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	text := strings.trim_space(s)
	cut := false // is there more than what fits?
	for para in strings.split_lines_iterator(&text) {
		words := strings.fields(para, context.temp_allocator)
		cur := strings.builder_make(context.temp_allocator)
		for word in words {
			try := fmt.tprintf("%s %s", strings.to_string(cur), word) if strings.builder_len(cur) > 0 else word
			if shell.text_width(try) > max_w && strings.builder_len(cur) > 0 {
				append(&out, strings.clone(strings.to_string(cur), context.temp_allocator))
				strings.builder_reset(&cur)
				if len(out) == max_lines {
					cut = true
					break
				}
				strings.write_string(&cur, word)
			} else {
				strings.builder_reset(&cur)
				strings.write_string(&cur, try)
			}
		}
		if len(out) == max_lines do break
		if strings.builder_len(cur) > 0 do append(&out, shell.fit_text(strings.to_string(cur), max_w))
		if len(out) == max_lines {
			cut = text != ""
			break
		}
	}
	if cut && len(out) > 0 {
		out[len(out) - 1] = shell.fit_text(fmt.tprintf("%s …", out[len(out) - 1]), max_w)
	}
	return out[:]
}

ago :: proc(t: time.Time) -> string {
	s := i64(time.duration_seconds(time.since(t)))
	switch {
	case s < 60:    return "now"
	case s < 3600:  return fmt.tprintf("%dm", s / 60)
	case s < 86400: return fmt.tprintf("%dh", s / 3600)
	}
	return fmt.tprintf("%dd", s / 86400)
}

// ---------------------------------------------------------------------------
// Updates
// ---------------------------------------------------------------------------

draw_updates_menu :: proc(c: ^Col) {
	heading(c, fmt.tprintf("Updates (%d)", len(upd.list)) if len(upd.list) > 0 else "Up to date")
	c.gap = 2
	for u, i in upd.list {
		if i == 15 {
			shell.label(c.ctx, next(c, 18), fmt.tprintf("and %d more", len(upd.list) - 15), theme.dim, app.small)
			break
		}
		r := next(c, 20)
		shell.label(c.ctx, r, u.name, theme.text, opt = {})
		shell.label(c.ctx, r, fmt.tprintf("%s → %s", u.from, u.to) if u.from != "" else u.to, theme.dim, app.small, opt = {.ALIGN_RIGHT})
	}
	c.gap = 6
	c.y += 6
	labels := make([dynamic]string, context.temp_allocator)
	ids := make([dynamic]string, context.temp_allocator)
	if len(upd.list) > 0 && config.updates_cmd != "" {
		append(&labels, fmt.tprintf("%s  Update", ICON.pkg))
		append(&ids, "upd-run")
	}
	append(&labels, fmt.tprintf("%s  %s", ICON.refresh, "Checking…" if upd.checking else "Check now"))
	append(&ids, "upd-check")
	i := button_row(c, labels[:], ids[:])
	if i >= 0 {
		switch ids[i] {
		case "upd-run":
			updates_run()
			menu_close()
		case "upd-check":
			updates_check()
		}
	}
}
