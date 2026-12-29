package shell

import "core:mem"
import "core:sys/linux"
import "core:time"

import mu "vendor:microui"

import xkb "../bindings/xkbcommon"
import wl "../deps/odin-wayland"
import wpcs "../protocols/wpcs"

// A key press as the window's `key` hook sees it.
Key_Event :: struct {
	sym:      xkb.Keysym, // compare with xkb.KEY_Escape etc., or a char: 'a'
	text:     string,     // UTF-8 the key produces ("" for most special keys)
	pressed:  bool,       // false = released
	repeat:   bool,
	ctrl, shift, alt, logo: bool,
}

@(private)
Input_Event :: struct {
	kind:     enum {Move, Down, Up, Scroll, Key_Down, Key_Up, Text},
	x, y:     i32,
	button:   mu.Mouse,
	key:      mu.Key,
	text:     [16]u8,
	text_len: int,
}

@(private)
Seat :: struct {
	seat:          ^wl.seat,
	pointer:       ^wl.pointer,
	keyboard:      ^wl.keyboard,
	cursor_dev:    ^wpcs.cursor_shape_device_v1,

	pointer_focus: ^Window,
	enter_serial:  u32,
	cursor:        wpcs.cursor_shape_device_v1_shape,
	mouse:         [2]i32,
	last_serial:   u32, // latest button/key press, for popup grabs

	kb_focus:      ^Window,
	xkb_ctx:       ^xkb.Context,
	keymap:        ^xkb.Keymap,
	state:         ^xkb.State,
	ctrl, shift, alt, logo, caps: bool,
	layout:        u32,

	repeat_rate:   i32, // keys per second, 0 = off
	repeat_delay:  i32, // ms
	repeat_key:    u32, // evdev code being repeated, 0 = none
	repeat_fd:     linux.Fd,
	repeat_watch:  ^Watch,
	repeat_last:   time.Tick, // when a repeat was last let through

	// per evdev code, the compositor's timestamps (ms)
	pressed_at, released_at: [256]u32,

	text_input:    Text_Input, // textinput.odin
}

BTN_LEFT   :: 0x110 // linux/input-event-codes.h
BTN_RIGHT  :: 0x111
BTN_MIDDLE :: 0x112

@(private)
window_for_surface :: proc(s: ^wl.surface) -> ^Window {
	if s == nil do return nil
	for w in S.windows do if w.surface == s && !w.dead do return w
	return nil
}

@(private)
push_event :: proc(w: ^Window, ev: Input_Event) {
	if w == nil || w.dead do return
	append(&w.events, ev)
	w.dirty = true
}

// A window is going away: drop references to it.
@(private)
seat_forget :: proc(w: ^Window) {
	text_input_forget(w)
	if S.seat.pointer_focus == w do S.seat.pointer_focus = nil
	if S.seat.kb_focus == w {
		S.seat.kb_focus = nil
		repeat_stop()
	}
}

@(private)
seat_update_cursor :: proc(w: ^Window) {
	s := &S.seat
	if s.pointer_focus != w || s.cursor_dev == nil || s.enter_serial == 0 do return
	want: wpcs.cursor_shape_device_v1_shape = .pointer if w.ui.hover_id != 0 else .default
	if want != s.cursor {
		wpcs.cursor_shape_device_v1_set_shape(s.cursor_dev, s.enter_serial, want)
		s.cursor = want
	}
}

@(private)
seat_destroy :: proc() {
	s := &S.seat
	repeat_stop()
	if s.repeat_fd > 0 do linux.close(s.repeat_fd)
	text_input_destroy()
	if s.cursor_dev != nil do wpcs.cursor_shape_device_v1_destroy(s.cursor_dev)
	if s.pointer != nil do wl.pointer_release(s.pointer)
	if s.keyboard != nil do wl.keyboard_release(s.keyboard)
	if s.state != nil do xkb.state_unref(s.state)
	if s.keymap != nil do xkb.keymap_unref(s.keymap)
	if s.xkb_ctx != nil do xkb.context_unref(s.xkb_ctx)
}

