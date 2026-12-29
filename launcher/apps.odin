package launcher

// Installed applications: .desktop files (freedesktop Desktop Entry spec).

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"

@(private)
scan_apps :: proc(v: ^View) {
	t := context.temp_allocator
	dirs := make([dynamic]string, t)
	home := os.get_env("XDG_DATA_HOME", t)
	append(&dirs, home if home != "" else fmt.tprintf("%s/.local/share", os.get_env("HOME", t)))
	data := os.get_env("XDG_DATA_DIRS", t)
	if data == "" do data = "/usr/local/share:/usr/share"
	for d in strings.split_iterator(&data, ":") do if d != "" do append(&dirs, d)

	// the first file with an id wins, even one that hides the app
	seen := make(map[string]bool, t)
	for d in dirs do scan_app_dir(v, fmt.tprintf("%s/applications", strings.trim_right(d, "/")), "", &seen, 0)
}

@(private)
scan_app_dir :: proc(v: ^View, dir, prefix: string, seen: ^map[string]bool, depth: int) {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil || depth > 4 do return
	for e in entries {
		path := fmt.tprintf("%s/%s", dir, e.name)
		if !strings.has_suffix(e.name, ".desktop") {
			if e.type == .Directory do scan_app_dir(v, path, fmt.tprintf("%s%s-", prefix, e.name), seen, depth + 1)
			continue
		}
		id := fmt.tprintf("%s%s", prefix, e.name)
		if id in seen do continue
		a := virtual.arena_allocator(&v.arena)
		it, status := parse_desktop(path, a)
		if status == .Unreadable do continue
		seen[id] = true
		if status != .Ok do continue
		it.key = strings.clone(id, a)
		finish_item(v, &it)
		append(&v.items, it)
	}
}

@(private)
Desktop_Status :: enum {Ok, Hidden, Unreadable}

@(private)
parse_desktop :: proc(path: string, a: mem.Allocator) -> (it: Item, status: Desktop_Status) {
	// these files hold every translation: don't keep them in the arena
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return {}, .Unreadable
	defer delete(data)
	return parse_desktop_text(string(data), path, a)
}

@(private)
parse_desktop_text :: proc(data, path: string, a: mem.Allocator) -> (it: Item, status: Desktop_Status) {
	lang := locale()
	// best translation so far: 0 none, 1 untranslated, 2 "zh", 3 "zh_TW"
	Text :: struct {s: string, rank: int}
	name, generic, comment, keywords: Text
	plain_name, try_exec, type: string
	hidden := false
	in_entry := false
	text := data
	for raw in strings.split_lines_iterator(&text) {
		l := strings.trim_space(raw)
		if l == "" || l[0] == '#' do continue
		if l[0] == '[' {
			in_entry = l == "[Desktop Entry]"
			continue
		}
		if !in_entry do continue // e.g. [Desktop Action ...]
		eq := strings.index_byte(l, '=')
		if eq < 0 do continue
		key, val := strings.trim_space(l[:eq]), strings.trim_space(l[eq + 1:])
		rank := 1
		if br := strings.index_byte(key, '['); br >= 0 {
			tag := strings.trim_suffix(key[br + 1:], "]")
			key = key[:br]
			if at := strings.index_byte(tag, '@'); at >= 0 do continue
			switch {
			case tag == lang:                                   rank = 3
			case len(lang) > 2 && tag == lang[:max(strings.index_byte(lang, '_'), 0)]: rank = 2
			case:                                               continue
			}
		}
		set :: proc(t: ^Text, s: string, rank: int) {if rank > t.rank do t^ = {s, rank}}
		switch key {
		case "Name":
			if rank == 1 do plain_name = val
			set(&name, val, rank)
		case "GenericName": set(&generic, val, rank)
		case "Comment":     set(&comment, val, rank)
		case "Keywords":    set(&keywords, val, rank)
		case "Type":        type = val
		case "Icon":        it.icon = strings.clone(unescape(val), a)
		case "Exec":        it.exec = strings.clone(unescape(val), a)
		case "Path":        it.dir = strings.clone(unescape(val), a)
		case "TryExec":     try_exec = unescape(val)
		case "Terminal":    it.terminal = val == "true"
		case "NoDisplay", "Hidden":
			if val == "true" do hidden = true
		case "OnlyShowIn":  if !for_desktop(val) do hidden = true
		case "NotShowIn":   if for_desktop(val) do hidden = true
		}
	}
	if hidden || type != "Application" || name.s == "" || it.exec == "" do return {}, .Hidden
	if try_exec != "" && !in_path(try_exec) do return {}, .Hidden
	it.kind = .App
	it.path = strings.clone(path, a)
	it.title = strings.clone(unescape(name.s), a)
	it.subtitle = strings.clone(unescape(comment.s if comment.s != "" else generic.s), a)
	// also found by its untranslated name, kind, keywords and program
	program := strings.fields(it.exec, context.temp_allocator)
	it.extra_l = strings.join({plain_name, unescape(generic.s), unescape(keywords.s), os.base(program[0]) if len(program) > 0 else ""}, " ", context.temp_allocator)
	return it, .Ok
}

