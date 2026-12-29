package ogbar

// Updates (check_cmd / update_cmd), custom modules (listen_cmd JSON) and
// strftime-style clock formats.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:text/regex"
import "core:time"
import "core:time/datetime"

import "../../shell"

// ---------------------------------------------------------------------------
// Updates
// ---------------------------------------------------------------------------

Update :: struct {name, from, to: string}

upd: struct {
	list:     [dynamic]Update,
	checking: bool,
}

updates_start :: proc() {
	if config.updates_check_cmd == "" do return
	updates_check()
	shell.timer_start(time.Duration(max(config.updates_interval, 60)) * time.Second, proc(t: ^shell.Timer) {updates_check()})
}

updates_check :: proc() {
	if upd.checking || config.updates_check_cmd == "" do return
	upd.checking = true
	shell.run_capture({"/bin/sh", "-c", config.updates_check_cmd}, proc(out: string, code: int, user: rawptr) {
		upd.checking = false
		for u in upd.list {delete(u.name); delete(u.from); delete(u.to)}
		clear(&upd.list)
		text := out
		for l in strings.split_lines_iterator(&text) {
			// "name old -> new", or just "name new"
			f := strings.fields(l, context.temp_allocator)
			switch {
			case len(f) >= 4 && f[2] == "->":
				append(&upd.list, Update{strings.clone(f[0]), strings.clone(f[1]), strings.clone(f[3])})
			case len(f) >= 2:
				append(&upd.list, Update{strings.clone(f[0]), "", strings.clone(f[len(f) - 1])})
			case len(f) == 1:
				append(&upd.list, Update{strings.clone(f[0]), "", ""})
			}
		}
		shell.redraw_all()
	})
	shell.redraw_all()
}

// Runs update_cmd (usually a terminal with the package manager), then
// checks again when it exits.
updates_run :: proc() {
	if config.updates_cmd == "" do return
	shell.process_run({"/bin/sh", "-c", config.updates_cmd}, on_exit = proc(p: ^shell.Process, code: int) {updates_check()})
}

// ---------------------------------------------------------------------------
// Custom modules
// ---------------------------------------------------------------------------

Custom_State :: struct {
	def:     ^Custom_Module,
	text:    string,
	alt:     string,
	tooltip: string,
	alert:   bool,
	icons:   [dynamic]struct {re: regex.Regular_Expression, icon: string},
	alert_re: Maybe(regex.Regular_Expression),
}

customs: [dynamic]^Custom_State

customs_start :: proc() {
	for &def in config.custom_modules {
		cm := new(Custom_State)
		cm.def = &def
		for ic in def.icons {
			if re, err := regex.create(ic.pattern); err == nil do append(&cm.icons, struct {re: regex.Regular_Expression, icon: string}{re, ic.icon})
		}
		if def.alert != "" {
			if re, err := regex.create(def.alert); err == nil do cm.alert_re = re
		}
		append(&customs, cm)
		if def.listen_cmd != "" do custom_listen(cm)
	}
}

custom_find :: proc(name: string) -> ^Custom_State {
	for cm in customs do if cm.def.name == name do return cm
	return nil
}

custom_icon :: proc(cm: ^Custom_State) -> string {
	for ic in cm.icons {
		if _, ok := regex.match(ic.re, cm.alt, context.temp_allocator); ok do return ic.icon
	}
	return cm.def.icon
}

custom_listen :: proc(cm: ^Custom_State) {
	shell.process_run({"/bin/sh", "-c", cm.def.listen_cmd},
		on_line = proc(p: ^shell.Process, l: string) {
			cm := cast(^Custom_State)p.user
			set :: proc(dst: ^string, s: string) {delete(dst^); dst^ = strings.clone(s)}
			v, err := json.parse_string(l, .JSON, true, context.temp_allocator)
			if o, ok := v.(json.Object); err == nil && ok {
				s :: proc(v: json.Value) -> string {
					#partial switch x in v {
					case json.String:  return x
					case json.Integer: return fmt.tprint(x)
					case json.Float:   return fmt.tprint(x)
					}
					return ""
				}
				set(&cm.text, s(o["text"]))
				set(&cm.alt, s(o["alt"]))
				set(&cm.tooltip, s(o["tooltip"]))
			} else {
				// plain text lines work too
				set(&cm.text, strings.trim_space(l))
				set(&cm.alt, "")
			}
			cm.alert = false
			if re, ok := cm.alert_re.?; ok {
				_, cm.alert = regex.match(re, cm.alt, context.temp_allocator)
			}
			shell.redraw_all()
		},
		on_exit = proc(p: ^shell.Process, code: int) {
			// restart it, like a service
			cm := cast(^Custom_State)p.user
			shell.later(5 * time.Second, proc(user: rawptr) {custom_listen(cast(^Custom_State)user)}, cm)
		},
		user = cm)
}

// ---------------------------------------------------------------------------
// strftime subset: %a %A %b %B %d %e %H %I %M %S %p %Y %y %m %j %R %T %F %D %Z %%
// ---------------------------------------------------------------------------

strftime :: proc(f: string, dt: datetime.DateTime) -> string {
	b := strings.builder_make(context.temp_allocator)
	y, m, d := int(dt.year), int(dt.month), int(dt.day)
	wd := day_of_week(y, m, d)
	for i := 0; i < len(f); i += 1 {
		if f[i] != '%' || i + 1 == len(f) {
			strings.write_byte(&b, f[i])
			continue
		}
		i += 1
		switch f[i] {
		case 'a': strings.write_string(&b, WEEKDAYS[wd])
		case 'A': strings.write_string(&b, WEEKDAYS_LONG[wd])
		case 'b', 'h': strings.write_string(&b, MONTHS[m - 1][:3])
		case 'B': strings.write_string(&b, MONTHS[m - 1])
		case 'd': fmt.sbprintf(&b, "%02d", d)
		case 'e': fmt.sbprintf(&b, "%2d", d)
		case 'H': fmt.sbprintf(&b, "%02d", dt.hour)
		case 'I': fmt.sbprintf(&b, "%02d", (int(dt.hour) + 11) % 12 + 1)
		case 'M': fmt.sbprintf(&b, "%02d", dt.minute)
		case 'S': fmt.sbprintf(&b, "%02d", dt.second)
		case 'p': strings.write_string(&b, "AM" if dt.hour < 12 else "PM")
		case 'Y': fmt.sbprintf(&b, "%d", y)
		case 'y': fmt.sbprintf(&b, "%02d", y % 100)
		case 'm': fmt.sbprintf(&b, "%02d", m)
		case 'j':
			doy := d
			for mm in 1 ..< m do doy += days_in_month(y, mm)
			fmt.sbprintf(&b, "%03d", doy)
		case 'R': fmt.sbprintf(&b, "%02d:%02d", dt.hour, dt.minute)
		case 'T': fmt.sbprintf(&b, "%02d:%02d:%02d", dt.hour, dt.minute, dt.second)
		case 'F': fmt.sbprintf(&b, "%d-%02d-%02d", y, m, d)
		case 'D': fmt.sbprintf(&b, "%02d/%02d/%02d", m, d, y % 100)
		case 'Z': strings.write_string(&b, app.zone_names[app.zone_idx] if app.zone_idx < len(app.zone_names) else "")
		case '%': strings.write_byte(&b, '%')
		case:
			strings.write_byte(&b, '%')
			strings.write_byte(&b, f[i])
		}
	}
	return strings.to_string(b)
}
