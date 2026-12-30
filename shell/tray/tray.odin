// tray — system tray (StatusNotifierItem) with menus (com.canonical.dbusmenu).
//
// Hosts items through an existing org.kde.StatusNotifierWatcher, or becomes
// the watcher when there is none (and takes over if the watcher exits).
// XEmbed-only tray icons are not supported, as in every Wayland tray.
//
//   tray.start()
//   for it in tray.state.items { shell.image(ctx, r, tray.icon(it)) }
//   tray.activate(it) / tray.menu_load(it) + it.menu / tray.menu_click(it, id)
package tray

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import mu "vendor:microui"

import shell ".."
import "../dbus"

WATCHER       :: "org.kde.StatusNotifierWatcher"
WATCHER_PATH  :: "/StatusNotifierWatcher"
ITEM_IFACE    :: "org.kde.StatusNotifierItem"
MENU_IFACE    :: "com.canonical.dbusmenu"

Toggle :: enum {None, Check, Radio}

Menu_Item :: struct {
	id:        i32,
	label:     string, // mnemonic underscores removed
	enabled:   bool,
	visible:   bool,
	separator: bool,
	toggle:    Toggle,
	checked:   bool,
	children:  [dynamic]Menu_Item,
}

Status :: enum {Active, Passive, Needs_Attention}

Item :: struct {
	key:            string, // unique bus name + object path
	service:        string, // unique bus name
	path:           string,
	id:             string,
	title:          string,
	status:         Status,
	icon:           shell.Image,
	attention_icon: shell.Image,
	menu_path:      string,
	item_is_menu:   bool,
	menu:           [dynamic]Menu_Item, // after menu_load
	iface:          string, // org.kde... or org.freedesktop.StatusNotifierItem
}

@(private) MAX_ITEMS      :: 64
@(private) MAX_MENU_ITEMS :: 500 // in one menu, submenus included

State :: struct {
	items:      [dynamic]^Item,
	is_watcher: bool, // we own org.kde.StatusNotifierWatcher
}

state: State

// Symbolic icons (*-symbolic) are drawn in this colour; set it to the bar's
// text colour before start(), or with set_symbolic_color later.
symbolic_color := mu.Color{230, 230, 230, 255}

@(private) svc: struct {
	changed:   proc(),
	host_name: string,
	registered: [dynamic]string, // as watcher: "service/path" of each item
	hosts:     int,
}

set_symbolic_color :: proc(c: mu.Color) {
	if symbolic_color == c do return
	symbolic_color = c
	reload_icons()
}

// Looks up the items' icons again, e.g. in another icon theme.
reload_icons :: proc() {
	for it in state.items do load_props(it)
}

start :: proc(changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	bus := dbus.session()
	if bus == nil do return
	svc.host_name = fmt.aprintf("org.kde.StatusNotifierHost-%d", os.get_pid())
	dbus.request_name(bus, svc.host_name)

	dbus.subscribe(bus, "type='signal',interface='org.kde.StatusNotifierWatcher'", on_watcher_signal)
	dbus.subscribe(bus, "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'", on_owner_changed)
	dbus.subscribe(bus, "type='signal',interface='org.kde.StatusNotifierItem'", on_item_signal)
	dbus.subscribe(bus, "type='signal',interface='org.freedesktop.StatusNotifierItem'", on_item_signal)
	dbus.subscribe(bus, "type='signal',interface='com.canonical.dbusmenu'", on_menu_signal)

	dbus.name_has_owner(bus, WATCHER, proc(r: dbus.Reply) {
		if len(r.args) > 0 && dbus.boolean(r.args[0]) {
			use_watcher()
		} else {
			become_watcher()
		}
	})
}

// The icon to draw (attention icon while it needs attention).
icon :: proc(it: ^Item) -> shell.Image {
	if it.status == .Needs_Attention && it.attention_icon != 0 do return it.attention_icon
	return it.icon
}

has_menu :: proc(it: ^Item) -> bool {return it.menu_path != "" && it.menu_path != "/"}

