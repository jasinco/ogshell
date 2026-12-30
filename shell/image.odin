package shell

// Images (PNG, SVG, raw ARGB pixels) and icon-theme lookup.
//
//   img := shell.image_load(shell.icon_lookup("firefox"))
//   shell.image(ctx, rect, img)
//
// Images go through microui as icon commands with ids above IMAGE_BASE, so
// they clip and layer like everything else, and ThorVG draws them at the
// output's scale (SVGs stay sharp).

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"

import mu "vendor:microui"

import tvg "../bindings/thorvg"

Image :: distinct u32 // 0 = none

@(private) IMAGE_BASE  :: 0x10000
@(private) RADIUS_BASE :: 0x8000 // icon ids RADIUS_BASE + r set the corner radius of following rects

@(private)
Image_Entry :: struct {
	paint: tvg.Paint, // master picture, never added to a canvas; duplicated per draw
	w, h:  f32,
	path:  string,    // "" for raw images
	refs:  int,
}

@(private) images: [dynamic]Image_Entry // index + 1 = Image

// Loads (or reuses) an image file. Returns 0 on failure, or if the file is
// larger than the limits; lower them for paths that come from other programs.
image_load :: proc(path: string, max_bytes := MAX_IMAGE_BYTES, max_pixels := MAX_IMAGE_PIXELS) -> Image {
	if path == "" do return 0
	for &e, i in images do if e.paint != nil && e.path == path {
		e.refs += 1
		return Image(i + 1)
	}
	if !image_file_ok(path, max_bytes, max_pixels) do return 0
	pic := tvg.picture_new()
	if tvg.picture_load(pic, strings.clone_to_cstring(path, context.temp_allocator)) != .SUCCESS {
		tvg.paint_unref(pic, true)
		return 0
	}
	return image_add(pic, strings.clone(path))
}

// Loads a symbolic icon (*-symbolic.svg: one dark colour, meant to be
// recoloured) in the given colour. Cached per path and colour.
image_load_symbolic :: proc(path: string, color: mu.Color) -> Image {
	if !strings.has_suffix(path, ".svg") do return image_load(path)
	key := fmt.tprintf("%s#%02x%02x%02x", path, color.r, color.g, color.b)
	for &e, i in images do if e.paint != nil && e.path == key {
		e.refs += 1
		return Image(i + 1)
	}
	if !image_file_ok(path, MAX_IMAGE_BYTES, MAX_IMAGE_PIXELS) do return 0
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return 0
	hex := fmt.tprintf("#%02x%02x%02x", color.r, color.g, color.b)
	svg := string(data)
	// the usual symbolic palette, plus currentColor
	for c in ([]string{"#2e3436", "#2E3436", "#222222", "#000000", "#000", "#bebebe", "#474747", "#232629", "#31363b", "#4d4d4d", "currentColor"}) {
		svg, _ = strings.replace_all(svg, c, hex, context.temp_allocator)
	}
	pic := tvg.picture_new()
	if tvg.picture_load_data(pic, raw_data(svg), u32(len(svg)), "svg", nil, true) != .SUCCESS {
		tvg.paint_unref(pic, true)
		return 0
	}
	return image_add(pic, strings.clone(key))
}

MAX_IMAGE_BYTES  :: 32 << 20
MAX_IMAGE_PIXELS :: 8192 * 4096

// A regular file of reasonable size? Opening a FIFO would block the whole
// shell, and a small PNG can unpack to gigabytes.
@(private)
image_file_ok :: proc(path: string, max_bytes, max_pixels: int) -> bool {
	fd, err := linux.open(strings.clone_to_cstring(path, context.temp_allocator), {.NONBLOCK, .CLOEXEC})
	if err != nil do return false
	defer linux.close(fd)
	st: linux.Stat
	if linux.fstat(fd, &st) != nil || !linux.S_ISREG(st.mode) || int(st.size) > max_bytes do return false
	h: [24]u8
	if n, e := linux.read(fd, h[:]); e != nil || n < len(h) do return e == nil // too short for a PNG
	if string(h[:8]) != "\x89PNG\r\n\x1a\n" do return true
	be :: proc(b: []u8) -> int {return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3])}
	w, hh := be(h[16:20]), be(h[20:24])
	return w > 0 && hh > 0 && w <= max_pixels && hh <= max_pixels && w * hh <= max_pixels
}

