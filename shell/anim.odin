package shell

// Animation. Nothing here runs while nothing moves: a window that is animating
// asks the compositor for a frame callback, and is redrawn when it arrives.
//
//  - animate / animate_color: a value that eases to its target. Call it every
//    frame in a draw callback with the value you want; use what it returns.
//  - Window_Desc.enter_ms / exit_ms / slide: fade a window in and out.
//  - fade: opacity of one part of a window.

import "core:math"
import "core:os"
import "core:strconv"
import "core:time"

import mu "vendor:microui"

import wl "../deps/odin-wayland"
import wlr "../protocols/wlr"

ANIM_MS :: 140 // default duration

@(private)
Anim :: struct {
	from, to, value: [4]f32,
	start:           time.Tick,
	frame:           u32, // last ui frame that used it
}

@(private)
anim: struct {
	scale:  f32, // multiplies every duration; 0 = no animation
	forced: bool, // $SHELL_ANIMATION wins over set_animation_scale
	now:    time.Tick, // one time for the whole frame
	win:    ^Window,   // the window whose draw callback is running
} = {scale = 1}

// Multiplies every duration: 1 = normal, 2 = half speed, 0 = no animation.
// The environment variable SHELL_ANIMATION, if set, takes precedence.
set_animation_scale :: proc(scale: f32) {
	if !anim.forced do anim.scale = max(scale, 0)
}

// The current value of something that should be `target`: when the target
// changes, it eases there over `ms`. The first time, and after a frame in which
// it was not used, it is at the target at once, or starts at `from` if given.
animate :: proc {animate_id, animate_str}

animate_str :: proc(ctx: ^mu.Context, id: string, target: f32, ms: i32 = ANIM_MS, from: Maybe(f32) = nil) -> f32 {
	return animate_id(ctx, mu.get_id(ctx, id), target, ms, from)
}

animate_id :: proc(ctx: ^mu.Context, id: mu.Id, target: f32, ms: i32 = ANIM_MS, from: Maybe(f32) = nil) -> f32 {
	start := target
	if f, ok := from.?; ok do start = f
	return anim_step(ctx, id, {target, 0, 0, 0}, {start, 0, 0, 0}, ms)[0]
}

// The same for a colour. Fading from or to {} (nothing) works as expected.
animate_color :: proc(ctx: ^mu.Context, id: mu.Id, target: mu.Color, ms: i32 = ANIM_MS) -> mu.Color {
	// premultiplied, so that "nothing" has no colour of its own
	a := f32(target.a)
	t := [4]f32{f32(target.r) * a / 255, f32(target.g) * a / 255, f32(target.b) * a / 255, a}
	v := anim_step(ctx, id ~ 0x9e3779b9, t, t, ms) // the id may also be used with animate
	if v == t || v.a < 1 do return target if v == t else {}
	un :: proc(c, a: f32) -> u8 {return u8(clamp(c * 255 / a + 0.5, 0, 255))}
	return {un(v.r, v.a), un(v.g, v.a), un(v.b, v.a), u8(v.a + 0.5)}
}

// Multiplies the opacity of everything drawn in r this frame, once all of it is
// drawn. For parts that do not overlap others, on a window without background.
fade :: proc(ctx: ^mu.Context, r: mu.Rect, alpha: f32) {
	if anim.win == nil || alpha >= 1 do return
	append(&anim.win.fades, Fade{r, max(alpha, 0)})
}

// ---------------------------------------------------------------------------

@(private)
Fade :: struct {
	rect:  mu.Rect,
	alpha: f32,
}

@(private)
Px_Rect :: struct {x0, y0, x1, y1: i32} // device pixels, end exclusive

@(private)
anim_init :: proc() {
	if v := os.get_env("SHELL_ANIMATION", context.temp_allocator); v != "" {
		if f, ok := strconv.parse_f32(v); ok do anim.scale, anim.forced = max(f, 0), true
	}
}

@(private)
ease_out :: proc(t: f32) -> f32 {
	u := 1 - clamp(t, 0, 1)
	return 1 - u * u * u
}

