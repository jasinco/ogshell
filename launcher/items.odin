package launcher

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../shell"

@(private)
Kind :: enum {
	App,     // a .desktop file
	Folder,  // a registered folder, or one inside it
	Script,  // an executable file in a folder
	File,    // any other file in a folder
	Listed,  // printed by a folder's `list` script
	Command, // what was typed, as a shell command
}

@(private)
Item :: struct {
	kind:     Kind,
	title:    string,
	subtitle: string,
	icon:     string, // file, icon-theme name, or up to 3 characters
	path:     string, // the file or folder; "" for Listed and Command
	exec:     string, // App: its Exec line; Listed, Command: a shell command
	arg:      string, // Listed: passed to `run`
	dir:      string, // App: working directory
	terminal: bool,
	folder:   Folder, // Folder
	key:      string, // for the usage history; "" = not remembered
	title_l:  string, // lower case, for searching
	extra_l:  string,
}

// One level: the top level, or a folder we are in.
@(private)
View :: struct {
	id:         int,
	folder:     Folder,
	arena:      virtual.Arena, // the items
	items:      [dynamic]Item,
	shown:      [dynamic]int,  // indices of the matching items, best first
	command:    Item,          // extra last row at the top level, if has_command
	has_command: bool,
	query:      [512]u8,
	query_len:  int,
	set_cursor: bool,          // put the cursor at the end on the next frame
	selected:   int,
	scroll:     int,
	message:    string,        // an error to show; static or in `arena`
	loading:    bool,
	exit_code:  int,           // of the last `stay` command
	request:    int,           // the newest request for results
	run:        int,           // the request proc_ is working on; older than `request` while typing goes on
	proc_:      ^shell.Process, // the running `list`, or nil
}

@(private) arena :: proc() -> mem.Allocator {return virtual.arena_allocator(&st.arena)}

@(private)
top :: proc() -> ^View {return st.views[len(st.views) - 1] if len(st.views) > 0 else nil}

@(private)
new_id :: proc() -> int {
	st.next_id += 1
	return st.next_id
}

@(private)
view_by_id :: proc(id: int) -> ^View {
	for v in st.views do if v.id == id do return v
	return nil
}

@(private)
push_root :: proc() {
	v := new(View)
	v.id = new_id()
	v.folder = {path = opts.dir}
	append(&st.views, v)
	scan_folder(v)
	scan_apps(v)
	filter(v)
}

@(private)
push_folder :: proc(f: Folder, query := "") {
	v := new(View)
	v.id = new_id()
	// the view it came from may reload while this one is open
	a := arena()
	v.folder = f
	v.folder.path = strings.clone(f.path, a)
	v.folder.title = strings.clone(f.title, a)
	v.folder.description = strings.clone(f.description, a)
	v.folder.icon, v.folder.keywords, v.folder.prefix = "", "", "" // not used from here
	append(&st.views, v)
	set_query(query, load = false)
	load(v)
}

@(private)
pop_view :: proc() {
	if len(st.views) <= 1 do return
	view_free(pop(&st.views))
	st.enter = false
	// a prefix brought us here: don't jump straight back in
	v := top()
	if f, _ := prefixed(v); f != nil do set_query("")
	v.set_cursor = true
	redraw()
}

@(private)
view_free :: proc(v: ^View) {
	shell.process_kill(v.proc_)
	delete(v.items)
	delete(v.shown)
	virtual.arena_destroy(&v.arena)
	free(v)
}

@(private)
redraw :: proc() {shell.window_redraw(st.win)}

// ---------------------------------------------------------------------------
// The query
// ---------------------------------------------------------------------------

@(private)
query_of :: proc(v: ^View) -> string {return string(v.query[:v.query_len])}

@(private)
set_query :: proc(q: string, load := true) {
	v := top()
	v.query_len = copy(v.query[:], q)
	v.set_cursor = true
	if load do query_changed()
}

@(private)
query_changed :: proc() {
	v := top()
	v.selected, v.scroll = 0, 0
	if len(st.views) == 1 {
		// a folder's prefix jumps into it: "=2+2"
		if f, rest := prefixed(v); f != nil {
			q := strings.clone(rest, context.temp_allocator)
			push_folder(f^, q)
			redraw()
			return
		}
	}
	if v.folder.live {
		v.loading = true
		v.request = new_id()
		// wait for a pause in the typing
		shell.later(120 * time.Millisecond, proc(user: rawptr) {
			for v in st.views do if v.request == int(uintptr(user)) do load(v)
		}, rawptr(uintptr(v.request)))
		redraw()
		return
	}
	filter(v)
	redraw()
}

// The top-level folder whose prefix the query starts with, and the rest.
@(private)
prefixed :: proc(v: ^View) -> (f: ^Folder, rest: string) {
	q := query_of(v)
	for &it in v.items {
		if it.kind != .Folder || it.folder.prefix == "" do continue
		after, ok := cut_prefix(q, it.folder.prefix)
		if !ok do continue
		if f != nil && len(it.folder.prefix) <= len(f.prefix) do continue // the longest wins
		f = &it.folder
		rest = strings.trim_left_space(after)
	}
	return
}

// strings.trim_prefix, except that the full-width forms an input method types
// ("？", "＝") match the plain ones.
@(private)
cut_prefix :: proc(s, prefix: string) -> (rest: string, ok: bool) {
	plain :: proc(r: rune) -> rune {return r - 0xfee0 if r >= '！' && r <= '～' else r}
	rest = s
	for p in prefix {
		r, n := utf8.decode_rune(rest)
		if n == 0 || plain(r) != plain(p) do return s, false
		rest = rest[n:]
	}
	return rest, true
}

