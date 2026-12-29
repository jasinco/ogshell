// launcher — a small program launcher (runs programs from $PATH), for shells
// written with ../shell. cmd/oglaunch is the same launcher as its own program.
//
//   launcher.init({})   // once, in setup
//   launcher.toggle()   // from an IPC command or a key
package launcher

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import mu "vendor:microui"

import xkb "../bindings/xkbcommon"
import "../shell"
import "../shell/niri"

Theme :: struct {
	bg, field, hover, selected: mu.Color,
	text, dim: mu.Color,
}

DEFAULT_THEME :: Theme {
	bg       = {0x14, 0x17, 0x1d, 0xff},
	field    = {0x22, 0x26, 0x2d, 0xff},
	hover    = {0x39, 0x3b, 0x44, 0xff},
	selected = {0x4b, 0x4e, 0x57, 0xff},
	text     = {0xc5, 0xc9, 0xc7, 0xff},
	dim      = {0x8a, 0x8e, 0x8c, 0xff},
}

Options :: struct {
	theme:  Maybe(Theme),
	closed: proc(), // called after the launcher has closed
}

ROWS :: 8

@(private) opts: Options
@(private) theme: Theme

@(private)
st: struct {
	win:       ^shell.Window, // nil while closed
	query:     [256]u8,
	query_len: int,
	programs:  [dynamic]string, // executables in $PATH, sorted
	selected:  int,
}

init :: proc(o: Options) {
	opts = o
	theme = opts.theme.? or_else DEFAULT_THEME
}

toggle :: proc() {
	if st.win != nil {
		shell.window_close(st.win)
		return
	}
	if len(st.programs) == 0 do scan_path()
	st.query_len, st.selected = 0, 0
	st.win = shell.window_open({
		namespace     = "oglaunch",
		layer         = .Overlay,
		anchor        = {.Top},
		margin        = #partial [shell.Edge]i32{.Top = 180},
		width         = 520,
		height        = 52 + ROWS * 28 + 8,
		keyboard      = .Exclusive,
		background    = theme.bg,
		corner_radius = 12,
		widget_radius = 6,
		draw          = draw,
		key           = on_key,
		closed        = proc(w: ^shell.Window) {
			st.win = nil
			if opts.closed != nil do opts.closed()
		},
	})
}

@(private)
matches :: proc() -> []string {
	q := string(st.query[:st.query_len])
	out := make([dynamic]string, context.temp_allocator)
	if q == "" do return out[:]
	for p in st.programs do if strings.has_prefix(p, q) {
		append(&out, p)
		if len(out) == ROWS do break
	}
	return out[:]
}

@(private)
launch :: proc(cmdline: string) {
	if strings.trim_space(cmdline) == "" do return
	if niri.state.connected {
		niri.spawn("/bin/sh", "-c", cmdline) // niri parents it, not us
	} else {
		shell.exec_shell(cmdline)
	}
	shell.window_close(st.win)
}

@(private)
on_key :: proc(w: ^shell.Window, ev: shell.Key_Event) -> bool {
	if !ev.pressed do return false
	ms := matches()
	switch ev.sym {
	case xkb.KEY_Escape:
		shell.window_close(w)
		return true
	case xkb.KEY_Down:
		if len(ms) > 0 do st.selected = (st.selected + 1) % len(ms)
		return true
	case xkb.KEY_Up:
		if len(ms) > 0 do st.selected = (st.selected + len(ms) - 1) % len(ms)
		return true
	case xkb.KEY_Tab:
		if st.selected < len(ms) {
			st.query_len = copy(st.query[:], ms[st.selected])
			w.ui.textbox_state.selection = {st.query_len, st.query_len}
		}
		return true
	case xkb.KEY_Return, xkb.KEY_KP_Enter:
		q := string(st.query[:st.query_len])
		launch(ms[st.selected] if st.selected < len(ms) && !strings.contains(q, " ") else q)
		return true
	}
	return false
}

@(private)
style :: proc(ctx: ^mu.Context) {
	ctx.style.padding = 6
	ctx.style.colors[.TEXT]         = theme.text
	ctx.style.colors[.BORDER]       = {}
	ctx.style.colors[.BUTTON]       = {}
	ctx.style.colors[.BUTTON_HOVER] = theme.hover
	ctx.style.colors[.BUTTON_FOCUS] = theme.selected
	ctx.style.colors[.BASE]         = theme.field
	ctx.style.colors[.BASE_HOVER]   = theme.field
	ctx.style.colors[.BASE_FOCUS]   = theme.field
}

@(private)
draw :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)

	// the text field always has focus
	id := mu.get_id(ctx, "query")
	mu.set_focus(ctx, id)
	before := st.query_len
	mu.textbox_raw(ctx, st.query[:], &st.query_len, id, {12, 12, w.size.x - 24, 32})
	if st.query_len != before do st.selected = 0
	if st.query_len == 0 do shell.label(ctx, {20, 12, 300, 32}, "Run a program…", theme.dim, opt = {})

	ms := matches()
	for p, i in ms {
		r := mu.Rect{12, 52 + i32(i) * 28, w.size.x - 24, 26}
		if .LEFT in shell.button(ctx, r, p, theme.text, id = fmt.tprintf("m%d", i), active = i == st.selected) {
			launch(p)
			return
		}
	}
	if len(ms) == 0 && st.query_len > 0 {
		shell.label(ctx, {20, 52, w.size.x - 40, 26}, "Enter runs it with /bin/sh", theme.dim, opt = {})
	}
}

@(private)
scan_path :: proc() {
	path := os.get_env("PATH", context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for dir in strings.split_iterator(&path, ":") {
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do continue
		for fi in infos {
			if fi.type == .Directory || fi.name in seen do continue
			if .Execute_User not_in fi.mode && .Execute_Other not_in fi.mode do continue
			seen[fi.name] = true
			append(&st.programs, strings.clone(fi.name))
		}
	}
	slice.sort(st.programs[:])
}
