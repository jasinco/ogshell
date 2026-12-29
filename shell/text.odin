package shell

import "core:fmt"
import "core:math"
import "core:strings"

import mu "vendor:microui"

import fcft "../bindings/fcft"

// A font as you ask for it: a fontconfig pattern and a logical pixel size.
// fcft fonts are created per output scale on first use, so text is always
// rasterised at device resolution. Characters the font lacks fall back to
// other fonts automatically (CJK, emoji, symbols).
@(private)
Font_Spec :: struct {
	pattern: cstring,
	size:    f32,
	cache:   [dynamic]Font_Entry,
}
@(private)
Font_Entry :: struct {
	scale120: u32,
	font:     ^fcft.Font,
}

@(private)
all_fonts: [dynamic]^Font_Spec

// Returns a font to put in ctx.style.font or pass to the widgets.
// Create fonts once (e.g. in setup), not per frame.
font_create :: proc(pattern: string, size: f32) -> mu.Font {
	f := new(Font_Spec)
	f.pattern = strings.clone_to_cstring(pattern)
	f.size = size
	append(&all_fonts, f)
	return mu.Font(f)
}

// Changes a font everywhere it is used. Not from a draw callback.
font_set :: proc(font: mu.Font, pattern: string, size: f32) {
	spec := cast(^Font_Spec)font
	if string(spec.pattern) == pattern && spec.size == size do return
	delete(spec.pattern)
	spec.pattern = strings.clone_to_cstring(pattern)
	spec.size = size
	width_cache_clear()
	for e in spec.cache do fcft.destroy(e.font)
	clear(&spec.cache)
}

// Creates the font the first time, changes it after that.
font_put :: proc(font: ^mu.Font, pattern: string, size: f32) {
	if font^ == nil do font^ = font_create(pattern, size)
	else do font_set(font^, pattern, size)
}

default_font :: proc() -> mu.Font {
	return mu.Font(S.default_font)
}

@(private)
font_get :: proc(font: mu.Font, scale120: u32) -> ^fcft.Font {
	spec := cast(^Font_Spec)font if font != nil else S.default_font
	for e in spec.cache do if e.scale120 == scale120 do return e.font

	names := [1]cstring{spec.pattern}
	attrs := strings.clone_to_cstring(fmt.tprintf("pixelsize=%.2f", spec.size * f32(scale120) / 120), context.temp_allocator)
	f := fcft.from_name(1, &names[0], attrs)
	if f == nil {
		fmt.eprintfln("shell: no font for %q", spec.pattern)
		return nil
	}
	// Outputs rarely have more than a couple of scales; drop the oldest beyond 4.
	if len(spec.cache) >= 4 {
		width_cache_clear()
		fcft.destroy(spec.cache[0].font)
		ordered_remove(&spec.cache, 0)
	}
	append(&spec.cache, Font_Entry{scale120, f})
	return f
}

@(private)
fonts_destroy :: proc() {
	for spec in all_fonts {
		width_cache_clear()
		for e in spec.cache do fcft.destroy(e.font)
		delete(spec.cache)
		delete(spec.pattern)
		free(spec)
	}
	clear(&all_fonts)
}

// A shaped (or per-codepoint) glyph sequence for one string.
@(private)
Run :: struct {
	glyphs: []^fcft.Glyph,
	run:    ^fcft.Text_Run, // non-nil when shaped; must be destroyed
}

@(private)
run_make :: proc(font: ^fcft.Font, s: string) -> (r: Run) {
	if font == nil do return
	s := clip_text(s, MAX_TEXT)
	cps := make([dynamic]u32, 0, len(s), context.temp_allocator)
	for c in s do append(&cps, u32(c))
	if len(cps) == 0 do return
	if S.shaping {
		r.run = fcft.rasterize_text_run_utf32(font, len(cps), raw_data(cps), .NONE)
		if r.run != nil {
			r.glyphs = r.run.glyphs[:r.run.count]
			return
		}
	}
	// No HarfBuzz: one glyph per codepoint (fallback still applies per glyph).
	gs := make([dynamic]^fcft.Glyph, 0, len(cps), context.temp_allocator)
	for cp in cps {
		if g := fcft.rasterize_char_utf32(font, cp, .NONE); g != nil do append(&gs, g)
	}
	r.glyphs = gs[:]
	return
}

@(private)
run_free :: proc(r: Run) {
	if r.run != nil do fcft.text_run_destroy(r.run)
}

@(private)
run_width_px :: proc(r: Run) -> i32 {
	w: i32
	for g in r.glyphs do w += g.advance.x
	return w
}

// Width of `s` in logical px, at the scale of the window being drawn.
text_width :: proc(s: string, font: mu.Font = nil) -> i32 {
	s := clip_text(s, MAX_TEXT)
	f := font_get(font, S.cur_scale120)
	if f == nil do return 0
	// Shaping is the expensive part, and bars measure the same strings
	// several times a frame and every frame: cache widths per fcft font
	// (which is per scale too).
	key := Width_Key{f, s}
	if w, ok := width_cache[key]; ok do return w
	r := run_make(f, s)
	defer run_free(r)
	w := i32(math.ceil(f32(run_width_px(r)) * 120 / f32(S.cur_scale120)))
	if len(width_cache) >= 2048 do width_cache_clear()
	width_cache[Width_Key{f, strings.clone(s)}] = w
	return w
}

@(private) Width_Key :: struct {font: ^fcft.Font, s: string}
@(private) width_cache: map[Width_Key]i32

// Also needed whenever an fcft font is destroyed (its address may be reused).
@(private)
width_cache_clear :: proc() {
	for k in width_cache do delete(k.s)
	clear(&width_cache)
}

// The longest string that is measured or drawn, in bytes: far more than fits a
// screen. Shaping takes time, and some text comes from other programs.
@(private) MAX_TEXT :: 4096

// The start of s, at most max_bytes long, without cutting a character in half.
clip_text :: proc(s: string, max_bytes: int) -> string {
	if len(s) <= max_bytes do return s
	n := max(max_bytes, 0)
	for n > 0 && s[n] & 0xc0 == 0x80 do n -= 1
	return s[:n]
}

// Line height of a font in logical px.
text_height :: proc(font: mu.Font = nil) -> i32 {
	f := font_get(font, S.cur_scale120)
	if f == nil do return 0
	return i32(math.ceil(f32(f.ascent + f.descent) * 120 / f32(S.cur_scale120)))
}

@(private)
mu_text_width :: proc(font: mu.Font, s: string) -> i32 {return text_width(s, font)}
@(private)
mu_text_height :: proc(font: mu.Font) -> i32 {return text_height(font)}
