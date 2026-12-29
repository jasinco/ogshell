// dbus — D-Bus on the shell's event loop, over sd-bus (libsystemd).
//
// Messages are decoded into plain `Value`s (temp-allocated: clone what you
// keep). Calls are asynchronous; signals and served objects call you back.
//
//   m := dbus.method_call(dbus.system(), "org.freedesktop.UPower", path, iface, "GetAll")
//   dbus.add(m, "org.freedesktop.UPower.Device")
//   dbus.call(dbus.system(), m, proc(r: dbus.Reply) { ... dbus.get(dbus.dict(r.args[0]), "Percentage") ... })
package dbus

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/linux"

import sd "../../bindings/sdbus"
import shell ".."

Bus :: struct {
	raw:   ^sd.Bus,
	watch: ^shell.Watch,
	timer: linux.Fd, // sd-bus timeouts and already-queued messages
	timer_watch: ^shell.Watch,
	name:  string, // our unique name, e.g. ":1.42"
}

Message :: sd.Message

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

// A decoded D-Bus value. Integers of every width become i64/u64, object
// paths and signatures become strings, variants are unwrapped, `ay` is
// []u8, other arrays and structs are []Value, `a{..}` is Dict.
Value :: union {
	bool,
	i64,
	u64,
	f64,
	string,
	[]u8,
	[]Value,
	Dict,
}
Pair :: struct {
	key: Value,
	val: Value,
}
Dict :: distinct []Pair

get :: proc(d: Dict, key: string) -> Value {
	for p in d do if k, ok := p.key.(string); ok && k == key do return p.val
	return nil
}
str :: proc(v: Value) -> string {s, _ := v.(string); return s}
boolean :: proc(v: Value) -> bool {b, _ := v.(bool); return b}
list :: proc(v: Value) -> []Value {l, _ := v.([]Value); return l}
dict :: proc(v: Value) -> Dict {d, _ := v.(Dict); return d}
bytes :: proc(v: Value) -> []u8 {b, _ := v.([]u8); return b}
int_ :: proc(v: Value) -> i64 {
	#partial switch x in v {
	case i64:  return x
	case u64:  return i64(x)
	case f64:  return i64(x)
	case bool: return 1 if x else 0
	}
	return 0
}
float :: proc(v: Value) -> f64 {
	#partial switch x in v {
	case f64: return x
	case i64: return f64(x)
	case u64: return f64(x)
	}
	return 0
}

// Decodes every remaining argument of m.
read_all :: proc(m: ^Message) -> []Value {
	out := make([dynamic]Value, context.temp_allocator)
	for sd.message_at_end(m, 0) == 0 {
		v, ok := read_value(m)
		if !ok do break
		append(&out, v)
	}
	return out[:]
}

