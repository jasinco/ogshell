// network — Wi-Fi, wired, VPN and airplane mode, from NetworkManager over
// D-Bus and the kernel's /dev/rfkill. Nothing is polled and no processes
// are started: NetworkManager's signals and rfkill events drive updates.
//
//   network.start()
//   network.state.wifi_ssid, network.state.wifi_signal
//   network.connect("MyWifi", password = "...")
package network

import "core:strings"
import "core:sys/linux"
import "core:time"

import shell ".."
import "../dbus"

Access_Point :: struct {
	ssid:     string,
	signal:   int, // 0..100
	secure:   bool,
	security: string, // "WPA2", "WPA3", "WPA2 802.1X", "WEP", ""
	in_use:   bool,
	known:    bool, // a saved connection exists
}

Vpn :: struct {
	name:   string,
	kind:   string, // "vpn", "wireguard"
	active: bool,
}

State :: struct {
	available:    bool, // NetworkManager is running
	wifi_enabled: bool,
	wifi_device:  string,
	wifi_ssid:    string, // "" = not connected
	wifi_signal:  int,
	wired:        bool,   // an ethernet connection is up
	connecting:   bool,
	airplane:     bool,   // every radio soft-blocked
	aps:          [dynamic]Access_Point, // strongest first, one per SSID
	vpns:         [dynamic]Vpn,
	scanning:     bool,
}

state: State

NM      :: "org.freedesktop.NetworkManager"
NM_PATH :: "/org/freedesktop/NetworkManager"

// --- NetworkManager objects, as last read ---

@(private) Dev :: struct {path, iface: string, type, state: u32}
@(private) Ap :: struct {path, ssid, security: string, strength: int, secure: bool}
@(private) Conn :: struct {path, id, type, ssid: string}
@(private) Active :: struct {path, conn: string, state: u32}

@(private) Objects :: struct {
	wifi_enabled: bool,
	devices:      [dynamic]Dev,
	aps:          [dynamic]Ap,
	active_ap:    string,
	actives:      [dynamic]Active,
	conns:        [dynamic]Conn,
}

@(private) svc: struct {
	changed:     proc(),
	cur:         Objects,
	stage:       Objects, // being filled by a refresh
	gen:         int,
	pending:     int,     // outstanding calls of this refresh
	with_conns:  bool,    // this refresh re-reads saved connections
	queued:      bool,
	conns_dirty: bool,
	redraw_soon: bool,

	// a connect() in progress
	activating:  string, // active-connection path
	added:       string, // connection created for it (deleted if it fails)
	on_done:     proc(ok: bool, msg: string),
	seen_active: bool,
	attempt:     int, // tells a superseded connect()'s reply apart
	reply_gen:   int, // refresh generation when the activation was accepted

	rfkill:      linux.Fd,
	radios:      map[u32]bool, // rfkill index -> soft-blocked
}

start :: proc(changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	rfkill_start()
	bus := dbus.system()
	if bus == nil do return
	dbus.subscribe(bus, "type='signal',sender='org.freedesktop.NetworkManager'", on_signal)
	dbus.subscribe(bus, "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.freedesktop.NetworkManager'", proc(s: dbus.Signal) {
		svc.conns_dirty = true
		queue_refresh(0)
	})
	svc.conns_dirty = true
	refresh()
}

vpn_active :: proc() -> bool {
	for v in state.vpns do if v.active do return true
	return false
}

set_wifi :: proc(on: bool) {
	state.wifi_enabled = on
	dbus.set_property(dbus.system(), NM, NM_PATH, NM, "WirelessEnabled", {"b", on})
}

