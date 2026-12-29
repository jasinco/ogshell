package main

// The locker's state, keys and drawing.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import "core:unicode/utf8"

import mu "vendor:microui"

import xkb "../../bindings/xkbcommon"
import "../../shell"
import "../../shell/pam"

st: struct {
	password:  [pam.MAX_PASSWORD]u8, // locked in memory, erased as soon as it is used
	len:       int,
	runes:     int,

	check:     ^pam.Check, // being checked
	again:     bool,       // Enter was pressed meanwhile
	waiting:   bool,       // a check was given up: the next one must wait
	accepted:  bool,       // correct, but the compositor hasn't confirmed the lock yet
	message:   string,     // why it was refused
	shakes:    int,        // refused attempts of this process, for the animation

	ended:     bool,       // the session is unlocked
	refused:   bool,       // it could not be locked

	tz:        ^datetime.TZ_Region,
	minute:    i64,
	battery:   string,
}

fonts: struct {
	clock, date, normal, small: mu.Font,
}

W :: 560 // the area that is drawn in, centred
H :: 480

// PAM makes a wrong password take about this long. Giving up on the check with
// Esc must not be a way around that, or passwords could be tried much faster.
GIVE_UP_DELAY :: 2 * time.Second

setup :: proc() {
	st.tz, _ = timezone.region_load("local")
	fonts.clock = shell.font_create(fmt.tprintf("%s:weight=bold", strings.split(config.font, ",", context.temp_allocator)[0]), 96)
	fonts.date = shell.font_create(config.font, 20)
	fonts.normal = shell.font_create(config.font, 15)
	fonts.small = shell.font_create(config.font, 13)
	battery_read()

	ok := shell.session_lock({
		window   = {draw = draw, key = on_key, background = {config.bg.r, config.bg.g, config.bg.b, 255}},
		locked   = on_locked,
		finished = proc(was_locked: bool) {
			if was_locked {
				st.ended = true
			} else {
				fmt.eprintln("oglock: the compositor refused to lock (is another locker running?)")
				st.refused = true
			}
			shell.quit()
		},
	})
	if !ok {
		fmt.eprintln("oglock: the compositor does not support ext-session-lock-v1")
		st.refused = true
		shell.quit()
		return
	}

	// every second, not every minute: after a suspend the clock must be right
	shell.timer_start(time.Second, proc(t: ^shell.Timer) {
		m := time.to_unix_seconds(time.now()) / 60
		if m == st.minute do return
		st.minute = m
		battery_read()
		shell.redraw_all()
	}, align = true)
}

on_locked :: proc() {
	shared.locked = true
	if ready_fd >= 0 {
		b := [1]u8{1}
		linux.send(ready_fd, b[:], {.NOSIGNAL}) // that process may be gone
		linux.close(ready_fd)
		ready_fd = -1
	}
	if st.accepted {
		unlock()
		return
	}
	shell.redraw_all() // now with the wallpaper
}

unlock :: proc() {
	if !shell.session_unlock() {
		st.accepted = true // not locked yet: as soon as it is
		return
	}
	st.ended = true
	shell.quit()
}

// ---------------------------------------------------------------------------
// The password
// ---------------------------------------------------------------------------

erase :: proc() {
	mem.zero_explicit(&st.password[0], len(st.password))
	st.len, st.runes = 0, 0
}

// Handles every key itself, so microui never sees the password.
on_key :: proc(w: ^shell.Window, ev: shell.Key_Event) -> bool {
	if !ev.pressed do return true
	if ev.repeat && ev.sym != xkb.KEY_BackSpace do return true
	defer shell.redraw_all() // the other outputs, too
	switch ev.sym {
	case xkb.KEY_Return, xkb.KEY_KP_Enter:
		submit()
	case xkb.KEY_Escape:
		if st.check != nil {
			pam.cancel(st.check)
			st.check = nil
			st.waiting = true
			shell.later(GIVE_UP_DELAY, proc(_: rawptr) {
				st.waiting = false
				if st.again do submit()
				shell.redraw_all()
			})
		}
		st.again = false
		erase()
	case xkb.KEY_BackSpace:
		if ev.ctrl {
			erase()
		} else if st.len > 0 {
			_, n := utf8.decode_last_rune(st.password[:st.len])
			mem.zero_explicit(&st.password[st.len - n], n)
			st.len -= n
			st.runes -= 1
		}
	case:
		if ev.ctrl {
			if ev.sym == 'u' || ev.sym == 'U' do erase()
			return true
		}
		if ev.alt || ev.logo || len(ev.text) == 0 || ev.text[0] < 0x20 || ev.text[0] == 0x7f do return true
		if st.len + len(ev.text) > len(st.password) do return true
		copy(st.password[st.len:], ev.text)
		st.len += len(ev.text)
		st.runes += utf8.rune_count(ev.text)
		set_message("")
	}
	return true
}

submit :: proc() {
	if st.len == 0 || st.accepted do return // an empty password would only count as a failure
	if st.check != nil || st.waiting {
		st.again = true
		return
	}
	st.again = false
	set_message("")
	st.check = pam.verify(service, st.password[:st.len], on_result)
	erase()
	if st.check == nil do set_message("Could not check the password. Try again.")
}