// ---------------------------------------------------------------------------
// Seat
// ---------------------------------------------------------------------------

@(private)
seat_capabilities :: proc "c" (data: rawptr, seat: ^wl.seat, caps: wl.seat_capability) {
	context = S.ctx
	s := &S.seat
	has_pointer := i32(caps) & i32(wl.seat_capability.pointer) != 0
	has_keyboard := i32(caps) & i32(wl.seat_capability.keyboard) != 0

	if has_pointer && s.pointer == nil {
		s.pointer = wl.seat_get_pointer(seat)
		wl.pointer_add_listener(s.pointer, &pointer_listener, nil)
		if S.cursor_mgr != nil do s.cursor_dev = wpcs.cursor_shape_manager_v1_get_pointer(S.cursor_mgr, s.pointer)
	} else if !has_pointer && s.pointer != nil {
		if s.cursor_dev != nil do wpcs.cursor_shape_device_v1_destroy(s.cursor_dev)
		wl.pointer_release(s.pointer)
		s.pointer, s.cursor_dev, s.pointer_focus = nil, nil, nil
	}

	if has_keyboard && s.keyboard == nil {
		if s.xkb_ctx == nil do s.xkb_ctx = xkb.context_new(0)
		s.keyboard = wl.seat_get_keyboard(seat)
		wl.keyboard_add_listener(s.keyboard, &keyboard_listener, nil)
	} else if !has_keyboard && s.keyboard != nil {
		repeat_stop()
		wl.keyboard_release(s.keyboard)
		s.keyboard, s.kb_focus = nil, nil
	}
}
@(private)
seat_name :: proc "c" (data: rawptr, seat: ^wl.seat, name: cstring) {}
@(private)
seat_listener := wl.seat_listener {
	capabilities = seat_capabilities,
	name         = seat_name,
}

// ---------------------------------------------------------------------------
// Pointer
// ---------------------------------------------------------------------------

@(private)
fixed_to_i32 :: proc "contextless" (f: wl.fixed_t) -> i32 {return i32(f) / 256}

