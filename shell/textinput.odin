package shell

// Input methods (fcitx5, ibus, ...) through zwp_text_input_v3.
//
// The input method takes the keys, and sends back the text being composed
// (the preedit) and the finished text (a commit). Only a window that draws a
// text_field turns it on, so shortcuts elsewhere keep getting plain keys. We
// tell it where the caret is, for its candidate window, and what the field is
// for.

import mu "vendor:microui"

import wl "../deps/odin-wayland"
import "../protocols/zwpti"

// What a field is for: a hint for the input method.
Text_Purpose :: enum {Normal, Latin, Number, Url, Email, Terminal}

@(private)
Text_Input :: struct {
	obj:       ^zwpti.text_input_v3,
	window:    ^Window, // has the text-input focus; requests only count while set
	enabled:   bool,
	commits:   u32,     // number of commit requests; `done` echoes it
	stale:     bool,    // the last `done` answered an older state: wait for a newer one

	// from the input method; the pending half applies on `done`
	next_preedit, next_commit: [dynamic]u8,
	next_cursor: [2]i32,
	preedit:   [dynamic]u8,
	cursor:    [2]i32,  // bytes in preedit; -1 = hidden

	// the field drawn this frame, and what was last sent
	field, sent: Text_Field,
}

@(private)
Text_Field :: struct {
	ui:      ^mu.Context, // nil: no focused field
	caret:   mu.Rect,     // logical px in the window
	purpose: Text_Purpose,
}

// mu.textbox_raw that works with input methods: the text being composed is
// shown underlined at the caret. Use it instead of mu.textbox.
text_field :: proc(ctx: ^mu.Context, buf: []u8, length: ^int, id: mu.Id, r: mu.Rect, opt := mu.Options{}, purpose := Text_Purpose.Normal) -> mu.Result_Set {
	mark := ctx.command_list.idx
	res := mu.textbox_raw(ctx, buf, length, id, r, opt)
	if ctx.focus_id != id do return res

	font := ctx.style.font
	text := string(buf[:length^])
	sel := ctx.textbox_state.selection
	th := ctx.text_height(font)
	caret := mu.Rect{0, r.y + (r.h - th) / 2, 1, th}

	if !text_input_composing(ctx) {
		caret.x = r.x + ctx.textbox_offset + ctx.text_width(font, text[:sel[0]])
	} else {
		// draw it again, with the preedit in place of the selection
		ctx.command_list.idx = mark
		ti := &S.seat.text_input
		pre := string(ti.preedit[:])
		before, after := text[:min(sel[0], sel[1])], text[max(sel[0], sel[1]):]
		hidden := ti.cursor[0] < 0 || ti.cursor[1] < 0
		from := clamp(int(min(ti.cursor[0], ti.cursor[1])), 0, len(pre))
		to := clamp(int(max(ti.cursor[0], ti.cursor[1])), 0, len(pre))
		if hidden do from, to = len(pre), len(pre)

		bw, pw := ctx.text_width(font, before), ctx.text_width(font, pre)
		head := bw + ctx.text_width(font, pre[:to])
		pad := ctx.style.padding
		lo := max(pad - head, r.w - (bw + pw + ctx.text_width(font, after)) - pad)
		hi := min(r.w - head - pad, pad)
		ctx.textbox_offset = clamp(ctx.textbox_offset, lo, hi)
		x := r.x + ctx.textbox_offset
		caret.x = x + head

		color := ctx.style.colors[.TEXT]
		mu.draw_control_frame(ctx, id, r, .BASE, opt)
		mu.push_clip_rect(ctx, r)
		if from != to { // the part being converted
			fx := bw + ctx.text_width(font, pre[:from])
			mu.draw_rect(ctx, {x + fx, caret.y, head - fx, th}, ctx.style.colors[.SELECTION_BG])
		}
		mu.draw_text(ctx, font, before, {x, caret.y}, color)
		mu.draw_text(ctx, font, pre, {x + bw, caret.y}, color)
		mu.draw_text(ctx, font, after, {x + bw + pw, caret.y}, color)
		mu.draw_rect(ctx, {x + bw, caret.y + th, pw, 1}, color)
		if !hidden && from == to do mu.draw_rect(ctx, caret, color)
		mu.pop_clip_rect(ctx)
	}
	caret.x = clamp(caret.x, r.x, r.x + max(r.w - 1, 0))
	S.seat.text_input.field = {ctx, caret, purpose}
	return res
}

// Whether an input method is in the middle of composing text in this window
// (e.g. to hide a placeholder).
text_input_composing :: proc(ctx: ^mu.Context) -> bool {
	ti := &S.seat.text_input
	return ti.window != nil && ti.window.ui == ctx && ti.enabled && len(ti.preedit) > 0
}

// ---------------------------------------------------------------------------
// Internals
// ---------------------------------------------------------------------------

@(private)
text_input_create :: proc() {
	if S.text_input_mgr == nil || S.seat.seat == nil do return
	ti := &S.seat.text_input
	ti.obj = zwpti.text_input_manager_v3_get_text_input(S.text_input_mgr, S.seat.seat)
	zwpti.text_input_v3_add_listener(ti.obj, &text_input_listener, nil)
}

@(private)
text_input_destroy :: proc() {
	ti := &S.seat.text_input
	if ti.obj != nil do zwpti.text_input_v3_destroy(ti.obj)
	delete(ti.next_preedit)
	delete(ti.next_commit)
	delete(ti.preedit)
	ti^ = {}
}

