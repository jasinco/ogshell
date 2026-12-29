package ogbar

// The settings panel: battery and session buttons, sliders (volume,
// microphone, brightness, keyboard backlight), quick toggles (Wi-Fi,
// Bluetooth, VPN, power profile, idle inhibitor, airplane mode, do not
// disturb, custom buttons), and the sub-pages behind their chevrons.

import "core:fmt"
import "core:strings"

import mu "vendor:microui"

import "../../shell"
import "../../shell/audio"
import "../../shell/bluetooth"
import "../../shell/network"
import "../../shell/notifd"
import "../../shell/power"

Sub :: enum {None, Sinks, Sources, Wifi, Bluetooth, Vpn, Power}

settings: struct {
	sub:       Sub,
	pw_ssid:   string,    // asking for this network's password
	pw:        [128]u8,
	pw_len:    int,
	status:    string,    // last connect result
	custom_on: [dynamic]bool,
	vol, mic, bright, kbd: Throttle,
}

settings_reset :: proc() {
	settings.sub = .None
	delete(settings.pw_ssid)
	settings.pw_ssid = ""
	for &b in settings.pw do b = 0
	settings.pw_len = 0
	delete(settings.status)
	settings.status = ""
}

// Enter in the password field connects.
settings_enter :: proc() -> bool {
	if settings.sub != .Wifi || settings.pw_ssid == "" || settings.pw_len == 0 do return false
	wifi_connect(settings.pw_ssid, string(settings.pw[:settings.pw_len]))
	return true
}

draw_settings :: proc(c: ^Col, w: ^shell.Window) {
	if settings.sub != .None {
		draw_sub(c)
		return
	}
	draw_header(c)
	draw_sliders(c)
	line(c)
	draw_toggles(c)
}

// --- header: battery, lock, power ------------------------------------------

draw_header :: proc(c: ^Col) {
	r := next(c, 32)
	b := &power.state.battery
	if b.present {
		t := fmt.tprintf("%s  %.0f%%", battery_icon(), b.percent)
		left := duration_text(b.time_left)
		switch b.state {
		case .Charging:    if left != "" do t = fmt.tprintf("%s  ·  full in %s", t, left)
		case .Discharging: if left != "" do t = fmt.tprintf("%s  ·  %s left", t, left)
		case .Full:        t = fmt.tprintf("%s  ·  full", t)
		case .Unknown, .Empty, .Pending_Charge, .Pending_Discharge:
		}
		shell.label(c.ctx, r, t, battery_color(), opt = {})
	}
	bw: i32 = 32
	x := r.x + r.w - bw
	if .LEFT in hit(c.ctx, {x, r.y, bw, r.h}, "set-power", fill = theme.neutral) do settings.sub = .Power
	shell.label(c.ctx, {x, r.y, bw, r.h}, ICON.power, theme.text)
	if config.lock_cmd != "" {
		x -= bw + 6
		if .LEFT in hit(c.ctx, {x, r.y, bw, r.h}, "set-lock", fill = theme.neutral) {
			menu_close()
			run_cmd(config.lock_cmd)
			return
		}
		shell.label(c.ctx, {x, r.y, bw, r.h}, ICON.lock, theme.text)
	}
	if b.present && (b.health > 0 || b.cycles >= 0) {
		parts := make([dynamic]string, context.temp_allocator)
		if b.health > 0 do append(&parts, fmt.tprintf("health %.0f%%", b.health))
		if b.cycles >= 0 do append(&parts, fmt.tprintf("%d cycles", b.cycles))
		if b.rate > 0.1 do append(&parts, fmt.tprintf("%.1f W", b.rate))
		shell.label(c.ctx, next(c, 16), strings.join(parts[:], "  ·  ", context.temp_allocator), theme.dim, app.small, opt = {})
	}
	for p in power.state.peripherals {
		kv(c, fmt.tprintf("%s  %s", peripheral_icon(p.kind), p.name), fmt.tprintf("%.0f%%", p.percent))
	}
}

// --- sliders -----------------------------------------------------------------