// Fills v.shown for the current query.
@(private)
filter :: proc(v: ^View) {
	clear(&v.shown)
	v.has_command = false
	q := strings.trim_space(query_of(v))
	Scored :: struct {i, score: int, title: string}
	found := make([dynamic]Scored, 0, len(v.items), context.temp_allocator)

	if v.folder.live {
		for _, i in v.items do append(&v.shown, i) // the script decides
		return
	}
	terms := strings.fields(strings.to_lower(q, context.temp_allocator), context.temp_allocator)
	for &it, i in v.items {
		s, ok := match(it.title_l, it.extra_l, terms)
		if !ok do continue
		bonus := usage_score(it.key)
		if len(terms) == 0 {
			// nothing typed: most used first, then folders, then the rest;
			// a script's own order is kept
			s = bonus * 10
			if it.kind == .Folder do s += 5
			if it.kind == .Listed do s = -i
		} else {
			s += bonus
			if it.kind == .Listed do s = s * 1000 - i
		}
		append(&found, Scored{i, s, it.title_l})
	}
	slice.sort_by(found[:], proc(a, b: Scored) -> bool {
		if a.score != b.score do return a.score > b.score
		if a.title != b.title do return a.title < b.title
		return a.i < b.i
	})
	for f in found do append(&v.shown, f.i)

	// at the top level, offer to run what was typed
	if len(st.views) == 1 && q != "" && in_path(strings.fields(q, context.temp_allocator)[0]) {
		v.has_command = true
		v.command = {kind = .Command, title = q, subtitle = "Run this command", exec = q}
	}
}

@(private)
row_count :: proc(v: ^View) -> int {return len(v.shown) + (1 if v.has_command else 0)}

@(private)
row_item :: proc(v: ^View, i: int) -> ^Item {
	if i < 0 || i >= row_count(v) do return nil
	return &v.items[v.shown[i]] if i < len(v.shown) else &v.command
}

@(private)
selected_item :: proc(v: ^View) -> ^Item {return row_item(v, v.selected)}

@(private)
in_path :: proc(name: string) -> bool {
	exe :: proc(p: string) -> bool {
		fi, err := os.stat(p, context.temp_allocator)
		return err == nil && fi.type == .Regular && is_executable(fi.mode)
	}
	if strings.contains(name, "/") do return exe(name)
	path := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split_iterator(&path, ":") {
		if dir != "" && exe(fmt.tprintf("%s/%s", dir, name)) do return true
	}
	return false
}

@(private)
is_executable :: proc(m: os.Permissions) -> bool {
	return m & {.Execute_User, .Execute_Group, .Execute_Other} != {}
}

// ---------------------------------------------------------------------------
// Running an item
// ---------------------------------------------------------------------------

@(private)
activate :: proc(v: ^View, it: ^Item) {
	f := &v.folder
	t := context.temp_allocator
	argv := make([dynamic]string, t)
	dir := f.path if len(st.views) > 1 else os.get_env("HOME", t)
	terminal := it.terminal

	switch it.kind {
	case .Folder:
		usage_add(it.key)
		push_folder(it.folder)
		return
	case .App:
		append(&argv, ..exec_argv(it))
		dir = it.dir if it.dir != "" else os.get_env("HOME", t)
	case .Script:
		append(&argv, it.path)
		terminal ||= f.terminal
	case .File:
		append(&argv, "xdg-open", it.path)
	case .Command:
		append(&argv, "/bin/sh", "-c", it.exec)
	case .Listed:
		if f.run {
			append(&argv, fmt.tprintf("%s/run", f.path), it.arg, query_of(v))
		} else if it.exec != "" {
			append(&argv, "/bin/sh", "-c", it.exec)
		} else {
			v.message = "This folder has no executable `run` script"
			return
		}
		terminal ||= f.terminal
	}
	if len(argv) == 0 {
		v.message = "Nothing to run"
		return
	}
	usage_add(it.key)

	if f.stay && !terminal && (it.kind == .Script || it.kind == .Listed) {
		// run it, then show the refreshed list
		v.loading = true
		v.exit_code = 0
		p := shell.process_run(argv[:], on_exit = proc(p: ^shell.Process, code: int) {
			v := view_by_id(int(uintptr(p.user)))
			if v == nil do return
			v.exit_code = code
			load(v)
		}, user = rawptr(uintptr(v.id)), dir = dir)
		if p == nil {
			v.loading = false
			v.message = "Could not run it"
		}
		return
	}

	full := make([dynamic]string, t)
	// its own session, so it isn't tied to our terminal or process group
	append(&full, "setsid", "--fork")
	if terminal do append(&full, ..terminal_argv())
	append(&full, ..argv[:])
	if shell.process_run(full[:], dir = dir) == nil {
		v.message = "Could not start it"
		return
	}
	// at once: the program may be a screenshot tool, or need the keyboard
	close(animated = false)
}

@(private)
terminal_argv :: proc() -> []string {
	if len(opts.terminal) > 0 do return opts.terminal
	t := context.temp_allocator
	out := make([dynamic]string, t)
	if term := os.get_env("TERMINAL", t); term != "" {
		append(&out, term, "-e")
		return out[:]
	}
	if in_path("xdg-terminal-exec") {
		append(&out, "xdg-terminal-exec")
		return out[:]
	}
	for name in ([]string{"ghostty", "kitty", "foot", "alacritty", "konsole", "xterm"}) {
		if in_path(name) {
			append(&out, name, "-e")
			return out[:]
		}
	}
	return out[:]
}
