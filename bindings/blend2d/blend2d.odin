// Minimal hand-written Odin bindings for the Blend2D C API (v0.21, snake_case
// API). Only what ogbar uses. Layouts checked against
// deps/blend2d/blend2d/core/*.h; see README for how to extend.
package blend2d

import "core:c"

when ODIN_OS == .Linux {
	foreign import lib {
		"../../build/blend2d/libblend2d.a",
		"system:pthread",
		"system:m",
		"system:rt",
	}
}

Result :: u32
SUCCESS :: Result(0)

// Every BL*Core object is a 16-byte BLObjectDetail.
Object_Core :: struct #align(8) {
	_d: [16]u8,
}
Image_Core      :: distinct Object_Core
Context_Core    :: distinct Object_Core
Font_Core       :: distinct Object_Core
Font_Face_Core  :: distinct Object_Core
Glyph_Buffer_Core :: struct {
	impl: rawptr,
}

Point   :: struct { x, y: f64 }
Point_I :: struct { x, y: i32 }
Rect    :: struct { x, y, w, h: f64 }
Box     :: struct { x0, y0, x1, y1: f64 }
Round_Rect :: struct { x, y, w, h, rx, ry: f64 }
Circle  :: struct { cx, cy, r: f64 }
Line    :: struct { x0, y0, x1, y1: f64 }

Context_Create_Info :: struct {
	flags:               u32,
	thread_count:        u32,
	cpu_features:        u32,
	command_queue_limit: u32,
	saved_state_limit:   u32,
	pixel_origin:        Point_I,
	reserved:            [1]u32,
}

Context_Cookie :: struct {
	data: [2]u64,
}

Font_Metrics :: struct {
	size:                    f32,
	ascent:                  f32,
	v_ascent:                f32,
	descent:                 f32,
	v_descent:               f32,
	line_gap:                f32,
	x_height:                f32,
	cap_height:              f32,
	x_min, y_min:            f32,
	x_max, y_max:            f32,
	underline_position:      f32,
	underline_thickness:     f32,
	strikethrough_position:  f32,
	strikethrough_thickness: f32,
}

Text_Metrics :: struct {
	advance:          Point,
	leading_bearing:  Point,
	trailing_bearing: Point,
	bounding_box:     Box,
}

Format :: enum u32 {
	NONE   = 0,
	PRGB32 = 1, // premultiplied ARGB32 == wl_shm ARGB8888
	XRGB32 = 2,
	A8     = 3,
}

Data_Access_Flags :: enum u32 {
	NO_FLAGS = 0,
	READ     = 1,
	WRITE    = 2,
	RW       = 3,
}

Comp_Op :: enum u32 {
	SRC_OVER = 0,
	SRC_COPY = 1,
}

Geometry_Type :: enum u32 {
	RECTD      = 4,
	CIRCLE     = 5,
	ROUND_RECT = 7,
	LINE       = 11,
}

Transform_Op :: enum u32 {
	RESET     = 0,
	ASSIGN    = 1,
	TRANSLATE = 2,
	SCALE     = 3,
}

Text_Encoding :: enum u32 {
	UTF8 = 0,
}

Destroy_External_Data_Func :: proc "c" (impl, external_data, user_data: rawptr)

@(default_calling_convention = "c", link_prefix = "bl_")
foreign lib {
	image_init_as_from_data :: proc(self: ^Image_Core, w, h: c.int, format: Format, pixel_data: rawptr, stride: int, access: Data_Access_Flags, destroy_func: Destroy_External_Data_Func, user_data: rawptr) -> Result ---
	image_destroy :: proc(self: ^Image_Core) -> Result ---

	context_init_as :: proc(self: ^Context_Core, image: ^Image_Core, cci: ^Context_Create_Info) -> Result ---
	context_end :: proc(self: ^Context_Core) -> Result ---
	context_destroy :: proc(self: ^Context_Core) -> Result ---
	context_save :: proc(self: ^Context_Core, cookie: ^Context_Cookie) -> Result ---
	context_restore :: proc(self: ^Context_Core, cookie: ^Context_Cookie) -> Result ---
	context_apply_transform_op :: proc(self: ^Context_Core, op: Transform_Op, op_data: rawptr) -> Result ---
	context_set_comp_op :: proc(self: ^Context_Core, op: Comp_Op) -> Result ---
	context_set_stroke_width :: proc(self: ^Context_Core, width: f64) -> Result ---
	context_clip_to_rect_d :: proc(self: ^Context_Core, rect: ^Rect) -> Result ---
	context_restore_clipping :: proc(self: ^Context_Core) -> Result ---
	context_clear_all :: proc(self: ^Context_Core) -> Result ---
	context_fill_all_rgba32 :: proc(self: ^Context_Core, rgba32: u32) -> Result ---
	context_fill_rect_d_rgba32 :: proc(self: ^Context_Core, rect: ^Rect, rgba32: u32) -> Result ---
	context_fill_geometry_rgba32 :: proc(self: ^Context_Core, type: Geometry_Type, data: rawptr, rgba32: u32) -> Result ---
	context_stroke_geometry_rgba32 :: proc(self: ^Context_Core, type: Geometry_Type, data: rawptr, rgba32: u32) -> Result ---
	context_fill_utf8_text_d_rgba32 :: proc(self: ^Context_Core, origin: ^Point, font: ^Font_Core, text: [^]u8, size: c.size_t, rgba32: u32) -> Result ---

	font_face_init :: proc(self: ^Font_Face_Core) -> Result ---
	font_face_destroy :: proc(self: ^Font_Face_Core) -> Result ---
	font_face_create_from_file :: proc(self: ^Font_Face_Core, file_name: cstring, read_flags: u32) -> Result ---

	font_init :: proc(self: ^Font_Core) -> Result ---
	font_destroy :: proc(self: ^Font_Core) -> Result ---
	font_create_from_face :: proc(self: ^Font_Core, face: ^Font_Face_Core, size: f32) -> Result ---
	font_get_metrics :: proc(self: ^Font_Core, out: ^Font_Metrics) -> Result ---
	font_shape :: proc(self: ^Font_Core, gb: ^Glyph_Buffer_Core) -> Result ---
	font_get_text_metrics :: proc(self: ^Font_Core, gb: ^Glyph_Buffer_Core, out: ^Text_Metrics) -> Result ---

	glyph_buffer_init :: proc(self: ^Glyph_Buffer_Core) -> Result ---
	glyph_buffer_destroy :: proc(self: ^Glyph_Buffer_Core) -> Result ---
	glyph_buffer_set_text :: proc(self: ^Glyph_Buffer_Core, text: rawptr, size: c.size_t, encoding: Text_Encoding) -> Result ---
}

// 0xAARRGGBB, straight (non-premultiplied) alpha, as Blend2D's *_rgba32 calls expect.
rgba32 :: #force_inline proc "contextless" (r, g, b, a: u8) -> u32 {
	return u32(a) << 24 | u32(r) << 16 | u32(g) << 8 | u32(b)
}