// Non-premultiplied ARGB pixels (as in StatusNotifierItem pixmaps after
// byte-swapping). The data is copied; images larger than max_side are shrunk to
// it, since these are icons and may come from any program.
image_from_argb :: proc(pixels: []u32, w, h: i32, max_side: i32 = 256) -> Image {
	pixels, w, h := pixels, w, h
	if w <= 0 || h <= 0 || int(w) * int(h) > len(pixels) do return 0
	if max(w, h) > max_side {
		step := (max(w, h) + max_side - 1) / max_side
		nw, nh := max(w / step, 1), max(h / step, 1)
		small := make([]u32, int(nw) * int(nh), context.temp_allocator)
		for y in 0 ..< nh do for x in 0 ..< nw {
			small[int(y) * int(nw) + int(x)] = pixels[int(min(y * step + step / 2, h - 1)) * int(w) + int(min(x * step + step / 2, w - 1))]
		}
		pixels, w, h = small, nw, nh
	}
	pic := tvg.picture_new()
	if tvg.picture_load_raw(pic, raw_data(pixels), u32(w), u32(h), .ARGB8888S, true) != .SUCCESS {
		tvg.paint_unref(pic, true)
		return 0
	}
	return image_add(pic, "")
}

@(private)
image_add :: proc(pic: tvg.Paint, path: string) -> Image {
	e := Image_Entry{paint = pic, path = path, refs = 1}
	tvg.picture_get_size(pic, &e.w, &e.h)
	for &slot, i in images do if slot.paint == nil {
		slot = e
		return Image(i + 1)
	}
	append(&images, e)
	return Image(len(images))
}

// Drops one reference; the image is freed with the last one.
image_free :: proc(img: Image) {
	if img == 0 || int(img) > len(images) do return
	e := &images[img - 1]
	if e.paint == nil do return
	e.refs -= 1
	if e.refs > 0 do return
	tvg.paint_unref(e.paint, true)
	delete(e.path)
	e^ = {}
}

image_size :: proc(img: Image) -> (w, h: f32) {
	if img == 0 || int(img) > len(images) do return
	return images[img - 1].w, images[img - 1].h
}

// Draws an image fitted (aspect kept) and centred in r.
image :: proc(ctx: ^mu.Context, r: mu.Rect, img: Image) {
	if img == 0 do return
	mu.draw_icon(ctx, mu.Icon(IMAGE_BASE + u32(img)), r, {255, 255, 255, 255})
}

// Corner radius of the rects that follow (until the next call or the end
// of the container). Pass -1 to go back to the window's widget_radius.
set_radius :: proc(ctx: ^mu.Context, r: f32) {
	cmd := mu.push_command(ctx, mu.Command_Icon)
	cmd.id = mu.Icon(RADIUS_BASE + u32(max(r, -1) * 4 + 4)) // quarter-pixel steps, -1 -> 0
}

@(private)
image_paint :: proc(id: u32, r: mu.Rect) -> tvg.Paint {
	i := int(id - IMAGE_BASE) - 1
	if i < 0 || i >= len(images) || images[i].paint == nil do return nil
	e := images[i]
	dup := tvg.paint_duplicate(e.paint)
	if dup == nil do return nil
	w, h := f32(r.w), f32(r.h)
	if e.w > 0 && e.h > 0 {
		s := min(w / e.w, h / e.h)
		w, h = e.w * s, e.h * s
	}
	tvg.picture_set_size(dup, w, h)
	tvg.paint_translate(dup, f32(r.x) + (f32(r.w) - w) / 2, f32(r.y) + (f32(r.h) - h) / 2)
	return dup
}

// ---------------------------------------------------------------------------
// Icon themes (freedesktop icon theme spec, simplified)
// ---------------------------------------------------------------------------

// Searched after the chosen theme. hicolor is the fallback every app installs into.
@(private) FALLBACK_THEMES :: []string{"Adwaita", "breeze", "Papirus", "hicolor"}

@(private) icon_theme: string // ours, see set_icon_theme
@(private) icon_cache: map[string]string

// The theme that icon_lookup prefers, by its folder's name ("WhiteSur-dark");
// "" for none. True if that is a change: icons that are already loaded stay as
// they are, so look them up again.
set_icon_theme :: proc(name: string) -> (changed: bool) {
	if name == icon_theme do return false
	delete(icon_theme)
	icon_theme = strings.clone(name) if name != "" else ""
	for k, v in icon_cache {
		delete(k)
		delete(v)
	}
	delete(icon_cache)
	icon_cache = nil
	return true
}

