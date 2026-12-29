package launcher

// User folders. Every subfolder of ~/.config/oglaunch (or a symlink to a
// folder anywhere) is an entry in the launcher that opens like a folder:
//
//   without a `list` script, its contents are shown:
//     executable files   run
//     *.desktop files    launch
//     subfolders         open, with these same rules
//     other files        open with xdg-open
//
//   with an executable `list`, what it prints is shown, one item per line:
//     title
//     title <TAB> subtitle <TAB> arg <TAB> icon
//     {"title": "...", "subtitle": "...", "arg": "...", "icon": "...", "exec": "..."}
//   Choosing one runs the folder's executable `run` with arg (default: the
//   title) and the typed text; without a `run`, the item's own `exec` line.
//
//   folder.json, all optional:
//     name, description, icon   how it looks
//     keywords                  more words to find it by
//     prefix                    typing it at the top level opens the folder
//     live                      `list` gets the typed text as $1 and runs again
//                               as you type, instead of being filtered here
//     stay                      keep open after running an item, and refresh
//     terminal                  run its scripts in a terminal
//
// Scripts run in the folder. Hidden files, folder.json, list, run and icon.*
// are not shown.

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import "../shell"

@(private)
Folder :: struct {
	path:        string,
	title:       string,
	description: string,
	icon:        string,
	keywords:    string,
	prefix:      string,
	live, stay, terminal: bool,
	list, run:   bool, // has these scripts
}

@(private) MAX_ITEMS :: 5000

@(private)
config_dir :: proc() -> string {
	t := context.temp_allocator
	if d := os.get_env("OGLAUNCH_DIR", t); d != "" do return strings.clone(d)
	if d := os.get_env("XDG_CONFIG_HOME", t); d != "" do return strings.concatenate({d, "/oglaunch"})
	return strings.concatenate({os.get_env("HOME", t), "/.config/oglaunch"})
}

// (Re)loads a folder's items.
@(private)
load :: proc(v: ^View) {
	if v.folder.list {
		run_list(v)
		return
	}
	reset_items(v)
	v.loading = false
	scan_folder(v)
	exit_message(v)
	filter(v)
	v.selected = clamp(v.selected, 0, max(row_count(v) - 1, 0))
	redraw()
}

// Reports a failed `stay` command on the refreshed list, once.
@(private)
exit_message :: proc(v: ^View) {
	if v.exit_code != 0 && v.message == "" {
		v.message = fmt.aprintf("It exited with code %d", v.exit_code, allocator = virtual.arena_allocator(&v.arena))
	}
	v.exit_code = 0
}

@(private)
reset_items :: proc(v: ^View) {
	clear(&v.items)
	clear(&v.shown)
	v.message = ""
	virtual.arena_free_all(&v.arena)
}

// Reads a folder's folder.json and looks for its scripts.
@(private)
read_folder :: proc(v: ^View, path: string) -> Folder {
	a := virtual.arena_allocator(&v.arena)
	t := context.temp_allocator
	f := Folder{path = strings.clone(path, a), title = strings.clone(os.base(path), a)}
	if data := shell.read_file(fmt.tprintf("%s/folder.json", path)); data != "" {
		val, err := json.parse_string(data, .JSON5, false, t)
		o, ok := val.(json.Object)
		if err != nil || !ok {
			f.description = "folder.json is not valid JSON"
		} else {
			if s := j_str(o["name"]); s != "" do f.title = strings.clone(s, a)
			f.description = strings.clone(j_str(o["description"]), a)
			f.keywords = strings.clone(j_str(o["keywords"]), a)
			f.prefix = strings.clone(j_str(o["prefix"]), a)
			f.icon = resolve_icon(v, path, j_str(o["icon"]))
			f.live, _ = o["live"].(json.Boolean)
			f.stay, _ = o["stay"].(json.Boolean)
			f.terminal, _ = o["terminal"].(json.Boolean)
		}
	}
	if f.icon == "" {
		for name in ([]string{"icon.svg", "icon.png"}) {
			if p := fmt.tprintf("%s/%s", path, name); os.exists(p) {
				f.icon = strings.clone(p, a)
				break
			}
		}
	}
	f.list = script(path, "list")
	f.run = script(path, "run")
	f.live &&= f.list
	return f

	script :: proc(dir, name: string) -> bool {
		fi, err := os.stat(fmt.tprintf("%s/%s", dir, name), context.temp_allocator)
		return err == nil && fi.type == .Regular && is_executable(fi.mode)
	}
}

// An icon named in a folder may be a file inside it.
@(private)
resolve_icon :: proc(v: ^View, dir, icon: string) -> string {
	if icon == "" do return ""
	a := virtual.arena_allocator(&v.arena)
	if !strings.has_prefix(icon, "/") {
		if p := fmt.tprintf("%s/%s", dir, icon); os.exists(p) && !os.is_dir(p) do return strings.clone(p, a)
	}
	return strings.clone(icon, a)
}