// Primary action (left click on items without a menu).
activate :: proc(it: ^Item, x: i32 = 0, y: i32 = 0) {item_call(it, "Activate", x, y)}
secondary_activate :: proc(it: ^Item, x: i32 = 0, y: i32 = 0) {item_call(it, "SecondaryActivate", x, y)}

// Fetches the item's menu into it.menu; `done` runs when it arrived.
menu_load :: proc(it: ^Item, done: proc(it: ^Item) = nil) {
	if !has_menu(it) do return
	bus := dbus.session()
	// AboutToShow lets apps build the menu lazily
	m := dbus.method_call(bus, it.service, it.menu_path, MENU_IFACE, "AboutToShow")
	dbus.add(m, i32(0))
	dbus.call(bus, m, proc(r: dbus.Reply) {})

	m2 := dbus.method_call(bus, it.service, it.menu_path, MENU_IFACE, "GetLayout")
	dbus.add(m2, i32(0), i32(-1))
	dbus.add_strings(m2, {})
	Ctx :: struct {key: string, done: proc(it: ^Item)}
	c := new(Ctx)
	c^ = {strings.clone(it.key), done}
	dbus.call(bus, m2, proc(r: dbus.Reply) {
		c := cast(^Ctx)r.user
		defer {delete(c.key); free(c)}
		it := find(c.key)
		if it == nil || r.error != "" || len(r.args) < 2 do return
		free_menu(&it.menu)
		root := dbus.list(r.args[1]) // (id, props, children)
		left := MAX_MENU_ITEMS
		if len(root) == 3 do parse_children(&it.menu, dbus.list(root[2]), &left)
		if c.done != nil do c.done(it)
		svc.changed()
	}, c)
}

menu_click :: proc(it: ^Item, id: i32) {
	bus := dbus.session()
	m := dbus.method_call(bus, it.service, it.menu_path, MENU_IFACE, "Event")
	dbus.add(m, id, "clicked", dbus.Variant{"i", i32(0)}, u32(time.time_to_unix(time.now())))
	dbus.call(bus, m, proc(r: dbus.Reply) {})
}

// ---------------------------------------------------------------------------
// Host side
// ---------------------------------------------------------------------------

@(private)
use_watcher :: proc() {
	state.is_watcher = false
	bus := dbus.session()
	m := dbus.method_call(bus, WATCHER, WATCHER_PATH, WATCHER, "RegisterStatusNotifierHost")
	dbus.add(m, svc.host_name)
	dbus.call(bus, m, proc(r: dbus.Reply) {})
	dbus.get_property(bus, WATCHER, WATCHER_PATH, WATCHER, "RegisteredStatusNotifierItems", proc(r: dbus.Reply) {
		if r.error != "" || len(r.args) == 0 do return
		for v in dbus.list(r.args[0]) do add_item(dbus.str(v), "")
	})
}

@(private)
on_watcher_signal :: proc(s: dbus.Signal) {
	if state.is_watcher || len(s.args) == 0 do return
	switch s.member {
	case "StatusNotifierItemRegistered":
		add_item(dbus.str(s.args[0]), "")
	case "StatusNotifierItemUnregistered":
		spec := dbus.str(s.args[0])
		for it, i in state.items do if spec == it.service || spec == it.key {
			remove_item(i)
			break
		}
	}
}

@(private)
on_owner_changed :: proc(s: dbus.Signal) {
	if len(s.args) < 3 do return
	name, new_owner := dbus.str(s.args[0]), dbus.str(s.args[2])
	if new_owner != "" do return
	if name == WATCHER && !state.is_watcher {
		// the watcher (e.g. another bar) exited: take over
		for i := len(state.items) - 1; i >= 0; i -= 1 do remove_item(i)
		become_watcher()
		return
	}
	for i := len(state.items) - 1; i >= 0; i -= 1 {
		if state.items[i].service == name do remove_item(i)
	}
	if state.is_watcher {
		for i := len(svc.registered) - 1; i >= 0; i -= 1 {
			if belongs_to(svc.registered[i], name) {
				emit_unregistered(svc.registered[i])
				delete(svc.registered[i])
				ordered_remove(&svc.registered, i)
			}
		}
	}
}

