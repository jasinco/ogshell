package ogbar

// The bar: three sections of slots; a slot is one pill holding one or more
// modules. Each section is measured, then drawn.

import "core:fmt"
import "core:strings"
import "core:text/regex"

import mu "vendor:microui"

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

// Lays out items along a pill. In the measuring pass nothing is drawn and
// no clicks happen; only the width is summed.
Strip :: struct {
	ctx:       ^mu.Context,
	bar:       ^Bar,
	measuring: bool,
	x, y, h:   i32,
	w:         i32, // total so far
}

advance :: proc(s: ^Strip, w: i32) -> mu.Rect {
	r := mu.Rect{s.x + s.w, s.y, w, s.h}
	s.w += w
	return r
}

item_text :: proc(s: ^Strip, text: string, color: mu.Color, font: mu.Font = nil, pad: i32 = 5) {
	if text == "" do return
	r := advance(s, shell.text_width(text, font) + pad * 2)
	if !s.measuring do shell.label(s.ctx, r, text, color, font)
}

item_button :: proc(s: ^Strip, text: string, color: mu.Color, id: string, active := false, fill: mu.Color = {}, font: mu.Font = nil, pad: i32 = 7) -> shell.Clicks {
	r := advance(s, shell.text_width(text, font) + pad * 2)
	if s.measuring do return {}
	inner := mu.Rect{r.x, r.y + 2, r.w, r.h - 4}
	c := hit(s.ctx, inner, id, active, fill)
	shell.label(s.ctx, r, text, color, font)
	return c
}

item_space :: proc(s: ^Strip, w: i32) {advance(s, w)}

// ---------------------------------------------------------------------------

draw_bar :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	bar := cast(^Bar)w.user
	full := mu.Rect{0, 0, w.size.x, w.size.y}

	// measure every section
	lw := section_width(ctx, bar, config.left, full)
	cw := section_width(ctx, bar, config.center, full)
	rw := section_width(ctx, bar, config.right, full)

	draw_section(ctx, bar, config.left, config.spacing, full)
	draw_section(ctx, bar, config.right, full.w - rw - config.spacing, full)
	// centre it, but never over the sides
	cx := clamp((full.w - cw) / 2, lw + config.spacing * 2, max(full.w - rw - cw - config.spacing * 2, lw + config.spacing * 2))
	draw_section(ctx, bar, config.center, cx, full)
}

section_width :: proc(ctx: ^mu.Context, bar: ^Bar, slots: []Slot, full: mu.Rect) -> i32 {
	total: i32
	for slot in slots {
		w := slot_width(ctx, bar, slot, full)
		if w > 0 do total += w + config.spacing
	}
	return max(total - config.spacing, 0)
}

slot_width :: proc(ctx: ^mu.Context, bar: ^Bar, slot: Slot, full: mu.Rect) -> i32 {
	s := Strip{ctx = ctx, bar = bar, measuring = true, y = config.pill_margin, h = full.h - config.pill_margin * 2}
	for m in slot do module(&s, m)
	return s.w + config.pill_padding * 2 if s.w > 0 else 0
}

draw_section :: proc(ctx: ^mu.Context, bar: ^Bar, slots: []Slot, x: i32, full: mu.Rect) {
	x := x
	for slot in slots {
		w := slot_width(ctx, bar, slot, full)
		if w == 0 do continue
		pill := mu.Rect{x, config.pill_margin, w, full.h - config.pill_margin * 2}
		shell.set_radius(ctx, config.radius)
		mu.draw_rect(ctx, pill, theme.weak)
		shell.set_radius(ctx, -1)
		s := Strip{ctx = ctx, bar = bar, x = x + config.pill_padding, y = pill.y, h = pill.h}
		for m in slot do module(&s, m)
		x += w + config.spacing
	}
}

