// bluetooth — adapter power and devices, from BlueZ over D-Bus.
//
//   bluetooth.start()
//   bluetooth.state.powered, bluetooth.state.devices
//   bluetooth.set_powered(true); bluetooth.connect(dev.path)
package bluetooth

import "core:strings"
import "core:time"

import shell ".."
import "../dbus"

Device :: struct {
	path:      string,
	name:      string,
	icon:      string, // "audio-headset", "input-mouse", ...
	paired:    bool,
	connected: bool,
	battery:   int,    // percent, -1 = unknown
}

State :: struct {
	available: bool, // an adapter exists
	adapter:   string,
	powered:   bool,
	devices:   [dynamic]Device, // connected first, then paired
}

state: State

@(private) svc: struct {
	changed: proc(),
	pending: bool,
}

BLUEZ :: "org.bluez"

start :: proc(changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	bus := dbus.system()
	if bus == nil do return
	dbus.subscribe(bus, "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.ObjectManager'", on_signal)
	dbus.subscribe(bus, "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path_namespace='/org/bluez'", on_signal)
	refresh()
}

connected_count :: proc() -> int {
	n := 0
	for d in state.devices do if d.connected do n += 1
	return n
}

set_powered :: proc(on: bool) {
	if state.adapter == "" do return
	state.powered = on
	dbus.set_property(dbus.system(), BLUEZ, state.adapter, "org.bluez.Adapter1", "Powered", {"b", on})
}

connect :: proc(path: string) {
	dbus.call(dbus.system(), dbus.method_call(dbus.system(), BLUEZ, path, "org.bluez.Device1", "Connect"), proc(r: dbus.Reply) {}, timeout_usec = 30 * 1_000_000)
}

disconnect :: proc(path: string) {
	dbus.call(dbus.system(), dbus.method_call(dbus.system(), BLUEZ, path, "org.bluez.Device1", "Disconnect"), proc(r: dbus.Reply) {})
}

// ---------------------------------------------------------------------------

@(private)
on_signal :: proc(s: dbus.Signal) {
	if svc.pending do return
	svc.pending = true
	shell.later(100 * time.Millisecond, proc(_: rawptr) {
		svc.pending = false
		refresh()
	})
}

@(private)
refresh :: proc() {
	m := dbus.method_call(dbus.system(), BLUEZ, "/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")
	dbus.call(dbus.system(), m, proc(r: dbus.Reply) {
		clear_state()
		if r.error != "" || len(r.args) == 0 {
			svc.changed()
			return
		}
		// a{o a{s a{sv}}}
		for obj in dbus.dict(r.args[0]) {
			path := dbus.str(obj.key)
			ifaces := dbus.dict(obj.val)
			if a := dbus.dict(dbus.get(ifaces, "org.bluez.Adapter1")); a != nil && state.adapter == "" {
				state.available = true
				state.adapter = strings.clone(path)
				state.powered = dbus.boolean(dbus.get(a, "Powered"))
			}
			if d := dbus.dict(dbus.get(ifaces, "org.bluez.Device1")); d != nil {
				paired := dbus.boolean(dbus.get(d, "Paired"))
				connected := dbus.boolean(dbus.get(d, "Connected"))
				if !paired && !connected do continue
				name := dbus.str(dbus.get(d, "Alias"))
				if name == "" do name = dbus.str(dbus.get(d, "Name"))
				dev := Device {
					path = strings.clone(path), name = strings.clone(name),
					icon = strings.clone(dbus.str(dbus.get(d, "Icon"))),
					paired = paired, connected = connected, battery = -1,
				}
				if b := dbus.dict(dbus.get(ifaces, "org.bluez.Battery1")); b != nil {
					dev.battery = int(dbus.int_(dbus.get(b, "Percentage")))
				}
				append(&state.devices, dev)
			}
		}
		// connected first, then by name
		for i in 1 ..< len(state.devices) {
			for j := i; j > 0; j -= 1 {
				a, b := state.devices[j - 1], state.devices[j]
				if (b.connected && !a.connected) || (b.connected == a.connected && b.name < a.name) {
					state.devices[j - 1], state.devices[j] = b, a
				} else {
					break
				}
			}
		}
		svc.changed()
	})
}

@(private)
clear_state :: proc() {
	for d in state.devices {
		delete(d.path)
		delete(d.name)
		delete(d.icon)
	}
	clear(&state.devices)
	delete(state.adapter)
	state.adapter = ""
	state.available, state.powered = false, false
}
