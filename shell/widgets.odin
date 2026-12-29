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
	mu.draw_control_text(ctx, text, r, .TEXT, opt)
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