slider_row :: proc(c: ^Col, id, icon: string, value: ^f32, hi: f32, on_icon: proc(), chevron: bool) -> (changed: bool, open_sub: bool) {
	r := next(c, 30)
	ir := mu.Rect{r.x, r.y, 30, r.h}
	if on_icon != nil && .LEFT in hit(c.ctx, ir, fmt.tprintf("%s-icon", id)) do on_icon()
	shell.label(c.ctx, ir, icon, theme.text)
	sw := r.w - 36 - (34 if chevron else 0) - 40
	sr := mu.Rect{r.x + 36, r.y + 3, sw, r.h - 6}
	changed = shell.slider(c.ctx, sr, value, 0, hi, id, theme.strong, theme.primary, 0.05)
	shell.label(c.ctx, {sr.x + sr.w, r.y, 40, r.h}, fmt.tprintf("%d%%", int(value^ * 100 + 0.5)), theme.dim, app.small)
	if chevron {
		cr := mu.Rect{r.x + r.w - 30, r.y, 30, r.h}
		open_sub = .LEFT in hit(c.ctx, cr, fmt.tprintf("%s-more", id))
		shell.label(c.ctx, cr, ICON.chevron_right, theme.text)
	}
	return
}

draw_sliders :: proc(c: ^Col) {
	if d := audio.default_sink(); d != nil {
		v := d.volume
		changed, sub := slider_row(c, "vol", volume_icon(d), &v, config.max_volume, proc() {audio.toggle_mute(.Sink)}, len(audio.state.sinks) > 1 || config.audio_sinks_more_cmd != "")
		if changed {
			d.volume = v
			throttle(&settings.vol, d.name, v, proc(k: string, v: f32) {audio.set_volume(.Sink, k, v)})
		}
		if sub do settings.sub = .Sinks
	}
	if d := audio.default_source(); d != nil {
		v := d.volume
		changed, sub := slider_row(c, "mic", ICON.mic_off if d.mute else ICON.mic, &v, 1, proc() {audio.toggle_mute(.Source)}, len(audio.state.sources) > 1 || config.audio_sources_more_cmd != "")
		if changed {
			d.volume = v
			throttle(&settings.mic, d.name, v, proc(k: string, v: f32) {audio.set_volume(.Source, k, v)})
		}
		if sub do settings.sub = .Sources
	}
	if power.state.has_backlight {
		v := power.state.brightness
		if changed, _ := slider_row(c, "bright", ICON.brightness, &v, 1, nil, false); changed {
			power.state.brightness = v
			throttle(&settings.bright, "", v, proc(_: string, v: f32) {power.set_brightness(v)})
		}
	}
	if power.state.kbd_available && config.keyboard_backlight_slider {
		v := power.state.kbd_brightness
		if changed, _ := slider_row(c, "kbd", ICON.keyboard, &v, 1, nil, false); changed {
			power.state.kbd_brightness = v
			throttle(&settings.kbd, "", v, proc(_: string, v: f32) {power.set_kbd_brightness(v)})
		}
	}
}

// --- quick toggles -----------------------------------------------------------

Tile :: struct {
	id, icon, title, detail: string,
	on, chevron:             bool,
}

// Two per row. Returns (clicked, chevron clicked).
tile :: proc(c: ^Col, t: Tile, col: ^int, row: ^mu.Rect) -> (bool, bool) {
	if col^ == 0 do row^ = next(c, 48)
	gap: i32 = 8
	tw := (row.w - gap) / 2
	r := mu.Rect{row.x + i32(col^) * (tw + gap), row.y, tw, row.h}
	col^ = (col^ + 1) % 2
	main := r
	if t.chevron do main.w -= 30
	fill := theme.primary if t.on else theme.neutral
	fg := theme.primary_text if t.on else theme.text
	shell.set_radius(c.ctx, config.radius * 5 / 3)
	mu.draw_rect(c.ctx, r, fill)
	shell.set_radius(c.ctx, -1)
	clicked := .LEFT in hit(c.ctx, main, t.id)
	shell.label(c.ctx, {r.x + 6, r.y, 28, r.h}, t.icon, fg, app.big)
	tx := r.x + 38
	tw2 := main.w - 42
	if t.detail != "" {
		shell.label(c.ctx, {tx, r.y + 5, tw2, 20}, shell.fit_text(t.title, tw2, app.bold), fg, app.bold, opt = {})
		shell.label(c.ctx, {tx, r.y + 24, tw2, 18}, shell.fit_text(t.detail, tw2, app.small), fg, app.small, opt = {})
	} else {
		shell.label(c.ctx, {tx, r.y, tw2, r.h}, shell.fit_text(t.title, tw2, app.bold), fg, app.bold, opt = {})
	}
	more := false
	if t.chevron {
		cr := mu.Rect{r.x + r.w - 30, r.y, 30, r.h}
		more = .LEFT in hit(c.ctx, cr, fmt.tprintf("%s-more", t.id))
		shell.label(c.ctx, cr, ICON.chevron_right, fg)
	}
	return clicked, more
}