// "zh_TW.UTF-8" -> "zh_TW"
@(private)
locale :: proc() -> string {
	for k in ([]string{"LC_ALL", "LC_MESSAGES", "LANG"}) {
		l := os.get_env(k, context.temp_allocator)
		if l == "" do continue
		if i := strings.index_any(l, ".@"); i >= 0 do l = l[:i]
		return l
	}
	return ""
}

// Is $XDG_CURRENT_DESKTOP ("niri", "ubuntu:GNOME") in this ;-list?
@(private)
for_desktop :: proc(list: string) -> bool {
	cur := os.get_env("XDG_CURRENT_DESKTOP", context.temp_allocator)
	for c in strings.split_iterator(&cur, ":") {
		l := list
		for d in strings.split_iterator(&l, ";") do if d != "" && strings.equal_fold(c, d) do return true
	}
	return false
}

// The escapes of string values: \s \n \t \r \\
@(private)
unescape :: proc(s: string) -> string {
	if !strings.contains(s, "\\") do return s
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] != '\\' || i + 1 == len(s) {
			strings.write_byte(&b, s[i])
			continue
		}
		i += 1
		switch s[i] {
		case 's':  strings.write_byte(&b, ' ')
		case 'n':  strings.write_byte(&b, '\n')
		case 't':  strings.write_byte(&b, '\t')
		case 'r':  strings.write_byte(&b, '\r')
		case '\\': strings.write_byte(&b, '\\')
		case:
			strings.write_byte(&b, '\\') // leave the Exec key's own escapes alone
			strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

// Splits an Exec line into arguments: "double quotes" with \ escapes, and
// field codes. We pass no files, so %f %F %u %U vanish.
@(private)
exec_argv :: proc(it: ^Item) -> []string {
	t := context.temp_allocator
	out := make([dynamic]string, t)
	b := strings.builder_make(t)
	s := it.exec
	quoted, started := false, false
	flush :: proc(out: ^[dynamic]string, b: ^strings.Builder, started: ^bool) {
		if started^ do append(out, strings.clone(strings.to_string(b^), context.temp_allocator))
		strings.builder_reset(b)
		started^ = false
	}
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch {
		case c == '"':
			quoted = !quoted
			started = true // "" is an empty argument
		case quoted && c == '\\' && i + 1 < len(s):
			i += 1
			strings.write_byte(&b, s[i])
		case !quoted && (c == ' ' || c == '\t'):
			flush(&out, &b, &started)
		case c == '%' && i + 1 < len(s):
			i += 1
			switch s[i] {
			case '%': strings.write_byte(&b, '%'); started = true
			case 'c': strings.write_string(&b, it.title); started = true
			case 'k': strings.write_string(&b, it.path); started = true
			case 'i':
				if it.icon != "" {
					flush(&out, &b, &started)
					append(&out, "--icon", it.icon)
				}
			}
		case:
			strings.write_byte(&b, c)
			started = true
		}
	}
	flush(&out, &b, &started)
	return out[:]
}
