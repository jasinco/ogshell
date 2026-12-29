package shell

// microui command list -> layers -> ThorVG shapes, then fcft text.
//
// One layer = one microui root container, in z order (the root window,
// then popups/panels microui puts above it). Per layer, ThorVG rasterises
// the shapes straight into the shm buffer (ARGB8888 premultiplied, same as
// wl_shm), then fcft rasterises the text and pixman composites it on top.
// So text is never drawn over shapes of a higher layer.

import "core:math"
import "core:strings"

import mu "vendor:microui"

import px "../bindings/pixman"
import tvg "../bindings/thorvg"

@(private)
Text_Item :: struct {
	str:   string,
	font:  mu.Font,
	pos:   mu.Vec2, // logical, top-left of the line box
	color: mu.Color,
	clip:  mu.Rect, // logical
}

@(private)
UNCLIPPED :: mu.Rect{0, 0, 0x1000000, 0x1000000}

@(private)
Frame :: struct {
	win:   ^Window,
	buf:   ^Buffer,
	scale: f32,
	offset: [2]i32,   // device px, while the window slides in
	dst:   ^px.Image, // pixman view of the same buffer, for text
	root:  tvg.Paint, // current layer's ThorVG scene (nil = no shapes yet)
	clip:  mu.Rect,   // for text; microui already clips rects itself
	radius: f32,      // corner radius for rects (set_radius)
	texts: [dynamic]Text_Item,
}

@(private)
rect_shape :: proc(x, y, w, h, r: f32, col: mu.Color) -> tvg.Paint {
	r := min(r, w / 2, h / 2)
	sh := tvg.shape_new()
	tvg.shape_append_rect(sh, x, y, w, h, r, r, true)
	tvg.shape_set_fill_color(sh, col.r, col.g, col.b, col.a)
	return sh
}

// Draw everything collected for the current layer: shapes, then text.
@(private)
flush_layer :: proc(f: ^Frame) {
	c := S.canvas
	if f.root != nil {
		tvg.canvas_add(c, f.root)
		tvg.canvas_update(c)
		tvg.canvas_draw(c, false)   // paint over: render() has filled the buffer
		tvg.canvas_sync(c)
		tvg.canvas_remove(c, nil)   // frees this layer's paints
	}
	f.root = nil

	for t in f.texts do draw_text_item(f, t)
	clear(&f.texts)
}

// No ThorVG clip groups: microui intersects every rect with its clip rect
// before emitting it, and text is clipped by pixman. (A clipped ThorVG scene
// is composited through an offscreen buffer, which darkened the corners of
// rounded rects on translucent windows.)
@(private)
layer_root :: proc(f: ^Frame) -> tvg.Paint {
	if f.root == nil {
		f.root = tvg.scene_new()
		tvg.paint_scale(f.root, f.scale) // shapes stay in logical px
		if f.offset != {} do tvg.paint_translate(f.root, f32(f.offset.x), f32(f.offset.y))
	}
	return f.root
}

@(private)
icon_shape :: proc(id: mu.Icon, r: mu.Rect, col: mu.Color) -> tvg.Paint {
	x, y, w, h := f32(r.x), f32(r.y), f32(r.w), f32(r.h)
	s := min(w, h) * 0.5 // icon box edge
	cx, cy := x + w / 2, y + h / 2
	l, t, rr, b := cx - s / 2, cy - s / 2, cx + s / 2, cy + s / 2

	sh := tvg.shape_new()
	stroke := true
	#partial switch id {
	case .CLOSE:
		tvg.shape_move_to(sh, l, t); tvg.shape_line_to(sh, rr, b)
		tvg.shape_move_to(sh, rr, t); tvg.shape_line_to(sh, l, b)
	case .CHECK:
		tvg.shape_move_to(sh, l, cy)
		tvg.shape_line_to(sh, cx - s * 0.1, b - s * 0.1)
		tvg.shape_line_to(sh, rr, t + s * 0.1)
	case .COLLAPSED: // ▸
		tvg.shape_move_to(sh, l + s * 0.2, t); tvg.shape_line_to(sh, rr - s * 0.1, cy)
		tvg.shape_line_to(sh, l + s * 0.2, b); tvg.shape_close(sh)
		stroke = false
	case .EXPANDED: // ▾
		tvg.shape_move_to(sh, l, t + s * 0.2); tvg.shape_line_to(sh, rr, t + s * 0.2)
		tvg.shape_line_to(sh, cx, b - s * 0.1); tvg.shape_close(sh)
		stroke = false
	case .RESIZE: // ◢
		tvg.shape_move_to(sh, rr, t); tvg.shape_line_to(sh, rr, b)
		tvg.shape_line_to(sh, l, b); tvg.shape_close(sh)
		stroke = false
	}
	if stroke {
		tvg.shape_set_stroke_width(sh, max(1.5, s * 0.15))
		tvg.shape_set_stroke_color(sh, col.r, col.g, col.b, col.a)
		tvg.shape_set_stroke_cap(sh, .ROUND)
		tvg.shape_set_stroke_join(sh, .ROUND)
	} else {
		tvg.shape_set_fill_color(sh, col.r, col.g, col.b, col.a)
	}
	return sh
}

