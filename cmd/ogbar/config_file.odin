package ogbar

// ~/.config/ogbar/config.dln: colours and display options, in DeLiN
// (../../deps/odin_delin). It overrides the defaults in config.odin and is applied again
// when it is saved, or by `ogbar msg reload`. `ogbar --print-config` prints one
// with everything in it.
//
// settings_list() lists every setting once; the same list reads and prints.

import "base:intrinsics"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"

import mu "vendor:microui"

import delin "../../deps/odin_delin"
import "../../shell"
import "../../shell/weather"

CONFIG_NAME :: "config.dln"
CWA_KEY_NAME :: "cwa-key"

settings_list :: proc(v: ^Visit, c: ^Config, t: ^Theme) {
	if section(v, "colors", `"#RRGGBB", or "#RRGGBBAA" with opacity`) {
		setting(v, "primary",      &t.primary,      "sliders, active tiles, icons that stand out")
		setting(v, "primary_text", &t.primary_text, "on top of primary")
		setting(v, "bg",           &t.bg,           "the bar, menus and toasts")
		setting(v, "weak",         &t.weak,         "pills, input fields")
		setting(v, "neutral",      &t.neutral,      "tiles and buttons in menus")
		setting(v, "strong",       &t.strong,       "under the pointer, empty part of sliders")
		setting(v, "stronger",     &t.stronger,     "pressed")
		setting(v, "text",         &t.text)
		setting(v, "dim",          &t.dim,          "less important text")
		setting(v, "success",      &t.success)
		setting(v, "warning",      &t.warning)
		setting(v, "danger",       &t.danger)
		setting(v, "workspaces",   &t.workspaces,   "one per output, repeated")
		section_end(v)
	}
	if section(v, "opacity", "0 (invisible) to 1") {
		number(v, "bar",      &c.bar_opacity,   0, 1)
		number(v, "menu",     &c.menu_opacity,  0, 1)
		number(v, "osd",      &c.osd_opacity,   0, 1)
		number(v, "toast",    &c.toast_opacity, 0, 1)
		number(v, "backdrop", &c.menu_backdrop, 0, 1, "how much the screen darkens behind a menu")
		section_end(v)
	}
	if section(v, "bar") {
		setting(v, "position",     &c.position)
		number(v,  "height",       &c.height, 16, 200)
		setting(v, "font",         &c.font, "fontconfig names, by preference")
		number(v,  "font_size",    &c.font_size, 6, 48)
		or_empty(v, "icon_theme",  &c.icon_theme, `a folder in /usr/share/icons, "" = the usual icons`)
		number(v,  "radius",       &c.radius, 0, 24, "rounding of pills and buttons; menus and toasts scale with it")
		number(v,  "spacing",      &c.spacing, 0, 64, "between pills")
		number(v,  "pill_padding", &c.pill_padding, 0, 64, "inside a pill, left and right")
		number(v,  "pill_margin",  &c.pill_margin, 0, 64, "above and below a pill")
		number(v,  "animation",    &c.animation, 0, 10, "multiplies every duration: 2 = slower, 0 = none")
		section_end(v)
	}
	if section(v, "modules", "[a, b] inside a list puts modules in one pill.", enum_names(Module, except = "Custom")) {
		setting(v, "left",   &c.left)
		setting(v, "center", &c.center)
		setting(v, "right",  &c.right)
		section_end(v)
	}
	if section(v, "display") {
		setting(v, "indicators",             &c.indicators, "SystemInfo", enum_names(Indicator))
		setting(v, "settings_indicators",    &c.settings_indicators, "Settings", enum_names(Settings_Indicator))
		setting(v, "clock_formats",          &c.clock_formats, "Tempo: right click for the next one; the letters are strftime's")
		setting(v, "week_start",             &c.week_start, "Tempo's calendar: Monday or Sunday")
		setting(v, "title_mode",             &c.title_mode, "WindowTitle")
		number(v,  "title_max_len",          &c.title_max_len, 5, 1000)
		setting(v, "battery_format",         &c.battery_format)
		setting(v, "battery_hide_when_full", &c.battery_hide_when_full)
		setting(v, "fahrenheit",             &c.fahrenheit)
		if section(v, "thresholds", "[warning, danger]: where the colour changes. % and, for temp, °C") {
			levels(v, "cpu",    &c.cpu_warn,  &c.cpu_alert,  100)
			levels(v, "memory", &c.mem_warn,  &c.mem_alert,  100)
			levels(v, "disk",   &c.disk_warn, &c.disk_alert, 100)
			levels(v, "temp",   &c.temp_warn, &c.temp_alert, 200)
			section_end(v)
		}
		setting(v, "osd",              &c.osd, "the volume and brightness popup")
		number(v,  "osd_timeout_ms",   &c.osd_timeout_ms, 100, 60_000)
		setting(v, "toast",            &c.toast, "new notifications (needs the Notifications module)")
		setting(v, "toast_position",   &c.toast_position)
		number(v,  "toast_timeout_ms", &c.toast_timeout_ms, 100, 600_000)
		number(v,  "toast_limit",      &c.toast_limit, 1, 20)
		section_end(v)
	}
	if section(v, "weather", "Shown next to the clock and in its menu, for Taiwan. Needs a free key from",
			"https://opendata.cwa.gov.tw in the file cwa-key, next to this one.",
			"\"auto\" follows your IP address, which ipinfo.io sees; \"auto 臺北市信義區\" shows",
			"that town when it can't tell or you are abroad.") {
		or_empty(v, "cwa", &c.weather_cwa, `county and town, "臺北市信義區"; or "auto"; "" = off`)
		section_end(v)
	}
}