draw_toggles :: proc(c: ^Col) {
	col := 0
	row: mu.Rect
	net := &network.state

	if net.available && net.wifi_device != "" {
		detail := net.wifi_ssid if net.wifi_ssid != "" else "Off" if !net.wifi_enabled else "Connecting…" if net.connecting else "Not connected"
		on, more := tile(c, {"t-wifi", ICON.wifi[3] if net.wifi_enabled else ICON.wifi_off, "Wi-Fi", detail, net.wifi_enabled, true}, &col, &row)
		if on do network.set_wifi(!net.wifi_enabled)
		if more {
			settings.sub = .Wifi
			network.scan()
		}
	}
	if net.wired do tile(c, {"t-eth", ICON.ethernet, "Wired", "Connected", true, false}, &col, &row)
	if len(net.vpns) > 0 {
		active := ""
		for v in net.vpns do if v.active do active = v.name
		on, more := tile(c, {"t-vpn", ICON.vpn, "VPN", active if active != "" else "Off", active != "", true}, &col, &row)
		if on {
			if active != "" do network.set_vpn(active, false)
			else if len(net.vpns) == 1 do network.set_vpn(net.vpns[0].name, true)
			else do settings.sub = .Vpn
		}
		if more do settings.sub = .Vpn
	}
	bt := &bluetooth.state
	if bt.available {
		n := bluetooth.connected_count()
		detail := "Off" if !bt.powered else fmt.tprintf("%d connected", n) if n > 0 else "On"
		on, more := tile(c, {"t-bt", ICON.bt_connected if n > 0 else ICON.bt if bt.powered else ICON.bt_off, "Bluetooth", detail, bt.powered, true}, &col, &row)
		if on do bluetooth.set_powered(!bt.powered)
		if more do settings.sub = .Bluetooth
	}
	if power.state.active_profile != "" {
		icon := ICON.speedometer if power.state.active_profile == "performance" else ICON.leaf if power.state.active_profile == "power-saver" else ICON.flash
		if on, _ := tile(c, {"t-pp", icon, "Power profile", profile_name(power.state.active_profile), power.state.active_profile != "balanced", false}, &col, &row); on {
			power.next_profile()
		}
	}
	if shell.idle_inhibit_supported() && !config.remove_idle_btn {
		if on, _ := tile(c, {"t-idle", ICON.coffee, "Idle inhibitor", "On" if app.idle_inhibit else "Off", app.idle_inhibit, false}, &col, &row); on {
			set_idle_inhibit(!app.idle_inhibit)
		}
	}
	if !config.remove_airplane_btn {
		if on, _ := tile(c, {"t-air", ICON.airplane, "Airplane mode", "", net.airplane, false}, &col, &row); on {
			network.set_airplane(!net.airplane)
		}
	}
	if app.notif_ok && !config.remove_dnd_btn {
		if on, _ := tile(c, {"t-dnd", ICON.bell_off, "Do not disturb", "", notifd.state.dnd, false}, &col, &row); on {
			notifd.state.dnd = !notifd.state.dnd
		}
	}
	for b, i in config.custom_buttons {
		for len(settings.custom_on) <= i do append(&settings.custom_on, false)
		if on, _ := tile(c, {fmt.tprintf("t-c%d", i), b.icon, b.name, "", settings.custom_on[i], false}, &col, &row); on {
			run_cmd(b.command)
			if b.status_command != "" {
				settings.custom_on[i] = !settings.custom_on[i] // until the status check says otherwise
				custom_button_status(i)
			}
		}
	}
}

profile_name :: proc(p: string) -> string {
	switch p {
	case "power-saver": return "Power saver"
	case "balanced":    return "Balanced"
	case "performance": return "Performance"
	}
	return p
}

// Re-reads each custom button's on/off state (exit status of status_command).
custom_buttons_refresh :: proc() {
	for _, i in config.custom_buttons do custom_button_status(i)
}

custom_button_status :: proc(i: int) {
	b := config.custom_buttons[i]
	if b.status_command == "" do return
	for len(settings.custom_on) <= i do append(&settings.custom_on, false)
	shell.run_capture({"/bin/sh", "-c", b.status_command}, proc(out: string, code: int, user: rawptr) {
		i := int(uintptr(user))
		if i < len(settings.custom_on) do settings.custom_on[i] = code == 0
		shell.redraw_all()
	}, rawptr(uintptr(i)))
}

// --- sub-pages ---------------------------------------------------------------