// How far (0..1) something that started at `start` is after `ms`.
@(private)
anim_t :: proc(start, now: time.Tick, ms: f32) -> f32 {
	d := ms * anim.scale
	if d <= 0 do return 1
	return clamp(f32(time.duration_milliseconds(time.tick_diff(start, now))) / d, 0, 1)
}

@(private)
anim_step :: proc(ctx: ^mu.Context, id: mu.Id, target, initial: [4]f32, ms: i32) -> [4]f32 {
	w := anim.win
	if w == nil || w.ui != ctx || anim.scale <= 0 do return target
	a, found := &w.anims[id]
	if !found {
		w.anims[id] = Anim{from = initial, to = target, value = initial, start = anim.now}
		a = &w.anims[id]
	}
	a.frame = w.ui_frames
	if a.to != target {
		a.from, a.to, a.start = a.value, target, anim.now
	}
	if a.value != a.to {
		t := anim_t(a.start, anim.now, f32(ms))
		a.value = a.to if t >= 1 else a.from + (a.to - a.from) * ease_out(t)
		if a.value != a.to do w.animating = true
	}
	return a.value
}

// Forgets the values this frame did not use.
@(private)
anim_sweep :: proc(w: ^Window) {
	old := make([dynamic]mu.Id, context.temp_allocator)
	for id, a in w.anims do if a.frame != w.ui_frames do append(&old, id)
	for id in old do delete_key(&w.anims, id)
}

// Redraw w when the compositor is ready for another frame. Before the commit.
@(private)
frame_request :: proc(w: ^Window) {
	if w.frame_cb != nil do return
	w.frame_cb = wl.surface_frame(w.surface)
	wl.callback_add_listener(w.frame_cb, &frame_listener, w)
}
@(private)
frame_done :: proc "c" (data: rawptr, cb: ^wl.callback, _: u32) {
	w := cast(^Window)data
	wl.callback_destroy(cb)
	w.frame_cb = nil
	w.dirty = true
}
@(private)
frame_listener := wl.callback_listener {
	done = frame_done,
}

// --- closing ---------------------------------------------------------------
//
// A window with exit_ms is gone for the app as soon as it is closed; what
// fades out is only its last picture, which gets no input any more.

@(private) EXIT_GRACE_MS :: 200 // the compositor may send no more frames

@(private)
exit_begin :: proc(w: ^Window) -> bool {
	if w.kind != .Layer || w.exit_ms == 0 || anim.scale <= 0 do return false
	if w.last == nil || w.level < 0.05 || w.layer_surface == nil do return false
	w.exiting = true
	w.exit_at = time.tick_now()
	w.exit_level = w.level

	wlr.layer_surface_v1_set_keyboard_interactivity(w.layer_surface, .none)
	none := wl.compositor_create_region(S.compositor)
	wl.surface_set_input_region(w.surface, none)
	wl.region_destroy(none)
	wl.surface_commit(w.surface)
	w.dirty = true
	return true
}

@(private)
exit_end :: proc(w: ^Window) {
	if !w.exiting do return
	w.exiting = false
	window_destroy_surface(w)
}

// Milliseconds until w is removed even without frame callbacks.
@(private)
exit_left :: proc(w: ^Window) -> i32 {
	d := f64(f32(w.exit_ms) * anim.scale + EXIT_GRACE_MS)
	return max(i32(math.ceil(d - time.duration_milliseconds(time.tick_since(w.exit_at)))), 0)
}

// Draws the next step of the fade: the last picture, a little fainter.
// Returns false if no buffer was free.
@(private)
exit_draw :: proc(w: ^Window) -> bool {
	t := anim_t(w.exit_at, time.tick_now(), f32(w.exit_ms))
	level := w.exit_level * (1 - ease_out(t))
	if t >= 1 || level < 0.01 {
		exit_end(w)
		return true
	}
	src := w.last
	dst := buffer_get(w, src.w, src.h) // may be src itself
	if dst == nil do return false
	k := fade_factor(level / w.level)
	if w.menu && w.panel.w > 0 {
		fill_outside(dst, src.inner, premultiply(w.background, level))
		dst.inner = src.inner
		pixels_scale(dst, src, src.inner, k)
	} else {
		pixels_scale(dst, src, {0, 0, src.w, src.h}, k)
	}
	dst.reusable = false
	w.level = level
	frame_request(w)
	window_commit(w, dst, {0, 0, dst.w, dst.h})
	return true
}

