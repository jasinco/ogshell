package ogbar

// On-screen display (volume, brightness, toggles from IPC) and notification
// toasts.

import "core:fmt"
import "core:time"

import mu "vendor:microui"

import "../../shell"
import "../../shell/audio"
import "../../shell/notifd"

// ---------------------------------------------------------------------------
// OSD
// ---------------------------------------------------------------------------

osd: struct {
	win:   ^shell.Window,
	icon:  string,
	value: f32,    // 0..1, or <0 for text only
	text:  string, // static strings only
	gen:   int,    // which show() the pending hide belongs to
}

osd_volume :: proc(k: audio.Kind) {
	d := audio.default_sink() if k == .Sink else audio.default_source()
	if d == nil do return
	icon := volume_icon(d) if k == .Sink else ICON.mic_off if d.mute else ICON.mic
	osd_show(icon, 0 if d.mute else d.volume, "")
}

osd_show :: proc(icon: string, value: f32, text: string) {
	if !config.osd do return
	osd.icon, osd.value, osd.text = icon, value, text
	osd.gen += 1
	if osd.win == nil {
		o := focused_output()
		osd.win = shell.window_open({
			namespace     = "ogbar-osd",
			output        = o,
			layer         = .Overlay,
			anchor        = {.Bottom},
			margin        = #partial [shell.Edge]i32{.Bottom = 96},
			width         = 280,
			height        = 52,
			background    = with_alpha(theme.bg, config.osd_opacity),
			corner_radius = 26,
			draw          = draw_osd,
			closed        = proc(w: ^shell.Window) {osd.win = nil},
		})
	} else {
		shell.window_redraw(osd.win)
	}
	shell.later(time.Duration(config.osd_timeout_ms) * time.Millisecond, proc(user: rawptr) {
		if int(uintptr(user)) == osd.gen && osd.win != nil do shell.window_close(osd.win)
	}, rawptr(uintptr(osd.gen)))
}

draw_osd :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	r := mu.Rect{16, 0, w.size.x - 32, w.size.y}
	shell.label(ctx, {r.x, r.y, 30, r.h}, osd.icon, theme.primary, app.big)
	if osd.value >= 0 {
		shell.progress(ctx, {r.x + 40, r.y + r.h / 2 - 4, r.w - 90, 8}, osd.value / max(config.max_volume, 1), theme.strong, theme.primary)
		shell.label(ctx, {r.x + r.w - 46, r.y, 46, r.h}, fmt.tprintf("%d%%", int(osd.value * 100 + 0.5)), theme.text)
	} else {
		shell.label(ctx, {r.x + 40, r.y, r.w - 40, r.h}, osd.text, theme.text, opt = {})
	}
}

// The output of the focused window (niri), else the first bar's.
focused_output :: proc() -> ^shell.Output {
	if len(app.bars) > 0 do return app.bars[0].output
	return nil
}

// ---------------------------------------------------------------------------
// Toasts
// ---------------------------------------------------------------------------

toasts: struct {
	win: ^shell.Window,
	ids: [dynamic]u32, // shown, oldest first
	expires: map[u32]time.Tick, // when each one goes; a replacement extends it
	timer:   ^shell.Timer,      // for the earliest of them
}

TOAST_W :: 360
TOAST_PAD :: 6 // around each card

toasts_height :: proc() -> i32 {
	h: i32
	for id in toasts.ids {
		if n, _ := notifd.find(id); n != nil do h += card_height(n, TOAST_W - TOAST_PAD * 2) + TOAST_PAD * 2 + 8
	}
	return max(h - 8, 1)
}

on_notification :: proc(n: ^notifd.Notification) {
	if !config.toast || app.menu_kind == .Notifications do return
	if notifd.state.dnd && n.urgency != .Critical do return
	shown := false // replaced while showing: restart its timer
	for id in toasts.ids do if id == n.id do shown = true
	if !shown do append(&toasts.ids, n.id)
	for len(toasts.ids) > max(config.toast_limit, 1) {
		delete_key(&toasts.expires, toasts.ids[0])
		ordered_remove(&toasts.ids, 0)
	}
	timeout := n.timeout_ms if n.timeout_ms > 0 else i32(config.toast_timeout_ms)
	delete_key(&toasts.expires, n.id)
	if n.urgency != .Critical && n.timeout_ms != 0 {
		toasts.expires[n.id] = time.tick_add(time.tick_now(), time.Duration(timeout) * time.Millisecond)
	}
	toasts_layout()
}