@(private)
text_input_commit :: proc(ti: ^Text_Input) {
	zwpti.text_input_v3_commit(ti.obj)
	ti.commits += 1
}

@(private)
text_input_clear :: proc(ti: ^Text_Input) {
	clear(&ti.preedit)
	clear(&ti.next_preedit)
	clear(&ti.next_commit)
	ti.stale = false
}

@(private)
text_input_disable :: proc(ti: ^Text_Input) {
	if !ti.enabled do return
	zwpti.text_input_v3_disable(ti.obj)
	text_input_commit(ti)
	ti.enabled = false
	text_input_clear(ti)
}

// After a frame of w: tell the input method about the field that was drawn.
@(private)
text_input_sync :: proc(w: ^Window) {
	ti := &S.seat.text_input
	if ti.obj == nil || ti.window != w do return
	if ti.field.ui != w.ui {
		text_input_disable(ti)
		return
	}
	if ti.enabled && (ti.stale || ti.sent == ti.field) do return
	if !ti.enabled {
		text_input_clear(ti)
		zwpti.text_input_v3_enable(ti.obj)
		ti.enabled = true
	}
	hint := zwpti.text_input_v3_content_hint.none
	purpose := zwpti.text_input_v3_content_purpose.normal
	switch ti.field.purpose {
	case .Normal:
	case .Latin:    hint = .latin
	case .Number:   purpose = .number
	case .Url:      purpose = .url
	case .Email:    purpose = .email
	case .Terminal: purpose = .terminal
	}
	c := ti.field.caret
	zwpti.text_input_v3_set_content_type(ti.obj, hint, purpose)
	zwpti.text_input_v3_set_cursor_rectangle(ti.obj, c.x, c.y, c.w, c.h)
	text_input_commit(ti)
	ti.sent = ti.field
}

// w is going away, while its surface still exists.
@(private)
text_input_forget :: proc(w: ^Window) {
	ti := &S.seat.text_input
	if ti.window != w do return
	text_input_disable(ti)
	ti.window = nil
}

@(private)
text_input_enter :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, surf: ^wl.surface) {
	context = S.ctx
	ti := &S.seat.text_input
	ti.window = window_for_surface(surf)
	ti.enabled = false
	window_redraw(ti.window) // enables it if there is a field
}
@(private)
text_input_leave :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, surf: ^wl.surface) {
	context = S.ctx
	ti := &S.seat.text_input
	window_redraw(ti.window)
	text_input_disable(ti)
	ti.window = nil
}
@(private)
text_input_preedit :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, text: cstring, begin, end: i32) {
	context = S.ctx
	ti := &S.seat.text_input
	clear(&ti.next_preedit)
	append(&ti.next_preedit, string(text))
	ti.next_cursor = {begin, end}
}
@(private)
text_input_commit_string :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, text: cstring) {
	context = S.ctx
	ti := &S.seat.text_input
	clear(&ti.next_commit)
	append(&ti.next_commit, string(text))
}
@(private)
text_input_done :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, serial: u32) {
	context = S.ctx
	ti := &S.seat.text_input
	if ti.window == nil || !ti.enabled {
		text_input_clear(ti)
		return
	}
	// finished text goes through the queue like typed text, so it keeps its
	// place among the keys
	text := string(ti.next_commit[:])
	ev := Input_Event{kind = .Text}
	for r, i in text {
		if r < 0x20 || r == 0x7f do continue // one line: no newlines or tabs
		n := min(rune_len(r), len(text) - i)
		if ev.text_len + n > len(ev.text) {
			push_event(ti.window, ev)
			ev = {kind = .Text}
		}
		copy(ev.text[ev.text_len:], text[i:][:n])
		ev.text_len += n
	}
	if ev.text_len > 0 do push_event(ti.window, ev)

	// no preedit since the last `done` means there is none any more
	ti.preedit, ti.next_preedit = ti.next_preedit, ti.preedit
	ti.cursor = ti.next_cursor
	clear(&ti.next_preedit)
	clear(&ti.next_commit)
	ti.stale = serial != ti.commits
	window_redraw(ti.window)
}

@(private)
rune_len :: proc(r: rune) -> int {
	return 1 if r < 0x80 else 2 if r < 0x800 else 3 if r < 0x10000 else 4
}

// We never send the surrounding text, so nothing may be deleted from it.
@(private)
text_input_delete_surrounding :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, before, after: u32) {}
// version 2 only; we bind version 1
@(private)
text_input_action :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, action: zwpti.text_input_v3_action, serial: u32) {}
@(private)
text_input_language :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, language: cstring) {}
@(private)
text_input_preedit_hint :: proc "c" (data: rawptr, t: ^zwpti.text_input_v3, start, end: u32, hint: zwpti.text_input_v3_preedit_hint) {}

@(private)
text_input_listener := zwpti.text_input_v3_listener {
	enter                   = text_input_enter,
	leave                   = text_input_leave,
	preedit_string          = text_input_preedit,
	commit_string           = text_input_commit_string,
	delete_surrounding_text = text_input_delete_surrounding,
	done                    = text_input_done,
	action                  = text_input_action,
	language                = text_input_language,
	preedit_hint            = text_input_preedit_hint,
}