// ---------------------------------------------------------------------------
// Reading and printing settings
// ---------------------------------------------------------------------------

Visit :: struct {
	out:      ^strings.Builder, // printing if set, else reading
	src:      string,
	problems: [dynamic]string, // temp-allocated
	sections: [dynamic]Section, // the open ones; temp-allocated
}

Section :: struct {
	obj:   ^delin.Object, // reading
	path:  string, // "display.thresholds."
	known: [dynamic]string,
}

@(private="file")
indent :: proc(v: ^Visit) {
	for _ in 1 ..< len(v.sections) do strings.write_string(v.out, "  ")
}

@(private="file")
problem :: proc(v: ^Visit, offset: int, format: string, args: ..any) {
	line, _ := delin.position(v.src, offset)
	append(&v.problems, fmt.tprintf("%s:%d: %s", CONFIG_NAME, line, fmt.tprintf(format, ..args)))
}

// False if there is nothing to read; otherwise close it with section_end.
section :: proc(v: ^Visit, name: string, notes: ..string) -> bool {
	outer := &v.sections[len(v.sections) - 1]
	inner := Section{path = fmt.tprintf("%s%s.", outer.path, name)}
	inner.known.allocator = context.temp_allocator
	if v.out != nil {
		if len(v.sections) == 1 do strings.write_byte(v.out, '\n')
		for n in notes {
			indent(v)
			fmt.sbprintfln(v.out, "# %s", n)
		}
		indent(v)
		fmt.sbprintfln(v.out, "%s: {{", name)
	} else {
		append(&outer.known, name)
		e := delin.get(outer.obj, name)
		if e == nil do return false
		ok: bool
		if inner.obj, ok = e.value.(^delin.Object); !ok {
			problem(v, e.offset, "%s%s must be a group: %s: {{ … }}", outer.path, name, name)
			return false
		}
	}
	append(&v.sections, inner)
	return true
}

section_end :: proc(v: ^Visit) {
	s := pop(&v.sections)
	if v.out != nil {
		indent(v)
		strings.write_string(v.out, "}\n")
	} else {
		unknown_names(v, s)
	}
}

unknown_names :: proc(v: ^Visit, s: Section) {
	next: for e in s.obj.entries {
		for k in s.known do if k == e.key do continue next
		problem(v, e.offset, "there is no setting %s%s", s.path, e.key)
	}
}

// What a value has to be, for messages; "" if `to` was set.
@(private="file")
read :: proc {read_bool, read_string, read_color, read_enum, read_mod, read_slot, read_list}
@(private="file")
write :: proc {write_bool, write_string, write_color, write_enum, write_mod, write_slot, write_list}

setting :: proc(v: ^Visit, name: string, to: ^$T, notes: ..string) {
	if v.out != nil {
		print_start(v, name, notes[1:] if len(notes) > 0 else nil)
		write(v.out, to^)
		print_end(v, notes)
		return
	}
	e := entry(v, name)
	if e == nil do return
	new_value: T
	if want := read(e.value, &new_value); want != "" {
		problem(v, e.offset, "%s must be %s", full_name(v, name), want)
		return
	}
	to^ = new_value
}