scan :: proc() {
	dev := wifi_device()
	if dev == nil do return
	state.scanning = true
	m := dbus.method_call(dbus.system(), NM, dev.path, "org.freedesktop.NetworkManager.Device.Wireless", "RequestScan")
	dbus.open(m, 'a', "{sv}")
	dbus.close(m)
	dbus.call(dbus.system(), m, proc(r: dbus.Reply) {})
	// results arrive as AccessPointAdded / LastScan changes; stop the spinner anyway
	shell.later(4 * time.Second, proc(_: rawptr) {
		state.scanning = false
		svc.changed()
	})
}

// Connects to a Wi-Fi network: a saved connection if there is one, else a
// new one (with password for secured networks). on_done reports the outcome
// once NetworkManager has finished (or failed) activating it.
connect :: proc(ssid: string, password := "", on_done: proc(ok: bool, msg: string) = nil) {
	dev := wifi_device()
	if dev == nil {
		if on_done != nil do on_done(false, "No Wi-Fi device")
		return
	}
	svc.on_done = nil // a previous attempt is superseded: drop it silently
	finish_connect(false, "")
	svc.attempt += 1
	attempt := rawptr(uintptr(svc.attempt))
	svc.on_done = on_done
	state.connecting = true
	bus := dbus.system()

	for c in svc.cur.conns do if c.ssid == ssid && password == "" {
		m := dbus.method_call(bus, NM, NM_PATH, NM, "ActivateConnection")
		dbus.add(m, dbus.Object_Path(c.path), dbus.Object_Path(dev.path), dbus.Object_Path("/"))
		dbus.call(bus, m, on_activate_reply, attempt)
		return
	}
	// new connection: NetworkManager fills SSID and key management from the AP
	ap := "/"
	for a in svc.cur.aps do if a.ssid == ssid {ap = a.path; break}
	m := dbus.method_call(bus, NM, NM_PATH, NM, "AddAndActivateConnection")
	dbus.open(m, 'a', "{sa{sv}}")
	if password != "" {
		dbus.open(m, 'e', "sa{sv}")
		dbus.add(m, "802-11-wireless-security")
		dbus.open(m, 'a', "{sv}")
		dbus.open(m, 'e', "sv")
		dbus.add(m, "psk", dbus.Variant{"s", password})
		dbus.close(m)
		dbus.close(m)
		dbus.close(m)
	}
	dbus.close(m)
	dbus.add(m, dbus.Object_Path(dev.path), dbus.Object_Path(ap))
	dbus.call(bus, m, on_activate_reply, attempt)
}

disconnect :: proc() {
	dev := wifi_device()
	if dev == nil do return
	dbus.call(dbus.system(), dbus.method_call(dbus.system(), NM, dev.path, "org.freedesktop.NetworkManager.Device", "Disconnect"), proc(r: dbus.Reply) {})
}

set_vpn :: proc(name: string, up: bool) {
	bus := dbus.system()
	for c in svc.cur.conns do if c.id == name {
		if up {
			m := dbus.method_call(bus, NM, NM_PATH, NM, "ActivateConnection")
			dbus.add(m, dbus.Object_Path(c.path), dbus.Object_Path("/"), dbus.Object_Path("/"))
			dbus.call(bus, m, proc(r: dbus.Reply) {})
		} else {
			for a in svc.cur.actives do if a.conn == c.path {
				m := dbus.method_call(bus, NM, NM_PATH, NM, "DeactivateConnection")
				dbus.add(m, dbus.Object_Path(a.path))
				dbus.call(bus, m, proc(r: dbus.Reply) {})
			}
		}
		return
	}
}

set_airplane :: proc(on: bool) {
	if svc.rfkill <= 0 do return
	// struct rfkill_event { u32 idx; u8 type, op, soft, hard; }: type 0 = all, op 3 = change all
	ev := [8]u8{0, 0, 0, 0, 0, 3, 1 if on else 0, 0}
	linux.write(svc.rfkill, ev[:])
}

is_known :: proc(ssid: string) -> bool {
	for c in svc.cur.conns do if c.ssid == ssid do return true
	return false
}

// ---------------------------------------------------------------------------
// Signals
// ---------------------------------------------------------------------------

