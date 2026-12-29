// notifd — a notification daemon (org.freedesktop.Notifications).
//
// start() fails (returns false) if another daemon (mako, dunst, ...) owns
// the name. History is kept in memory; the UI decides about toasts.
//
//   notifd.start(on_new = proc(n: ^notifd.Notification) { show a toast })
//   notifd.invoke(n.id, "default"); notifd.dismiss(n.id)
package notifd

import "core:strings"
import "core:time"

import shell ".."
import "../dbus"

NAME :: "org.freedesktop.Notifications"
PATH :: "/org/freedesktop/Notifications"

Urgency :: enum u8 {Low, Normal, Critical}

Action :: struct {
	key, label: string,
}

Notification :: struct {
	id:          u32,
	app:         string,
	desktop:     string, // desktop-entry hint
	summary:     string,
	body:        string,
	icon:        shell.Image,
	actions:     [dynamic]Action,
	urgency:     Urgency,
	timeout_ms:  i32, // -1: server decides, 0: never
	at:          time.Time,
}

Close_Reason :: enum u32 {Expired = 1, Dismissed = 2, Closed = 3}

State :: struct {
	active: bool, // we are the daemon
	items:  [dynamic]^Notification, // oldest first
	dnd:    bool,
}

state: State

@(private) svc: struct {
	changed: proc(),
	on_new:  proc(n: ^Notification),
	next_id: u32,
	limit:   int,
}

start :: proc(on_new: proc(n: ^Notification) = nil, changed: proc() = nil, history_limit := 200) -> bool {
	svc.changed = changed if changed != nil else shell.redraw_all
	svc.on_new = on_new
	svc.next_id = 1
	svc.limit = clamp(history_limit, 1, 1000)
	bus := dbus.session()
	if bus == nil || !dbus.request_name(bus, NAME) do return false
	dbus.serve(bus, PATH, handle)
	state.active = true
	return true
}

find :: proc(id: u32) -> (^Notification, int) {
	for n, i in state.items do if n.id == id do return n, i
	return nil, -1
}

// Runs an action (the app gets ActionInvoked) and dismisses the notification.
invoke :: proc(id: u32, key: string) {
	k := key
	Sig :: struct {id: u32, key: string}
	s := Sig{id, k}
	dbus.emit(dbus.session(), PATH, NAME, "ActionInvoked", proc(m: ^dbus.Message, user: rawptr) {
		s := cast(^Sig)user
		dbus.add(m, s.id, s.key)
	}, &s)
	dismiss(id)
}

dismiss :: proc(id: u32, reason := Close_Reason.Dismissed) {
	n, i := find(id)
	if n == nil do return
	ordered_remove(&state.items, i)
	free_notification(n)
	emit_closed(id, reason)
	svc.changed()
}

clear_all :: proc() {
	for len(state.items) > 0 do dismiss(state.items[0].id)
}

// ---------------------------------------------------------------------------

@(private)
handle :: proc(r: ^dbus.Request) -> bool {
	if r.iface != NAME do return false
	switch r.member {
	case "GetCapabilities":
		m := dbus.reply_begin(r)
		dbus.add_strings(m, {"body", "actions", "icon-static", "persistence"})
		dbus.reply_send(r, m)
	case "GetServerInformation":
		m := dbus.reply_begin(r)
		dbus.add(m, shell.app_id(), "ogbar", "0.1", "1.2")
		dbus.reply_send(r, m)
	case "CloseNotification":
		if len(r.args) > 0 do dismiss(u32(dbus.int_(r.args[0])), .Closed)
		dbus.reply_ok(r)
	case "Notify":
		if len(r.args) < 8 {
			dbus.reply_error(r, "org.freedesktop.DBus.Error.InvalidArgs", "Notify takes 8 arguments")
			return true
		}
		id := notify(r.args)
		m := dbus.reply_begin(r)
		dbus.add(m, id)
		dbus.reply_send(r, m)
	case:
		return false
	}
	return true
}

// Any program on the session bus can send anything, sandboxed ones included:
// what we keep and draw has limits.
@(private) MAX_ACTIONS   :: 8
@(private) MAX_ICONS     :: 50       // only the newest notifications keep their picture
@(private) MAX_ICON_FILE :: 4 << 20  // bytes
@(private) MAX_ICON_SIZE :: 1024 * 1024 // pixels