// Text that may also be "".
or_empty :: proc(v: ^Visit, name: string, to: ^string, notes: ..string) {
	if v.out == nil {
		if e := delin.get(v.sections[len(v.sections) - 1].obj, name); e != nil {
			if s, ok := e.value.(string); ok && s == "" {
				entry(v, name) // known
				to^ = ""
				return
			}
		}
	}
	setting(v, name, to, ..notes)
}

number :: proc(v: ^Visit, name: string, to: ^$T, lo, hi: T, notes: ..string) where intrinsics.type_is_numeric(T) {
	if v.out != nil {
		print_start(v, name, nil)
		write_number(v.out, f64(to^))
		print_end(v, notes)
		return
	}
	e := entry(v, name)
	if e == nil do return
	n, ok := as_number(e.value)
	when intrinsics.type_is_integer(T) {
		if _, whole := e.value.(i128); !whole do ok = false
	}
	if !ok || n < f64(lo) || n > f64(hi) {
		problem(v, e.offset, "%s must be a %s from %v to %v", full_name(v, name), "whole number" if intrinsics.type_is_integer(T) else "number", lo, hi)
		return
	}
	to^ = T(n)
}

levels :: proc(v: ^Visit, name: string, warn, alert: ^f32, hi: f64) {
	if v.out != nil {
		print_start(v, name, nil)
		strings.write_byte(v.out, '[')
		write_number(v.out, f64(warn^))
		strings.write_string(v.out, ", ")
		write_number(v.out, f64(alert^))
		strings.write_byte(v.out, ']')
		print_end(v, nil)
		return
	}
	e := entry(v, name)
	if e == nil do return
	if list, ok := e.value.([]delin.Value); ok && len(list) == 2 {
		a, a_ok := as_number(list[0])
		b, b_ok := as_number(list[1])
		if a_ok && b_ok && 0 <= a && a <= b && b <= hi {
			warn^, alert^ = f32(a), f32(b)
			return
		}
	}
	problem(v, e.offset, "%s must be two numbers from 0 to %v, the smaller one first: [60, 80]", full_name(v, name), hi)
}

@(private="file")
full_name :: proc(v: ^Visit, name: string) -> string {
	return fmt.tprintf("%s%s", v.sections[len(v.sections) - 1].path, name)
}

@(private="file")
entry :: proc(v: ^Visit, name: string) -> ^delin.Entry {
	s := &v.sections[len(v.sections) - 1]
	append(&s.known, name)
	return delin.get(s.obj, name)
}

// The first note goes after the value, longer ones above it.
@(private="file")
print_start :: proc(v: ^Visit, name: string, above: []string) {
	for n in above {
		indent(v)
		fmt.sbprintfln(v.out, "# %s", n)
	}
	indent(v)
	fmt.sbprintf(v.out, "%s: ", name)
}

@(private="file")
print_end :: proc(v: ^Visit, notes: []string) {
	if len(notes) > 0 do fmt.sbprintf(v.out, "  # %s", notes[0])
	strings.write_byte(v.out, '\n')
}

@(private="file")
as_number :: proc(v: delin.Value) -> (f64, bool) {
	#partial switch x in v {
	case i128: return f64(x), true
	case f64:  return x, true
	}
	return 0, false
}

// Enough digits for an f32, and no more: 0.92, not 0.9200000166893005.
@(private="file")
write_number :: proc(b: ^strings.Builder, n: f64) {
	if n == f64(i64(n)) {
		fmt.sbprint(b, i64(n))
		return
	}
	buf: [32]u8
	s := strconv.write_float(buf[:], n, 'f', 4, 64)
	strings.write_string(b, strings.trim_right(strings.trim_prefix(s, "+"), "0"))
}

@(private="file")
read_bool :: proc(v: delin.Value, to: ^bool) -> (want: string) {
	b, ok := v.(bool)
	to^ = b
	return "" if ok else "true or false"
}
@(private="file")
write_bool :: proc(b: ^strings.Builder, x: bool) {fmt.sbprint(b, x)}

@(private="file")
read_string :: proc(v: delin.Value, to: ^string) -> (want: string) {
	s, ok := v.(string)
	if !ok || strings.trim_space(s) == "" do return "text in quotes"
	to^ = strings.clone(s)
	return ""
}
@(private="file")
write_string :: proc(b: ^strings.Builder, s: string) {delin.write_string(b, s)}