@(private)
on_signal :: proc(s: dbus.Signal) {
	// Signal strength changes are by far the most frequent signal: apply
	// them in place instead of re-reading everything.
	if strings.has_prefix(s.path, "/org/freedesktop/NetworkManager/AccessPoint/") && s.member == "PropertiesChanged" && len(s.args) >= 1 {
		// org.freedesktop.DBus.Properties: (iface, changed, invalidated);
		// older NetworkManager also sends its own (changed)
		props := dbus.dict(s.args[1] if len(s.args) >= 2 else s.args[0])
		only_strength := true
		for p in props do if dbus.str(p.key) != "Strength" && dbus.str(p.key) != "LastSeen" do only_strength = false
		if v := dbus.get(props, "Strength"); v != nil && only_strength {
			for &a in svc.cur.aps do if a.path == s.path do a.strength = int(dbus.int_(v))
			publish(false)
			return
		}
	}
	if strings.has_prefix(s.path, "/org/freedesktop/NetworkManager/Settings") do svc.conns_dirty = true
	queue_refresh(150 * time.Millisecond)
}

@(private)
queue_refresh :: proc(delay: time.Duration) {
	if svc.queued do return
	svc.queued = true
	shell.later(delay, proc(_: rawptr) {
		svc.queued = false
		refresh()
	})
}

// ---------------------------------------------------------------------------
// Reading NetworkManager's objects
// ---------------------------------------------------------------------------

// Each async call carries its refresh generation and the object path.
@(private) Tag :: struct {gen: int, path: string}

@(private)
tag :: proc(path: string) -> rawptr {
	svc.pending += 1
	return new_clone(Tag{svc.gen, strings.clone(path)})
}

// Takes a call's tag back; false if a newer refresh superseded it.
@(private)
untag :: proc(user: rawptr) -> (path: string, current: bool) {
	t := cast(^Tag)user
	path = strings.clone(t.path, context.temp_allocator)
	current = t.gen == svc.gen
	delete(t.path)
	free(t)
	if current do svc.pending -= 1
	return
}

@(private)
refresh :: proc() {
	// a superseded refresh that was re-reading connections hands that on
	with_conns := svc.conns_dirty || (svc.pending > 0 && svc.with_conns)
	svc.gen += 1
	svc.pending = 0
	objects_free(&svc.stage, true)
	svc.with_conns = with_conns
	svc.conns_dirty = false
	bus := dbus.system()
	if bus == nil do return

	dbus.get_all(bus, NM, NM_PATH, NM, proc(r: dbus.Reply) {
		_, current := untag(r.user)
		if !current do return
		if r.error != "" || len(r.args) == 0 {
			state.available = false
			finish_refresh()
			return
		}
		state.available = true
		d := dbus.dict(r.args[0])
		svc.stage.wifi_enabled = dbus.boolean(dbus.get(d, "WirelessEnabled"))
		for v in dbus.list(dbus.get(d, "Devices")) {
			dbus.get_all(dbus.system(), NM, dbus.str(v), "org.freedesktop.NetworkManager.Device", on_device, tag(dbus.str(v)))
		}
		for v in dbus.list(dbus.get(d, "ActiveConnections")) {
			dbus.get_all(dbus.system(), NM, dbus.str(v), "org.freedesktop.NetworkManager.Connection.Active", on_active, tag(dbus.str(v)))
		}
		finish_refresh()
	}, tag(NM_PATH))

	if svc.with_conns {
		m := dbus.method_call(bus, NM, "/org/freedesktop/NetworkManager/Settings", "org.freedesktop.NetworkManager.Settings", "ListConnections")
		dbus.call(bus, m, proc(r: dbus.Reply) {
			_, current := untag(r.user)
			if !current do return
			if r.error == "" && len(r.args) > 0 {
				for v in dbus.list(r.args[0]) {
					p := dbus.str(v)
					m := dbus.method_call(dbus.system(), NM, p, "org.freedesktop.NetworkManager.Settings.Connection", "GetSettings")
					dbus.call(dbus.system(), m, on_settings, tag(p))
				}
			}
			finish_refresh()
		}, tag("settings"))
	}
}

