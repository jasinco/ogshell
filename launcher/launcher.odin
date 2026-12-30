// launcher — an app launcher for shells written with ../shell.
//
// It lists the installed applications, plus whatever folders the user has
// registered. Registering a folder is creating (or symlinking) a subfolder
// of ~/.config/oglaunch; what is inside decides what it does. See
// folders.odin for the format.
//
//   launcher.init({})                 // once, in setup
//   launcher.toggle()                 // from an IPC command or a key
//   launcher.open("power")            // straight into a folder
//   launcher.open("", "fire")         // with a query
//
//   launcher.odin   the window, keys and drawing
//   items.odin      items, views (levels), searching, running an item
//   folders.odin    user folders
//   apps.odin       .desktop files
//   match.odin      fuzzy matching and usage history
//
// Everything is loaded when it opens and freed when it closes, so it costs
// no memory while closed and never shows stale entries.
package launcher

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import mu "vendor:microui"

import xkb "../bindings/xkbcommon"
import "../shell"

Theme :: struct {
	bg, field, selected: mu.Color,
	text, dim, accent, error: mu.Color,
}

Options :: struct {
	font:      string,   // fontconfig pattern; default: the shell's font is not known here, so "sans-serif"
	font_size: f32,      // default 14
	theme:     Maybe(Theme),
	width:     i32,      // default 640
	rows:      int,      // default 8
	scroll_margin: int,  // rows kept in view above and below the selected one, like nvim's scrolloff; default 2, -1 = none
	backdrop:  u8,       // 0..255 dim behind the launcher
	dir:       string,   // default $OGLAUNCH_DIR, else $XDG_CONFIG_HOME/oglaunch
	terminal:  []string, // command that runs a program in a terminal, e.g. {"kitty", "-e"}; default: found
	closed:    proc(),
	key_debounce: i32, // ms: the same key again this soon after its release is a slip; default 40, -1 = off
	key_repeat:   i32, // ms between repeats of a held arrow key, the only keys that repeat; default 80
	key_repeat_delay: i32, // ms before that starts; default 250, or the compositor's if shorter
}

DEFAULT_THEME :: Theme {
	bg       = {0x14, 0x17, 0x1d, 250},
	field    = {0x22, 0x26, 0x2D, 255},
	selected = {0x39, 0x3B, 0x44, 255},
	text     = {0xC5, 0xC9, 0xC7, 255},
	dim      = {0x8a, 0x8e, 0x8c, 255},
	accent   = {0x7F, 0xB4, 0xCA, 255},
	error    = {0xC3, 0x40, 0x43, 255},
}

@(private) opts: Options
@(private) theme: Theme
@(private) fonts: struct {normal, bold, small: mu.Font}

// The open launcher. Everything it allocates lives in `arena`.
@(private) st: struct {
	win:       ^shell.Window,
	arena:     virtual.Arena,
	views:     [dynamic]^View, // the last one is shown; [0] is the top level
	history:   map[string]Usage,
	images:    map[string]shell.Image,
	enter:     bool, // Enter was pressed while loading; handled when that is done
	mouse:     mu.Vec2,
	next_id:   int,
}

// Call it again to change the options.
init :: proc(o: Options) {
	dir := opts.dir
	opts = o
	if opts.font == "" do opts.font = "sans-serif"
	if opts.font_size == 0 do opts.font_size = 14
	if opts.width == 0 do opts.width = 640
	if opts.rows == 0 do opts.rows = 8
	if opts.scroll_margin == 0 do opts.scroll_margin = 2
	if opts.key_debounce == 0 do opts.key_debounce = 40
	if opts.key_repeat == 0 do opts.key_repeat = 80
	if opts.key_repeat_delay == 0 do opts.key_repeat_delay = 250
	if opts.dir == "" do opts.dir = dir if dir != "" else config_dir()
	theme = opts.theme.? or_else DEFAULT_THEME
	base := strings.split(opts.font, ",", context.temp_allocator)[0]
	shell.font_put(&fonts.normal, opts.font, opts.font_size)
	shell.font_put(&fonts.bold, fmt.tprintf("%s:weight=bold", base), opts.font_size)
	shell.font_put(&fonts.small, opts.font, opts.font_size - 3)
}

is_open :: proc() -> bool {return st.win != nil}

close :: proc(animated := true) {
	if st.win != nil do shell.window_close(st.win, animated)
}

toggle :: proc(folder := "", query := "") -> bool {
	if is_open() {
		close()
		return true
	}
	return open(folder, query)
}

