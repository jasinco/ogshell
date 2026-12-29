// niri — workspaces, windows and keyboard layouts from niri's IPC event
// stream ($NIRI_SOCKET), plus actions. Like Quickshell's compositor services:
// read the state in your draw procs, it is kept current for you.
//
//   niri.start()                       // in Config.setup
//   for ws in niri.workspaces_on(o.name) { ... }
//   niri.focus_workspace(ws.id)
package niri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"

import shell ".."

Workspace :: struct {
	id:               u64,
	idx:              int,    // 1-based position on its output
	name:             string, // "" if unnamed
	output:           string,
	is_active:        bool,   // shown on its output
	is_focused:       bool,
	is_urgent:        bool,
	active_window_id: u64,    // 0 = none
}

Window :: struct {
	id:           u64,
	title:        string,
	app_id:       string,
	workspace_id: u64,
	is_focused:   bool,
	is_floating:  bool,
	is_urgent:    bool,
}

State :: struct {
	connected:        bool,
	workspaces:       [dynamic]Workspace, // sorted by output, then idx
	windows:          [dynamic]Window,
	focused_window:   u64,
	keyboard_layouts: [dynamic]string,
	current_layout:   int,
	overview_open:    bool,
	casts:            int, // active screencasts (privacy indicator)
}

state: State

@(private)
conn: struct {
	fd:      linux.Fd,
	watch:   ^shell.Watch,
	reader:  shell.Line_Reader,
	changed: proc(),
}

// Connects to niri. `changed` runs after each event that changed the state;
// by default every window is redrawn.
start :: proc(changed: proc() = nil) -> bool {
	path := os.get_env("NIRI_SOCKET", context.temp_allocator)
	if path == "" do return false
	fd, ok := shell.unix_connect(path)
	if !ok {
		fmt.eprintfln("niri: cannot connect to %s", path)
		return false
	}
	if !shell.write_all(fd, "\"EventStream\"\n") {
		linux.close(fd)
		return false
	}
	conn.fd = fd
	conn.changed = changed if changed != nil else shell.redraw_all
	conn.watch = shell.watch_fd(fd, readable)
	state.connected = true
	return true
}

stop :: proc() {
	if !state.connected do return
	shell.unwatch(conn.watch)
	linux.close(conn.fd)
	shell.line_reader_destroy(&conn.reader)
	clear_workspaces()
	clear_windows()
	for s in state.keyboard_layouts do delete(s)
	delete(state.keyboard_layouts)
	delete(state.workspaces)
	delete(state.windows)
	state = {}
	conn = {}
}

// ---------------------------------------------------------------------------
// Queries (results are views into the state, or temp-allocated)
// ---------------------------------------------------------------------------

workspaces_on :: proc(output: string) -> []Workspace {
	out := make([dynamic]Workspace, context.temp_allocator)
	for ws in state.workspaces do if ws.output == output do append(&out, ws)
	return out[:]
}

workspace :: proc(id: u64) -> ^Workspace {
	for &ws in state.workspaces do if ws.id == id do return &ws
	return nil
}

window :: proc(id: u64) -> ^Window {
	if id == 0 do return nil
	for &w in state.windows do if w.id == id do return &w
	return nil
}

focused_window :: proc() -> ^Window {
	return window(state.focused_window)
}

// The output a window is on ("" if unknown).
window_output :: proc(w: ^Window) -> string {
	if w == nil do return ""
	ws := workspace(w.workspace_id)
	return ws.output if ws != nil else ""
}

keyboard_layout :: proc() -> string {
	i := state.current_layout
	return state.keyboard_layouts[i] if i >= 0 && i < len(state.keyboard_layouts) else ""
}

// ---------------------------------------------------------------------------
// Actions (see `niri msg action --help`; JSON as niri-ipc serialises it)
// ---------------------------------------------------------------------------