@(private)
on_device :: proc(r: dbus.Reply) {
	path, current := untag(r.user)
	if !current do return
	if r.error == "" && len(r.args) > 0 {
		d := dbus.dict(r.args[0])
		dev := Dev{
			path = strings.clone(path), iface = strings.clone(dbus.str(dbus.get(d, "Interface"))),
			type = u32(dbus.int_(dbus.get(d, "DeviceType"))), state = u32(dbus.int_(dbus.get(d, "State"))),
		}
		append(&svc.stage.devices, dev)
		if dev.type == 2 { // Wi-Fi
			dbus.get_all(dbus.system(), NM, path, "org.freedesktop.NetworkManager.Device.Wireless", proc(r: dbus.Reply) {
				_, current := untag(r.user)
				if !current do return
				if r.error == "" && len(r.args) > 0 {
					d := dbus.dict(r.args[0])
					active := dbus.str(dbus.get(d, "ActiveAccessPoint"))
					if svc.stage.active_ap == "" && active != "/" do svc.stage.active_ap = strings.clone(active)
					for v in dbus.list(dbus.get(d, "AccessPoints")) {
						dbus.get_all(dbus.system(), NM, dbus.str(v), "org.freedesktop.NetworkManager.AccessPoint", on_ap, tag(dbus.str(v)))
					}
				}
				finish_refresh()
			}, tag(path))
		}
	}
	finish_refresh()
}

@(private)
on_ap :: proc(r: dbus.Reply) {
	path, current := untag(r.user)
	if !current do return
	if r.error == "" && len(r.args) > 0 {
		d := dbus.dict(r.args[0])
		ssid := string(dbus.bytes(dbus.get(d, "Ssid")))
		if ssid != "" {
			flags := dbus.int_(dbus.get(d, "Flags"))
			wpa := dbus.int_(dbus.get(d, "WpaFlags"))
			rsn := dbus.int_(dbus.get(d, "RsnFlags"))
			append(&svc.stage.aps, Ap{
				path = strings.clone(path), ssid = strings.clone(ssid),
				strength = int(dbus.int_(dbus.get(d, "Strength"))),
				secure = flags & 1 != 0 || wpa != 0 || rsn != 0,
				security = security_name(flags, wpa, rsn),
			})
		}
	}
	finish_refresh()
}

// NM_802_11_AP_SEC_*: 0x100 PSK, 0x200 802.1X, 0x400 SAE (WPA3), 0x800 OWE
@(private)
security_name :: proc(flags, wpa, rsn: i64) -> string {
	switch {
	case rsn & 0x400 != 0:         return "WPA3"
	case rsn & 0x200 != 0:         return "WPA2 802.1X"
	case rsn & 0x100 != 0:         return "WPA2"
	case wpa & 0x200 != 0:         return "WPA 802.1X"
	case wpa & 0x100 != 0:         return "WPA"
	case rsn & 0x800 != 0:         return "OWE"
	case flags & 1 != 0:           return "WEP"
	}
	return ""
}

@(private)
on_active :: proc(r: dbus.Reply) {
	path, current := untag(r.user)
	if !current do return
	if r.error == "" && len(r.args) > 0 {
		d := dbus.dict(r.args[0])
		append(&svc.stage.actives, Active{
			path = strings.clone(path), conn = strings.clone(dbus.str(dbus.get(d, "Connection"))),
			state = u32(dbus.int_(dbus.get(d, "State"))),
		})
	}
	finish_refresh()
}

