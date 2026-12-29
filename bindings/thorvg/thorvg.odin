// Minimal hand-written Odin bindings for the ThorVG C API (v1.1.x,
// src/bindings/capi/thorvg_capi.h). Only what ogbar uses; see README.
package thorvg

import "core:c"

when ODIN_OS == .Linux {
	foreign import lib {
		"../../build/thorvg/src/libthorvg-1.a",
		"system:stdc++",
		"system:m",
	}
}

Canvas :: distinct rawptr
Paint  :: distinct rawptr

Result :: enum c.int {
	SUCCESS                = 0,
	INVALID_ARGUMENT       = 1,
	INSUFFICIENT_CONDITION = 2,
	FAILED_ALLOCATION      = 3,
	MEMORY_CORRUPTION      = 4,
	NOT_SUPPORTED          = 5,
	UNKNOWN                = 255,
}

Colorspace :: enum c.int {
	ABGR8888   = 0, // premultiplied
	ARGB8888   = 1, // premultiplied == wl_shm ARGB8888
	ABGR8888S  = 2,
	ARGB8888S  = 3,
	GRAYSCALE8 = 4,
	XBGR8888   = 5,
	XRGB8888   = 6,
	UNKNOWN    = 255,
}

Engine_Option :: enum c.int {
	NONE         = 0,
	DEFAULT      = 1 << 0,
	SMART_RENDER = 1 << 1,
	ALIASED      = 1 << 2,
}

Point :: struct { x, y: f32 }

Text_Metrics :: struct {
	ascent:  f32, // baseline to top, positive
	descent: f32, // baseline to bottom, negative
	linegap: f32,
	advance: f32,
}

Stroke_Cap :: enum c.int {
	BUTT   = 0,
	ROUND  = 1,
	SQUARE = 2,
}

Stroke_Join :: enum c.int {
	MITER = 0,
	ROUND = 1,
	BEVEL = 2,
}

Glyph_Metrics :: struct {
	advance: f32,
	bearing: f32,
	min:     Point,
	max:     Point,
}

@(default_calling_convention = "c", link_prefix = "tvg_")
foreign lib {
	engine_init :: proc(threads: c.uint) -> Result ---
	engine_term :: proc() -> Result ---

	swcanvas_create :: proc(op: Engine_Option) -> Canvas ---
	swcanvas_set_target :: proc(canvas: Canvas, buffer: [^]u32, stride, w, h: u32, cs: Colorspace) -> Result ---
	canvas_destroy :: proc(canvas: Canvas) -> Result ---
	canvas_add :: proc(canvas: Canvas, paint: Paint) -> Result ---
	// paint == nil removes (and frees) every paint on the canvas
	canvas_remove :: proc(canvas: Canvas, paint: Paint) -> Result ---
	canvas_update :: proc(canvas: Canvas) -> Result ---
	canvas_draw :: proc(canvas: Canvas, clear: bool) -> Result ---
	canvas_sync :: proc(canvas: Canvas) -> Result ---

	paint_rel :: proc(paint: Paint) -> Result ---
	paint_scale :: proc(paint: Paint, factor: f32) -> Result ---
	paint_translate :: proc(paint: Paint, x, y: f32) -> Result ---
	paint_set_opacity :: proc(paint: Paint, opacity: u8) -> Result ---
	paint_set_clip :: proc(paint: Paint, clipper: Paint) -> Result ---

	shape_new :: proc() -> Paint ---
	shape_append_rect :: proc(paint: Paint, x, y, w, h, rx, ry: f32, cw: bool) -> Result ---
	shape_set_fill_color :: proc(paint: Paint, r, g, b, a: u8) -> Result ---
	shape_move_to :: proc(paint: Paint, x, y: f32) -> Result ---
	shape_line_to :: proc(paint: Paint, x, y: f32) -> Result ---
	shape_close :: proc(paint: Paint) -> Result ---
	shape_append_circle :: proc(paint: Paint, cx, cy, rx, ry: f32, cw: bool) -> Result ---
	shape_set_stroke_width :: proc(paint: Paint, width: f32) -> Result ---
	shape_set_stroke_color :: proc(paint: Paint, r, g, b, a: u8) -> Result ---
	shape_set_stroke_cap :: proc(paint: Paint, cap: Stroke_Cap) -> Result ---
	shape_set_stroke_join :: proc(paint: Paint, join: Stroke_Join) -> Result ---

	paint_duplicate :: proc(paint: Paint) -> Paint ---
	paint_unref :: proc(paint: Paint, free: bool) -> u16 ---

	picture_new :: proc() -> Paint ---
	picture_load :: proc(picture: Paint, path: cstring) -> Result ---
	// data: w*h pixels; copy = true makes ThorVG keep its own copy
	picture_load_raw :: proc(picture: Paint, data: [^]u32, w, h: u32, cs: Colorspace, copy: bool) -> Result ---
	picture_load_data :: proc(picture: Paint, data: [^]u8, size: u32, mimetype: cstring, rpath: cstring, copy: bool) -> Result ---
	picture_set_size :: proc(picture: Paint, w, h: f32) -> Result ---
	picture_get_size :: proc(picture: Paint, w, h: ^f32) -> Result ---

	scene_new :: proc() -> Paint ---
	scene_add :: proc(scene: Paint, paint: Paint) -> Result ---

	text_new :: proc() -> Paint ---
	text_set_font :: proc(text: Paint, name: cstring) -> Result ---
	text_set_size :: proc(text: Paint, size: f32) -> Result --- // points; px = pt * 96/72
	text_set_text :: proc(text: Paint, utf8: cstring) -> Result ---
	text_set_color :: proc(text: Paint, r, g, b: u8) -> Result ---
	text_get_text_metrics :: proc(text: Paint, metrics: ^Text_Metrics) -> Result ---
	// Metrics of the glyph at `ch`; `next` receives the start of the following character.
	text_get_glyph_metrics :: proc(text: Paint, ch: cstring, metrics: ^Glyph_Metrics, next: ^cstring) -> Result ---

	// Font is registered under its file name without extension.
	font_load :: proc(path: cstring) -> Result ---
	font_unload :: proc(path: cstring) -> Result ---
}

// Text sizes are in points; this converts a pixel size.
px_to_pt :: #force_inline proc "contextless" (px: f32) -> f32 {return px * 72.0 / 96.0}