// Opens at the top level, or inside a registered folder (by its directory
// name or its title). False if there is no such folder.
open :: proc(folder := "", query := "") -> bool {
	if is_open() do close()
	history_load()
	push_root()
	if folder != "" {
		found := false
		for &it in top().items do if it.kind == .Folder && (strings.equal_fold(os.base(it.path), folder) || strings.equal_fold(it.title, folder)) {
			push_folder(it.folder)
			found = true
			break
		}
		if !found {
			free_all_state()
			return false
		}
	}
	st.win = shell.menu_open(nil, {
		namespace     = "oglaunch",
		key_debounce   = u32(max(opts.key_debounce, 0)),
		key_repeat_gap = u32(max(opts.key_repeat, 0)),
		key_repeat_delay = u32(max(opts.key_repeat_delay, 0)),
		only_arrows_repeat = true,
		keyboard      = .Exclusive,
		widget_radius = 8,
		enter_ms      = 120,
		exit_ms       = 90,
		slide         = {0, -10},
		draw          = draw,
		key           = on_key,
		closed        = proc(w: ^shell.Window) {
			st.win = nil
			free_all_state()
			if opts.closed != nil do opts.closed()
		},
	}, opts.backdrop)
	set_query(query)
	return true
}

@(private)
free_all_state :: proc() {
	for v in st.views do view_free(v)
	delete(st.views)
	for _, img in st.images do shell.image_free(img)
	delete(st.images)
	delete(st.history)
	virtual.arena_destroy(&st.arena)
	id := st.next_id // late replies of list scripts must not match a new view
	st = {}
	st.next_id = id
}

// ---------------------------------------------------------------------------
// Keys
// ---------------------------------------------------------------------------

@(private)
on_key :: proc(w: ^shell.Window, ev: shell.Key_Event) -> bool {
	if !ev.pressed do return false
	switch ev.sym {
	case xkb.KEY_Escape, xkb.KEY_Down, xkb.KEY_Up, xkb.KEY_Page_Down, xkb.KEY_Page_Up, xkb.KEY_ISO_Left_Tab,
	     xkb.KEY_Tab, xkb.KEY_Return, xkb.KEY_KP_Enter, xkb.KEY_BackSpace:
	case 'n', 'j', 'p', 'k':
		if !ev.ctrl do return false
	case:
		return false
	}
	// what was typed before this key comes first
	if !shell.window_flush_input(w) do return true
	v := top()
	switch ev.sym {
	case xkb.KEY_Escape:
		// out of the folder, or close
		if len(st.views) > 1 do pop_view()
		else do shell.window_close(w)
	case xkb.KEY_Down, 'n', 'j':                  move(v, 1, true)
	case xkb.KEY_Up, xkb.KEY_ISO_Left_Tab, 'p', 'k': move(v, -1, true)
	case xkb.KEY_Page_Down:                       move(v, opts.rows, false)
	case xkb.KEY_Page_Up:                         move(v, -opts.rows, false)
	case xkb.KEY_Tab:
		// Tab opens a folder, else moves on
		if it := selected_item(v); it != nil && it.kind == .Folder && !v.loading do push_folder(it.folder)
		else do move(v, 1, true)
	case xkb.KEY_Return, xkb.KEY_KP_Enter:
		// while a script is still working on the query, wait for its answer
		if v.loading do st.enter = true
		else if it := selected_item(v); it != nil do activate(v, it)
	case xkb.KEY_BackSpace:
		// in an empty field: go up one folder
		if v.query_len > 0 || len(st.views) == 1 do return false
		pop_view()
	}
	return true
}

@(private)
move :: proc(v: ^View, by: int, wrap: bool) {
	n := row_count(v)
	if n == 0 do return
	s := v.selected + by
	v.selected = (s + n) % n if wrap else clamp(s, 0, n - 1)
	reveal(v)
}

@(private)
reveal :: proc(v: ^View) {
	v.scroll = scroll_for(v.scroll, v.selected, row_count(v), opts.rows, margin())
}

// Never so large that no row is left between the two.
@(private)
margin :: proc() -> int {return clamp(opts.scroll_margin, 0, (opts.rows - 1) / 2)}

// The first row to show so that `selected` has `margin` rows on both sides,
// moving as little as possible. There are fewer only at the ends of the list.
@(private)
scroll_for :: proc(scroll, selected, n, rows, margin: int) -> int {
	s := clamp(scroll, selected + margin - rows + 1, selected - margin)
	return clamp(s, 0, max(n - rows, 0))
}