@(private)
on_settings :: proc(r: dbus.Reply) {
	path, current := untag(r.user)
	if !current do return
	if r.error == "" && len(r.args) > 0 {
		s := dbus.dict(r.args[0])
		c := dbus.dict(dbus.get(s, "connection"))
		w := dbus.dict(dbus.get(s, "802-11-wireless"))
		append(&svc.stage.conns, Conn{
			path = strings.clone(path), id = strings.clone(dbus.str(dbus.get(c, "id"))),
			type = strings.clone(dbus.str(dbus.get(c, "type"))),
			ssid = strings.clone(string(dbus.bytes(dbus.get(w, "ssid")))),
		})
	}
	finish_refresh()
}

// After each reply: when the last one of this refresh is in, swap it in.
@(private)
finish_refresh :: proc() {
	if svc.pending > 0 do return
	keep_conns := !svc.with_conns
	if keep_conns {
		// conns weren't re-read: carry the current ones over
		svc.stage.conns, svc.cur.conns = svc.cur.conns, svc.stage.conns
	}
	objects_free(&svc.cur, true)
	// the old lists (now empty) become the next refresh's buffers
	svc.cur, svc.stage = svc.stage, svc.cur
	svc.with_conns = false
	check_connect()
	publish(true)
}

@(private)
objects_free :: proc(o: ^Objects, conns: bool) {
	for d in o.devices {delete(d.path); delete(d.iface)}
	for a in o.aps {delete(a.path); delete(a.ssid)}
	for a in o.actives {delete(a.path); delete(a.conn)}
	delete(o.active_ap)
	clear(&o.devices); clear(&o.aps); clear(&o.actives)
	o.active_ap = ""
	if conns {
		for c in o.conns {delete(c.path); delete(c.id); delete(c.type); delete(c.ssid)}
		clear(&o.conns)
	}
}

@(private)
wifi_device :: proc() -> ^Dev {
	for &d in svc.cur.devices do if d.type == 2 do return &d
	return nil
}

// ---------------------------------------------------------------------------
// Objects -> State
// ---------------------------------------------------------------------------

@(private)
publish :: proc(now: bool) {
	o := &svc.cur
	state.wifi_enabled = o.wifi_enabled
	wifi := wifi_device()
	state.wifi_device = wifi.iface if wifi != nil else ""
	state.wired, state.connecting = false, false
	for d in o.devices {
		// NM_DEVICE_STATE: 40..90 = preparing..secondaries, 100 = activated
		if d.type == 1 && d.state == 100 do state.wired = true
		if (d.type == 1 || d.type == 2) && d.state >= 40 && d.state < 100 do state.connecting = true
	}
	if svc.activating != "" do state.connecting = true

	state.wifi_ssid, state.wifi_signal = "", 0
	if wifi != nil && wifi.state == 100 {
		for a in o.aps do if a.path == o.active_ap {
			state.wifi_ssid = a.ssid
			state.wifi_signal = a.strength
		}
	}

	// one entry per SSID, the strongest
	clear(&state.aps)
	for a in o.aps {
		in_use := a.ssid == state.wifi_ssid
		dup := false
		for &e in state.aps do if e.ssid == a.ssid {
			dup = true
			if a.strength > e.signal do e.signal = a.strength
		}
		if !dup do append(&state.aps, Access_Point{ssid = a.ssid, signal = a.strength, secure = a.secure, security = a.security, in_use = in_use, known = is_known(a.ssid)})
	}
	// in use first, then strongest
	for i in 1 ..< len(state.aps) {
		for j := i; j > 0; j -= 1 {
			a, b := state.aps[j - 1], state.aps[j]
			if (b.in_use && !a.in_use) || (b.in_use == a.in_use && b.signal > a.signal) {
				state.aps[j - 1], state.aps[j] = b, a
			} else {
				break
			}
		}
	}

	clear(&state.vpns)
	for c in o.conns {
		if c.type != "vpn" && c.type != "wireguard" do continue
		active := false
		for a in o.actives do if a.conn == c.path && (a.state == 1 || a.state == 2) do active = true
		append(&state.vpns, Vpn{name = c.id, kind = c.type, active = active})
	}

	if now {
		svc.changed()
	} else if !svc.redraw_soon {
		// strength-only updates: at most one redraw a second
		svc.redraw_soon = true
		shell.later(time.Second, proc(_: rawptr) {
			svc.redraw_soon = false
			svc.changed()
		})
	}
}