@(private)
draw_text_item :: proc(f: ^Frame, t: Text_Item) {
	font := font_get(t.font, f.win.scale120)
	if font == nil do return
	s := f.scale
	// clip in device pixels
	cr := t.clip
	cx0 := max(i32(math.floor(f32(cr.x) * s)) + f.offset.x, 0)
	cy0 := max(i32(math.floor(f32(cr.y) * s)) + f.offset.y, 0)
	cx1 := min(i32(math.ceil(f32(cr.x + cr.w) * s)) + f.offset.x, f.buf.w)
	cy1 := min(i32(math.ceil(f32(cr.y + cr.h) * s)) + f.offset.y, f.buf.h)
	if cx1 <= cx0 || cy1 <= cy0 do return

	region: px.Region32
	px.region32_init_rect(&region, cx0, cy0, u32(cx1 - cx0), u32(cy1 - cy0))
	px.image_set_clip_region32(f.dst, &region)
	defer {
		px.image_set_clip_region32(f.dst, nil)
		px.region32_fini(&region)
	}

	col := px.color_from_rgba8(t.color.r, t.color.g, t.color.b, t.color.a)
	src := px.image_create_solid_fill(&col)
	defer px.image_unref(src)

	r := run_make(font, t.str)
	defer run_free(r)

	pen := i32(math.round(f32(t.pos.x) * s)) + f.offset.x
	baseline := i32(math.round(f32(t.pos.y) * s)) + f.offset.y + font.ascent
	for g in r.glyphs {
		gx, gy := pen + g.x, baseline - g.y
		if g.is_color_glyph {
			// colour emoji: the glyph is the image itself (t.color is ignored)
			px.image_composite32(.OVER, g.pix, nil, f.dst, 0, 0, 0, 0, gx, gy, g.width, g.height)
		} else {
			// coverage mask: paint the solid colour through it
			px.image_composite32(.OVER, src, g.pix, f.dst, 0, 0, 0, 0, gx, gy, g.width, g.height)
		}
		pen += g.advance.x
	}
}

@(private)
Backdrop :: struct {
	path:   string,
	dim:    mu.Color,
	pixels: []u32, // scaled to the buffer's size; empty if it can't be loaded
	w, h:   i32,   // that size; 0 = not loaded yet
	gen:    u32,   // changes with the pixels
}

@(private)
backdrop_prepare :: proc(w: ^Window, bw, bh: i32) {
	d := &w.backdrop
	if d.path == "" || (d.w == bw && d.h == bh) do return
	delete(d.pixels)
	d.pixels, d.w, d.h = nil, bw, bh
	d.gen += 1
	if !image_file_ok(d.path, MAX_IMAGE_BYTES, MAX_IMAGE_PIXELS) do return
	pic := tvg.picture_new()
	iw, ih: f32
	if tvg.picture_load(pic, strings.clone_to_cstring(d.path, context.temp_allocator)) != .SUCCESS ||
	   tvg.picture_get_size(pic, &iw, &ih) != .SUCCESS || iw <= 0 || ih <= 0 {
		tvg.paint_unref(pic, true)
		return
	}
	d.pixels = make([]u32, int(bw) * int(bh))
	bg := premultiply({w.background.r, w.background.g, w.background.b, 255})
	for &p in d.pixels do p = bg
	s := max(f32(bw) / iw, f32(bh) / ih)
	tvg.picture_set_size(pic, iw * s, ih * s)
	tvg.paint_translate(pic, (f32(bw) - iw * s) / 2, (f32(bh) - ih * s) / 2)
	scene := tvg.scene_new()
	tvg.scene_add(scene, pic)
	if d.dim.a > 0 do tvg.scene_add(scene, rect_shape(0, 0, f32(bw), f32(bh), 0, d.dim))
	c := S.canvas
	tvg.swcanvas_set_target(c, raw_data(d.pixels), u32(bw), u32(bw), u32(bh), .ARGB8888)
	tvg.canvas_add(c, scene)
	tvg.canvas_update(c)
	tvg.canvas_draw(c, false)
	tvg.canvas_sync(c)
	tvg.canvas_remove(c, nil)
}