@(private="file")
read_color :: proc(v: delin.Value, to: ^mu.Color) -> (want: string) {
	WANT :: `a colour like "#7FB4CA"`
	s, ok := v.(string)
	if !ok || (len(s) != 7 && len(s) != 9) || s[0] != '#' do return WANT
	n: u32
	for c in s[1:] {
		switch c {
		case '0' ..= '9': n = n << 4 | u32(c - '0')
		case 'a' ..= 'f': n = n << 4 | u32(c - 'a' + 10)
		case 'A' ..= 'F': n = n << 4 | u32(c - 'A' + 10)
		case: return WANT
		}
	}
	to^ = hex(n) if len(s) == 7 else hex(n >> 8, u8(n))
	return ""
}
@(private="file")
write_color :: proc(b: ^strings.Builder, c: mu.Color) {
	fmt.sbprintf(b, "\"#%02X%02X%02X", c.r, c.g, c.b)
	if c.a != 255 do fmt.sbprintf(b, "%02X", c.a)
	strings.write_byte(b, '"')
}

@(private="file")
read_enum :: proc(v: delin.Value, to: ^$T) -> (want: string) where intrinsics.type_is_enum(T) {
	if s, ok := v.(string); ok {
		for e in T do if strings.equal_fold(reflect.enum_string(e), s) {
			to^ = e
			return ""
		}
	}
	return fmt.tprintf("one of: %s", enum_names(T))
}
@(private="file")
write_enum :: proc(b: ^strings.Builder, e: $T) where intrinsics.type_is_enum(T) {
	delin.write_string(b, reflect.enum_string(e))
}

enum_names :: proc($T: typeid, except := "") -> string {
	names := make([dynamic]string, context.temp_allocator)
	for e in T do if s := reflect.enum_string(e); s != except do append(&names, s)
	return strings.join(names[:], ", ", context.temp_allocator)
}

// A module by name; a custom module (config.odin) by its own.
@(private="file")
read_mod :: proc(v: delin.Value, to: ^Mod) -> (want: string) {
	if s, ok := v.(string); ok {
		for m in config.custom_modules do if m.name == s {
			to^ = {.Custom, m.name}
			return ""
		}
	}
	if read_enum(v, &to.kind) == "" && to.kind != .Custom do return ""
	return fmt.tprintf("a list of modules: %s", enum_names(Module, except = "Custom"))
}
@(private="file")
write_mod :: proc(b: ^strings.Builder, m: Mod) {
	if m.kind == .Custom do delin.write_string(b, m.custom)
	else do write_enum(b, m.kind)
}

@(private="file")
read_slot :: proc(v: delin.Value, to: ^Slot) -> (want: string) {
	list, group := v.([]delin.Value)
	if !group {
		one := make([]Mod, 1)
		to^ = one
		return read_mod(v, &one[0])
	}
	mods := make([]Mod, len(list))
	to^ = mods
	for x, i in list do if want = read_mod(x, &mods[i]); want != "" do return want
	return ""
}
@(private="file")
write_slot :: proc(b: ^strings.Builder, s: Slot) {
	if len(s) == 1 {
		write_mod(b, s[0])
		return
	}
	strings.write_byte(b, '[')
	for m, i in s {
		if i > 0 do strings.write_string(b, ", ")
		write_mod(b, m)
	}
	strings.write_byte(b, ']')
}

@(private="file")
read_list :: proc(v: delin.Value, to: ^[]$T) -> (want: string) {
	list, ok := v.([]delin.Value)
	out := make([]T, len(list))
	for x, i in list {
		if want = read(x, &out[i]); want != "" do break
	}
	if !ok {
		first: T
		want = read(nil, &first)
	}
	to^ = out
	if want == "" || strings.has_prefix(want, "a list") do return want
	return fmt.tprintf("a list, each %s", want)
}
@(private="file")
write_list :: proc(b: ^strings.Builder, list: []$T) {
	strings.write_byte(b, '[')
	for x, i in list {
		if i > 0 do strings.write_string(b, ", ")
		write(b, x)
	}
	strings.write_byte(b, ']')
}

// ---------------------------------------------------------------------------