on_result :: proc(c: ^pam.Check, result: pam.Result, message: string) {
	st.check = nil
	switch result {
	case .Ok:
		erase()
		unlock()
		return
	case .Denied:
		shared.failed += 1
		st.shakes += 1
		set_message(message if message != "" else "Wrong password")
	case .Error:
		st.shakes += 1
		set_message(message if message != "" else "Could not check the password. Try again.")
	}
	if st.again do submit()
	shell.redraw_all()
}

set_message :: proc(s: string) {
	delete(st.message)
	st.message = strings.clone(s)
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

draw :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	ctx.style.font = fonts.normal
	r := mu.Rect{(w.size.x - W) / 2, max((w.size.y - H) / 2, 0), W, H}
	w.panel = r
	// not before the lock is confirmed: loading a large picture takes a moment
	if config.wallpaper != "" && !shared.crashed && w.user == nil && shell.session_locked() {
		w.user = &st
		path := config.wallpaper
		if strings.has_prefix(path, "~/") do path = fmt.tprintf("%s%s", os.get_env("HOME", context.temp_allocator), path[1:])
		shell.window_set_backdrop(w, path, config.dim)
	}

	dt, _ := time.time_to_datetime(time.now())
	if st.tz != nil do dt, _ = timezone.datetime_to_tz(dt, st.tz)
	hour := int(dt.hour)
	if !config.clock_24h do hour = (hour + 11) % 12 + 1
	shell.label(ctx, {r.x, r.y, r.w, 120}, fmt.tprintf("%02d:%02d", hour, dt.minute), config.text, fonts.clock)
	shell.label(ctx, {r.x, r.y + 124, r.w, 28}, date_text(dt), config.dim_text, fonts.date)

	draw_field(ctx, {r.x + (r.w - 320) / 2, r.y + 250, 320, 48})

	y := r.y + 312
	if st.message != "" {
		shell.label(ctx, {r.x, y, r.w, 22}, shell.fit_text(st.message, r.w - 16, fonts.normal), config.error)
	}
	if shell.caps_lock() do shell.label(ctx, {r.x, y + 26, r.w, 22}, "Caps Lock is on", config.warning)

	parts := make([dynamic]string, context.temp_allocator)
	if shared.failed > 0 do append(&parts, fmt.tprintf("%d wrong password%s", shared.failed, "" if shared.failed == 1 else "s"))
	if l := shell.keyboard_layout(); l != "" do append(&parts, l)
	if st.battery != "" do append(&parts, st.battery)
	shell.label(ctx, {r.x, r.y + r.h - 28, r.w, 20}, strings.join(parts[:], "   ·   ", context.temp_allocator), config.dim_text, fonts.small)
}

draw_field :: proc(ctx: ^mu.Context, field: mu.Rect) {
	r := field
	if st.shakes > 0 { // a refused password shakes the field
		v := shell.animate(ctx, fmt.tprintf("shake%d", st.shakes), 0, 450, from = 1)
		r.x += i32(math.round(math.sin(v * math.PI * 6) * v * 14))
	}
	border := config.dim_text
	border.a = 90
	if st.check != nil || st.accepted || (st.waiting && st.again) do border = config.accent
	else if st.message != "" do border = config.error
	else if st.runes > 0 do border = {config.accent.r, config.accent.g, config.accent.b, 150}
	border = shell.animate_color(ctx, mu.get_id(ctx, "border"), border, 160)
	shell.set_radius(ctx, f32(r.h) / 2)
	mu.draw_rect(ctx, r, border)
	in_ := mu.Rect{r.x + 2, r.y + 2, r.w - 4, r.h - 4}
	shell.set_radius(ctx, f32(in_.h) / 2)
	mu.draw_rect(ctx, in_, {config.field.r, config.field.g, config.field.b, 255})

	if st.runes == 0 {
		shell.set_radius(ctx, -1)
		text := "Checking…" if st.check != nil || st.accepted else "Enter password"
		shell.label(ctx, r, text, config.dim_text)
		return
	}
	// one dot per character, up to what fits
	STEP :: 16
	n := min(st.runes, int(in_.w - 40) / STEP)
	width := shell.animate(ctx, "dots", f32(n * STEP), 90)
	x0 := f32(r.x) + (f32(r.w) - width) / 2
	for i in 0 ..< n {
		size := shell.animate(ctx, fmt.tprintf("dot%d", i), 8, 90, from = 2)
		d := i32(size + 0.5)
		cx := i32(x0 + f32(i * STEP) + STEP / 2)
		shell.set_radius(ctx, size / 2)
		mu.draw_rect(ctx, {cx - d / 2, r.y + (r.h - d) / 2, d, d}, config.text)
	}
	shell.set_radius(ctx, -1)
}

date_text :: proc(dt: datetime.DateTime) -> string {
	days := [?]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
	months := [?]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}
	ord, _ := datetime.date_to_ordinal(dt.date)
	return fmt.tprintf("%s, %d %s", days[int(ord % 7 + 7) % 7], dt.day, months[clamp(int(dt.month), 1, 12) - 1])
}

battery_read :: proc() {
	delete(st.battery)
	st.battery = ""
	if !config.show_battery do return
	for i in 0 ..< 3 {
		dir := fmt.tprintf("/sys/class/power_supply/BAT%d", i)
		percent := strings.trim_space(shell.read_file(fmt.tprintf("%s/capacity", dir)))
		if percent == "" do continue
		status := shell.read_file(fmt.tprintf("%s/status", dir))
		charging := strings.trim_space(status) == "Charging"
		st.battery = fmt.aprintf("Battery %s%%%s", percent, ", charging" if charging else "")
		return
	}
}