@(private)
render :: proc(w: ^Window, b: ^Buffer) {
	if w.panel.w > 0 do backdrop_prepare(w, b.w, b.h) // before set_target: it draws elsewhere
	tvg.swcanvas_set_target(S.canvas, raw_data(b.pixels), u32(b.w), u32(b.w), u32(b.h), .ARGB8888)

	f := Frame{win = w, buf = b, scale = w.scale, clip = UNCLIPPED, radius = w.widget_radius}
	f.texts = make([dynamic]Text_Item, context.temp_allocator)
	f.dst = px.image_create_bits_no_clear(.a8r8g8b8, b.w, b.h, raw_data(b.pixels), b.w * 4)
	defer px.image_unref(f.dst)

	// The window background. A full-screen menu is mostly backdrop: fill that
	// ourselves, and only where the buffer doesn't have it already.
	if w.level < 1 && w.slide != {} {
		for i in 0 ..< 2 do f.offset[i] = i32(math.round(f32(w.slide[i]) * w.scale * (1 - w.level)))
	}
	all := Px_Rect{0, 0, b.w, b.h}
	part := w.panel.w > 0 && (w.menu || w.kind == .Lock)
	if part {
		inner := px_rect(w.panel, w.scale, f.offset, b.w, b.h)
		outer := premultiply(w.background, w.level)
		bd := &w.backdrop
		if !b.reusable || b.outer != outer || b.inner != inner || b.backdrop != bd.gen {
			if bd.w > 0 && len(bd.pixels) > 0 do copy(b.pixels, bd.pixels)
			else do fill_outside(b, inner, outer)
		}
		b.inner, b.outer, b.reusable, b.backdrop = inner, outer, true, bd.gen
		if bd.w > 0 && len(bd.pixels) > 0 {
			for y in inner.y0 ..< inner.y1 do copy(b.pixels[y * b.w + inner.x0:][:inner.x1 - inner.x0], bd.pixels[y * b.w + inner.x0:])
		} else {
			fill_rect(b, inner, premultiply(w.background)) // faded below, with the panel
		}
	} else {
		b.inner, b.reusable = {}, false
		fill_rect(b, all, premultiply(w.background) if w.corner_radius <= 0 else 0)
	}
	if !part && w.background.a != 0 && w.corner_radius > 0 {
		tvg.scene_add(layer_root(&f), rect_shape(0, 0, f32(w.size[0]), f32(w.size[1]), w.corner_radius, w.background))
	}

	// Walk microui's command list ourselves: its iterator follows Jump commands
	// silently, but a Jump is exactly where one root container (layer) ends
	// and the next, higher one begins.
	items := &w.ui.command_list.items
	end := cast(^mu.Command)&items[w.ui.command_list.idx]
	cmd := cast(^mu.Command)&items[0]
	for cmd != end {
		next := cast(^mu.Command)(uintptr(cmd) + uintptr(cmd.size))
		switch c in cmd.variant {
		case ^mu.Command_Jump:
			// layer boundary: draw this layer before the next container starts
			if f.root != nil || len(f.texts) > 0 do flush_layer(&f)
			f.clip = UNCLIPPED
			f.radius = w.widget_radius
			next = cast(^mu.Command)c.dst
		case ^mu.Command_Clip:
			f.clip = c.rect
		case ^mu.Command_Rect:
			if c.color.a != 0 {
				r := c.rect
				tvg.scene_add(layer_root(&f), rect_shape(f32(r.x), f32(r.y), f32(r.w), f32(r.h), f.radius, c.color))
			}
		case ^mu.Command_Text:
			append(&f.texts, Text_Item{str = c.str, font = c.font, pos = c.pos, color = c.color, clip = f.clip})
		case ^mu.Command_Icon:
			id := u32(c.id)
			switch {
			case id >= IMAGE_BASE:
				if p := image_paint(id, c.rect); p != nil do tvg.scene_add(layer_root(&f), p)
			case id >= RADIUS_BASE:
				r := f32(id - RADIUS_BASE) / 4 - 1
				f.radius = w.widget_radius if r < 0 else r
			case c.color.a != 0:
				tvg.scene_add(layer_root(&f), icon_shape(c.id, c.rect, c.color))
			}
		}
		cmd = next
	}
	flush_layer(&f)

	for fd in w.fades {
		pixels_scale(b, b, px_rect(fd.rect, w.scale, f.offset, b.w, b.h), fade_factor(fd.alpha))
	}
	if w.level < 1 do pixels_scale(b, b, b.inner if part else all, fade_factor(w.level))
}
