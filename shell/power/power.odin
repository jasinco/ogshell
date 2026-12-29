// power — battery and peripheral batteries (UPower), screen brightness
// (sysfs + logind), keyboard backlight (UPower), power profiles
// (power-profiles-daemon). Everything over D-Bus except reading brightness.
//
//   power.start()
//   power.state.battery.percent, power.state.brightness
//   power.set_brightness(0.5)
package power

import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import shell ".."
import "../dbus"

Battery_State :: enum {Unknown, Charging, Discharging, Empty, Full, Pending_Charge, Pending_Discharge}

Battery :: struct {
	present:      bool,
	percent:      f32,
	state:        Battery_State,
	time_left:    i64, // seconds to empty (discharging) or full (charging); 0 = unknown
	health:       f32, // capacity vs design, percent; 0 = unknown
	cycles:       int, // -1 = unknown
	rate:         f32, // watts
}

Peripheral_Kind :: enum {Other, Mouse, Keyboard, Headphones, Gamepad, Phone, Pen, Touchpad}

Peripheral :: struct {
	name:    string,
	kind:    Peripheral_Kind,
	percent: f32,
}

State :: struct {
	battery:         Battery,
	peripherals:     [dynamic]Peripheral,

	has_backlight:   bool,
	brightness:      f32, // 0..1
	kbd_available:   bool,
	kbd_brightness:  f32, // 0..1
	kbd_max:         i32,

	profiles:        [dynamic]string, // "power-saver", "balanced", "performance"
	active_profile:  string,          // "" = no power-profiles-daemon
}

state: State

UPOWER :: "org.freedesktop.UPower"

@(private) svc: struct {
	changed:    proc(),
	brightness: proc(), // brightness changed (for an OSD)
	pending:    bool,
	gen:        int, // UPower refresh; replies to an older one are ignored
	backlight:  string, // /sys/class/backlight/<name>
	bl_name:    string,
	bl_max:     f32,
	pp_iface:   string,
	pp_path:    string,
	pp_dest:    string,
}

// brightness_changed: called when the screen brightness changes by any means.
start :: proc(changed: proc() = nil, brightness_changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	svc.brightness = brightness_changed
	bus := dbus.system()
	if bus != nil {
		dbus.subscribe(bus, "type='signal',sender='org.freedesktop.UPower',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path_namespace='/org/freedesktop/UPower'", on_upower)
		dbus.subscribe(bus, "type='signal',sender='org.freedesktop.UPower',interface='org.freedesktop.UPower'", on_upower)
		dbus.subscribe(bus, "type='signal',sender='org.freedesktop.UPower',interface='org.freedesktop.UPower.KbdBacklight'", proc(s: dbus.Signal) {
			if s.member == "BrightnessChanged" || s.member == "BrightnessChangedWithSource" {
				if len(s.args) > 0 && state.kbd_max > 0 do state.kbd_brightness = f32(dbus.int_(s.args[0])) / f32(state.kbd_max)
				svc.changed()
			}
		})
		refresh_upower()
		init_kbd()
		init_profiles()
	}
	init_backlight()
}

// ---------------------------------------------------------------------------
// Screen brightness
// ---------------------------------------------------------------------------

set_brightness :: proc(v: f32) {
	if !state.has_backlight do return
	v := clamp(v, 0.01, 1)
	state.brightness = v
	m := dbus.method_call(dbus.system(), "org.freedesktop.login1", "/org/freedesktop/login1/session/auto", "org.freedesktop.login1.Session", "SetBrightness")
	dbus.add(m, "backlight", svc.bl_name, u32(v * svc.bl_max + 0.5))
	dbus.call(dbus.system(), m)
}

change_brightness :: proc(delta: f32) {set_brightness(state.brightness + delta)}

@(private)
init_backlight :: proc() {
	dir, err := os.read_all_directory_by_path("/sys/class/backlight", context.temp_allocator)
	if err != nil || len(dir) == 0 do return
	svc.bl_name = strings.clone(dir[0].name)
	svc.backlight = strings.concatenate({"/sys/class/backlight/", svc.bl_name})
	m, _ := strconv.parse_f32(shell.read_file(strings.concatenate({svc.backlight, "/max_brightness"}, context.temp_allocator)))
	if m <= 0 do return
	svc.bl_max = m
	state.has_backlight = true
	read_backlight(false)
	// sysfs brightness has no change notification; a cheap read 4x a second
	shell.timer_start(250 * time.Millisecond, proc(t: ^shell.Timer) {read_backlight(true)})
}

