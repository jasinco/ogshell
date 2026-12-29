package shell

// Locking the session (ext-session-lock-v1), for screen lockers.
//
// The compositor does the locking: it hides everything and sends input only to
// the lock's windows, one per output. If the locker dies, the session stays
// locked; a new locker can then take over. So nothing but session_unlock
// unlocks: not quit(), not closing the windows, not a crash.

import "core:math"

import wl "../deps/odin-wayland"
import "../protocols/extlock"

Lock_Desc :: struct {
	// For each output's window, the ones plugged in later included. `draw`
	// must set w.panel to the area it draws in: only that is repainted.
	window:   Window_Desc,
	// The session is locked, and nothing of it is visible any more.
	locked:   proc(),
	// The compositor refused the lock (another locker is running), or ended it.
	finished: proc(was_locked: bool),
}

@(private)
Lock :: struct {
	using desc: Lock_Desc,
	obj:        ^extlock.session_lock_v1,
	is_locked:  bool,
}

// Asks the compositor to lock. Returns false if it can't; else `locked` or
// `finished` is called later.
session_lock :: proc(desc: Lock_Desc) -> bool {
	if S.lock_mgr == nil || S.lock.obj != nil do return false
	S.lock = {desc = desc}
	S.lock.obj = extlock.session_lock_manager_v1_lock(S.lock_mgr)
	extlock.session_lock_v1_add_listener(S.lock.obj, &lock_listener, nil)
	for o in S.outputs do if o.announced && !o.dead do lock_window(o)
	return true
}

session_locked :: proc() -> bool {return S.lock.is_locked}

// Unlocks. Returns false if the session was not locked by us (yet).
session_unlock :: proc() -> bool {
	if !S.lock.is_locked do return false
	extlock.session_lock_v1_unlock_and_destroy(S.lock.obj)
	S.lock.obj, S.lock.is_locked = nil, false
	lock_windows_close()
	wl.display_roundtrip(S.display) // or it might get lost if we exit now
	return true
}

// ---------------------------------------------------------------------------

@(private)
lock_window :: proc(o: ^Output) {
	if S.lock.obj == nil do return
	d := S.lock.window
	d.output = o
	w := window_new(d)
	w.kind = .Lock
	// no commit before the first configure
	w.lock_surface = extlock.session_lock_v1_get_lock_surface(S.lock.obj, w.surface, o.wl)
	extlock.session_lock_surface_v1_add_listener(w.lock_surface, &lock_surface_listener, w)
}

@(private)
lock_windows_close :: proc() {
	for w in S.windows do if w.kind == .Lock do window_close(w)
}

@(private)
lock_configure :: proc "c" (data: rawptr, ls: ^extlock.session_lock_surface_v1, serial, width, height: u32) {
	w := cast(^Window)data
	extlock.session_lock_surface_v1_ack_configure(ls, serial)
	w.size = {i32(width), i32(height)}
	// the fractional scale only arrives after the first frame: guess it, so
	// that this one is already sharp
	if o := w.output; !w.configured && w.viewport != nil && o != nil && width > 0 && height > 0 {
		s := math.round(f32(o.width) * 120 / f32(width))
		if s >= 60 && s <= 960 && abs(f32(o.height) * 120 / f32(height) - s) < 2 {
			w.scale120 = u32(s)
			w.scale = s / 120
		}
	}
	w.configured = true
	w.dirty = true
}
@(private)
lock_surface_listener := extlock.session_lock_surface_v1_listener {
	configure = lock_configure,
}

@(private)
lock_locked :: proc "c" (data: rawptr, l: ^extlock.session_lock_v1) {
	context = S.ctx
	S.lock.is_locked = true
	if S.lock.locked != nil do S.lock.locked()
}
@(private)
lock_finished :: proc "c" (data: rawptr, l: ^extlock.session_lock_v1) {
	context = S.ctx
	was := S.lock.is_locked
	if was do extlock.session_lock_v1_unlock_and_destroy(l)
	else do extlock.session_lock_v1_destroy(l)
	S.lock.obj, S.lock.is_locked = nil, false
	lock_windows_close()
	if S.lock.finished != nil do S.lock.finished(was)
}
@(private)
lock_listener := extlock.session_lock_v1_listener {
	locked   = lock_locked,
	finished = lock_finished,
}
