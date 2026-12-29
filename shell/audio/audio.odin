// audio — output and input devices, volume and mute, through `pactl`
// (PulseAudio, or PipeWire's pipewire-pulse). Follows `pactl subscribe`.
//
//   audio.start()
//   s := audio.default_sink()   // s.volume 0..1.5, s.mute
//   audio.set_volume(.Sink, s.name, 0.5)
package audio

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

import shell ".."

Kind :: enum {Sink, Source}

Device :: struct {
	name:        string,
	description: string,
	icon:        string, // device.icon_name
	volume:      f32,    // 1 = 100 %
	mute:        bool,
	available:   bool,   // false: e.g. an HDMI output with nothing plugged in
}

State :: struct {
	ready:          bool,
	sinks:          [dynamic]Device,
	sources:        [dynamic]Device, // without monitors
	default_sink:   string,
	default_source: string,
	recording:      [dynamic]string, // apps capturing from a microphone (privacy)
}

state: State

@(private) svc: struct {
	changed: proc(),
	pending: bool,
	sub:     ^shell.Process,
}

start :: proc(changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	refresh()
	follow()
}

default_sink :: proc() -> ^Device {return find(.Sink, state.default_sink)}
default_source :: proc() -> ^Device {return find(.Source, state.default_source)}

find :: proc(k: Kind, name: string) -> ^Device {
	list := &state.sinks if k == .Sink else &state.sources
	for &d in list do if d.name == name do return &d
	return nil
}

set_volume :: proc(k: Kind, name: string, v: f32) {
	if d := find(k, name); d != nil do d.volume = v // show it right away
	pct := fmt.tprintf("%d%%", int(max(v, 0) * 100 + 0.5))
	shell.exec("pactl", "set-sink-volume" if k == .Sink else "set-source-volume", name, pct)
}

// Relative change, in fractions (0.05 = +5 %), clamped to 0..max.
change_volume :: proc(k: Kind, delta: f32, max_v: f32 = 1) {
	d := default_sink() if k == .Sink else default_source()
	if d == nil do return
	set_volume(k, d.name, clamp(d.volume + delta, 0, max_v))
}

toggle_mute :: proc(k: Kind, name: string = "") {
	n := name
	if n == "" do n = state.default_sink if k == .Sink else state.default_source
	if d := find(k, n); d != nil do d.mute = !d.mute
	shell.exec("pactl", "set-sink-mute" if k == .Sink else "set-source-mute", n, "toggle")
}

set_mute :: proc(k: Kind, mute: bool) {
	n := state.default_sink if k == .Sink else state.default_source
	if d := find(k, n); d != nil do d.mute = mute // show it right away
	shell.exec("pactl", "set-sink-mute" if k == .Sink else "set-source-mute", n, "1" if mute else "0")
}

set_default :: proc(k: Kind, name: string, post_cmd := "") {
	shell.exec("pactl", "set-default-sink" if k == .Sink else "set-default-source", name)
	if post_cmd != "" do shell.exec_shell(post_cmd)
}

// ---------------------------------------------------------------------------

@(private)
follow :: proc() {
	// pactl ignores SIGPIPE, so it would outlive a crashed or killed bar;
	// setpriv has the kernel end it with us.
	svc.sub = shell.process_run({"setpriv", "--pdeathsig", "TERM", "pactl", "subscribe"}, proc(p: ^shell.Process, line: string) {
		// Event 'change' on sink #56 / server / source-output ...
		if !strings.contains(line, "client") do schedule()
	}, proc(p: ^shell.Process, code: int) {
		svc.sub = nil
		// the sound server went away (restart): try again in a while
		shell.later(3 * time.Second, proc(_: rawptr) {
			refresh()
			follow()
		})
	})
}

@(private)
schedule :: proc() {
	if svc.pending do return
	svc.pending = true
	shell.later(60 * time.Millisecond, proc(_: rawptr) {
		svc.pending = false
		refresh()
	})
}

@(private)
refresh :: proc() {
	shell.run_capture({"pactl", "-f", "json", "list", "sinks"}, proc(out: string, code: int, user: rawptr) {
		parse_devices(&state.sinks, out)
		done()
	})
	shell.run_capture({"pactl", "-f", "json", "list", "sources"}, proc(out: string, code: int, user: rawptr) {
		parse_devices(&state.sources, out)
		done()
	})
	shell.run_capture({"pactl", "-f", "json", "list", "source-outputs"}, proc(out: string, code: int, user: rawptr) {
		parse_recording(out)
		done()
	})
	shell.run_capture({"pactl", "get-default-sink"}, proc(out: string, code: int, user: rawptr) {
		delete(state.default_sink)
		state.default_sink = strings.clone(strings.trim_space(out))
		done()
	})
	shell.run_capture({"pactl", "get-default-source"}, proc(out: string, code: int, user: rawptr) {
		delete(state.default_source)
		state.default_source = strings.clone(strings.trim_space(out))
		done()
	})
}

@(private)
done :: proc() {
	state.ready = true
	svc.changed()
}

@(private)
parse_devices :: proc(list: ^[dynamic]Device, out: string) {
	v, err := json.parse_string(out, .JSON, true, context.temp_allocator)
	if err != nil do return
	arr, ok := v.(json.Array)
	if !ok do return
	for d in list do free_device(d)
	clear(list)
	for item in arr {
		o := item.(json.Object) or_continue
		name := str(o["name"])
		if strings.has_suffix(name, ".monitor") do continue
		props, _ := o["properties"].(json.Object)
		d := Device {
			name        = strings.clone(name),
			description = strings.clone(str(o["description"])),
			icon        = strings.clone(str(props["device.icon_name"])),
			mute        = bool_of(o["mute"]),
			available   = true,
		}
		// average of the channels
		if vols, ok := o["volume"].(json.Object); ok {
			sum: f32
			n: int
			for _, ch in vols {
				cho := ch.(json.Object) or_continue
				pct := strings.trim_suffix(str(cho["value_percent"]), "%")
				p, _ := strconv.parse_f32(pct)
				sum += p / 100
				n += 1
			}
			if n > 0 do d.volume = sum / f32(n)
		}
		active := str(o["active_port"])
		if ports, ok := o["ports"].(json.Array); ok && active != "" {
			for pv in ports {
				po := pv.(json.Object) or_continue
				if str(po["name"]) == active do d.available = str(po["availability"]) != "not available"
			}
		}
		append(list, d)
	}
}

@(private)
parse_recording :: proc(out: string) {
	for s in state.recording do delete(s)
	clear(&state.recording)
	v, err := json.parse_string(out, .JSON, true, context.temp_allocator)
	if err != nil do return
	arr, _ := v.(json.Array)
	for item in arr {
		o := item.(json.Object) or_continue
		props, _ := o["properties"].(json.Object)
		// peak meters of volume controls (pavucontrol) are not recordings
		if strings.contains(str(props["media.name"]), "Peak detect") do continue
		app := str(props["application.name"])
		if app == "" do app = str(props["node.name"])
		append(&state.recording, strings.clone(app))
	}
}

@(private)
free_device :: proc(d: Device) {
	delete(d.name)
	delete(d.description)
	delete(d.icon)
}

@(private) str :: proc(v: json.Value) -> string {s, _ := v.(json.String); return s}
@(private) bool_of :: proc(v: json.Value) -> bool {b, _ := v.(json.Boolean); return b}