@(private)
read_backlight :: proc(notify: bool) {
	v, ok := strconv.parse_f32(shell.read_file(strings.concatenate({svc.backlight, "/brightness"}, context.temp_allocator)))
	if !ok do return
	b := v / svc.bl_max
	if abs(b - state.brightness) < 0.001 do return
	state.brightness = b
	if notify {
		svc.changed()
		if svc.brightness != nil do svc.brightness()
	}
}

// ---------------------------------------------------------------------------
// Keyboard backlight
// ---------------------------------------------------------------------------

set_kbd_brightness :: proc(v: f32) {
	if !state.kbd_available do return
	v := clamp(v, 0, 1)
	state.kbd_brightness = v
	m := dbus.method_call(dbus.system(), UPOWER, "/org/freedesktop/UPower/KbdBacklight", "org.freedesktop.UPower.KbdBacklight", "SetBrightness")
	dbus.add(m, i32(v * f32(state.kbd_max) + 0.5))
	dbus.call(dbus.system(), m)
}

@(private)
init_kbd :: proc() {
	m := dbus.method_call(dbus.system(), UPOWER, "/org/freedesktop/UPower/KbdBacklight", "org.freedesktop.UPower.KbdBacklight", "GetMaxBrightness")
	dbus.call(dbus.system(), m, proc(r: dbus.Reply) {
		if r.error != "" || len(r.args) == 0 do return
		state.kbd_max = i32(dbus.int_(r.args[0]))
		if state.kbd_max <= 0 do return
		m := dbus.method_call(dbus.system(), UPOWER, "/org/freedesktop/UPower/KbdBacklight", "org.freedesktop.UPower.KbdBacklight", "GetBrightness")
		dbus.call(dbus.system(), m, proc(r: dbus.Reply) {
			if r.error != "" || len(r.args) == 0 do return
			state.kbd_available = true
			state.kbd_brightness = f32(dbus.int_(r.args[0])) / f32(state.kbd_max)
			svc.changed()
		})
	})
}

// ---------------------------------------------------------------------------
// Power profiles
// ---------------------------------------------------------------------------

set_profile :: proc(name: string) {
	if svc.pp_dest == "" do return
	delete(state.active_profile)
	state.active_profile = strings.clone(name)
	dbus.set_property(dbus.system(), svc.pp_dest, svc.pp_path, svc.pp_iface, "ActiveProfile", {"s", name})
	svc.changed()
}

// Cycles power-saver -> balanced -> performance.
next_profile :: proc() {
	if len(state.profiles) == 0 do return
	i := 0
	for p, j in state.profiles do if p == state.active_profile do i = j
	set_profile(state.profiles[(i + 1) % len(state.profiles)])
}

@(private)
init_profiles :: proc() {
	// the new name first, then the original one
	dbus.name_has_owner(dbus.system(), "org.freedesktop.UPower.PowerProfiles", proc(r: dbus.Reply) {
		if len(r.args) > 0 && dbus.boolean(r.args[0]) {
			use_profiles("org.freedesktop.UPower.PowerProfiles", "/org/freedesktop/UPower/PowerProfiles", "org.freedesktop.UPower.PowerProfiles")
			return
		}
		dbus.name_has_owner(dbus.system(), "net.hadess.PowerProfiles", proc(r: dbus.Reply) {
			if len(r.args) > 0 && dbus.boolean(r.args[0]) {
				use_profiles("net.hadess.PowerProfiles", "/net/hadess/PowerProfiles", "net.hadess.PowerProfiles")
			}
		})
	})
}

@(private)
use_profiles :: proc(dest, path, iface: string) {
	svc.pp_dest, svc.pp_path, svc.pp_iface = dest, path, iface
	dbus.watch_properties(dbus.system(), "", path, proc(s: dbus.Signal) {read_profiles()})
	read_profiles()
}