sub_header :: proc(c: ^Col, title: string, right_icon := "", right_id := "") -> bool {
	r := next(c, 30)
	if .LEFT in hit(c.ctx, {r.x, r.y, 30, r.h}, "sub-back") {
		settings_reset()
		return false
	}
	shell.label(c.ctx, {r.x, r.y, 30, r.h}, ICON.chevron_left, theme.text)
	shell.label(c.ctx, {r.x + 36, r.y, r.w - 72, r.h}, title, theme.text, app.big, opt = {})
	clicked := false
	if right_icon != "" {
		rr := mu.Rect{r.x + r.w - 30, r.y, 30, r.h}
		clicked = .LEFT in hit(c.ctx, rr, right_id)
		shell.label(c.ctx, rr, right_icon, theme.text)
	}
	line(c)
	return clicked
}

draw_sub :: proc(c: ^Col) {
	c.gap = 2
	defer c.gap = 6
	switch settings.sub {
	case .None:
	case .Sinks, .Sources:
		k: audio.Kind = .Sink if settings.sub == .Sinks else .Source
		sub_header(c, "Output" if k == .Sink else "Input")
		list := audio.state.sinks[:] if k == .Sink else audio.state.sources[:]
		def := audio.state.default_sink if k == .Sink else audio.state.default_source
		for d, i in list {
			icon := ICON.speaker if k == .Sink else ICON.mic
			if strings.contains(d.icon, "headset") || strings.contains(d.icon, "headphone") do icon = ICON.headphones
			if .LEFT in menu_row(c, fmt.tprintf("dev%d", i), icon, d.description, ICON.check if d.name == def else "", active = d.name == def, enabled = d.available) {
				audio.set_default(k, d.name, config.audio_sink_post_switch_cmd if k == .Sink else config.audio_source_post_switch_cmd)
			}
		}
		more := config.audio_sinks_more_cmd if k == .Sink else config.audio_sources_more_cmd
		if more != "" {
			line(c)
			if .LEFT in menu_row(c, "dev-more", ICON.cog, "More…") {menu_close(); run_cmd(more)}
		}

	case .Wifi:
		net := &network.state
		if sub_header(c, "Wi-Fi", ICON.refresh, "wifi-scan") do network.scan()
		if net.scanning && len(net.aps) == 0 do menu_row(c, "wifi-scanning", "", "Scanning…", enabled = false)
		for ap, i in net.aps {
			if i == 12 do break
			detail := ICON.check if ap.in_use else ICON.lock if ap.secure && !ap.known else ""
			icon := ICON.wifi[clamp(ap.signal / 25, 0, 3)]
			if .LEFT in menu_row(c, fmt.tprintf("ap%d", i), icon, ap.ssid, detail, active = ap.in_use) {
				if ap.in_use {
					network.disconnect()
				} else if ap.secure && !ap.known {
					delete(settings.pw_ssid)
					settings.pw_ssid = strings.clone(ap.ssid)
					settings.pw_len = 0
				} else {
					wifi_connect(ap.ssid, "")
				}
			}
			if settings.pw_ssid == ap.ssid && !ap.in_use do draw_password(c)
		}
		if settings.status != "" do shell.label(c.ctx, next(c, 18), settings.status, theme.warning, app.small, opt = {})
		if config.wifi_more_cmd != "" {
			line(c)
			if .LEFT in menu_row(c, "wifi-more", ICON.cog, "More…") {menu_close(); run_cmd(config.wifi_more_cmd)}
		}

	case .Vpn:
		sub_header(c, "VPN")
		for v, i in network.state.vpns {
			if .LEFT in menu_row(c, fmt.tprintf("vpn%d", i), ICON.vpn, v.name, "on" if v.active else "", active = v.active) {
				network.set_vpn(v.name, !v.active)
			}
		}
		if config.vpn_more_cmd != "" {
			line(c)
			if .LEFT in menu_row(c, "vpn-more", ICON.cog, "More…") {menu_close(); run_cmd(config.vpn_more_cmd)}
		}

	case .Bluetooth:
		bt := &bluetooth.state
		sub_header(c, "Bluetooth")
		if !bt.powered do menu_row(c, "bt-off", ICON.bt_off, "Bluetooth is off", enabled = false)
		else if len(bt.devices) == 0 do menu_row(c, "bt-none", ICON.bt, "No paired devices", enabled = false)
		for d, i in bt.devices {
			if !bt.powered do break
			detail := fmt.tprintf("%d%%", d.battery) if d.battery >= 0 && d.connected else "connected" if d.connected else ""
			if .LEFT in menu_row(c, fmt.tprintf("bt%d", i), bt_icon(d.icon), d.name, detail, active = d.connected) {
				if d.connected do bluetooth.disconnect(d.path)
				else do bluetooth.connect(d.path)
			}
		}
		if config.bluetooth_more_cmd != "" {
			line(c)
			if .LEFT in menu_row(c, "bt-more", ICON.cog, "More…") {menu_close(); run_cmd(config.bluetooth_more_cmd)}
		}

	case .Power:
		sub_header(c, "Power")
		Entry :: struct {icon, label, cmd: string}
		entries := [?]Entry{
			{ICON.lock, "Lock", config.lock_cmd},
			{ICON.sleep, "Suspend", config.suspend_cmd},
			{ICON.snowflake, "Hibernate", config.hibernate_cmd},
			{ICON.restart, "Reboot", config.reboot_cmd},
			{ICON.power, "Shut down", config.shutdown_cmd},
			{ICON.logout, "Log out", config.logout_cmd},
		}
		for e, i in entries {
			if e.cmd == "" do continue
			if .LEFT in menu_row(c, fmt.tprintf("pw%d", i), e.icon, e.label) {
				menu_close()
				run_cmd(e.cmd)
				return
			}
		}
	}
}