module :: proc(s: ^Strip, m: Mod) {
	switch m.kind {
	case .Workspaces:     mod_workspaces(s)
	case .WindowTitle:    mod_title(s)
	case .SystemInfo:     mod_sysinfo(s)
	case .KeyboardLayout: mod_layout(s)
	case .KeyboardSubmap: // Hyprland / MangoWC only; niri has no submaps
	case .Tray:           mod_tray(s)
	case .Tempo:          mod_tempo(s)
	case .Privacy:        mod_privacy(s)
	case .Settings:       mod_settings(s)
	case .MediaPlayer:    mod_media(s)
	case .Notifications:  mod_notifications(s)
	case .Updates:        mod_updates(s)
	case .Custom:         mod_custom(s, m.custom)
	}
}

// A whole module as one button: measure its items, then (drawing) put a
// hover/click area under them. Returns the clicks and the module's rect.
Module_Hit :: struct {
	clicks: shell.Clicks,
	rect:   mu.Rect,
	scroll: i32, // -1 up, +1 down, 0 none
}

module_begin :: proc(s: ^Strip, id: string, width: i32, active := false) -> (h: Module_Hit) {
	if s.measuring do return
	h.rect = {s.x + s.w, s.y, width, s.h}
	inner := mu.Rect{h.rect.x, h.rect.y + 2, h.rect.w, h.rect.h - 4}
	h.clicks = hit(s.ctx, inner, id, active)
	if shell.hovered(s.ctx, h.rect) && s.ctx.scroll_delta.y != 0 {
		h.scroll = 1 if s.ctx.scroll_delta.y > 0 else -1
	}
	return
}

// Measures what `items` would take, without drawing.
measure :: proc(s: ^Strip, items: proc(s: ^Strip, user: rawptr), user: rawptr = nil) -> i32 {
	m := Strip{ctx = s.ctx, bar = s.bar, measuring = true, y = s.y, h = s.h}
	items(&m, user)
	return m.w
}

// Draws items as one clickable module; the click area spans all of them.
clickable :: proc(s: ^Strip, id: string, items: proc(s: ^Strip, user: rawptr), user: rawptr = nil, active := false) -> Module_Hit {
	w := measure(s, items, user)
	if w == 0 do return {}
	h := module_begin(s, id, w, active)
	items(s, user)
	return h
}

// The bar-space x centre of a module, for anchoring its menu.
center_x :: proc(r: mu.Rect) -> i32 {return r.x + r.w / 2}

// Remembers where a module that opens `kind` was drawn (for `ogbar msg menu`).
anchor :: proc(s: ^Strip, kind: Menu_Kind, h: Module_Hit) {
	if !s.measuring && h.rect.w > 0 do s.bar.anchors[kind] = center_x(h.rect)
}

// ---------------------------------------------------------------------------
// Workspaces
// ---------------------------------------------------------------------------

mod_workspaces :: proc(s: ^Strip) {
	if !niri.state.connected {
		item_text(s, "niri?", theme.dim)
		return
	}
	outs := shell.outputs()
	start_w := s.w
	if config.ws_visibility == .All {
		for o, oi in outs {
			if config.ws_group_by_monitor && oi > 0 do item_space(s, 8)
			ws_buttons(s, o.name, oi)
		}
	} else {
		oi := 0
		for o, i in outs do if o == s.bar.output do oi = i
		ws_buttons(s, s.bar.output.name, oi)
	}
	// scroll anywhere on the module
	if !s.measuring {
		r := mu.Rect{s.x + start_w, s.y, s.w - start_w, s.h}
		if shell.hovered(s.ctx, r) && s.ctx.scroll_delta.y != 0 {
			app.ws_scroll += s.ctx.scroll_delta.y
			if abs(app.ws_scroll) >= 10 {
				down := app.ws_scroll > 0
				if config.ws_invert_scroll do down = !down
				if down do niri.focus_workspace_down()
				else do niri.focus_workspace_up()
				app.ws_scroll = 0
			}
		}
	}
}