// Is "service/path" of this service? (":1.1" must not match ":1.10/...")
@(private)
belongs_to :: proc(spec, service: string) -> bool {
	return strings.has_prefix(spec, service) && (len(spec) == len(service) || spec[len(service)] == '/')
}

// spec: "service", "service/path" or "/path" (then sender is the service)
@(private)
add_item :: proc(spec: string, sender: string) {
	service, path := spec, "/StatusNotifierItem"
	if strings.has_prefix(spec, "/") {
		service, path = sender, spec
	} else if slash := strings.index_byte(spec, '/'); slash > 0 {
		service, path = spec[:slash], spec[slash:]
	}
	if service == "" do return
	// resolve a well-known name to its owner so one app counts once
	m := dbus.method_call(dbus.session(), "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner")
	dbus.add(m, service)
	dbus.call(dbus.session(), m, proc(r: dbus.Reply) {
		path := cast(^string)r.user
		defer {delete(path^); free(path)}
		if r.error != "" || len(r.args) == 0 do return
		owner := dbus.str(r.args[0])
		key := strings.concatenate({owner, path^}, context.temp_allocator)
		if find(key) != nil || len(state.items) >= MAX_ITEMS do return
		it := new(Item)
		it.key = strings.clone(key)
		it.service = strings.clone(owner)
		it.path = strings.clone(path^)
		it.iface = ITEM_IFACE
		append(&state.items, it)
		load_props(it)
	}, new_clone(strings.clone(path)))
}

@(private)
remove_item :: proc(i: int) {
	it := state.items[i]
	ordered_remove(&state.items, i)
	shell.image_free(it.icon)
	shell.image_free(it.attention_icon)
	free_menu(&it.menu)
	delete(it.menu)
	delete(it.key); delete(it.service); delete(it.path); delete(it.id); delete(it.title); delete(it.menu_path)
	free(it)
	svc.changed()
}

@(private)
find :: proc(key: string) -> ^Item {
	for it in state.items do if it.key == key do return it
	return nil
}

@(private)
on_item_signal :: proc(s: dbus.Signal) {
	for it in state.items do if it.service == s.sender && it.path == s.path {
		load_props(it)
		return
	}
}

@(private)
on_menu_signal :: proc(s: dbus.Signal) {
	// menus are fetched when opened; LayoutUpdated while open refreshes it
	for it in state.items do if it.service == s.sender && it.menu_path == s.path && len(it.menu) > 0 {
		menu_load(it)
		return
	}
}

@(private)
load_props :: proc(it: ^Item) {
	dbus.get_all(dbus.session(), it.service, it.path, it.iface, proc(r: dbus.Reply) {
		key := cast(^string)r.user
		defer {delete(key^); free(key)}
		it := find(key^)
		if it == nil do return
		if r.error != "" || len(r.args) == 0 {
			// some items only answer on the freedesktop interface name
			if it.iface == ITEM_IFACE {
				it.iface = "org.freedesktop.StatusNotifierItem"
				load_props(it)
			}
			return
		}
		d := dbus.dict(r.args[0])
		set :: proc(dst: ^string, s: string) {delete(dst^); dst^ = strings.clone(shell.clip_text(s, 1024))}
		set(&it.id, dbus.str(dbus.get(d, "Id")))
		set(&it.title, dbus.str(dbus.get(d, "Title")))
		set(&it.menu_path, dbus.str(dbus.get(d, "Menu")))
		it.item_is_menu = dbus.boolean(dbus.get(d, "ItemIsMenu"))
		switch dbus.str(dbus.get(d, "Status")) {
		case "Passive":        it.status = .Passive
		case "NeedsAttention": it.status = .Needs_Attention
		case:                  it.status = .Active
		}
		theme_path := dbus.str(dbus.get(d, "IconThemePath"))
		// load before freeing: an unchanged icon is then reused, not re-read
		old, old_att := it.icon, it.attention_icon
		it.icon = load_icon(dbus.str(dbus.get(d, "IconName")), dbus.get(d, "IconPixmap"), theme_path)
		it.attention_icon = load_icon(dbus.str(dbus.get(d, "AttentionIconName")), dbus.get(d, "AttentionIconPixmap"), theme_path)
		shell.image_free(old)
		shell.image_free(old_att)
		svc.changed()
	}, new_clone(strings.clone(it.key)))
}

