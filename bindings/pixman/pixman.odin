// Minimal hand-written Odin bindings for pixman (/usr/include/pixman-1/pixman.h),
// just enough to composite fcft glyphs onto a wl_shm buffer.
package pixman

import "core:c"

foreign import lib "system:pixman-1"

Image :: struct {} // opaque pixman_image_t

Format_Code :: enum u32 {
	// PIXMAN_FORMAT(32, PIXMAN_TYPE_ARGB, 8, 8, 8, 8): premultiplied, == wl_shm ARGB8888
	a8r8g8b8 = 32 << 24 | 2 << 16 | 8 << 12 | 8 << 8 | 8 << 4 | 8,
}

Op :: enum c.int {
	CLEAR = 0,
	SRC   = 1,
	DST   = 2,
	OVER  = 3,
}

// 16 bits per channel, premultiplied.
Color :: struct {
	red, green, blue, alpha: u16,
}

Box32 :: struct {
	x1, y1, x2, y2: i32,
}

Region32 :: struct {
	extents: Box32,
	data:    rawptr,
}

@(default_calling_convention = "c", link_prefix = "pixman_")
foreign lib {
	image_create_bits_no_clear :: proc(format: Format_Code, width, height: c.int, bits: [^]u32, rowstride_bytes: c.int) -> ^Image ---
	image_create_solid_fill :: proc(color: ^Color) -> ^Image ---
	image_unref :: proc(image: ^Image) -> b32 ---
	image_set_clip_region32 :: proc(image: ^Image, region: ^Region32) -> b32 ---
	image_composite32 :: proc(op: Op, src, mask, dest: ^Image, src_x, src_y, mask_x, mask_y, dest_x, dest_y, width, height: i32) ---

	region32_init_rect :: proc(region: ^Region32, x, y: c.int, width, height: c.uint) ---
	region32_fini :: proc(region: ^Region32) ---
}

// 8-bit straight-alpha RGBA -> premultiplied 16-bit pixman colour.
color_from_rgba8 :: proc "contextless" (r, g, b, a: u8) -> Color {
	pm :: #force_inline proc "contextless" (v, a: u8) -> u16 {
		return u16(u32(v) * u32(a) / 255 * 257)
	}
	return {pm(r, a), pm(g, a), pm(b, a), u16(a) * 257}
}