@(private)
pointer_enter :: proc "c" (data: rawptr, p: ^wl.pointer, serial: u32, surf: ^wl.surface, x, y: wl.fixed_t) {
	context = S.ctx
	s := &S.seat
	s.pointer_focus = window_for_surface(surf)
	s.enter_serial = serial
	if s.cursor_dev != nil {
		wpcs.cursor_shape_device_v1_set_shape(s.cursor_dev, serial, .default)
		s.cursor = .default
	}
	s.mouse = {fixed_to_i32(x), fixed_to_i32(y)}
	push_event(s.pointer_focus, {kind = .Move, x = s.mouse.x, y = s.mouse.y})
}
@(private)
pointer_leave :: proc "c" (data: rawptr, p: ^wl.pointer, serial: u32, surf: ^wl.surface) {
	context = S.ctx
	s := &S.seat
	// park the mouse off-surface so nothing stays hovered
	push_event(s.pointer_focus, {kind = .Move, x = -1, y = -1})
	s.pointer_focus = nil
	s.enter_serial = 0
}
@(private)
pointer_motion :: proc "c" (data: rawptr, p: ^wl.pointer, time: u32, x, y: wl.fixed_t) {
	context = S.ctx
	s := &S.seat
	s.mouse = {fixed_to_i32(x), fixed_to_i32(y)}
	push_event(s.pointer_focus, {kind = .Move, x = s.mouse.x, y = s.mouse.y})
}
@(private)
pointer_button :: proc "c" (data: rawptr, p: ^wl.pointer, serial, time, button: u32, state: wl.pointer_button_state) {
	context = S.ctx
	s := &S.seat
	btn: mu.Mouse
	switch button {
	case BTN_LEFT:   btn = .LEFT
	case BTN_RIGHT:  btn = .RIGHT
	case BTN_MIDDLE: btn = .MIDDLE
	case:            return
	}
	pressed := state == .pressed
	if pressed do s.last_serial = serial
	push_event(s.pointer_focus, {kind = .Down if pressed else .Up, x = s.mouse.x, y = s.mouse.y, button = btn})
}
@(private)
pointer_axis :: proc "c" (data: rawptr, p: ^wl.pointer, time: u32, axis: wl.pointer_axis, value: wl.fixed_t) {
	context = S.ctx
	v := fixed_to_i32(value)
	if v == 0 do return
	ev := Input_Event{kind = .Scroll}
	if axis == .vertical_scroll do ev.y = v
	else do ev.x = v
	push_event(S.seat.pointer_focus, ev)
}
@(private)
pointer_frame :: proc "c" (data: rawptr, p: ^wl.pointer) {}
@(private)
pointer_axis_source :: proc "c" (data: rawptr, p: ^wl.pointer, src: wl.pointer_axis_source) {}
@(private)
pointer_axis_stop :: proc "c" (data: rawptr, p: ^wl.pointer, time: u32, axis: wl.pointer_axis) {}
@(private)
pointer_axis_discrete :: proc "c" (data: rawptr, p: ^wl.pointer, axis: wl.pointer_axis, discrete: i32) {}
@(private)
pointer_axis_value120 :: proc "c" (data: rawptr, p: ^wl.pointer, axis: wl.pointer_axis, v: i32) {}
@(private)
pointer_axis_relative_direction :: proc "c" (data: rawptr, p: ^wl.pointer, axis: wl.pointer_axis, d: wl.pointer_axis_relative_direction) {}
@(private)
pointer_warp :: proc "c" (data: rawptr, p: ^wl.pointer, x, y: wl.fixed_t) {}
@(private)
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
// Keyboard
// ---------------------------------------------------------------------------