@(private)
read_value :: proc(m: ^Message) -> (Value, bool) {
	t: c.char
	contents: cstring
	if sd.message_peek_type(m, &t, &contents) <= 0 do return nil, false
	switch u8(t) {
	case 'y':
		x: u8; sd.message_read_basic(m, 'y', &x); return u64(x), true
	case 'b':
		x: c.int; sd.message_read_basic(m, 'b', &x); return x != 0, true
	case 'n':
		x: i16; sd.message_read_basic(m, 'n', &x); return i64(x), true
	case 'q':
		x: u16; sd.message_read_basic(m, 'q', &x); return u64(x), true
	case 'i', 'h':
		x: i32; sd.message_read_basic(m, t, &x); return i64(x), true
	case 'u':
		x: u32; sd.message_read_basic(m, 'u', &x); return u64(x), true
	case 'x':
		x: i64; sd.message_read_basic(m, 'x', &x); return x, true
	case 't':
		x: u64; sd.message_read_basic(m, 't', &x); return x, true
	case 'd':
		x: f64; sd.message_read_basic(m, 'd', &x); return x, true
	case 's', 'o', 'g':
		x: cstring; sd.message_read_basic(m, t, &x)
		return strings.clone_from_cstring(x, context.temp_allocator), true
	case 'v':
		if sd.message_enter_container(m, 'v', contents) < 0 do return nil, false
		v, ok := read_value(m)
		sd.message_exit_container(m)
		return v, ok
	case 'a':
		if contents == "y" {
			ptr: rawptr
			n: c.size_t
			sd.message_read_array(m, 'y', &ptr, &n)
			return ([^]u8)(ptr)[:n], true // points into the message; valid during the callback
		}
		if sd.message_enter_container(m, 'a', contents) < 0 do return nil, false
		defer sd.message_exit_container(m)
		if len(contents) > 0 && (cast([^]u8)contents)[0] == '{' {
			pairs := make([dynamic]Pair, context.temp_allocator)
			inner := strings.clone_from_cstring(contents, context.temp_allocator)
			inner_c := strings.clone_to_cstring(inner[1:len(inner) - 1], context.temp_allocator)
			for sd.message_enter_container(m, 'e', inner_c) > 0 {
				k, _ := read_value(m)
				v, _ := read_value(m)
				append(&pairs, Pair{k, v})
				sd.message_exit_container(m)
			}
			return Dict(pairs[:]), true
		}
		items := make([dynamic]Value, context.temp_allocator)
		for sd.message_at_end(m, 0) == 0 {
			v, ok := read_value(m)
			if !ok do break
			append(&items, v)
		}
		return items[:], true
	case 'r', '(':
		if sd.message_enter_container(m, 'r', contents) < 0 do return nil, false
		defer sd.message_exit_container(m)
		items := make([dynamic]Value, context.temp_allocator)
		for sd.message_at_end(m, 0) == 0 {
			v, ok := read_value(m)
			if !ok do break
			append(&items, v)
		}
		return items[:], true
	}
	sd.message_skip(m, nil)
	return nil, true
}

// ---------------------------------------------------------------------------
// Building messages
// ---------------------------------------------------------------------------

Variant :: struct {
	sig: cstring, // "s", "b", "i", "u", "d", ...
	val: any,
}

// Adds values by their Odin type: string -> s, bool -> b, i32 -> i,
// u32 -> u, i64 -> x, u64 -> t, f64 -> d, u8 -> y, Variant -> v.
add :: proc(m: ^Message, args: ..any) {
	for a in args do add_one(m, a)
}

@(private)
add_one :: proc(m: ^Message, a: any) {
	switch x in a {
	case string:
		cs := strings.clone_to_cstring(x, context.temp_allocator)
		sd.message_append_basic(m, 's', rawptr(cs))
	case cstring:
		sd.message_append_basic(m, 's', rawptr(x))
	case bool:
		v := c.int(1 if x else 0); sd.message_append_basic(m, 'b', &v)
	case i32:
		v := x; sd.message_append_basic(m, 'i', &v)
	case u32:
		v := x; sd.message_append_basic(m, 'u', &v)
	case int:
		v := i32(x); sd.message_append_basic(m, 'i', &v)
	case i64:
		v := x; sd.message_append_basic(m, 'x', &v)
	case u64:
		v := x; sd.message_append_basic(m, 't', &v)
	case f64:
		v := x; sd.message_append_basic(m, 'd', &v)
	case u8:
		v := x; sd.message_append_basic(m, 'y', &v)
	case Variant:
		sd.message_open_container(m, 'v', x.sig)
		add_one(m, x.val)
		sd.message_close_container(m)
	case Object_Path:
		cs := strings.clone_to_cstring(string(x), context.temp_allocator)
		sd.message_append_basic(m, 'o', rawptr(cs))
	case:
		fmt.eprintfln("dbus: can't append %v", a.id)
	}
}

Object_Path :: distinct string

open :: proc(m: ^Message, type: u8, contents: cstring) {sd.message_open_container(m, c.char(type), contents)}
close :: proc(m: ^Message) {sd.message_close_container(m)}

// Adds `as` (an array of strings).
add_strings :: proc(m: ^Message, ss: []string) {
	open(m, 'a', "s")
	for s in ss do add(m, s)
	close(m)
}