@(private)
notify :: proc(a: []dbus.Value) -> u32 {
	replaces := u32(dbus.int_(a[1]))
	hints := dbus.dict(a[6])
	n: ^Notification
	if replaces != 0 {
		if old, _ := find(replaces); old != nil {
			n = old
			free_fields(n)
		}
	}
	if n == nil {
		n = new(Notification)
		n.id = svc.next_id
		svc.next_id += 1
		append(&state.items, n)
		for len(state.items) > svc.limit {
			free_notification(state.items[0])
			ordered_remove(&state.items, 0)
		}
	}
	n.app = clone(a[0], 256)
	n.summary = clone(a[3], 1024)
	n.body = clone(a[4], 4096)
	acts := dbus.list(a[5])
	for i := 0; i + 1 < len(acts); i += 2 {
		// a shortened key would be a different action
		if len(n.actions) == MAX_ACTIONS || len(dbus.str(acts[i])) > 1024 do break
		append(&n.actions, Action{clone(acts[i], 1024), clone(acts[i + 1], 256)})
	}
	n.timeout_ms = i32(dbus.int_(a[7]))
	n.urgency = Urgency(clamp(dbus.int_(dbus.get(hints, "urgency")), 0, 2)) if dbus.get(hints, "urgency") != nil else .Normal
	n.desktop = clone(dbus.get(hints, "desktop-entry"), 256)
	n.at = time.now()

	// image: image-data hint, image-path hint, then app_icon
	if img := dbus.list(dbus.get(hints, "image-data")); len(img) == 7 {
		n.icon = image_data(img)
	} else if img := dbus.list(dbus.get(hints, "image_data")); len(img) == 7 {
		n.icon = image_data(img)
	}
	if n.icon == 0 {
		name := dbus.str(dbus.get(hints, "image-path"))
		if name == "" do name = dbus.str(a[2])
		name = strings.trim_prefix(name, "file://")
		if p := shell.icon_lookup(name); p != "" do n.icon = shell.image_load(p, MAX_ICON_FILE, MAX_ICON_SIZE)
	}
	for old in state.items[:max(len(state.items) - MAX_ICONS, 0)] {
		if old == n do continue
		shell.image_free(old.icon)
		old.icon = 0
	}

	if svc.on_new != nil do svc.on_new(n)
	svc.changed()
	return n.id
}

@(private)
clone :: proc(v: dbus.Value, max_bytes: int) -> string {
	return strings.clone(shell.clip_text(dbus.str(v), max_bytes))
}

// (iiibiiay): width, height, rowstride, has_alpha, bits, channels, data
@(private)
image_data :: proc(v: []dbus.Value) -> shell.Image {
	w, h, stride := i32(dbus.int_(v[0])), i32(dbus.int_(v[1])), int(dbus.int_(v[2]))
	alpha, ch := dbus.boolean(v[3]), int(dbus.int_(v[5]))
	data := dbus.bytes(v[6])
	// any program can send this: distrust every number
	if w <= 0 || h <= 0 || w > 4096 || h > 4096 || ch < 3 || ch > 4 || dbus.int_(v[4]) != 8 || stride < int(w) * ch || stride > 1 << 20 do return 0
	if len(data) < stride * int(h - 1) + int(w) * ch do return 0
	px := make([]u32, w * h, context.temp_allocator)
	for y in 0 ..< int(h) do for x in 0 ..< int(w) {
		p := data[y * stride + x * ch:]
		a := u32(p[3]) if alpha && ch >= 4 else 255
		px[y * int(w) + x] = a << 24 | u32(p[0]) << 16 | u32(p[1]) << 8 | u32(p[2])
	}
	return shell.image_from_argb(px, w, h)
}

@(private)
emit_closed :: proc(id: u32, reason: Close_Reason) {
	Sig :: struct {id: u32, reason: u32}
	s := Sig{id, u32(reason)}
	dbus.emit(dbus.session(), PATH, NAME, "NotificationClosed", proc(m: ^dbus.Message, user: rawptr) {
		s := cast(^Sig)user
		dbus.add(m, s.id, s.reason)
	}, &s)
}

@(private)
free_fields :: proc(n: ^Notification) {
	delete(n.app); delete(n.desktop); delete(n.summary); delete(n.body)
	for a in n.actions {delete(a.key); delete(a.label)}
	clear(&n.actions)
	shell.image_free(n.icon)
	n.icon = 0
}

@(private)
free_notification :: proc(n: ^Notification) {
	free_fields(n)
	delete(n.actions)
	free(n)
}