ws_buttons :: proc(s: ^Strip, output: string, output_index: int) {
	color := theme.workspaces[output_index % len(theme.workspaces)] if len(theme.workspaces) > 0 else theme.primary
	list := niri.workspaces_on(output)
	n := 0
	for ws in list {
		n = max(n, ws.idx)
		name := ws.name
		if name == "" && ws.idx - 1 < len(config.ws_names) do name = config.ws_names[ws.idx - 1]
		if name == "" do name = fmt.tprint(ws.idx)
		fg := theme.danger if ws.is_urgent else theme.primary_text if ws.is_active else theme.text
		// the active one is wider, like ashell
		id := fmt.tprintf("ws%d", ws.id)
		pad := i32(shell.animate(s.ctx, fmt.tprintf("%s-pad", id), 12 if ws.is_active else 7, 160) + 0.5)
		c := item_button(s, name, fg, id, active = ws.is_active, fill = color if ws.is_active else {}, pad = pad)
		if .LEFT in c do niri.focus_workspace(ws.id)
	}
	if config.ws_filling && config.ws_max > n {
		for idx in n + 1 ..= config.ws_max {
			name := config.ws_names[idx - 1] if idx - 1 < len(config.ws_names) else fmt.tprint(idx)
			if .LEFT in item_button(s, name, theme.stronger, fmt.tprintf("wsf%s%d", output, idx)) {
				niri.focus_workspace_index(idx)
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Window title
// ---------------------------------------------------------------------------

mod_title :: proc(s: ^Strip) {
	fw := niri.focused_window()
	if fw == nil do return
	t := fw.app_id if config.title_mode == .Class else fw.title
	t = truncate_middle(t, config.title_max_len)
	// and in pixels: at most a third of the bar
	t = shell.fit_text(t, s.bar.win.size.x / 3, nil, .Middle)
	item_text(s, t, theme.text)
}

// "head…tail" when longer than n characters.
truncate_middle :: proc(s: string, n: int) -> string {
	if n <= 0 || strings.rune_count(s) <= n do return s
	runes := make([dynamic]rune, context.temp_allocator)
	for r in s do append(&runes, r)
	head := n / 2
	tail := n - head - 1
	b := strings.builder_make(context.temp_allocator)
	for r in runes[:head] do strings.write_rune(&b, r)
	strings.write_string(&b, "…")
	for r in runes[len(runes) - tail:] do strings.write_rune(&b, r)
	return strings.to_string(b)
}

truncate_end :: proc(s: string, n: int) -> string {
	if n <= 0 || strings.rune_count(s) <= n do return s
	b := strings.builder_make(context.temp_allocator)
	i := 0
	for r in s {
		if i == n - 1 do break
		strings.write_rune(&b, r)
		i += 1
	}
	strings.write_string(&b, "…")
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// System info
// ---------------------------------------------------------------------------

level_color :: proc(v, warn, alert: f32) -> mu.Color {
	if v >= alert do return theme.danger
	if v >= warn do return theme.warning
	return theme.text
}

mod_sysinfo :: proc(s: ^Strip) {
	items :: proc(s: ^Strip, _: rawptr) {
		st := &sysinfo.state
		for ind in config.indicators {
			switch ind {
			case .Cpu:
				v := st.cpu * 100
				item_text(s, fmt.tprintf("%s %.0f%%", ICON.cpu, v), level_color(v, config.cpu_warn, config.cpu_alert))
			case .Memory:
				v := pct(st.mem_used, st.mem_total)
				item_text(s, fmt.tprintf("%s %.0f%%", ICON.memory, v), level_color(v, config.mem_warn, config.mem_alert))
			case .MemorySwap:
				if st.swap_total == 0 do continue
				v := pct(st.swap_used, st.swap_total)
				item_text(s, fmt.tprintf("%s %.0f%%", ICON.swap, v), level_color(v, config.mem_warn, config.mem_alert))
			case .Disk:
				for d in st.disks {
					v := pct(d.used, d.total)
					item_text(s, fmt.tprintf("%s %s %.0f%%", ICON.disk, d.mount, v), level_color(v, config.disk_warn, config.disk_alert))
				}
			case .IpAddress:
				if st.ip != "" do item_text(s, fmt.tprintf("%s %s", ICON.ip, st.ip), theme.text)
			case .DownloadSpeed:
				item_text(s, fmt.tprintf("%s %s", ICON.download, rate_text(st.rx_bps)), theme.text)
			case .UploadSpeed:
				item_text(s, fmt.tprintf("%s %s", ICON.upload, rate_text(st.tx_bps)), theme.text)
			case .Temperature:
				if st.temp <= 0 do continue
				item_text(s, fmt.tprintf("%s %s", ICON.thermometer, temp_text(st.temp)), level_color(st.temp, config.temp_warn, config.temp_alert))
			}
		}
	}
	h := clickable(s, "mod:sysinfo", items, active = app.menu_kind == .SystemInfo)
	anchor(s, .SystemInfo, h)
	if .LEFT in h.clicks do menu_toggle(s.bar, .SystemInfo, center_x(h.rect))
}

pct :: proc(a, b: u64) -> f32 {return f32(f64(a) / f64(b) * 100) if b > 0 else 0}

rate_text :: proc(bps: f64) -> string {
	v, unit := sysinfo.format_bytes(bps)
	return fmt.tprintf("%.0f %s/s", v, unit) if v >= 10 || unit == "B" else fmt.tprintf("%.1f %s/s", v, unit)
}

// ---------------------------------------------------------------------------
// Keyboard layout
// ---------------------------------------------------------------------------

mod_layout :: proc(s: ^Strip) {
	if len(niri.state.keyboard_layouts) < 2 do return
	items :: proc(s: ^Strip, _: rawptr) {item_text(s, layout_label(niri.keyboard_layout()), theme.text)}
	h := clickable(s, "mod:layout", items)
	if .LEFT in h.clicks || h.scroll > 0 do niri.switch_layout_next()
	if .RIGHT in h.clicks || h.scroll < 0 do niri.switch_layout_prev()
}

layout_label :: proc(name: string) -> string {
	for l in config.layout_labels do if l.name == name do return l.label
	return name
}

// ---------------------------------------------------------------------------
// Tray
// ---------------------------------------------------------------------------

tray_visible :: proc(it: ^tray.Item) -> bool {
	if it.status == .Passive do return false
	for re in app.tray_block {
		if _, ok := regex.match(re, it.id, context.temp_allocator); ok do return false
		if _, ok := regex.match(re, it.title, context.temp_allocator); ok do return false
	}
	return true
}

mod_tray :: proc(s: ^Strip) {
	ICON_SIZE :: 16
	for it, i in tray.state.items {
		if !tray_visible(it) do continue
		r := advance(s, ICON_SIZE + 12)
		if s.measuring do continue
		inner := mu.Rect{r.x, r.y + 2, r.w, r.h - 4}
		c := hit(s.ctx, inner, fmt.tprintf("tray:%s", it.key), active = app.menu_kind == .Tray && app.tray_key == it.key)
		ir := shell.center(r, ICON_SIZE, ICON_SIZE)
		if img := tray.icon(it); img != 0 {
			shell.image(s.ctx, ir, img)
		} else {
			name := it.title if it.title != "" else it.id
			initial := "?"
			for _, at in name { // the first character, which may be several bytes
				initial = name
				if at > 0 {
					initial = name[:at]
					break
				}
			}
			shell.label(s.ctx, r, initial, theme.text)
		}
		if it.status == .Needs_Attention {
			shell.set_radius(s.ctx, config.radius / 2)
			mu.draw_rect(s.ctx, {ir.x + ir.w - 3, ir.y - 1, 6, 6}, theme.danger)
			shell.set_radius(s.ctx, -1)
		}
		switch {
		case .LEFT in c:
			if tray.has_menu(it) do tray_menu_open(s.bar, it, center_x(r))
			else do tray.activate(it)
		case .RIGHT in c:
			if tray.has_menu(it) && !it.item_is_menu do tray.activate(it)
			else if tray.has_menu(it) do tray_menu_open(s.bar, it, center_x(r))
		case .MIDDLE in c:
			tray.secondary_activate(it)
		}
		_ = i
	}
}

// ---------------------------------------------------------------------------
// Tempo: clock (+ weather)
// ---------------------------------------------------------------------------

mod_tempo :: proc(s: ^Strip) {
	items :: proc(s: ^Strip, _: rawptr) {
		if weather.state.ok {
			c := &weather.state.current
			item_text(s, fmt.tprintf("%s %.0f°", weather_icon(c.code, c.is_day), c.temp), theme.text)
		}
		f := config.clock_formats[app.format_idx % len(config.clock_formats)] if len(config.clock_formats) > 0 else "%H:%M"
		item_text(s, strftime(f, local_now()), theme.text)
		if len(app.zones) > 1 do item_text(s, app.zone_names[app.zone_idx], theme.dim, app.small, pad = 3)
	}
	h := clickable(s, "mod:tempo", items, active = app.menu_kind == .Tempo)
	anchor(s, .Tempo, h)
	if .LEFT in h.clicks {
		app.cal_offset = 0
		menu_toggle(s.bar, .Tempo, center_x(h.rect))
	}
	if .RIGHT in h.clicks && len(config.clock_formats) > 0 {
		app.format_idx = (app.format_idx + 1) % len(config.clock_formats)
	}
	if h.scroll != 0 && len(app.zones) > 1 {
		app.zone_idx = (app.zone_idx + len(app.zones) + int(h.scroll)) % len(app.zones)
	}
}

weather_icon :: proc(code: int, day := true) -> string {
	switch code {
	case 0, 1:                      return ICON.sunny if day else ICON.night
	case 2:                         return ICON.partly_cloudy
	case 3:                         return ICON.cloudy
	case 45, 48:                    return ICON.fog
	case 51, 53, 55, 56, 57, 61, 63, 80, 81: return ICON.rain
	case 65, 66, 67, 82:            return ICON.pouring
	case 71, 73, 75, 77, 85, 86:    return ICON.snowy
	case 95, 96, 99:                return ICON.lightning
	}
	return ICON.cloudy
}

// ---------------------------------------------------------------------------
// Privacy
// ---------------------------------------------------------------------------

mod_privacy :: proc(s: ^Strip) {
	if len(audio.state.recording) > 0 do item_text(s, ICON.mic, theme.warning, pad = 4)
	if privacy.state.camera do item_text(s, ICON.webcam, theme.warning, pad = 4)
	if niri.state.casts > 0 do item_text(s, ICON.screen_share, theme.warning, pad = 4)
}

// ---------------------------------------------------------------------------
// Settings indicators
// ---------------------------------------------------------------------------

mod_settings :: proc(s: ^Strip) {
	items :: proc(s: ^Strip, _: rawptr) {
		start := s.w
		for ind in config.settings_indicators {
			switch ind {
			case .IdleInhibitor:
				if app.idle_inhibit do item_text(s, ICON.coffee, theme.warning, pad = 4)
			case .PowerProfile:
				switch power.state.active_profile {
				case "performance": item_text(s, ICON.speedometer, theme.danger, pad = 4)
				case "power-saver": item_text(s, ICON.leaf, theme.success, pad = 4)
				}
			case .Audio:
				if d := audio.default_sink(); d != nil do item_text(s, volume_icon(d), theme.text, pad = 4)
			case .Microphone:
				if d := audio.default_source(); d != nil && d.mute do item_text(s, ICON.mic_off, theme.dim, pad = 4)
			case .Bluetooth:
				if bluetooth.state.powered {
					item_text(s, ICON.bt_connected if bluetooth.connected_count() > 0 else ICON.bt, theme.text, pad = 4)
				}
			case .Network:
				item_text(s, network_icon(), theme.text, pad = 4)
			case .Vpn:
				if network.vpn_active() do item_text(s, ICON.vpn, theme.warning, pad = 4)
			case .Battery:
				battery_item(s)
			case .Brightness:
				if power.state.has_backlight do item_text(s, fmt.tprintf("%s %d%%", ICON.brightness, int(power.state.brightness * 100 + 0.5)), theme.text, pad = 4)
			case .PeripheralBattery:
				for p in power.state.peripherals {
					col := theme.danger if p.percent < 15 else theme.text
					item_text(s, fmt.tprintf("%s %.0f%%", peripheral_icon(p.kind), p.percent), col, pad = 4)
				}
			}
		}
		if s.w == start do item_text(s, ICON.cog, theme.text, pad = 4)
	}
	h := clickable(s, "mod:settings", items, active = app.menu_kind == .Settings)
	anchor(s, .Settings, h)
	if .LEFT in h.clicks {
		settings_reset()
		menu_toggle(s.bar, .Settings, center_x(h.rect))
	}
	if h.scroll != 0 {
		audio.change_volume(.Sink, -config.volume_step * f32(h.scroll), config.max_volume)
	}
}

volume_icon :: proc(d: ^audio.Device) -> string {
	if d.mute || d.volume <= 0 do return ICON.volume_off
	if d.volume < 0.34 do return ICON.volume_low
	if d.volume < 0.67 do return ICON.volume_medium
	return ICON.volume_high
}

network_icon :: proc() -> string {
	st := &network.state
	if st.airplane do return ICON.airplane
	if st.wired do return ICON.ethernet
	if st.wifi_ssid != "" do return ICON.wifi[clamp(st.wifi_signal / 25, 0, 3)]
	return ICON.wifi_off
}

battery_icon :: proc() -> string {
	b := &power.state.battery
	if b.state == .Charging do return ICON.battery_charging
	if b.state == .Full do return ICON.battery[10]
	if b.percent < 5 do return ICON.battery_alert
	return ICON.battery[clamp(int(b.percent + 5) / 10, 0, 10)]
}

battery_color :: proc() -> mu.Color {
	b := &power.state.battery
	if b.state == .Charging do return theme.success
	if b.percent < 10 do return theme.danger
	if b.percent < 20 do return theme.warning
	return theme.text
}

battery_item :: proc(s: ^Strip) {
	b := &power.state.battery
	if !b.present do return
	if config.battery_hide_when_full && b.state == .Full do return
	col := battery_color()
	switch config.battery_format {
	case .Icon:              item_text(s, battery_icon(), col, pad = 4)
	case .Percentage:        item_text(s, fmt.tprintf("%.0f%%", b.percent), col, pad = 4)
	case .IconAndPercentage: item_text(s, fmt.tprintf("%s %.0f%%", battery_icon(), b.percent), col, pad = 4)
	case .IconAndTime:
		t := duration_text(b.time_left)
		item_text(s, fmt.tprintf("%s %s", battery_icon(), t if t != "" else fmt.tprintf("%.0f%%", b.percent)), col, pad = 4)
	}
}

peripheral_icon :: proc(k: power.Peripheral_Kind) -> string {
	switch k {
	case .Mouse:      return ICON.mouse
	case .Keyboard:   return ICON.keyboard
	case .Headphones: return ICON.headphones
	case .Gamepad:    return ICON.gamepad
	case .Phone:      return ICON.phone
	case .Pen:        return ICON.pen
	case .Touchpad:   return ICON.touchpad
	case .Other:
	}
	return ICON.battery[8]
}

// ---------------------------------------------------------------------------
// Media player
// ---------------------------------------------------------------------------

mod_media :: proc(s: ^Strip) {
	p := mpris.active()
	if p == nil || (p.title == "" && p.artist == "") do return
	items :: proc(s: ^Strip, user: rawptr) {
		p := cast(^mpris.Player)user
		text := p.title if p.artist == "" else fmt.tprintf("%s - %s", p.artist, p.title)
		item_text(s, fmt.tprintf("%s %s", ICON.pause if p.status == .Playing else ICON.play, truncate_end(text, config.media_max_len)), theme.text)
	}
	h := clickable(s, "mod:media", items, p, active = app.menu_kind == .Media)
	anchor(s, .Media, h)
	if .LEFT in h.clicks do media_action(s.bar, config.media_left, p, h.rect)
	if .MIDDLE in h.clicks do media_action(s.bar, config.media_middle, p, h.rect)
	if .RIGHT in h.clicks do media_action(s.bar, config.media_right, p, h.rect)
	if h.scroll != 0 && config.media_scroll_volume && p.volume >= 0 {
		mpris.set_volume(p, p.volume - 0.05 * f32(h.scroll))
	}
}

media_action :: proc(bar: ^Bar, a: Media_Action, p: ^mpris.Player, r: mu.Rect) {
	switch a {
	case .None:
	case .Menu:      menu_toggle(bar, .Media, center_x(r))
	case .Prev:      mpris.previous(p)
	case .PlayPause: mpris.play_pause(p)
	case .Next:      mpris.next(p)
	}
}

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

mod_notifications :: proc(s: ^Strip) {
	items :: proc(s: ^Strip, _: rawptr) {
		n := len(notifd.state.items)
		icon := ICON.bell_off if notifd.state.dnd || !app.notif_ok else ICON.bell
		item_text(s, icon, theme.text if app.notif_ok else theme.dim, pad = 4)
		if n > 0 do item_text(s, fmt.tprint(n), theme.primary, app.bold, pad = 2)
	}
	h := clickable(s, "mod:notifications", items, active = app.menu_kind == .Notifications)
	anchor(s, .Notifications, h)
	if .LEFT in h.clicks do menu_toggle(s.bar, .Notifications, center_x(h.rect))
	if .RIGHT in h.clicks && app.notif_ok {
		notifd.state.dnd = !notifd.state.dnd
		shell.redraw_all()
	}
}

// ---------------------------------------------------------------------------
// Updates
// ---------------------------------------------------------------------------

mod_updates :: proc(s: ^Strip) {
	if config.updates_check_cmd == "" do return
	items :: proc(s: ^Strip, _: rawptr) {
		if upd.checking && len(upd.list) == 0 {
			item_text(s, ICON.refresh, theme.dim, pad = 4)
		} else if len(upd.list) > 0 {
			item_text(s, fmt.tprintf("%s %d", ICON.pkg, len(upd.list)), theme.warning)
		} else {
			item_text(s, ICON.check, theme.success, pad = 4)
		}
	}
	h := clickable(s, "mod:updates", items, active = app.menu_kind == .Updates)
	anchor(s, .Updates, h)
	if .LEFT in h.clicks do menu_toggle(s.bar, .Updates, center_x(h.rect))
}

// ---------------------------------------------------------------------------
// Custom modules
// ---------------------------------------------------------------------------

mod_custom :: proc(s: ^Strip, name: string) {
	cm := custom_find(name)
	if cm == nil do return
	items :: proc(s: ^Strip, user: rawptr) {
		cm := cast(^Custom_State)user
		icon := custom_icon(cm)
		text := cm.text
		col := theme.text
		if icon != "" && text != "" do item_text(s, fmt.tprintf("%s %s", icon, text), col)
		else if icon != "" do item_text(s, icon, col, pad = 4)
		else do item_text(s, text, col)
		if cm.alert {
			r := mu.Rect{s.x + s.w - 6, s.y + 4, 6, 6}
			if !s.measuring {
				shell.set_radius(s.ctx, config.radius / 2)
				mu.draw_rect(s.ctx, r, theme.danger)
				shell.set_radius(s.ctx, -1)
			}
		}
	}
	if cm.def.kind == .Text {
		items(s, cm)
		return
	}
	h := clickable(s, fmt.tprintf("mod:custom:%s", name), items, cm)
	if .LEFT in h.clicks do run_cmd(cm.def.command)
	if .RIGHT in h.clicks do run_cmd(cm.def.on_right_click)
	if .MIDDLE in h.clicks do run_cmd(cm.def.on_middle_click)
	if h.scroll < 0 do run_cmd(cm.def.on_scroll_up)
	if h.scroll > 0 do run_cmd(cm.def.on_scroll_down)
}