// Reads `src` over c and t, with context.allocator for what they keep. If it
// is not DeLiN at all, ok is false and nothing was changed. Problems are
// temp-allocated.
config_parse :: proc(src: string, c: ^Config, t: ^Theme) -> (problems: []string, ok: bool) {
	v := Visit{src = src}
	v.problems.allocator = context.temp_allocator
	v.sections.allocator = context.temp_allocator

	root, err := delin.parse(src, context.temp_allocator)
	if e, bad := err.?; bad {
		append(&v.problems, fmt.tprintf("%s:%d:%d: %s", CONFIG_NAME, e.line, e.col, e.msg))
		if line := unquoted_color(src, e.line); line > 0 {
			append(&v.problems, fmt.tprintf("%s:%d: colours need quotes: \"#7FB4CA\" (# starts a comment)", CONFIG_NAME, line))
		}
		return v.problems[:], false
	}
	obj, is_obj := root.(^delin.Object)
	if !is_obj {
		append(&v.problems, fmt.tprintf("%s: expected settings like bar.height: 30", CONFIG_NAME))
		return v.problems[:], false
	}
	top := Section{obj = obj}
	top.known.allocator = context.temp_allocator
	append(&v.sections, top)
	settings_list(&v, c, t)
	unknown_names(&v, v.sections[0])
	if room := (c.height - 10) / 2; c.pill_margin > room {
		append(&v.problems, fmt.tprintf("%s: bar.pill_margin can be at most %d in a bar %d high", CONFIG_NAME, room, c.height))
		c.pill_margin = room
	}
	if _, _, place_ok := weather.cwa_setting(c.weather_cwa); c.weather_cwa != "" && !place_ok {
		append(&v.problems, fmt.tprintf("%s: weather.cwa must be a county and a town, like \"臺北市信義區\", or \"auto\"", CONFIG_NAME))
		c.weather_cwa = ""
	}
	return v.problems[:], true
}

// `primary: #7FB4CA` is a comment, and the parser only trips over what comes
// next. The last such line before the error, or 0.
@(private="file")
unquoted_color :: proc(src: string, error_line: int) -> (found: int) {
	text := src
	n := 0
	for l in strings.split_lines_iterator(&text) {
		n += 1
		if n > error_line do break
		colon := strings.index_byte(l, ':')
		if colon < 0 || strings.contains(l[:colon], "#") do continue
		if v := strings.trim_space(l[colon + 1:]); len(v) >= 7 && v[0] == '#' {
			if _, is_hex := strconv.parse_u64_of_base(v[1:7], 16); is_hex do found = n
		}
	}
	return
}

// The settings as a file; temp-allocated.
config_print :: proc(c: Config, t: Theme) -> string {
	c, t := c, t
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `# ogbar's settings: ~/.config/ogbar/config.dln. Saving it applies it.
# Anything left out keeps its default. "ogbar msg reload" lists mistakes.
# The format is DeLiN: https://delin-lang.github.io/delin/
`)
	v := Visit{out = &b}
	v.sections.allocator = context.temp_allocator
	append(&v.sections, Section{})
	settings_list(&v, &c, &t)
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Loading and reloading
// ---------------------------------------------------------------------------

@(private="file")
file: struct {
	default_config: Config,
	default_theme:  Theme,
	arena:          ^virtual.Arena, // what the current config allocated

	dir, parent:    string, // ~/.config/ogbar, ~/.config
	fd:             linux.Fd,
	dir_wd:         linux.Wd,
	parent_wd:      linux.Wd,
	gen:            int,
}

@(private="file")
config_dir_init :: proc() {
	if file.dir != "" do return
	base := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if base == "" || base[0] != '/' do base = strings.concatenate({os.get_env("HOME", context.temp_allocator), "/.config"}, context.temp_allocator)
	file.parent = strings.clone(base)
	file.dir = strings.concatenate({base, "/ogbar"})
}

cwa_key_file :: proc() -> string {
	return strings.concatenate({file.dir, "/" + CWA_KEY_NAME}, context.temp_allocator)
}