// ---------------------------------------------------------------------------
// Buses
// ---------------------------------------------------------------------------

@(private) session_bus, system_bus: ^Bus

session :: proc() -> ^Bus {
	if session_bus == nil do session_bus = connect(true)
	return session_bus
}
system :: proc() -> ^Bus {
	if system_bus == nil do system_bus = connect(false)
	return system_bus
}

@(private)
connect :: proc(user: bool) -> ^Bus {
	raw: ^sd.Bus
	r := sd.open_user(&raw) if user else sd.open_system(&raw)
	if r < 0 {
		fmt.eprintfln("dbus: cannot open the %s bus (%d)", "session" if user else "system", r)
		return nil
	}
	b := new(Bus)
	b.raw = raw
	b.watch = shell.watch_fd(linux.Fd(sd.get_fd(raw)), bus_readable, b)
	tfd, terr := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
	if terr == nil {
		b.timer = tfd
		b.timer_watch = shell.watch_fd(tfd, bus_timer, b)
	}
	name: cstring
	if sd.get_unique_name(raw, &name) >= 0 do b.name = strings.clone_from_cstring(name)
	settle(b)
	return b
}

@(private)
bus_readable :: proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {
	dispatch(cast(^Bus)w.user)
}

@(private)
bus_timer :: proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {
	b := cast(^Bus)w.user
	exp: [8]u8
	linux.read(b.timer, exp[:])
	dispatch(b)
}

// Runs the callbacks of everything received. Only ever called from the event
// loop: callbacks change the services' lists, so running them inside call()
// would pull data out from under the code (e.g. a menu being drawn) that made
// the call.
@(private)
dispatch :: proc(b: ^Bus) {
	for sd.process(b.raw, nil) > 0 {}
	if sd.is_open(b.raw) <= 0 {
		// the bus went away; keep polling its fd and the loop would spin
		fmt.eprintln("dbus: connection lost")
		shell.unwatch(b.watch)
		shell.unwatch(b.timer_watch)
		if b.timer > 0 do linux.close(b.timer)
		b.watch, b.timer_watch, b.timer = nil, nil, 0
		return
	}
	settle(b)
}

// Writes what is pending, and arms the timer for what the fd won't wake us
// for: messages already queued inside sd-bus, and calls timing out.
@(private)
settle :: proc(b: ^Bus) {
	sd.flush(b.raw)
	if b.timer <= 0 do return
	usec: u64
	spec: linux.ITimer_Spec // zero: disarmed
	if sd.get_timeout(b.raw, &usec) > 0 && usec != max(u64) {
		spec.value = {time_sec = uint(usec / 1e6), time_nsec = uint(usec % 1e6) * 1000}
		if usec == 0 do spec.value.time_nsec = 1 // now
	}
	linux.timerfd_settime(b.timer, {.ABSTIME}, &spec, nil)
}

// ---------------------------------------------------------------------------
// Calls
// ---------------------------------------------------------------------------

Reply :: struct {
	args:  []Value,
	error: string, // "" on success, else the D-Bus error name: message
	user:  rawptr,
}

method_call :: proc(b: ^Bus, dest, path, iface, member: string) -> ^Message {
	if b == nil do return nil
	m: ^Message
	t := context.temp_allocator
	sd.message_new_method_call(b.raw, &m,
		strings.clone_to_cstring(dest, t), strings.clone_to_cstring(path, t),
		strings.clone_to_cstring(iface, t) if iface != "" else nil, strings.clone_to_cstring(member, t))
	return m
}

@(private)
Pending :: struct {
	cb:   proc(r: Reply),
	user: rawptr,
}

