// Minimal hand-written Odin bindings for fcft 3.x (/usr/include/fcft/fcft.h).
// fcft does font lookup + per-glyph fallback (fontconfig), shaping
// (HarfBuzz) and rasterisation (FreeType); glyphs come back as pixman images.
package fcft

import "core:c"
import px "../pixman"

foreign import lib "system:fcft"

Log_Colorize :: enum c.int { NEVER, ALWAYS, AUTO }
Log_Class    :: enum c.int { NONE, ERROR, WARNING, INFO, DEBUG }

Subpixel :: enum c.int {
	DEFAULT,        // from fontconfig
	NONE,           // grayscale AA (use this on translucent surfaces)
	HORIZONTAL_RGB,
	HORIZONTAL_BGR,
	VERTICAL_RGB,
	VERTICAL_BGR,
}

Capabilities :: enum c.int {
	GRAPHEME_SHAPING = 0x1,
	TEXT_RUN_SHAPING = 0x2,
	SVG              = 0x4,
}

Emoji_Presentation :: enum c.int { DEFAULT, TEXT, EMOJI }

Font :: struct {
	name:        cstring,
	height:      c.int,
	descent:     c.int,
	ascent:      c.int,
	max_advance: struct { x, y: c.int },
	underline:   struct { position, thickness: c.int },
	strikeout:   struct { position, thickness: c.int },
	antialias:   bool,
	subpixel:    Subpixel,
}

Glyph :: struct {
	cp:             u32,
	cols:           c.int,
	font_name:      cstring,
	pix:            ^px.Image,
	x, y:           c.int, // pen-relative offset: draw at (pen_x + x, baseline - y)
	width, height:  c.int,
	advance:        struct { x, y: c.int },
	is_color_glyph: bool,  // blend pix directly instead of using it as a mask
}

Text_Run :: struct {
	glyphs:  [^]^Glyph,
	cluster: [^]c.int,
	count:   c.size_t,
}

@(default_calling_convention = "c", link_prefix = "fcft_")
foreign lib {
	init :: proc(colorize: Log_Colorize, do_syslog: bool, log_level: Log_Class) -> bool ---
	fini :: proc() ---
	capabilities :: proc() -> Capabilities ---

	// names[0] is the primary font; any others are explicit fallbacks
	// (fontconfig fallback applies on top). attributes e.g. "pixelsize=18".
	from_name :: proc(count: c.size_t, names: [^]cstring, attributes: cstring) -> ^Font ---
	destroy :: proc(font: ^Font) ---

	rasterize_char_utf32 :: proc(font: ^Font, cp: u32, subpixel: Subpixel) -> ^Glyph ---
	rasterize_text_run_utf32 :: proc(font: ^Font, len: c.size_t, text: [^]u32, subpixel: Subpixel) -> ^Text_Run ---
	text_run_destroy :: proc(run: ^Text_Run) ---
	kerning :: proc(font: ^Font, left, right: u32, x, y: ^c.long) -> bool ---

	set_emoji_presentation :: proc(font: ^Font, presentation: Emoji_Presentation) ---
}