// The other way round, for the wheel: the row to select so that it stays
// in view, with its margin, when the list has scrolled.
@(private)
selected_for :: proc(scroll, selected, n, rows, margin: int) -> int {
	lo := scroll + margin if scroll > 0 else 0
	hi := scroll + rows - 1 - margin if scroll + rows < n else n - 1
	return clamp(selected, lo, max(lo, hi))
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

@(private) PAD :: 12
@(private) ROW_H :: 46
@(private) FIELD_H :: 42
@(private) FOOT_H :: 26

@(private)
draw :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	if len(st.views) == 0 do return
	ctx.style.font = fonts.normal
	ctx.style.colors[.TEXT] = theme.text
	ctx.style.colors[.BASE], ctx.style.colors[.BASE_HOVER], ctx.style.colors[.BASE_FOCUS] = theme.field, theme.field, theme.field
	ctx.style.colors[.BORDER] = {}

	width := min(opts.width, w.size.x - 16)
	height := i32(PAD + FIELD_H + 8 + opts.rows * ROW_H + FOOT_H)
	p := shell.menu_panel(w, ctx, w.size.x / 2, max((w.size.y - height) / 3, 0), width, height, theme.bg, 14)

	draw_field(ctx, {p.x + PAD, p.y + PAD, p.w - PAD * 2, FIELD_H})
	v := top() // typing a prefix may have opened a folder

	if st.enter && !v.loading {
		st.enter = false
		if it := selected_item(v); it != nil {
			activate(v, it)
			if st.win == nil do return // launched: closed
			v = top()
		}
	}

	n := row_count(v)
	list := mu.Rect{p.x + PAD, p.y + PAD + FIELD_H + 8, p.w - PAD * 2, i32(opts.rows) * ROW_H}
	if shell.hovered(ctx, list) && ctx.scroll_delta.y != 0 {
		v.scroll = clamp(v.scroll + (1 if ctx.scroll_delta.y > 0 else -1), 0, max(n - opts.rows, 0))
		if n > 0 do v.selected = selected_for(v.scroll, v.selected, n, opts.rows, margin())
	}
	v.scroll = clamp(v.scroll, 0, max(n - opts.rows, 0))
	// hovering selects, but only when the mouse really moves: otherwise the
	// row under a resting pointer would steal the selection while typing
	moved := ctx.mouse_pos != st.mouse && st.mouse != {}
	st.mouse = ctx.mouse_pos

	// the highlight glides to the selected row
	if row := v.selected - v.scroll; n > 0 && row >= 0 && row < opts.rows {
		y := shell.animate(ctx, "highlight", f32(row) * ROW_H, 90)
		mu.draw_rect(ctx, {list.x, list.y + i32(y + 0.5), list.w, ROW_H - 2}, theme.selected)
	}
	for i in v.scroll ..< min(v.scroll + opts.rows, n) {
		r := mu.Rect{list.x, list.y + i32(i - v.scroll) * ROW_H, list.w, ROW_H - 2}
		if shell.hovered(ctx, r) {
			if moved do v.selected = i
			if .LEFT in ctx.mouse_pressed_bits {
				v.selected = i
				activate(v, row_item(v, i))
				shell.window_redraw(w)
				return
			}
		}
		draw_row(ctx, r, row_item(v, i))
	}
	if n == 0 {
		msg := v.message if v.message != "" else "Working…" if v.loading else "Nothing here" if v.query_len == 0 else "No matches"
		shell.label(ctx, {list.x, list.y, list.w, ROW_H}, shell.fit_text(msg, list.w, nil), theme.error if v.message != "" else theme.dim)
	} else if n > opts.rows {
		// scroll position
		h := max(list.h * i32(opts.rows) / i32(n), 16)
		y := list.y + i32(int(list.h - h) * v.scroll / (n - opts.rows))
		shell.set_radius(ctx, 1.5)
		mu.draw_rect(ctx, {p.x + p.w - 7, y, 3, h}, theme.selected)
		shell.set_radius(ctx, -1)
	}

	foot := mu.Rect{list.x + 4, list.y + list.h, list.w - 8, FOOT_H}
	hint := "↵ open   esc close" if len(st.views) == 1 else "↵ run   esc back"
	shell.label(ctx, foot, hint, theme.dim, fonts.small, opt = {})
	status := v.message if v.message != "" && n > 0 else "…" if v.loading else fmt.tprintf("%d", n) if n > 0 else ""
	shell.label(ctx, foot, status, theme.error if v.message != "" else theme.dim, fonts.small, opt = {.ALIGN_RIGHT})
}