// Adds a folder's contents to v.
@(private)
scan_folder :: proc(v: ^View) {
	dir := v.folder.path
	a := virtual.arena_allocator(&v.arena)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		// the top level needs no config directory
		if len(st.views) > 1 do v.message = "Can't read this folder"
		return
	}
	for e in entries {
		if len(v.items) >= MAX_ITEMS {
			v.message = fmt.aprintf("Only the first %d entries are shown", MAX_ITEMS, allocator = a)
			break
		}
		if strings.has_prefix(e.name, ".") || strings.has_suffix(e.name, "~") do continue
		switch e.name {
		case "folder.json", "icon.svg", "icon.png": continue
		case "list", "run":
			// only here if it isn't executable, else `list` would have run
			if len(st.views) > 1 {
				if e.name == "list" && !v.folder.list do v.message = "`list` is not executable (chmod +x list)"
				continue
			}
		}
		path := fmt.tprintf("%s/%s", dir, e.name)
		fi, serr := os.stat(path, context.temp_allocator) // follows symlinks
		if serr != nil do continue // a dangling one
		it := Item{path = strings.clone(path, a)}
		it.key = it.path
		switch {
		case fi.type == .Directory:
			it.kind = .Folder
			it.folder = read_folder(v, path)
			it.title, it.subtitle, it.icon = it.folder.title, it.folder.description, it.folder.icon
			finish_item(v, &it, it.folder.keywords, e.name, it.folder.prefix)
		case fi.type != .Regular:
			continue
		case strings.has_suffix(e.name, ".desktop"):
			app, status := parse_desktop(path, a)
			if status != .Ok do continue
			app.key = it.key
			finish_item(v, &app)
			it = app
		case is_executable(fi.mode):
			it.kind = .Script
			it.title = strings.clone(os.stem(e.name), a)
			finish_item(v, &it, e.name)
		case:
			it.kind = .File
			it.title = strings.clone(e.name, a)
			finish_item(v, &it)
		}
		append(&v.items, it)
	}
}

// Fills in what searching needs.
@(private)
finish_item :: proc(v: ^View, it: ^Item, more: ..string) {
	a := virtual.arena_allocator(&v.arena)
	it.title_l = strings.to_lower(it.title, a)
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, it.extra_l, it.subtitle)
	append(&parts, ..more)
	it.extra_l = strings.to_lower(strings.join(parts[:], " ", context.temp_allocator), a)
}

// ---------------------------------------------------------------------------
// `list` scripts
// ---------------------------------------------------------------------------

@(private)
run_list :: proc(v: ^View) {
	shell.process_kill(v.proc_) // of an older query; its output is ignored
	v.proc_ = nil
	v.loading = true
	v.request = new_id()
	v.run = v.request
	argv := []string{fmt.tprintf("%s/list", v.folder.path), query_of(v) if v.folder.live else ""}
	p := shell.run_capture(argv[:2 if v.folder.live else 1], list_done, rawptr(uintptr(v.request)), dir = v.folder.path)
	// list_done has already run if it could not be started
	if v.loading do v.proc_ = p
	redraw()
}

@(private)
list_done :: proc(out: string, code: int, user: rawptr) {
	v: ^View
	for x in st.views do if x.run == int(uintptr(user)) do v = x
	if v == nil do return // closed, or replaced by a newer run
	v.proc_ = nil // freed after this returns, whether or not we want its output
	if v.request != v.run do return // more was typed since: a new run is due
	v.loading = false
	reset_items(v)
	parse_list(v, out)
	a := virtual.arena_allocator(&v.arena)
	if code == -1 {
		v.message = "Could not run `list` (is its #! line right?)"
	} else if code != 0 {
		v.message = fmt.aprintf("`list` exited with code %d", code, allocator = a)
	}
	exit_message(v)
	filter(v)
	v.selected = clamp(v.selected, 0, max(row_count(v) - 1, 0))
	reveal(v)
	redraw()
}

@(private)
parse_list :: proc(v: ^View, out: string) {
	a := virtual.arena_allocator(&v.arena)
	text := out
	for raw in strings.split_lines_iterator(&text) {
		if len(v.items) >= MAX_ITEMS do break
		l := strings.trim_right(raw, "\r")
		if strings.trim_space(l) == "" do continue
		it := Item{kind = .Listed}
		icon: string
		if l[0] == '{' {
			val, err := json.parse_string(l, .JSON, false, context.temp_allocator)
			o, ok := val.(json.Object)
			if err != nil || !ok {
				v.message = "`list` printed a line that is not valid JSON"
				continue
			}
			it.title = strings.clone(j_str(o["title"]), a)
			it.subtitle = strings.clone(j_str(o["subtitle"]), a)
			it.arg = strings.clone(j_str(o["arg"]), a)
			it.exec = strings.clone(j_str(o["exec"]), a)
			icon = j_str(o["icon"])
		} else {
			f := strings.split(l, "\t", context.temp_allocator)
			it.title = strings.clone(f[0], a)
			if len(f) > 1 do it.subtitle = strings.clone(f[1], a)
			if len(f) > 2 do it.arg = strings.clone(f[2], a)
			if len(f) > 3 do icon = f[3]
		}
		if it.arg == "" do it.arg = it.title
		it.icon = resolve_icon(v, v.folder.path, icon)
		finish_item(v, &it)
		append(&v.items, it)
	}
}

@(private)
j_str :: proc(v: json.Value) -> string {
	#partial switch x in v {
	case json.String:  return x
	case json.Integer: return fmt.tprint(x)
	case json.Float:   return fmt.tprint(x)
	}
	return ""
}
