package shell

// Small widgets on top of microui for bar-style layouts, where things sit at
// computed positions rather than in microui's row layout. All of microui's
// own widgets (layout_row, textbox, slider, checkbox, ...) work as well.

import mu "vendor:microui"

Clicks :: mu.Mouse_Set

// Text at an absolute rect, in its own colour and font.
label :: proc(ctx: ^mu.Context, r: mu.Rect, text: string, color: mu.Color, font: mu.Font = nil, opt: mu.Options = {.ALIGN_CENTER}) {
	old_col, old_font := ctx.style.colors[.TEXT], ctx.style.font
	ctx.style.colors[.TEXT] = color
	if font != nil do ctx.style.font = font
	mu.draw_control_text(ctx, clip_text(text, MAX_TEXT), r, .TEXT, opt)
	ctx.style.colors[.TEXT], ctx.style.font = old_col, old_font
}

// Button at an absolute rect. `id` keeps it the same widget while its text
// changes (a clock); it defaults to the text. Returns the mouse buttons that
// went down on it this frame: `.LEFT in clicks`.
button :: proc(ctx: ^mu.Context, r: mu.Rect, text: string, color: mu.Color, id: string = "", font: mu.Font = nil, active := false) -> (clicks: Clicks) {
	uid := mu.get_id(ctx, id if id != "" else text)
	mu.update_control(ctx, uid, r, {})
	if ctx.focus_id == uid && ctx.mouse_pressed_bits != {} {
		clicks = ctx.mouse_pressed_bits
	}
	frame: mu.Color_Type = .BUTTON
	if ctx.focus_id == uid || active do frame = .BUTTON_FOCUS
	else if ctx.hover_id == uid do frame = .BUTTON_HOVER
	mu.draw_rect(ctx, r, ctx.style.colors[frame])
	label(ctx, r, text, color, font)
	return
}

// Is the mouse over r (and not over a higher container)?
hovered :: proc(ctx: ^mu.Context, r: mu.Rect) -> bool {
	return mu.mouse_over(ctx, r)
}

// Lays items out from both ends of a strip, for bars.
//
//   row := shell.row(ctx, {0, 0, w, h}, pad = 8)
//   shell.row_label(&row, .Left, "hello", FG)
//   if .LEFT in shell.row_button(&row, .Right, clock, FG, id = "clock") { ... }
Row :: struct {
	ctx:          ^mu.Context,
	rect:         mu.Rect,
	left, right:  i32, // next free x from each side
	pad:          i32, // inside each item, each side
	gap:          i32, // between items
	inset:        i32, // vertical, top and bottom
	last:         mu.Rect,
}

Side :: enum {Left, Right}

row :: proc(ctx: ^mu.Context, r: mu.Rect, pad: i32 = 8, gap: i32 = 2, inset: i32 = 3) -> Row {
	return {ctx = ctx, rect = r, left = r.x + gap, right = r.x + r.w - gap, pad = pad, gap = gap, inset = inset}
}

// Reserves a slot of width w (plus padding) and returns it.
row_slot :: proc(rw: ^Row, side: Side, w: i32) -> mu.Rect {
	w := w + rw.pad * 2
	r := mu.Rect{0, rw.rect.y + rw.inset, w, rw.rect.h - rw.inset * 2}
	switch side {
	case .Left:
		r.x = rw.left
		rw.left += w + rw.gap
	case .Right:
		rw.right -= w
		r.x = rw.right
		rw.right -= rw.gap
	}
	rw.last = r
	return r
}

row_label :: proc(rw: ^Row, side: Side, text: string, color: mu.Color, font: mu.Font = nil) {
	if text == "" do return
	label(rw.ctx, row_slot(rw, side, text_width(text, font)), text, color, font)
}

row_button :: proc(rw: ^Row, side: Side, text: string, color: mu.Color, id: string = "", font: mu.Font = nil, active := false) -> Clicks {
	r := row_slot(rw, side, text_width(text, font))
	return button(rw.ctx, r, text, color, id, font, active)
}

// Space left between the two sides.
row_remaining :: proc(rw: ^Row) -> mu.Rect {
	return {rw.left, rw.rect.y + rw.inset, max(rw.right - rw.left, 0), rw.rect.h - rw.inset * 2}
}