// The query, after the folders we are in.
@(private)
draw_field :: proc(ctx: ^mu.Context, r: mu.Rect) {
	mu.draw_rect(ctx, r, theme.field)
	v := top()
	x := r.x + 8
	for lv in st.views[1:] {
		t := shell.fit_text(lv.folder.title, 160, fonts.bold)
		tw := shell.text_width(t, fonts.bold) + 16
		chip := mu.Rect{x, r.y + 8, tw, r.h - 16}
		mu.draw_rect(ctx, chip, theme.accent)
		shell.label(ctx, chip, t, theme.bg, fonts.bold)
		x += tw + 6
	}
	tr := mu.Rect{x, r.y, r.x + r.w - x - 4, r.h}
	id := mu.get_id(ctx, "query")
	mu.set_focus(ctx, id) // the field always has the focus
	if v.query_len == 0 && !shell.text_input_composing(ctx) {
		hint := v.folder.description if v.folder.description != "" else "Search…"
		shell.label(ctx, {tr.x + 6, tr.y, tr.w - 12, tr.h}, shell.fit_text(hint, tr.w - 12), theme.dim, opt = {})
	}
	if v.set_cursor {
		ctx.textbox_state.id = u64(id)
		ctx.textbox_state.selection = {v.query_len, v.query_len}
		v.set_cursor = false
	}
	if .CHANGE in shell.text_field(ctx, v.query[:], &v.query_len, id, tr, {.NO_FRAME}) do query_changed()
}

@(private)
draw_row :: proc(ctx: ^mu.Context, r: mu.Rect, it: ^Item) {
	draw_icon(ctx, {r.x + 8, r.y + (r.h - 28) / 2, 28, 28}, it)
	tx := r.x + 46
	tw := r.w - 46 - (28 if it.kind == .Folder else 8)
	title := shell.fit_text(it.title, tw, fonts.bold)
	if it.subtitle != "" {
		shell.label(ctx, {tx, r.y + 4, tw, 20}, title, theme.text, fonts.bold, opt = {})
		shell.label(ctx, {tx, r.y + 23, tw, 16}, shell.fit_text(it.subtitle, tw, fonts.small), theme.dim, fonts.small, opt = {})
	} else {
		shell.label(ctx, {tx, r.y, tw, r.h}, title, theme.text, fonts.bold, opt = {})
	}
	if it.kind == .Folder do shell.label(ctx, {r.x + r.w - 26, r.y, 20, r.h}, "›", theme.accent, fonts.bold)
}

// An item's icon: an image (file or icon-theme name), a short text such as
// an emoji, or the first letter of the title.
@(private)
draw_icon :: proc(ctx: ^mu.Context, r: mu.Rect, it: ^Item) {
	if img := icon_image(it); img != 0 {
		shell.image(ctx, r, img)
		return
	}
	text := it.icon
	if text == "" || strings.rune_count(text) > 3 {
		text = "?"
		for c in it.title {
			text = fmt.tprint(c)
			break
		}
		mu.draw_rect(ctx, r, theme.field)
	}
	shell.label(ctx, r, text, theme.accent, fonts.bold)
}

@(private)
icon_image :: proc(it: ^Item) -> shell.Image {
	name := it.icon
	if name == "" {
		#partial switch it.kind {
		case .Folder:          name = "folder"
		case .Script, .Command: name = "application-x-executable"
		case .File:            name = "text-x-generic"
		case .App:             name = "application-x-executable"
		}
	}
	if name == "" || strings.rune_count(name) <= 3 do return 0
	if img, ok := st.images[name]; ok do return img
	path := shell.icon_lookup(name)
	img := shell.image_load_symbolic(path, theme.text) if is_monochrome(path) else shell.image_load(path)
	st.images[strings.clone(name, arena())] = img // 0 too: don't look again
	return img
}

// One-colour icons (Adwaita's *-symbolic, breeze's actions) are dark grey and
// meant to be recoloured; as they are, they'd vanish on a dark background.
@(private)
is_monochrome :: proc(path: string) -> bool {
	if !strings.has_suffix(path, ".svg") do return false
	if strings.has_suffix(path, "-symbolic.svg") do return true
	svg := shell.read_file(path)
	return strings.contains(svg, "currentColor") && strings.contains(svg, "ColorScheme-Text") &&
	       !strings.contains(svg, "Gradient") && !strings.contains(svg, "ColorScheme-Highlight") && !strings.contains(svg, "ColorScheme-Accent")
}