bt_icon :: proc(kind: string) -> string {
	switch {
	case strings.has_prefix(kind, "audio"):       return ICON.headphones
	case kind == "input-mouse":                   return ICON.mouse
	case kind == "input-keyboard":                return ICON.keyboard
	case kind == "input-gaming":                  return ICON.gamepad
	case kind == "phone":                         return ICON.phone
	}
	return ICON.bt
}

// A password field that never draws the password: only dots. (microui's
// textbox draws its text in the text pass, above any cover.)
draw_password :: proc(c: ^Col) {
	r := next(c, 30)
	ctx := c.ctx
	for ch in strings.to_string(ctx.text_input) {
		bytes, n := utf8_bytes(ch)
		if settings.pw_len + n <= len(settings.pw) {
			copy(settings.pw[settings.pw_len:], bytes[:n])
			settings.pw_len += n
		}
	}
	if .BACKSPACE in ctx.key_pressed_bits && settings.pw_len > 0 {
		// drop the last UTF-8 character
		i := settings.pw_len - 1
		for i > 0 && settings.pw[i] & 0xc0 == 0x80 do i -= 1
		for &b in settings.pw[i:settings.pw_len] do b = 0
		settings.pw_len = i
	}
	tw := r.w - 90
	fr := mu.Rect{r.x + 8, r.y, tw, r.h}
	shell.set_radius(ctx, config.radius)
	mu.draw_rect(ctx, fr, theme.weak)
	shell.set_radius(ctx, -1)
	n := strings.rune_count(string(settings.pw[:settings.pw_len]))
	shell.label(ctx, {fr.x + 6, r.y, tw - 12, r.h}, strings.repeat("•", n, context.temp_allocator) if n > 0 else "Password", theme.text if n > 0 else theme.dim, opt = {})
	br := mu.Rect{r.x + r.w - 76, r.y, 76, r.h}
	if .LEFT in hit(ctx, br, "wifi-pw-go", fill = theme.primary) && settings.pw_len > 0 {
		wifi_connect(settings.pw_ssid, string(settings.pw[:settings.pw_len]))
	}
	shell.label(ctx, br, "Connect", theme.primary_text)
}

utf8_bytes :: proc(r: rune) -> ([4]u8, int) {
	b: [4]u8
	c := u32(r)
	switch {
	case c < 0x80:
		b[0] = u8(c); return b, 1
	case c < 0x800:
		b[0] = u8(0xc0 | c >> 6); b[1] = u8(0x80 | c & 0x3f); return b, 2
	case c < 0x10000:
		b[0] = u8(0xe0 | c >> 12); b[1] = u8(0x80 | (c >> 6) & 0x3f); b[2] = u8(0x80 | c & 0x3f); return b, 3
	}
	b[0] = u8(0xf0 | c >> 18); b[1] = u8(0x80 | (c >> 12) & 0x3f); b[2] = u8(0x80 | (c >> 6) & 0x3f); b[3] = u8(0x80 | c & 0x3f)
	return b, 4
}

wifi_connect :: proc(ssid, password: string) {
	delete(settings.status)
	settings.status = strings.clone(fmt.tprintf("Connecting to %s…", ssid))
	network.connect(ssid, password, proc(ok: bool, msg: string) {
		delete(settings.status)
		settings.status = "" if ok else strings.clone(msg)
		if ok {
			delete(settings.pw_ssid)
			settings.pw_ssid = ""
			settings.pw_len = 0
		}
		shell.redraw_all()
	})
	// forget the typed password right away (it is already in the D-Bus message)
	for &b in settings.pw do b = 0
	settings.pw_len = 0
}