// Sends {"Action": <json>} on a fresh connection; the reply is discarded.
action :: proc(json_action: string) {
	path := os.get_env("NIRI_SOCKET", context.temp_allocator)
	fd, ok := shell.unix_connect(path)
	if !ok do return
	req := fmt.tprintf("{{\"Action\":%s}}\n", json_action)
	if !shell.write_all(fd, req) {
		linux.close(fd)
		return
	}
	// close once niri has answered, without blocking the loop
	shell.watch_fd(fd, proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {
		buf: [512]u8
		n, err := linux.read(w.fd, buf[:])
		if err == .EINTR || err == .EAGAIN do return
		if n > 0 && buf[n - 1] != '\n' do return
		shell.unwatch(w)
		linux.close(w.fd)
	})
}

focus_workspace :: proc(id: u64) {
	action(fmt.tprintf(`{{"FocusWorkspace":{{"reference":{{"Id":%d}}}}}}`, id))
}
focus_workspace_up :: proc() {action(`{"FocusWorkspaceUp":{}}`)}
focus_workspace_down :: proc() {action(`{"FocusWorkspaceDown":{}}`)}
focus_window :: proc(id: u64) {
	action(fmt.tprintf(`{{"FocusWindow":{{"id":%d}}}}`, id))
}
toggle_overview :: proc() {action(`{"ToggleOverview":{}}`)}
switch_layout_next :: proc() {action(`{"SwitchLayout":{"layout":"Next"}}`)}
switch_layout_prev :: proc() {action(`{"SwitchLayout":{"layout":"Prev"}}`)}
// By position on the focused output (1-based), e.g. for empty workspace slots.
focus_workspace_index :: proc(idx: int) {
	action(fmt.tprintf(`{{"FocusWorkspace":{{"reference":{{"Index":%d}}}}}}`, idx))
}
spawn :: proc(argv: ..string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"Spawn":{"command":[`)
	for a, i in argv {
		if i > 0 do strings.write_byte(&b, ',')
		json_quote(&b, a)
	}
	strings.write_string(&b, `]}}`)
	action(strings.to_string(b))
}

@(private)
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in s {
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case:
			if c < 0x20 do fmt.sbprintf(b, `\u%04x`, int(c))
			else do strings.write_rune(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// ---------------------------------------------------------------------------
// Event stream
// ---------------------------------------------------------------------------

@(private)
readable :: proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {
	if !shell.line_reader_read(&conn.reader, conn.fd, on_line) {
		fmt.eprintln("niri: event stream closed")
		stop()
		shell.redraw_all()
	}
}

@(private)
on_line :: proc(line: string, user: rawptr) {
	v, err := json.parse_string(line, .JSON, true, context.temp_allocator)
	if err != nil do return
	obj, ok := v.(json.Object)
	if !ok || len(obj) != 1 do return
	for kind, body in obj {
		b, _ := body.(json.Object)
		if handle(kind, b) do conn.changed()
	}
}

@(private)
handle :: proc(kind: string, b: json.Object) -> bool {
	switch kind {
	case "WorkspacesChanged":
		clear_workspaces()
		for v in arr(b["workspaces"]) do append(&state.workspaces, parse_workspace(obj(v)))
		slice.sort_by(state.workspaces[:], proc(a, b: Workspace) -> bool {
			return a.output < b.output if a.output != b.output else a.idx < b.idx
		})

	case "WorkspaceActivated":
		ws := workspace(u64_of(b["id"]))
		if ws == nil do return false
		focused := bool_of(b["focused"])
		for &o in state.workspaces {
			if o.output == ws.output do o.is_active = o.id == ws.id
			if focused do o.is_focused = o.id == ws.id
		}

	case "WorkspaceActiveWindowChanged":
		ws := workspace(u64_of(b["workspace_id"]))
		if ws == nil do return false
		ws.active_window_id = u64_of(b["active_window_id"])

	case "WorkspaceUrgencyChanged":
		ws := workspace(u64_of(b["id"]))
		if ws == nil do return false
		ws.is_urgent = bool_of(b["urgent"])

	case "WindowsChanged":
		clear_windows()
		state.focused_window = 0
		for v in arr(b["windows"]) {
			w := parse_window(obj(v))
			if w.is_focused do state.focused_window = w.id
			append(&state.windows, w)
		}

	case "WindowOpenedOrChanged":
		nw := parse_window(obj(b["window"]))
		if nw.is_focused {
			state.focused_window = nw.id
			for &o in state.windows do o.is_focused = false
		}
		if old := window(nw.id); old != nil {
			free_window(old^)
			old^ = nw
		} else {
			append(&state.windows, nw)
		}

	case "WindowClosed":
		id := u64_of(b["id"])
		for w, i in state.windows do if w.id == id {
			free_window(w)
			ordered_remove(&state.windows, i)
			break
		}
		if state.focused_window == id do state.focused_window = 0

	case "WindowFocusChanged":
		state.focused_window = u64_of(b["id"]) // null -> 0
		for &o in state.windows do o.is_focused = o.id == state.focused_window

	case "WindowUrgencyChanged":
		w := window(u64_of(b["id"]))
		if w == nil do return false
		w.is_urgent = bool_of(b["urgent"])

	case "KeyboardLayoutsChanged":
		kl := obj(b["keyboard_layouts"])
		for s in state.keyboard_layouts do delete(s)
		clear(&state.keyboard_layouts)
		for v in arr(kl["names"]) do append(&state.keyboard_layouts, strings.clone(str(v)))
		state.current_layout = int(u64_of(kl["current_idx"]))

	case "KeyboardLayoutSwitched":
		state.current_layout = int(u64_of(b["idx"]))

	case "OverviewOpenedOrClosed":
		state.overview_open = bool_of(b["is_open"])

	case "CastsChanged":
		state.casts = len(arr(b["casts"]))

	case:
		// other cast events: ask for the current list
		if strings.has_prefix(kind, "Cast") {
			shell.run_capture({"niri", "msg", "--json", "casts"}, proc(out: string, code: int, user: rawptr) {
				v, err := json.parse_string(out, .JSON, true, context.temp_allocator)
				if err != nil do return
				state.casts = len(arr(v))
				conn.changed()
			})
		}
		return false
	}
	return true
}

@(private)
parse_workspace :: proc(o: json.Object) -> Workspace {
	return {
		id               = u64_of(o["id"]),
		idx              = int(u64_of(o["idx"])),
		name             = strings.clone(str(o["name"])),
		output           = strings.clone(str(o["output"])),
		is_active        = bool_of(o["is_active"]),
		is_focused       = bool_of(o["is_focused"]),
		is_urgent        = bool_of(o["is_urgent"]),
		active_window_id = u64_of(o["active_window_id"]),
	}
}

@(private)
parse_window :: proc(o: json.Object) -> Window {
	return {
		id           = u64_of(o["id"]),
		title        = strings.clone(str(o["title"])),
		app_id       = strings.clone(str(o["app_id"])),
		workspace_id = u64_of(o["workspace_id"]),
		is_focused   = bool_of(o["is_focused"]),
		is_floating  = bool_of(o["is_floating"]),
		is_urgent    = bool_of(o["is_urgent"]),
	}
}

@(private)
free_window :: proc(w: Window) {
	delete(w.title)
	delete(w.app_id)
}

@(private)
clear_windows :: proc() {
	for w in state.windows do free_window(w)
	clear(&state.windows)
}

@(private)
clear_workspaces :: proc() {
	for ws in state.workspaces {
		delete(ws.name)
		delete(ws.output)
	}
	clear(&state.workspaces)
}

// --- json helpers: missing or null fields read as zero values ---

@(private)
obj :: proc(v: json.Value) -> json.Object {o, _ := v.(json.Object); return o}
@(private)
arr :: proc(v: json.Value) -> json.Array {a, _ := v.(json.Array); return a}
@(private)
str :: proc(v: json.Value) -> string {s, _ := v.(json.String); return s}
@(private)
bool_of :: proc(v: json.Value) -> bool {b, _ := v.(json.Boolean); return b}
@(private)
u64_of :: proc(v: json.Value) -> u64 {
	#partial switch x in v {
	case json.Integer: return u64(x)
	case json.Float:   return u64(x)
	}
	return 0
}