@(private)
keyboard_keymap :: proc "c" (data: rawptr, k: ^wl.keyboard, format: wl.keyboard_keymap_format, fd: i32, size: u32) {
	context = S.ctx
	s := &S.seat
	defer linux.close(linux.Fd(fd))
	if format != .xkb_v1 || s.xkb_ctx == nil do return
	ptr, err := linux.mmap(0, uint(size), {.READ}, {.PRIVATE}, linux.Fd(fd), 0)
	if err != nil do return
	defer linux.munmap(ptr, uint(size))

	keymap := xkb.keymap_new_from_string(s.xkb_ctx, cstring(ptr), xkb.KEYMAP_FORMAT_TEXT_V1, 0)
	if keymap == nil do return
	state := xkb.state_new(keymap)
	if s.state != nil do xkb.state_unref(s.state)
	if s.keymap != nil do xkb.keymap_unref(s.keymap)
	s.keymap, s.state = keymap, state
}
@(private)
keyboard_enter :: proc "c" (data: rawptr, k: ^wl.keyboard, serial: u32, surf: ^wl.surface, keys: wl.array) {
	context = S.ctx
	S.seat.kb_focus = window_for_surface(surf)
}
@(private)
keyboard_leave :: proc "c" (data: rawptr, k: ^wl.keyboard, serial: u32, surf: ^wl.surface) {
	context = S.ctx
	s := &S.seat
	repeat_stop()
	// release modifiers in microui so nothing stays held
	if s.kb_focus != nil {
		for key in ([]mu.Key{.SHIFT, .CTRL, .ALT}) do push_event(s.kb_focus, {kind = .Key_Up, key = key})
	}
	s.kb_focus = nil
}
@(private)
keyboard_key :: proc "c" (data: rawptr, k: ^wl.keyboard, serial, ms, key: u32, state: wl.keyboard_key_state) {
	context = S.ctx
	s := &S.seat
	pressed := state != .released
	if pressed do s.last_serial = serial

	bounce, repeat := false, false
	if key < len(s.pressed_at) {
		if pressed {
			// fcitx5 repeats held keys itself: a release and a press that both
			// carry the time of the first press
			repeat = ms != 0 && ms == s.pressed_at[key]
			bounce = !repeat && s.kb_focus != nil && s.released_at[key] != 0 && ms - s.released_at[key] < s.kb_focus.key_debounce
			s.pressed_at[key] = ms
		} else {
			s.released_at[key] = ms
		}
	}
	if !bounce do key_event(key, pressed, repeat)

	if !pressed && key == s.repeat_key do repeat_stop()
	if pressed && s.keymap != nil && xkb.keymap_key_repeats(s.keymap, key + 8) != 0 do repeat_start(key)
}
@(private)
keyboard_modifiers :: proc "c" (data: rawptr, k: ^wl.keyboard, serial, depressed, latched, locked, group: u32) {
	context = S.ctx
	s := &S.seat
	if s.state == nil do return
	xkb.state_update_mask(s.state, depressed, latched, locked, 0, 0, group)
	active :: proc(st: ^xkb.State, name: cstring) -> bool {
		return xkb.state_mod_name_is_active(st, name, xkb.STATE_MODS_EFFECTIVE) > 0
	}
	ctrl, shift, alt := active(s.state, xkb.MOD_CTRL), active(s.state, xkb.MOD_SHIFT), active(s.state, xkb.MOD_ALT)
	s.logo = active(s.state, xkb.MOD_LOGO)
	w := s.kb_focus
	caps := active(s.state, xkb.MOD_CAPS)
	layout := xkb.state_serialize_layout(s.state, xkb.STATE_LAYOUT_EFFECTIVE)
	if caps != s.caps || layout != s.layout do window_redraw(w)
	s.caps, s.layout = caps, layout
	if ctrl != s.ctrl   do push_event(w, {kind = .Key_Down if ctrl else .Key_Up, key = .CTRL})
	if shift != s.shift do push_event(w, {kind = .Key_Down if shift else .Key_Up, key = .SHIFT})
	if alt != s.alt     do push_event(w, {kind = .Key_Down if alt else .Key_Up, key = .ALT})
	s.ctrl, s.shift, s.alt = ctrl, shift, alt
}
@(private)
keyboard_repeat_info :: proc "c" (data: rawptr, k: ^wl.keyboard, rate, delay: i32) {
	S.seat.repeat_rate, S.seat.repeat_delay = rate, delay
}
@(private)
keyboard_listener := wl.keyboard_listener {
	keymap      = keyboard_keymap,
	enter       = keyboard_enter,
	leave       = keyboard_leave,
	key         = keyboard_key,
	modifiers   = keyboard_modifiers,
	repeat_info = keyboard_repeat_info,
}

caps_lock :: proc() -> bool {return S.seat.caps}

// The active keyboard layout, e.g. "English (US)", if there are several to
// choose from; else "".
keyboard_layout :: proc() -> string {
	k := S.seat.keymap
	if k == nil || xkb.keymap_num_layouts(k) < 2 do return ""
	return string(xkb.keymap_layout_get_name(k, S.seat.layout))
}

