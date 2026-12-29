package ogbar

// A small program launcher: `ogbar msg launcher` (bind it to a key in niri).

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import mu "vendor:microui"

import xkb "bindings/xkbcommon"
import "shell"
import "shell/niri"

launcher_state: struct {
	query:     [256]u8,
	query_len: int,
	programs:  [dynamic]string, // executables in $PATH, sorted
	selected:  int,
}

// ---------------------------------------------------------------------------
// Launcher overlay
// ---------------------------------------------------------------------------

LAUNCHER_ROWS :: 8

toggle_launcher :: proc() {
	if app.launcher != nil {
		shell.window_close(app.launcher)
		return
	}
	if len(launcher_state.programs) == 0 do scan_path()
	launcher_state.query_len, launcher_state.selected = 0, 0
	app.launcher = shell.window_open({
		namespace     = "ogbar-launcher",
		layer         = .Overlay,
		anchor        = {.Top},
		margin        = #partial [shell.Edge]i32{.Top = 180},
		width         = 520,
		height        = 52 + LAUNCHER_ROWS * 28 + 8,
		keyboard      = .Exclusive,
		background    = with_alpha(theme.bg, config.menu_opacity),
		corner_radius = 12,
		widget_radius = 6,
		draw          = draw_launcher,
		key           = launcher_key,
		closed        = proc(w: ^shell.Window) {app.launcher = nil},
	})
}

matches :: proc() -> []string {
	q := string(launcher_state.query[:launcher_state.query_len])
	out := make([dynamic]string, context.temp_allocator)
	if q == "" do return out[:]
	for p in launcher_state.programs do if strings.has_prefix(p, q) {
		append(&out, p)
		if len(out) == LAUNCHER_ROWS do break
	}
	return out[:]
}

launch :: proc(cmdline: string) {
	if strings.trim_space(cmdline) == "" do return
	if niri.state.connected {
		niri.spawn("/bin/sh", "-c", cmdline) // niri parents it, not us
	} else {
		shell.exec_shell(cmdline)
	}
	shell.window_close(app.launcher)
}

launcher_key :: proc(w: ^shell.Window, ev: shell.Key_Event) -> bool {
	if !ev.pressed do return false
	ms := matches()
	switch ev.sym {
	case xkb.KEY_Escape:
		shell.window_close(w)
		return true
	case xkb.KEY_Down:
		if len(ms) > 0 do launcher_state.selected = (launcher_state.selected + 1) % len(ms)
		return true
	case xkb.KEY_Up:
		if len(ms) > 0 do launcher_state.selected = (launcher_state.selected + len(ms) - 1) % len(ms)
		return true
	case xkb.KEY_Tab:
		if launcher_state.selected < len(ms) {
			launcher_state.query_len = copy(launcher_state.query[:], ms[launcher_state.selected])
			w.ui.textbox_state.selection = {launcher_state.query_len, launcher_state.query_len}
		}
		return true
	case xkb.KEY_Return, xkb.KEY_KP_Enter:
		q := string(launcher_state.query[:launcher_state.query_len])
		launch(ms[launcher_state.selected] if launcher_state.selected < len(ms) && !strings.contains(q, " ") else q)
		return true
	}
	return false
}

draw_launcher :: proc(w: ^shell.Window, ctx: ^mu.Context) {
	style(ctx)
	ctx.style.colors[.TEXT] = theme.text

	// the text field always has focus
	id := mu.get_id(ctx, "query")
	mu.set_focus(ctx, id)
	before := launcher_state.query_len
	mu.textbox_raw(ctx, launcher_state.query[:], &launcher_state.query_len, id, {12, 12, w.size.x - 24, 32})
	if launcher_state.query_len != before do launcher_state.selected = 0
	if launcher_state.query_len == 0 do shell.label(ctx, {20, 12, 300, 32}, "Run a program…", theme.dim, opt = {})

	ms := matches()
	for p, i in ms {
		r := mu.Rect{12, 52 + i32(i) * 28, w.size.x - 24, 26}
		if .LEFT in shell.button(ctx, r, p, theme.text, id = fmt.tprintf("m%d", i), active = i == launcher_state.selected) {
			launch(p)
			return
		}
	}
	if len(ms) == 0 && launcher_state.query_len > 0 {
		shell.label(ctx, {20, 52, w.size.x - 40, 26}, "Enter runs it with /bin/sh", theme.dim, opt = {})
	}
}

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
			append(&launcher_state.programs, strings.clone(fi.name))
		}
	}
	slice.sort(launcher_state.programs[:])
}