// A rect of size (w, h) centred in r.
center :: proc(r: mu.Rect, w, h: i32) -> mu.Rect {
	return {r.x + (r.w - w) / 2, r.y + (r.h - h) / 2, w, h}
}

// A horizontal slider: drag or scroll. value stays within lo..hi; scroll
// moves it by step. Returns true when the user changed it this frame.
slider :: proc(ctx: ^mu.Context, r: mu.Rect, value: ^f32, lo, hi: f32, id: string, track, fill: mu.Color, step: f32 = 0) -> bool {
	uid := mu.get_id(ctx, id)
	mu.update_control(ctx, uid, r, {})
	old := value^
	if ctx.focus_id == uid && .LEFT in ctx.mouse_down_bits && r.w > 0 {
		t := clamp(f32(ctx.mouse_pos.x - r.x) / f32(r.w), 0, 1)
		value^ = lo + t * (hi - lo)
	}
	if step > 0 && mu.mouse_over(ctx, r) && ctx.scroll_delta.y != 0 {
		value^ += -step if ctx.scroll_delta.y > 0 else step
	}
	value^ = clamp(value^, lo, hi)

	h := min(r.h, 8)
	tr := mu.Rect{r.x, r.y + (r.h - h) / 2, r.w, h}
	set_radius(ctx, f32(h) / 2)
	mu.draw_rect(ctx, tr, track)
	t := (value^ - lo) / (hi - lo) if hi > lo else 0
	fw := max(i32(f32(r.w) * t), h)
	mu.draw_rect(ctx, {tr.x, tr.y, fw, h}, fill)
	// knob
	k := min(r.h, 16)
	set_radius(ctx, f32(k) / 2)
	mu.draw_rect(ctx, {tr.x + fw - k / 2 - h / 2, r.y + (r.h - k) / 2, k, k}, fill)
	set_radius(ctx, -1)
	return value^ != old
}

// A filled bar (battery, disk, ...): t in 0..1.
progress :: proc(ctx: ^mu.Context, r: mu.Rect, t: f32, track, fill: mu.Color) {
	set_radius(ctx, f32(r.h) / 2)
	mu.draw_rect(ctx, r, track)
	if t > 0 do mu.draw_rect(ctx, {r.x, r.y, max(i32(f32(r.w) * clamp(t, 0, 1)), r.h), r.h}, fill)
	set_radius(ctx, -1)
}

Ellipsis :: enum {End, Middle}

// Shortens s with "…" so it fits in max_w logical px.
fit_text :: proc(s: string, max_w: i32, font: mu.Font = nil, where_ := Ellipsis.End) -> string {
	if max_w <= 0 do return ""
	s := clip_text(s, MAX_TEXT)
	if text_width(s, font) <= max_w do return s
	runes := utf8_runes(s)
	lo, hi := 0, len(runes)
	best := "…"
	for lo <= hi {
		n := (lo + hi) / 2
		cand: string
		switch where_ {
		case .End:
			cand = join_runes(runes[:n], "…", nil)
		case .Middle:
			head := (n + 1) / 2
			cand = join_runes(runes[:head], "…", runes[len(runes) - (n - head):])
		}
		if text_width(cand, font) <= max_w {
			best = cand
			lo = n + 1
		} else {
			hi = n - 1
		}
	}
	return best
}

@(private)
utf8_runes :: proc(s: string) -> []rune {
	out := make([dynamic]rune, 0, len(s), context.temp_allocator)
	for r in s do append(&out, r)
	return out[:]
}

@(private)
join_runes :: proc(a: []rune, mid: string, b: []rune) -> string {
	buf := make([dynamic]u8, context.temp_allocator)
	for r in a {
		bytes, n := utf8_encode(r)
		append(&buf, ..bytes[:n])
	}
	append(&buf, mid)
	for r in b {
		bytes, n := utf8_encode(r)
		append(&buf, ..bytes[:n])
	}
	return string(buf[:])
}

@(private)
utf8_encode :: proc(r: rune) -> ([4]u8, int) {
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
