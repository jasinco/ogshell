package shell

import "core:strings"

import wl "../deps/odin-wayland"

// A screen. Valid from output_added until output_removed returns.
Output :: struct {
	name:        string, // connector, e.g. "eDP-1"
	description: string,
	x, y:        i32,    // position in the compositor's global space
	width:       i32,    // current mode, device px
	height:      i32,
	scale:       i32,    // integer scale (fractional scale comes per surface)
	user:        rawptr, // yours

	wl:          ^wl.output,
	global:      u32,
	announced:   bool,
	dead:        bool,
}

output_by_name :: proc(name: string) -> ^Output {
	for o in S.outputs do if !o.dead && o.name == name do return o
	return nil
}

@(private)
output_bind :: proc(reg: ^wl.registry, name: u32, version: u32) {
	o := new(Output)
	o.global = name
	o.scale = 1
	// v4 has the name event; v3 has release.
	o.wl = cast(^wl.output)wl.registry_bind(reg, name, &wl.output_interface, min(version, 4))
	wl.output_add_listener(o.wl, &output_listener, o)
	append(&S.outputs, o)
}

@(private)
output_global_removed :: proc(name: u32) {
	for o in S.outputs {
		if o.global != name || o.dead do continue
		if o.announced && S.cfg.output_removed != nil do S.cfg.output_removed(o)
		for w in S.windows do if w.output == o do window_close(w)
		o.dead = true
	}
}

@(private)
output_free :: proc(o: ^Output) {
	if wl.proxy_get_version(cast(^wl.proxy)o.wl) >= 3 do wl.output_release(o.wl)
	else do wl.output_destroy(o.wl)
	delete(o.name)
	delete(o.description)
	free(o)
}

@(private)
output_geometry :: proc "c" (data: rawptr, out: ^wl.output, x, y, pw, ph: i32, sub: wl.output_subpixel, make, model: cstring, tr: wl.output_transform) {
	o := cast(^Output)data
	o.x, o.y = x, y
}
@(private)
output_mode :: proc "c" (data: rawptr, out: ^wl.output, flags: wl.output_mode, w, h, refresh: i32) {
	o := cast(^Output)data
	if i32(flags) & i32(wl.output_mode.current) != 0 do o.width, o.height = w, h
}
@(private)
output_done :: proc "c" (data: rawptr, out: ^wl.output) {
	context = S.ctx
	o := cast(^Output)data
	if o.announced || o.dead do return
	o.announced = true
	if S.cfg.output_added != nil do S.cfg.output_added(o)
	lock_window(o)
}
@(private)
output_scale :: proc "c" (data: rawptr, out: ^wl.output, factor: i32) {
	(cast(^Output)data).scale = factor
}
@(private)
output_name :: proc "c" (data: rawptr, out: ^wl.output, name: cstring) {
	context = S.ctx
	o := cast(^Output)data
	delete(o.name)
	o.name = strings.clone_from_cstring(name)
}
@(private)
output_description :: proc "c" (data: rawptr, out: ^wl.output, desc: cstring) {
	context = S.ctx
	o := cast(^Output)data
	delete(o.description)
	o.description = strings.clone_from_cstring(desc)
}

@(private)
output_listener := wl.output_listener {
	geometry    = output_geometry,
	mode        = output_mode,
	done        = output_done,
	scale       = output_scale,
	name        = output_name,
	description = output_description,
}