// Reads the file and makes it the current config. Before the shell runs, that
// is all; `apply`, if set, puts the change on screen while the previous config
// is still there.
config_load :: proc(apply: proc(old: Config) = nil) -> (problems: []string) {
	if file.dir == "" {
		config_dir_init()
		file.default_config, file.default_theme = config, theme
	}
	path := strings.concatenate({file.dir, "/" + CONFIG_NAME}, context.temp_allocator)
	text: string
	if os.exists(path) {
		st, serr := os.stat(path, context.temp_allocator)
		if serr != nil || st.type != .Regular || st.size > 1 << 20 {
			return report({fmt.tprintf("%s is not a file of at most 1 MB", path)})
		}
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return report({fmt.tprintf("can't read %s: %v", path, err)})
		text = string(data)
	}

	arena := new(virtual.Arena)
	if virtual.arena_init_growing(arena, 16 << 10) != nil {
		free(arena)
		return report({"out of memory"})
	}
	c, t := file.default_config, file.default_theme
	ok: bool
	{
		context.allocator = virtual.arena_allocator(arena)
		problems, ok = config_parse(text, &c, &t)
	}
	old, old_arena := config, file.arena
	if ok {
		config, theme, file.arena = c, t, arena
		if apply != nil do apply(old)
	} else {
		old_arena = arena // keep the current one
	}
	if old_arena != nil {
		virtual.arena_destroy(old_arena)
		free(old_arena)
	}
	if config.weather_cwa != "" && weather.cwa_key(cwa_key_file()) == "" {
		more := make([dynamic]string, context.temp_allocator)
		append(&more, ..problems)
		append(&more, fmt.tprintf("weather.cwa needs a key from https://opendata.cwa.gov.tw in %s", cwa_key_file()))
		problems = more[:]
	}
	return report(problems)
}

@(private="file")
report :: proc(problems: []string) -> []string {
	for p in problems do fmt.eprintfln("ogbar: %s", p)
	// the caller's slice may be a literal on its stack
	out := make([]string, len(problems), context.temp_allocator)
	copy(out, problems)
	return out
}

config_reload :: proc() -> (problems: []string) {
	return config_load(proc(old: Config) {
		apply_look()
		start_services()
		if app.menu != nil do shell.window_close(app.menu, animated = false)
		if !app.hidden && (config.position != old.position || config.height != old.height) {
			set_visible(false)
			set_visible(true)
		}
		shell.redraw_all()
	})
}

// Watches the folder, not the file: editors replace files when they save.
// While there is no folder, its parent.
config_watch :: proc() {
	fd, err := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if err != nil do return
	file.fd, file.dir_wd, file.parent_wd = fd, -1, -1
	watch_dir()
	shell.watch_fd(fd, on_events)
}

@(private="file")
watch_dir :: proc() {
	add :: proc(path: string, mask: linux.Inotify_Event_Mask) -> linux.Wd {
		wd, err := linux.inotify_add_watch(file.fd, strings.clone_to_cstring(path, context.temp_allocator), mask + {.ONLYDIR})
		return wd if err == nil else -1
	}
	// the parent first: the folder may appear in between
	if file.parent_wd < 0 do file.parent_wd = add(file.parent, {.CREATE, .MOVED_TO})
	file.dir_wd = add(file.dir, {.CLOSE_WRITE, .MOVED_TO, .MOVED_FROM, .DELETE, .DELETE_SELF, .MOVE_SELF})
	if file.dir_wd >= 0 && file.parent_wd >= 0 {
		linux.inotify_rm_watch(file.fd, file.parent_wd)
		file.parent_wd = -1
	}
}

@(private="file")
on_events :: proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {
	buf: [4096]u8 = ---
	changed, moved: bool
	for {
		n, err := linux.read(file.fd, buf[:])
		if err != nil || n <= 0 do break
		for off := 0; off + size_of(linux.Inotify_Event) <= n; {
			ev := (cast(^linux.Inotify_Event)&buf[off])^
			name := strings.trim_right_null(string(buf[off + size_of(linux.Inotify_Event):][:ev.len]))
			off += size_of(linux.Inotify_Event) + int(ev.len)
			switch {
			case .Q_OVERFLOW in ev.mask: changed = true
			case ev.wd == file.dir_wd:
				if .DELETE_SELF in ev.mask || .MOVE_SELF in ev.mask do moved = true
				else if name == CONFIG_NAME || name == CWA_KEY_NAME do changed = true
			case ev.wd == file.parent_wd:
				if name == "ogbar" do moved = true
			}
		}
	}
	if moved {
		if file.dir_wd >= 0 do linux.inotify_rm_watch(file.fd, file.dir_wd)
		watch_dir()
	}
	if !changed && !moved do return
	// one save can be several events: wait for the last
	file.gen += 1
	shell.later(100 * time.Millisecond, proc(user: rawptr) {
		if int(uintptr(user)) == file.gen do config_reload()
	}, rawptr(uintptr(file.gen)))
}