// Sends m (consumed). cb runs with the reply, later, from the event loop; nil
// to not wait for one. If the call can't be sent, cb runs right away with an
// error, so what `user` points to is always handed back.
call :: proc(b: ^Bus, m: ^Message, cb: proc(r: Reply) = nil, user: rawptr = nil, timeout_usec: u64 = 0) {
	if b == nil || m == nil {
		if m != nil do sd.message_unref(m)
		if cb != nil do cb({error = "not connected", user = user})
		return
	}
	failed := false
	if cb == nil {
		sd.send(b.raw, m, nil)
	} else {
		p := new(Pending)
		p^ = {cb = cb, user = user}
		if sd.call_async(b.raw, nil, m, call_done, p, timeout_usec) < 0 {
			free(p)
			failed = true
		}
	}
	sd.message_unref(m)
	settle(b)
	if failed do cb({error = "could not send the call", user = user})
}

@(private)
call_done :: proc "c" (m: ^Message, userdata: rawptr, ret_error: ^sd.Error) -> c.int {
	context = shell.default_context()
	p := cast(^Pending)userdata
	r := Reply{user = p.user}
	if e := sd.message_get_error(m); e != nil && e.name != nil {
		r.error = fmt.tprintf("%s: %s", e.name, e.message)
	} else {
		r.args = read_all(m)
	}
	cb := p.cb
	free(p)
	cb(r)
	return 0
}

// Properties.GetAll -> cb gets args[0] as a Dict.
get_all :: proc(b: ^Bus, dest, path, iface: string, cb: proc(r: Reply), user: rawptr = nil) {
	m := method_call(b, dest, path, "org.freedesktop.DBus.Properties", "GetAll")
	add(m, iface)
	call(b, m, cb, user)
}

get_property :: proc(b: ^Bus, dest, path, iface, name: string, cb: proc(r: Reply), user: rawptr = nil) {
	m := method_call(b, dest, path, "org.freedesktop.DBus.Properties", "Get")
	add(m, iface, name)
	call(b, m, cb, user)
}

set_property :: proc(b: ^Bus, dest, path, iface, name: string, value: Variant, cb: proc(r: Reply) = nil) {
	m := method_call(b, dest, path, "org.freedesktop.DBus.Properties", "Set")
	add(m, iface, name, value)
	call(b, m, cb)
}

// ---------------------------------------------------------------------------
// Signals
// ---------------------------------------------------------------------------

Signal :: struct {
	sender, path, iface, member: string,
	args: []Value,
	user: rawptr,
}

Subscription :: struct {
	slot: ^sd.Slot,
	cb:   proc(s: Signal),
	user: rawptr,
}

// Match rule, e.g. "type='signal',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path='/x'".
subscribe :: proc(b: ^Bus, rule: string, cb: proc(s: Signal), user: rawptr = nil) -> ^Subscription {
	if b == nil do return nil
	s := new(Subscription)
	s^ = {cb = cb, user = user}
	if sd.add_match(b.raw, &s.slot, strings.clone_to_cstring(rule, context.temp_allocator), signal_received, s) < 0 {
		free(s)
		return nil
	}
	settle(b)
	return s
}

unsubscribe :: proc(s: ^Subscription) {
	if s == nil do return
	sd.slot_unref(s.slot)
	free(s)
}

@(private)
signal_received :: proc "c" (m: ^Message, userdata: rawptr, ret_error: ^sd.Error) -> c.int {
	context = shell.default_context()
	s := cast(^Subscription)userdata
	s.cb({
		sender = cs(sd.message_get_sender(m)), path = cs(sd.message_get_path(m)),
		iface = cs(sd.message_get_interface(m)), member = cs(sd.message_get_member(m)),
		args = read_all(m), user = s.user,
	})
	return 0
}

@(private)
cs :: proc(s: cstring) -> string {
	return strings.clone_from_cstring(s, context.temp_allocator) if s != nil else ""
}

// Watches PropertiesChanged of one object; cb gets args {iface, changed Dict, invalidated}.
watch_properties :: proc(b: ^Bus, sender, path: string, cb: proc(s: Signal), user: rawptr = nil) -> ^Subscription {
	rule := fmt.tprintf("type='signal',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path='%s'%s", path,
		fmt.tprintf(",sender='%s'", sender) if sender != "" else "")
	return subscribe(b, rule, cb, user)
}