@(private)
load_icon :: proc(name: string, pixmaps: dbus.Value, theme_path: string) -> shell.Image {
	if name != "" {
		if p := shell.icon_lookup(name, theme_path); p != "" {
			img := shell.image_load_symbolic(p, symbolic_color) if strings.has_suffix(name, "-symbolic") else shell.image_load(p, 4 << 20, 1024 * 1024)
			if img != 0 do return img
		}
	}
	// a(iiay): pick the largest up to 96 px, else the smallest larger one
	best: []dbus.Value
	bw: i64
	for v in dbus.list(pixmaps) {
		pm := dbus.list(v)
		if len(pm) < 3 do continue
		w := dbus.int_(pm[0])
		if best == nil || (w <= 96 && (w > bw || bw > 96)) || (bw > 96 && w < bw) {
			best, bw = pm, w
		}
	}
	if best == nil do return 0
	w, h := i32(dbus.int_(best[0])), i32(dbus.int_(best[1]))
	data := dbus.bytes(best[2])
	if w <= 0 || h <= 0 || w > 4096 || h > 4096 || len(data) < int(w * h * 4) do return 0
	px := make([]u32, w * h, context.temp_allocator)
	for i in 0 ..< int(w * h) {
		// network byte order A R G B
		b := data[i * 4:]
		px[i] = u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
	}
	return shell.image_from_argb(px, w, h)
}

@(private)
item_call :: proc(it: ^Item, method: string, x, y: i32) {
	m := dbus.method_call(dbus.session(), it.service, it.path, it.iface, method)
	dbus.add(m, x, y)
	dbus.call(dbus.session(), m, proc(r: dbus.Reply) {})
}

// --- dbusmenu layout: (i id, a{sv} props, av children) ---

@(private)
parse_children :: proc(out: ^[dynamic]Menu_Item, children: []dbus.Value, left: ^int) {
	for cv in children {
		if left^ <= 0 do return
		left^ -= 1
		node := dbus.list(cv)
		if len(node) < 3 do continue
		props := dbus.dict(node[1])
		item := Menu_Item{id = i32(dbus.int_(node[0])), enabled = true, visible = true}
		if v := dbus.get(props, "enabled"); v != nil do item.enabled = dbus.boolean(v)
		if v := dbus.get(props, "visible"); v != nil do item.visible = dbus.boolean(v)
		item.separator = dbus.str(dbus.get(props, "type")) == "separator"
		switch dbus.str(dbus.get(props, "toggle-type")) {
		case "checkmark": item.toggle = .Check
		case "radio":     item.toggle = .Radio
		}
		item.checked = dbus.int_(dbus.get(props, "toggle-state")) == 1
		item.label = strip_mnemonic(shell.clip_text(dbus.str(dbus.get(props, "label")), 512))
		parse_children(&item.children, dbus.list(node[2]), left)
		append(out, item)
	}
}