@(private)
read_profiles :: proc() {
	dbus.get_all(dbus.system(), svc.pp_dest, svc.pp_path, svc.pp_iface, proc(r: dbus.Reply) {
		if r.error != "" || len(r.args) == 0 do return
		d := dbus.dict(r.args[0])
		delete(state.active_profile)
		state.active_profile = strings.clone(dbus.str(dbus.get(d, "ActiveProfile")))
		for p in state.profiles do delete(p)
		clear(&state.profiles)
		for p in dbus.list(dbus.get(d, "Profiles")) {
			append(&state.profiles, strings.clone(dbus.str(dbus.get(dbus.dict(p), "Profile"))))
		}
		svc.changed()
	})
}

// ---------------------------------------------------------------------------
// UPower batteries
// ---------------------------------------------------------------------------

@(private)
on_upower :: proc(s: dbus.Signal) {
	if svc.pending do return
	svc.pending = true
	shell.later(100 * time.Millisecond, proc(_: rawptr) {
		svc.pending = false
		refresh_upower()
	})
}

@(private)
refresh_upower :: proc() {
	svc.gen += 1
	dbus.get_all(dbus.system(), UPOWER, "/org/freedesktop/UPower/devices/DisplayDevice", "org.freedesktop.UPower.Device", proc(r: dbus.Reply) {
		if r.error != "" || len(r.args) == 0 do return
		d := dbus.dict(r.args[0])
		b := &state.battery
		b.present = dbus.boolean(dbus.get(d, "IsPresent"))
		b.percent = f32(dbus.float(dbus.get(d, "Percentage")))
		st := dbus.int_(dbus.get(d, "State"))
		b.state = Battery_State(st) if st >= 0 && st <= 6 else .Unknown
		b.rate = f32(dbus.float(dbus.get(d, "EnergyRate")))
		b.time_left = dbus.int_(dbus.get(d, "TimeToFull" if b.state == .Charging else "TimeToEmpty"))
		svc.changed()
	})
	m := dbus.method_call(dbus.system(), UPOWER, "/org/freedesktop/UPower", UPOWER, "EnumerateDevices")
	dbus.call(dbus.system(), m, proc(r: dbus.Reply) {
		if int(uintptr(r.user)) != svc.gen || r.error != "" || len(r.args) == 0 do return
		for p in state.peripherals do delete(p.name)
		clear(&state.peripherals)
		for v in dbus.list(r.args[0]) {
			dbus.get_all(dbus.system(), UPOWER, dbus.str(v), "org.freedesktop.UPower.Device", proc(r: dbus.Reply) {
				if int(uintptr(r.user)) != svc.gen || r.error != "" || len(r.args) == 0 do return
				d := dbus.dict(r.args[0])
				kind := dbus.int_(dbus.get(d, "Type"))
				if dbus.boolean(dbus.get(d, "PowerSupply")) {
					if kind == 2 { // the laptop battery: health and cycles
						energy_full := dbus.float(dbus.get(d, "EnergyFull"))
						design := dbus.float(dbus.get(d, "EnergyFullDesign"))
						state.battery.health = f32(energy_full / design * 100) if design > 0 else f32(dbus.float(dbus.get(d, "Capacity")))
						c := dbus.get(d, "ChargeCycles")
						state.battery.cycles = int(dbus.int_(c)) if c != nil else -1
						svc.changed()
					}
					return
				}
				pk: Peripheral_Kind
				switch kind {
				case 5:          pk = .Mouse
				case 6:          pk = .Keyboard
				case 8:          pk = .Phone
				case 12:         pk = .Gamepad
				case 13:         pk = .Pen
				case 14:         pk = .Touchpad
				case 17, 19, 18: pk = .Headphones
				case 1, 0:       return // line power / unknown
				}
				name := dbus.str(dbus.get(d, "Model"))
				if name == "" do name = dbus.str(dbus.get(d, "NativePath"))
				append(&state.peripherals, Peripheral{name = strings.clone(name), kind = pk, percent = f32(dbus.float(dbus.get(d, "Percentage")))})
				svc.changed()
			}, r.user)
		}
	}, rawptr(uintptr(svc.gen)))
}