emit :: proc(b: ^Bus, path, iface, member: string, build: proc(m: ^Message, user: rawptr) = nil, user: rawptr = nil) {
	if b == nil do return
	m: ^Message
	t := context.temp_allocator
	sd.message_new_signal(b.raw, &m, strings.clone_to_cstring(path, t), strings.clone_to_cstring(iface, t), strings.clone_to_cstring(member, t))
	if build != nil do build(m, user)
	sd.send(b.raw, m, nil)
	sd.message_unref(m)
	settle(b)
}

// ---------------------------------------------------------------------------
// Serving objects
// ---------------------------------------------------------------------------

Request :: struct {
	sender, path, iface, member: string,
	args: []Value,
	user: rawptr,
	msg:  ^Message,
	bus:  ^Bus,
}

Object :: struct {
	slot: ^sd.Slot,
	cb:   proc(r: ^Request) -> bool, // return false: not handled (UnknownMethod)
	user: rawptr,
	bus:  ^Bus,
}

// Handles method calls to `path` (and below it, with subtree).
serve :: proc(b: ^Bus, path: string, cb: proc(r: ^Request) -> bool, user: rawptr = nil, subtree := false) -> ^Object {
	if b == nil do return nil
	o := new(Object)
	o^ = {cb = cb, user = user, bus = b}
	p := strings.clone_to_cstring(path, context.temp_allocator)
	r := sd.add_fallback(b.raw, &o.slot, p, object_call, o) if subtree else sd.add_object(b.raw, &o.slot, p, object_call, o)
	if r < 0 {
		free(o)
		return nil
	}
	return o
}

@(private)
object_call :: proc "c" (m: ^Message, userdata: rawptr, ret_error: ^sd.Error) -> c.int {
	context = shell.default_context()
	o := cast(^Object)userdata
	r := Request {
		sender = cs(sd.message_get_sender(m)), path = cs(sd.message_get_path(m)),
		iface = cs(sd.message_get_interface(m)), member = cs(sd.message_get_member(m)),
		args = read_all(m), user = o.user, msg = m, bus = o.bus,
	}
	return 1 if o.cb(&r) else 0
}

// Start a reply to r; append the return values, then reply_send.
reply_begin :: proc(r: ^Request) -> ^Message {
	m: ^Message
	sd.message_new_method_return(r.msg, &m)
	return m
}

reply_send :: proc(r: ^Request, m: ^Message) {
	sd.send(r.bus.raw, m, nil)
	sd.message_unref(m)
	sd.flush(r.bus.raw)
}

// An empty reply.
reply_ok :: proc(r: ^Request) {
	reply_send(r, reply_begin(r))
}

reply_error :: proc(r: ^Request, name, text: string) {
	t := context.temp_allocator
	e := sd.Error{name = strings.clone_to_cstring(name, t), message = strings.clone_to_cstring(text, t)}
	m: ^Message
	sd.message_new_method_error(r.msg, &m, &e)
	sd.send(r.bus.raw, m, nil)
	sd.message_unref(m)
	sd.flush(r.bus.raw)
}

// Owns a well-known name. Fails if someone else has it.
request_name :: proc(b: ^Bus, name: string, replace := false) -> bool {
	if b == nil do return false
	flags: u64 = sd.NAME_REPLACE_EXISTING if replace else 0
	r := sd.request_name(b.raw, strings.clone_to_cstring(name, context.temp_allocator), flags)
	settle(b)
	return r >= 0
}

release_name :: proc(b: ^Bus, name: string) {
	if b == nil do return
	sd.release_name(b.raw, strings.clone_to_cstring(name, context.temp_allocator))
	settle(b)
}

// Is `name` owned by anyone? (async)
name_has_owner :: proc(b: ^Bus, name: string, cb: proc(r: Reply), user: rawptr = nil) {
	m := method_call(b, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner")
	add(m, name)
	call(b, m, cb, user)
}