// Finds an icon file by name ("firefox", "audio-volume-high-symbolic").
// extra_dir: searched first (StatusNotifierItem IconThemePath).
// Absolute paths are returned as they are. "" if nothing is found. The result
// is valid until the theme changes.
icon_lookup :: proc(name: string, extra_dir := "") -> string {
	if name == "" do return ""
	if strings.has_prefix(name, "/") do return name if os.exists(name) else ""
	key := strings.concatenate({extra_dir, "|", name}, context.temp_allocator)
	if p, ok := icon_cache[key]; ok do return p

	dirs := make([dynamic]string, context.temp_allocator)
	home := os.get_env("HOME", context.temp_allocator)
	append(&dirs, strings.concatenate({home, "/.local/share/icons"}, context.temp_allocator))
	append(&dirs, strings.concatenate({home, "/.icons"}, context.temp_allocator))
	data_dirs := os.get_env("XDG_DATA_DIRS", context.temp_allocator)
	if data_dirs == "" do data_dirs = "/usr/local/share:/usr/share"
	for d in strings.split_iterator(&data_dirs, ":") {
		append(&dirs, strings.concatenate({d, "/icons"}, context.temp_allocator))
	}

	found := icon_find(name, icon_theme, dirs[:], extra_dir)
	if found == "" {
		for ext in ([]string{".svg", ".png"}) {
			p := strings.concatenate({"/usr/share/pixmaps/", name, ext}, context.temp_allocator)
			if os.exists(p) {
				found = p
				break
			}
		}
	}
	// names can come from other programs, so the cache must not grow forever
	if len(icon_cache) >= 4096 do return strings.clone(found, context.temp_allocator)
	icon_cache[strings.clone(key)] = strings.clone(found)
	return icon_cache[key]
}

// The search itself: extra_dir, then `theme` in all of `dirs`, and only then
// the fallback themes. Temp-allocated.
icon_find :: proc(name, theme: string, dirs: []string, extra_dir := "") -> string {
	in_theme :: proc(base, theme, name: string) -> string {
		if theme == "" do return ""
		root := strings.concatenate({base, "/", theme}, context.temp_allocator)
		return find_in(root, name) if os.is_dir(root) else ""
	}
	// may hold icons directly, or a hicolor-style tree
	fallback :: proc(base, name: string) -> string {
		if p := find_in(base, name); p != "" do return p
		for th in FALLBACK_THEMES do if p := in_theme(base, th, name); p != "" do return p
		return ""
	}
	if extra_dir != "" {
		if p := find_in(extra_dir, name); p != "" do return p
		if p := in_theme(extra_dir, theme, name); p != "" do return p
		if p := fallback(extra_dir, name); p != "" do return p
	}
	for d in dirs do if p := in_theme(d, theme, name); p != "" do return p
	for d in dirs do if p := fallback(d, name); p != "" do return p
	return ""
}

@(private)
find_in :: proc(root, name: string) -> string {
	SIZES :: []string{"scalable", "256x256", "128x128", "96x96", "64x64", "48x48", "32x32", "24x24", "22x22", "16x16", "512x512", "symbolic"}
	SIZES_N :: []string{"symbolic", "scalable", "256", "128", "96", "64", "48", "32", "24", "22", "16"}
	CTX :: []string{"apps", "status", "devices", "actions", "panel", "categories", "places", "mimetypes", "mimes", "legacy"}
	EXT :: []string{".svg", ".png"}
	t := context.temp_allocator
	for ext in EXT {
		p := strings.concatenate({root, "/", name, ext}, t)
		if os.exists(p) do return p
	}
	// theme/size/context/name (hicolor, Adwaita)
	for sz in SIZES do for cx in CTX do for ext in EXT {
		p := strings.concatenate({root, "/", sz, "/", cx, "/", name, ext}, t)
		if os.exists(p) do return p
	}
	// theme/context/size/name (Papirus, breeze, WhiteSur)
	for cx in CTX do for sz in SIZES_N do for ext in EXT {
		p := strings.concatenate({root, "/", cx, "/", sz, "/", name, ext}, t)
		if os.exists(p) do return p
	}
	return ""
}
