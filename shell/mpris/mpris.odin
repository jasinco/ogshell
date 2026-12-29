// mpris — media players (MPRIS over the session bus).
//
//   mpris.start()
//   p := mpris.active()     // playing first; nil when no player
//   mpris.play_pause(p)
package mpris

import "core:strings"
import "core:time"

import shell ".."
import "../dbus"

Status :: enum {Stopped, Playing, Paused}

Player :: struct {
	bus_name:     string, // org.mpris.MediaPlayer2.<name>
	identity:     string, // "Firefox", "Spotify"
	desktop:      string, // desktop entry name, for focusing its window
	title:        string,
	artist:       string,
	album:        string,
	art_url:      string,
	status:       Status,
	volume:       f32,    // -1 = not supported
	can_next:     bool,
	can_prev:     bool,
	can_raise:    bool,
}

State :: struct {
	players: [dynamic]Player,
}

state: State

PREFIX :: "org.mpris.MediaPlayer2."
PATH   :: "/org/mpris/MediaPlayer2"

@(private) svc: struct {
	changed: proc(),
	pending: bool,
}

start :: proc(changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	bus := dbus.session()
	if bus == nil do return
	dbus.subscribe(bus, "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0namespace='org.mpris.MediaPlayer2'", on_change)
	dbus.subscribe(bus, "type='signal',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path='/org/mpris/MediaPlayer2'", on_change)
	refresh()
}

// The player to show: a playing one, else a paused one, else any.
active :: proc() -> ^Player {
	best: ^Player
	for &p in state.players {
		if p.status == .Playing do return &p
		if best == nil || (p.status == .Paused && best.status != .Paused) do best = &p
	}
	return best
}

play_pause :: proc(p: ^Player) {player_call(p, "PlayPause")}
next :: proc(p: ^Player) {player_call(p, "Next")}
previous :: proc(p: ^Player) {player_call(p, "Previous")}

set_volume :: proc(p: ^Player, v: f32) {
	if p == nil || p.volume < 0 do return
	p.volume = clamp(v, 0, 1)
	dbus.set_property(dbus.session(), p.bus_name, PATH, "org.mpris.MediaPlayer2.Player", "Volume", {"d", f64(p.volume)})
}

raise :: proc(p: ^Player) {
	if p == nil do return
	dbus.call(dbus.session(), dbus.method_call(dbus.session(), p.bus_name, PATH, "org.mpris.MediaPlayer2", "Raise"))
}

// ---------------------------------------------------------------------------

@(private)
player_call :: proc(p: ^Player, method: string) {
	if p == nil do return
	dbus.call(dbus.session(), dbus.method_call(dbus.session(), p.bus_name, PATH, "org.mpris.MediaPlayer2.Player", method))
}

@(private)
on_change :: proc(s: dbus.Signal) {
	if svc.pending do return
	svc.pending = true
	shell.later(50 * time.Millisecond, proc(_: rawptr) {
		svc.pending = false
		refresh()
	})
}

@(private)
refresh :: proc() {
	m := dbus.method_call(dbus.session(), "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames")
	dbus.call(dbus.session(), m, proc(r: dbus.Reply) {
		if r.error != "" || len(r.args) == 0 do return
		names := make([dynamic]string, context.temp_allocator)
		for v in dbus.list(r.args[0]) {
			n := dbus.str(v)
			// playerctld mirrors another player
			if strings.has_prefix(n, PREFIX) && !strings.has_suffix(n, ".playerctld") do append(&names, n)
		}
		// drop players that went away
		for i := len(state.players) - 1; i >= 0; i -= 1 {
			gone := true
			for n in names do if n == state.players[i].bus_name do gone = false
			if gone {
				free_player(state.players[i])
				ordered_remove(&state.players, i)
			}
		}
		for n in names {
			exists := false
			for p in state.players do if p.bus_name == n do exists = true
			if !exists do append(&state.players, Player{bus_name = strings.clone(n), volume = -1})
			// each callback gets (and frees) its own copy of the name
			dbus.get_all(dbus.session(), n, PATH, "org.mpris.MediaPlayer2.Player", on_player_props, rawptr(new_clone(strings.clone(n))))
			dbus.get_all(dbus.session(), n, PATH, "org.mpris.MediaPlayer2", on_root_props, rawptr(new_clone(strings.clone(n))))
		}
		svc.changed()
	})
}

@(private)
find :: proc(name: ^string) -> ^Player {
	for &p in state.players do if p.bus_name == name^ do return &p
	return nil
}

@(private)
on_player_props :: proc(r: dbus.Reply) {
	name := cast(^string)r.user
	defer {delete(name^); free(name)}
	p := find(name)
	if p == nil || r.error != "" || len(r.args) == 0 do return
	d := dbus.dict(r.args[0])
	md := dbus.dict(dbus.get(d, "Metadata"))
	set :: proc(dst: ^string, s: string) {delete(dst^); dst^ = strings.clone(shell.clip_text(s, 1024))} // web pages choose these
	set(&p.title, dbus.str(dbus.get(md, "xesam:title")))
	artists := dbus.list(dbus.get(md, "xesam:artist"))
	set(&p.artist, dbus.str(artists[0]) if len(artists) > 0 else "")
	set(&p.album, dbus.str(dbus.get(md, "xesam:album")))
	set(&p.art_url, dbus.str(dbus.get(md, "mpris:artUrl")))
	switch dbus.str(dbus.get(d, "PlaybackStatus")) {
	case "Playing": p.status = .Playing
	case "Paused":  p.status = .Paused
	case:           p.status = .Stopped
	}
	vol := dbus.get(d, "Volume")
	p.volume = f32(dbus.float(vol)) if vol != nil else -1
	p.can_next = dbus.boolean(dbus.get(d, "CanGoNext"))
	p.can_prev = dbus.boolean(dbus.get(d, "CanGoPrevious"))
	svc.changed()
}

@(private)
on_root_props :: proc(r: dbus.Reply) {
	name := cast(^string)r.user
	defer {delete(name^); free(name)}
	p := find(name)
	if p == nil || r.error != "" || len(r.args) == 0 do return
	d := dbus.dict(r.args[0])
	delete(p.identity)
	p.identity = strings.clone(shell.clip_text(dbus.str(dbus.get(d, "Identity")), 1024))
	delete(p.desktop)
	p.desktop = strings.clone(dbus.str(dbus.get(d, "DesktopEntry")))
	p.can_raise = dbus.boolean(dbus.get(d, "CanRaise"))
	svc.changed()
}

@(private)
free_player :: proc(p: Player) {
	delete(p.bus_name)
	delete(p.identity)
	delete(p.desktop)
	delete(p.title)
	delete(p.artist)
	delete(p.album)
	delete(p.art_url)
}