// ---------------------------------------------------------------------------
// connect() outcome
// ---------------------------------------------------------------------------

@(private)
on_activate_reply :: proc(r: dbus.Reply) {
	if int(uintptr(r.user)) != svc.attempt do return
	if r.error != "" {
		finish_connect(false, r.error)
		publish(true) // no longer connecting
		return
	}
	// ActivateConnection -> (o active); AddAndActivateConnection -> (o path, o active)
	if len(r.args) >= 2 {
		svc.added = strings.clone(dbus.str(r.args[0]))
		svc.activating = strings.clone(dbus.str(r.args[1]))
	} else if len(r.args) == 1 {
		svc.activating = strings.clone(dbus.str(r.args[0]))
	}
	svc.seen_active = false
	svc.reply_gen = svc.gen
	queue_refresh(0)
}

// NM_ACTIVE_CONNECTION_STATE: 1 activating, 2 activated, 3 deactivating, 4 deactivated
@(private)
check_connect :: proc() {
	if svc.activating == "" do return
	for a in svc.cur.actives do if a.path == svc.activating {
		svc.seen_active = true
		switch a.state {
		case 2:    finish_connect(true, "")
		case 3, 4: finish_connect(false, "Could not connect. Wrong password?")
		}
		return
	}
	// not in the list: it failed, if we had seen it or this list was read
	// after the activation started
	if svc.seen_active || svc.gen > svc.reply_gen do finish_connect(false, "Could not connect. Wrong password?")
}

@(private)
finish_connect :: proc(ok: bool, msg: string) {
	if !ok && svc.added != "" {
		// don't keep a saved connection with a wrong password
		dbus.call(dbus.system(), dbus.method_call(dbus.system(), NM, svc.added, "org.freedesktop.NetworkManager.Settings.Connection", "Delete"), proc(r: dbus.Reply) {})
	}
	delete(svc.added)
	delete(svc.activating)
	svc.added, svc.activating = "", ""
	cb := svc.on_done
	svc.on_done = nil
	if cb != nil do cb(ok, msg)
}

// ---------------------------------------------------------------------------
// rfkill: airplane mode = every radio soft-blocked
// ---------------------------------------------------------------------------

@(private)
rfkill_start :: proc() {
	fd, err := linux.open("/dev/rfkill", {.RDWR, .NONBLOCK, .CLOEXEC})
	if err != nil {
		fd, err = linux.open("/dev/rfkill", {.NONBLOCK, .CLOEXEC}) // read-only: no toggling
		if err != nil do return
	}
	svc.rfkill = fd
	shell.watch_fd(fd, proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {rfkill_read()})
	rfkill_read() // the kernel queues an ADD event per radio on open
}

@(private)
rfkill_read :: proc() {
	changed := false
	for {
		ev: [8]u8
		n, err := linux.read(svc.rfkill, ev[:])
		if err != nil || n < 8 do break
		idx := u32(ev[0]) | u32(ev[1]) << 8 | u32(ev[2]) << 16 | u32(ev[3]) << 24
		switch ev[5] { // op
		case 0, 2: svc.radios[idx] = ev[6] != 0 // add, change: soft-blocked?
		case 1:    delete_key(&svc.radios, idx)
		}
		changed = true
	}
	if !changed do return
	all := len(svc.radios) > 0
	for _, blocked in svc.radios do if !blocked do all = false
	if all != state.airplane {
		state.airplane = all
		svc.changed()
	}
}