// One press/release (or repeat) of evdev `key`: the window's hook first,
// then microui's keys and text.
@(private)
key_event :: proc(key: u32, pressed, repeat: bool) {
	s := &S.seat
	w := s.kb_focus
	if w == nil || s.state == nil do return
	code := key + 8
	sym := xkb.state_key_get_one_sym(s.state, code)
	if repeat {
		arrow := sym == xkb.KEY_Up || sym == xkb.KEY_Down || sym == xkb.KEY_Left || sym == xkb.KEY_Right
		if w.only_arrows_repeat && !arrow do return
		now := time.tick_now()
		if time.tick_diff(s.repeat_last, now) < time.Duration(w.key_repeat_gap) * time.Millisecond * 9 / 10 do return // timers jitter
		s.repeat_last = now
	}

	buf: [16]u8
	defer if w.kind == .Lock do mem.zero_explicit(&buf[0], len(buf)) // part of a password
	n := int(xkb.state_key_get_utf8(s.state, code, &buf[0], len(buf)))
	n = clamp(n, 0, len(buf) - 1)

	ev := Key_Event {
		sym = sym, text = string(buf[:n]), pressed = pressed, repeat = repeat,
		ctrl = s.ctrl, shift = s.shift, alt = s.alt, logo = s.logo,
	}
	if w.key != nil && w.key(w, ev) {
		w.dirty = true
		return
	}
	if w.dead do return
	if w.menu && pressed && sym == xkb.KEY_Escape {
		window_close(w)
		return
	}

	mk, has_mk := sym_to_mu(sym, s.ctrl)
	if has_mk {
		if pressed {
			// microui only sees a press when the key goes down: on repeat,
			// release it first so every repeat counts.
			if repeat do push_event(w, {kind = .Key_Up, key = mk})
			push_event(w, {kind = .Key_Down, key = mk})
		} else {
			push_event(w, {kind = .Key_Up, key = mk})
		}
	}
	printable := n > 0 && buf[0] >= 0x20 && buf[0] != 0x7f
	if pressed && printable && !s.ctrl && !s.alt {
		ev := Input_Event{kind = .Text, text_len = n}
		copy(ev.text[:], buf[:n])
		push_event(w, ev)
	}
}

@(private)
sym_to_mu :: proc(sym: xkb.Keysym, ctrl: bool) -> (mu.Key, bool) {
	switch sym {
	case xkb.KEY_BackSpace:               return .BACKSPACE, true
	case xkb.KEY_Delete:                  return .DELETE, true
	case xkb.KEY_Return, xkb.KEY_KP_Enter: return .RETURN, true
	case xkb.KEY_Left:                    return .LEFT, true
	case xkb.KEY_Right:                   return .RIGHT, true
	case xkb.KEY_Home:                    return .HOME, true
	case xkb.KEY_End:                     return .END, true
	}
	if ctrl {
		switch sym {
		case 'a', 'A': return .A, true
		case 'x', 'X': return .X, true
		case 'c', 'C': return .C, true
		case 'v', 'V': return .V, true
		}
	}
	return .SHIFT, false
}

// --- key repeat (a timerfd armed with the compositor's delay and rate) ---

@(private)
repeat_start :: proc(key: u32) {
	s := &S.seat
	if s.repeat_rate <= 0 do return
	if s.repeat_fd <= 0 {
		fd, err := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
		if err != nil do return
		s.repeat_fd = fd
		s.repeat_watch = watch_fd(fd, repeat_fire)
	}
	s.repeat_key = key
	interval := 1_000_000_000 / int(s.repeat_rate)
	delay := int(s.repeat_delay) * 1_000_000
	if w := s.kb_focus; w != nil {
		interval = max(interval, int(w.key_repeat_gap) * 1_000_000)
		if w.key_repeat_delay > 0 do delay = min(delay, int(w.key_repeat_delay) * 1_000_000)
	}
	spec := linux.ITimer_Spec {
		value    = {time_sec = uint(delay / 1e9), time_nsec = uint(delay % 1e9)},
		interval = {time_sec = uint(interval / 1e9), time_nsec = uint(interval % 1e9)},
	}
	linux.timerfd_settime(s.repeat_fd, {}, &spec, nil)
}

@(private)
repeat_stop :: proc() {
	s := &S.seat
	s.repeat_key = 0
	if s.repeat_fd > 0 {
		spec: linux.ITimer_Spec
		linux.timerfd_settime(s.repeat_fd, {}, &spec, nil)
	}
}

@(private)
repeat_fire :: proc(wt: ^Watch, rev: linux.Fd_Poll_Events) {
	s := &S.seat
	exp: [8]u8
	linux.read(s.repeat_fd, exp[:])
	if s.repeat_key != 0 do key_event(s.repeat_key, true, true)
}