// The loop has ended: let what is still fading finish.
@(private)
exit_drain :: proc() {
	any_exiting :: proc() -> (wait: i32) {
		for w in S.windows do if w.exiting {
			if exit_left(w) == 0 do exit_end(w)
			else do wait = max(wait, exit_left(w))
		}
		return
	}
	for {
		for w in S.windows do if w.exiting && w.dirty do w.dirty = !exit_draw(w)
		wait := any_exiting()
		if wait == 0 do return
		if !wayland_wait(wait) do return
	}
}

// --- pixels ----------------------------------------------------------------

@(private)
premultiply :: proc(c: mu.Color, level: f32 = 1) -> u32 {
	a := u32(f32(c.a) * clamp(level, 0, 1) + 0.5)
	m :: proc(v: u8, a: u32) -> u32 {return (u32(v) * a + 127) / 255}
	return a << 24 | m(c.r, a) << 16 | m(c.g, a) << 8 | m(c.b, a)
}

@(private)
fade_factor :: proc(f: f32) -> u32 {return u32(clamp(f, 0, 1) * 256 + 0.5)}

// Logical rect -> the device pixels it touches, moved by `offset` pixels.
@(private)
px_rect :: proc(r: mu.Rect, scale: f32, offset: [2]i32, w, h: i32) -> Px_Rect {
	p := Px_Rect {
		i32(math.floor(f32(r.x) * scale)) + offset.x, i32(math.floor(f32(r.y) * scale)) + offset.y,
		i32(math.ceil(f32(r.x + r.w) * scale)) + offset.x, i32(math.ceil(f32(r.y + r.h) * scale)) + offset.y,
	}
	p.x0, p.x1 = clamp(p.x0, 0, w), clamp(p.x1, 0, w)
	p.y0, p.y1 = clamp(p.y0, 0, h), clamp(p.y1, 0, h)
	if p.x1 <= p.x0 || p.y1 <= p.y0 do return {}
	return p
}

@(private)
fill_rect :: proc(b: ^Buffer, r: Px_Rect, color: u32) {
	if r.x1 <= r.x0 do return
	for y in r.y0 ..< r.y1 {
		row := b.pixels[y * b.w + r.x0:][:r.x1 - r.x0]
		#no_bounds_check for i in 0 ..< len(row) do row[i] = color
	}
}

@(private)
fill_outside :: proc(b: ^Buffer, inner: Px_Rect, color: u32) {
	fill_rect(b, {0, 0, b.w, inner.y0}, color)
	fill_rect(b, {0, inner.y0, inner.x0, inner.y1}, color)
	fill_rect(b, {inner.x1, inner.y0, b.w, inner.y1}, color)
	fill_rect(b, {0, inner.y1, b.w, b.h}, color)
}

// dst = src * k / 256 within r, all four premultiplied channels. The buffers
// have the same size and may be the same.
@(private)
pixels_scale :: proc(dst, src: ^Buffer, r: Px_Rect, k: u32) {
	if r.x1 <= r.x0 do return
	n := int(r.x1 - r.x0)
	for y in r.y0 ..< r.y1 {
		at := y * src.w + r.x0
		s, d := raw_data(src.pixels[at:][:n]), raw_data(dst.pixels[at:][:n])
		for i in 0 ..< n {
			p := s[i]
			rb := ((p & 0x00ff00ff) * k + 0x00800080) >> 8 & 0x00ff00ff
			ag := ((p >> 8 & 0x00ff00ff) * k + 0x00800080) & 0xff00ff00
			d[i] = rb | ag
		}
	}
}