@(private)
strip_mnemonic :: proc(s: string) -> string {
	b := strings.builder_make()
	for i := 0; i < len(s); i += 1 {
		if s[i] == '_' {
			if i + 1 < len(s) && s[i + 1] == '_' {
				strings.write_byte(&b, '_')
				i += 1
			}
			continue
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

@(private)
free_menu :: proc(m: ^[dynamic]Menu_Item) {
	for &it in m {
		delete(it.label)
		free_menu(&it.children)
		delete(it.children)
	}
	clear(m)
}

// ---------------------------------------------------------------------------
// Watcher side (only when nobody else is)
// ---------------------------------------------------------------------------

@(private)
become_watcher :: proc() {
	bus := dbus.session()
	if !dbus.request_name(bus, WATCHER) {
		use_watcher() // lost a race: someone else is the watcher now
		return
	}
	state.is_watcher = true
	dbus.serve(bus, WATCHER_PATH, watcher_call)
	dbus.emit(bus, WATCHER_PATH, WATCHER, "StatusNotifierHostRegistered")
}

@(private)
watcher_call :: proc(r: ^dbus.Request) -> bool {
	switch {
	case r.iface == WATCHER && r.member == "RegisterStatusNotifierItem":
		spec := dbus.str(r.args[0]) if len(r.args) > 0 else ""
		full := spec
		if strings.has_prefix(spec, "/") {
			full = strings.concatenate({r.sender, spec}, context.temp_allocator)
		} else if !strings.contains(spec, "/") {
			full = strings.concatenate({spec, "/StatusNotifierItem"}, context.temp_allocator)
		}
		known := false
		for s in svc.registered do if s == full do known = true
		if !known && len(svc.registered) >= MAX_ITEMS {
			dbus.reply_error(r, "org.freedesktop.DBus.Error.LimitsExceeded", "Too many tray items")
			return true
		}
		if !known {
			append(&svc.registered, strings.clone(full))
			dbus.emit(r.bus, WATCHER_PATH, WATCHER, "StatusNotifierItemRegistered", proc(m: ^dbus.Message, user: rawptr) {
				dbus.add(m, (cast(^string)user)^)
			}, &full)
			add_item(full, r.sender)
		}
		dbus.reply_ok(r)
		return true
	case r.iface == WATCHER && r.member == "RegisterStatusNotifierHost":
		svc.hosts += 1
		dbus.emit(r.bus, WATCHER_PATH, WATCHER, "StatusNotifierHostRegistered")
		dbus.reply_ok(r)
		return true
	case r.iface == "org.freedesktop.DBus.Properties" && r.member == "Get":
		name := dbus.str(r.args[1]) if len(r.args) > 1 else ""
		m := dbus.reply_begin(r)
		switch name {
		case "RegisteredStatusNotifierItems":
			dbus.open(m, 'v', "as")
			dbus.add_strings(m, svc.registered[:])
			dbus.close(m)
		case "IsStatusNotifierHostRegistered":
			dbus.add(m, dbus.Variant{"b", true})
		case "ProtocolVersion":
			dbus.add(m, dbus.Variant{"i", i32(0)})
		case:
			dbus.reply_error(r, "org.freedesktop.DBus.Error.UnknownProperty", name)
			return true
		}
		dbus.reply_send(r, m)
		return true
	case r.iface == "org.freedesktop.DBus.Properties" && r.member == "GetAll":
		m := dbus.reply_begin(r)
		dbus.open(m, 'a', "{sv}")
		dbus.open(m, 'e', "sv"); dbus.add(m, "RegisteredStatusNotifierItems")
		dbus.open(m, 'v', "as"); dbus.add_strings(m, svc.registered[:]); dbus.close(m); dbus.close(m)
		dbus.open(m, 'e', "sv"); dbus.add(m, "IsStatusNotifierHostRegistered", dbus.Variant{"b", true}); dbus.close(m)
		dbus.open(m, 'e', "sv"); dbus.add(m, "ProtocolVersion", dbus.Variant{"i", i32(0)}); dbus.close(m)
		dbus.close(m)
		dbus.reply_send(r, m)
		return true
	}
	return false
}

@(private)
emit_unregistered :: proc(spec: string) {
	s := spec
	dbus.emit(dbus.session(), WATCHER_PATH, WATCHER, "StatusNotifierItemUnregistered", proc(m: ^dbus.Message, user: rawptr) {
		dbus.add(m, (cast(^string)user)^)
	}, &s)
}