// Arms the one timer for the next toast to expire. (One timer each would let a
// program that floods us with notifications use up our file descriptors.)
toasts_arm :: proc() {
	shell.timer_stop(toasts.timer)
	toasts.timer = nil
	if len(toasts.expires) == 0 do return
	now := time.tick_now()
	next := max(time.Duration)
	for _, at in toasts.expires do next = min(next, time.tick_diff(now, at))
	toasts.timer = shell.timer_start(max(next, 0) + time.Millisecond, proc(t: ^shell.Timer) {
		#reverse for id, i in toasts.ids {
			if at, ok := toasts.expires[id]; ok && time.tick_since(at) >= 0 {
				delete_key(&toasts.expires, id)
				ordered_remove(&toasts.ids, i)
			}
		}
		toasts_layout()
	}, repeat = false)
}

toasts_layout :: proc() {
	// drop ones dismissed elsewhere
	for i := len(toasts.ids) - 1; i >= 0; i -= 1 {
		if n, _ := notifd.find(toasts.ids[i]); n == nil {
			delete_key(&toasts.expires, toasts.ids[i])
			ordered_remove(&toasts.ids, i)
		}
	}
	toasts_arm()
	if len(toasts.ids) == 0 {
		if toasts.win != nil do shell.window_close(toasts.win)
		return
	}
	h := toasts_height()
	if toasts.win != nil {
		toasts.win.height = h
		shell.window_update(toasts.win)
		return
	}
	anchor: shell.Edges
	margin: [shell.Edge]i32
	gap := config.height + 8
	switch config.toast_position {
	case .TopLeft:      anchor = {.Top, .Left}
	case .TopCenter:    anchor = {.Top}
	case .TopRight:     anchor = {.Top, .Right}
	case .BottomLeft:   anchor = {.Bottom, .Left}
	case .BottomCenter: anchor = {.Bottom}
	case .BottomRight:  anchor = {.Bottom, .Right}
	}
	margin[.Top] = gap if config.position == .Top else 8
	margin[.Bottom] = gap if config.position == .Bottom else 8
	margin[.Left], margin[.Right] = 8, 8
	toasts.win = shell.window_open({
		namespace     = "ogbar-toast",
		output        = focused_output(),
		layer         = .Overlay,
		anchor        = anchor,
		margin        = margin,
		width         = TOAST_W,
		height        = h,
		widget_radius = 6,
		draw          = draw_toasts,
		closed        = proc(w: ^shell.Window) {
			toasts.win = nil
			clear(&toasts.ids)
			clear(&toasts.expires)
		},
	})
}

draw_toasts :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	y: i32
	for id in toasts.ids {
		n, _ := notifd.find(id)
		if n == nil { // closed by its app, or from the menu
			shell.later(0, proc(_: rawptr) {toasts_layout()})
			continue
		}
		h := card_height(n, w.size.x - TOAST_PAD * 2) + TOAST_PAD * 2
		shell.set_radius(ctx, 12)
		mu.draw_rect(ctx, {0, y, w.size.x, h}, with_alpha(theme.bg, config.toast_opacity))
		shell.set_radius(ctx, -1)
		inner := Col{ctx = ctx, x = TOAST_PAD, w = w.size.x - TOAST_PAD * 2, y = y + TOAST_PAD, gap = 0}
		if notification_card(&inner, n, "toast") {
			shell.later(0, proc(_: rawptr) {toasts_layout()})
			return
		}
		y += h + 8
	}
	// a replaced notification can change height
	if want := toasts_height(); want != w.height {
		w.height = want
		shell.window_update(w)
	}
}
