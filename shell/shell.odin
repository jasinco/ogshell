// shell — a small toolkit for writing Wayland desktop shells in Odin,
// in the spirit of Quickshell: you write the config as code, the toolkit
// does Wayland, input, rendering and the event loop.
//
//   shell.run({
//       app_id        = "ogbar",
//       font          = "Noto Sans:weight=medium", font_size = 13,
//       setup         = proc() { ... start services, timers ... },
//       output_added  = proc(o: ^shell.Output) { shell.window_open({...}) },
//       ipc           = proc(args: []string) -> string { ... },
//   })
//
// What it gives you:
//   - Outputs (screens) as they come and go           output.odin
//   - Layer-shell windows (bars, panels, overlays)    window.odin
//     and xdg popups anchored to them, with grabs
//   - Pointer, scroll and keyboard input (xkb)        input.odin
//   - microui for widgets, drawn by ThorVG (shapes)   render.odin
//     and fcft (text, with font fallback)             text.odin
//   - Timers, child processes, fd watches             sources.odin
//   - An IPC socket: `<app> msg <args...>`            ipc.odin
//
// Everything runs on one thread. Callbacks may open and close windows,
// start and stop timers and processes; anything closed is freed at the end
// of the loop iteration, so pointers stay valid until the callback returns.
package shell

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

import mu "vendor:microui"

import fcft "../bindings/fcft"
import tvg "../bindings/thorvg"
import wl "../deps/odin-wayland"
import wp "../deps/odin-wayland/wp"
import xdg "../deps/odin-wayland/xdg"
import "../protocols/extlock"
import wlr "../protocols/wlr"
import wpcs "../protocols/wpcs"
import wpfs "../protocols/wpfs"
import zwpii "../protocols/zwpii"
import "../protocols/zwpti"

Config :: struct {
	app_id:         string, // default layer namespace and IPC socket name
	font:           string, // fontconfig pattern of the default font
	font_size:      f32,    // logical px

	// Called once after Wayland is up, before any output is announced.
	setup:          proc(),
	// Called for every output, the ones present at startup included.
	output_added:   proc(o: ^Output),
	// Called before an output goes away. Windows on it are closed for you.
	output_removed: proc(o: ^Output),
	// `<app> msg a b c` calls this with {"a", "b", "c"}; the result is
	// printed by the client. Built in: "quit" (unless no_quit), "ping".
	ipc:            proc(args: []string) -> string,
	no_quit:        bool,
	// Called once when the loop ends.
	shutdown:       proc(),
}

// A file descriptor the loop polls for you.
Watch :: struct {
	fd:       linux.Fd,
	events:   linux.Fd_Poll_Events,
	callback: proc(w: ^Watch, revents: linux.Fd_Poll_Events),
	user:     rawptr,
	dead:     bool,
}

@(private)
Shell :: struct {
	cfg:          Config,
	ctx:          runtime.Context,
	running:      bool,
	trim_pending: bool, // see trim_later

	display:      ^wl.display,
	registry:     ^wl.registry,
	compositor:   ^wl.compositor,
	shm:          ^wl.shm,
	layer_shell:  ^wlr.layer_shell_v1,
	wm_base:      ^xdg.wm_base,
	viewporter:   ^wp.viewporter,
	frac_mgr:     ^wpfs.fractional_scale_manager_v1,
	cursor_mgr:   ^wpcs.cursor_shape_manager_v1,
	idle_mgr:     ^zwpii.idle_inhibit_manager_v1,
	text_input_mgr: ^zwpti.text_input_manager_v3,
	lock_mgr:     ^extlock.session_lock_manager_v1,
	lock:         Lock,

	seat:         Seat,
	outputs:      [dynamic]^Output,
	windows:      [dynamic]^Window,
	watches:      [dynamic]^Watch,
	processes:    [dynamic]^Process,
	signal_pipe:  [2]linux.Fd,

	canvas:       tvg.Canvas,
	shaping:      bool, // fcft has HarfBuzz text-run shaping
	default_font: ^Font_Spec,
	cur_scale120: u32,  // scale of the window being laid out / drawn
}

@(private)
S: Shell

// ---------------------------------------------------------------------------
// Public helpers
// ---------------------------------------------------------------------------

watch_fd :: proc(fd: linux.Fd, callback: proc(w: ^Watch, revents: linux.Fd_Poll_Events), user: rawptr = nil, events: linux.Fd_Poll_Events = {.IN}) -> ^Watch {
	w := new(Watch)
	w^ = {fd = fd, events = events, callback = callback, user = user}
	append(&S.watches, w)
	return w
}

// Stops polling. Does not close the fd.
unwatch :: proc(w: ^Watch) {
	if w != nil do w.dead = true
}

// Ask every window to draw again (e.g. when a service's data changed).
redraw_all :: proc() {
	for w in S.windows do w.dirty = true
}

quit :: proc() {
	S.running = false
}

outputs :: proc() -> []^Output {
	return S.outputs[:]
}

windows :: proc() -> []^Window {
	return S.windows[:]
}

// The context the shell runs callbacks with (for "c" callbacks of C libraries).
default_context :: proc "contextless" () -> runtime.Context {
	return S.ctx
}

app_id :: proc() -> string {
	return S.cfg.app_id
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

@(private)
registry_global :: proc "c" (data: rawptr, reg: ^wl.registry, name: u32, iface: cstring, version: u32) {
	context = S.ctx
	switch iface {
	case wl.compositor_interface.name:
		S.compositor = cast(^wl.compositor)wl.registry_bind(reg, name, &wl.compositor_interface, min(version, 4))
	case wl.shm_interface.name:
		S.shm = cast(^wl.shm)wl.registry_bind(reg, name, &wl.shm_interface, 1)
	case wl.seat_interface.name:
		if S.seat.seat == nil {
			// v5: every pointer/keyboard event up to v5 has a handler.
			S.seat.seat = cast(^wl.seat)wl.registry_bind(reg, name, &wl.seat_interface, min(version, 5))
			wl.seat_add_listener(S.seat.seat, &seat_listener, nil)
		}
	case wl.output_interface.name:
		output_bind(reg, name, version)
	case wlr.layer_shell_v1_interface.name:
		S.layer_shell = cast(^wlr.layer_shell_v1)wl.registry_bind(reg, name, &wlr.layer_shell_v1_interface, min(version, 4))
	case xdg.wm_base_interface.name:
		S.wm_base = cast(^xdg.wm_base)wl.registry_bind(reg, name, &xdg.wm_base_interface, 1)
		xdg.wm_base_add_listener(S.wm_base, &wm_base_listener, nil)
	case wp.viewporter_interface.name:
		S.viewporter = cast(^wp.viewporter)wl.registry_bind(reg, name, &wp.viewporter_interface, 1)
	case wpfs.fractional_scale_manager_v1_interface.name:
		S.frac_mgr = cast(^wpfs.fractional_scale_manager_v1)wl.registry_bind(reg, name, &wpfs.fractional_scale_manager_v1_interface, 1)
	case zwpii.idle_inhibit_manager_v1_interface.name:
		S.idle_mgr = cast(^zwpii.idle_inhibit_manager_v1)wl.registry_bind(reg, name, &zwpii.idle_inhibit_manager_v1_interface, 1)
	case zwpti.text_input_manager_v3_interface.name:
		S.text_input_mgr = cast(^zwpti.text_input_manager_v3)wl.registry_bind(reg, name, &zwpti.text_input_manager_v3_interface, 1)
	case extlock.session_lock_manager_v1_interface.name:
		S.lock_mgr = cast(^extlock.session_lock_manager_v1)wl.registry_bind(reg, name, &extlock.session_lock_manager_v1_interface, 1)
	case wpcs.cursor_shape_manager_v1_interface.name:
		S.cursor_mgr = cast(^wpcs.cursor_shape_manager_v1)wl.registry_bind(reg, name, &wpcs.cursor_shape_manager_v1_interface, 1)
	}
}

@(private)
registry_global_remove :: proc "c" (data: rawptr, reg: ^wl.registry, name: u32) {
	context = S.ctx
	output_global_removed(name)
}

@(private)
registry_listener := wl.registry_listener {
	global        = registry_global,
	global_remove = registry_global_remove,
}

@(private)
wm_base_ping :: proc "c" (data: rawptr, b: ^xdg.wm_base, serial: u32) {
	xdg.wm_base_pong(b, serial)
}

@(private)
wm_base_listener := xdg.wm_base_listener {
	ping = wm_base_ping,
}

// ---------------------------------------------------------------------------
// Run
// ---------------------------------------------------------------------------

// Runs the shell until quit() (0) or the compositor goes away (1). Returns an
// exit code. If the program was started as `<app> msg ...`, acts as the IPC client.
run :: proc(cfg: Config) -> int {
	S.cfg = cfg
	S.ctx = context
	if S.cfg.app_id == "" do S.cfg.app_id = "shell"
	if S.cfg.font == "" do S.cfg.font = "sans-serif"
	if S.cfg.font_size == 0 do S.cfg.font_size = 13
	S.cur_scale120 = 120

	if len(os.args) >= 2 && os.args[1] == "msg" {
		return ipc_client(os.args[2:])
	}

	if !init() do return 1
	if !ipc_listen() do return 1
	catch_signals()
	profile_start()
	anim_init()
	S.running = true // before setup, which may already quit()
	if S.cfg.setup != nil do S.cfg.setup()

	// Outputs' first `done` (and so output_added) arrives here.
	wl.display_roundtrip(S.display)

	loop()
	lost := S.running // not quit(): the compositor went away, or cut us off
	exit_drain()

	if S.cfg.shutdown != nil do S.cfg.shutdown()
	cleanup()
	return 1 if lost else 0
}

// SIGTERM, SIGINT and SIGHUP end the loop, so cleanup runs and helper
// processes are stopped. A handler and a pipe rather than a signalfd: that
// needs the signals blocked, which programs we start would inherit.
@(private)
catch_signals :: proc() {
	if linux.pipe2(&S.signal_pipe, {.CLOEXEC, .NONBLOCK}) != nil do return
	watch_fd(S.signal_pipe[0], proc(w: ^Watch, rev: linux.Fd_Poll_Events) {quit()})
	// libc's sigaction, not core:sys/linux's: that one's return trampoline
	// crashes in unoptimised builds.
	for sig in ([]posix.Signal{.SIGTERM, .SIGINT, .SIGHUP}) {
		act: posix.sigaction_t
		act.sa_handler = proc "c" (sig: posix.Signal) {
			b := [1]u8{1}
			linux.write(S.signal_pipe[1], b[:])
		}
		posix.sigaction(sig, &act, nil)
	}
}

@(private)
init :: proc() -> bool {
	S.display = wl.display_connect(nil)
	if S.display == nil {
		fmt.eprintln("shell: cannot connect to the Wayland display")
		return false
	}
	S.registry = wl.display_get_registry(S.display)
	wl.registry_add_listener(S.registry, &registry_listener, nil)
	wl.display_roundtrip(S.display)
	if S.compositor == nil || S.shm == nil || S.layer_shell == nil {
		fmt.eprintln("shell: the compositor lacks wl_compositor, wl_shm or zwlr_layer_shell_v1")
		return false
	}

	text_input_create()

	// 0 threads: render synchronously on this thread.
	if tvg.engine_init(0) != .SUCCESS {
		fmt.eprintln("shell: thorvg engine_init failed")
		return false
	}
	// DEFAULT, not SMART_RENDER: every draw must paint everything added,
	// because fcft text is composited between ThorVG passes.
	S.canvas = tvg.swcanvas_create(.DEFAULT)

	if !fcft.init(.AUTO, false, .WARNING) {
		fmt.eprintln("shell: fcft_init failed")
		return false
	}
	S.shaping = i32(fcft.capabilities()) & i32(fcft.Capabilities.TEXT_RUN_SHAPING) != 0
	S.default_font = cast(^Font_Spec)font_create(S.cfg.font, S.cfg.font_size)
	return true
}

@(private)
loop :: proc() {
	wl_fd := linux.Fd(wl.display_get_fd(S.display))
	fds: [dynamic]linux.Poll_Fd
	defer delete(fds)

	run: for S.running {
		pending := false
		wait := i32(-1)
		for w in S.windows {
			if w.exiting {
				if w.dirty do w.dirty = !exit_draw(w)
				if left := exit_left(w); left == 0 do exit_end(w)
				else do wait = left if wait < 0 else min(wait, left)
			}
			if w.dead || !w.configured do continue
			if w.settle && !w.dirty {
				w.settle = false
				w.dirty = true
			}
			if !w.dirty do continue
			w.dirty = false
			if !window_draw(w) {
				w.dirty = true // no free buffer; wl_buffer.release wakes us
			} else if w.dirty || w.settle {
				pending = true
			}
		}
		reap()
		free_all(context.temp_allocator)
		if !S.running do break

		for wl.display_prepare_read(S.display) != 0 {
			if wl.display_dispatch_pending(S.display) < 0 do break run
			pending = true // it may have made a window dirty: draw before sleeping
		}
		wl.display_flush(S.display)

		clear(&fds)
		append(&fds, linux.Poll_Fd{fd = wl_fd, events = {.IN}})
		n := len(S.watches)
		for wt in S.watches[:n] {
			append(&fds, linux.Poll_Fd{fd = wt.fd if !wt.dead else -1, events = wt.events})
		}

		_, perr := linux.poll(fds[:], 0 if pending else wait)
		if perr != nil && perr != .EINTR {
			wl.display_cancel_read(S.display)
			break
		}
		if .IN in fds[0].revents {
			if wl.display_read_events(S.display) < 0 do break
		} else {
			wl.display_cancel_read(S.display)
			if fds[0].revents & {.HUP, .ERR} != {} do break
		}
		if wl.display_dispatch_pending(S.display) < 0 do break

		for i in 0 ..< n {
			wt := S.watches[i]
			rev := fds[i + 1].revents
			if wt.dead || rev == {} do continue
			wt.callback(wt, rev)
		}
	}
}

// Waits up to ms for the compositor, and handles what it sent; nothing else.
@(private)
wayland_wait :: proc(ms: i32) -> bool {
	for wl.display_prepare_read(S.display) != 0 {
		if wl.display_dispatch_pending(S.display) < 0 do return false
	}
	wl.display_flush(S.display)
	fd := [1]linux.Poll_Fd{{fd = linux.Fd(wl.display_get_fd(S.display)), events = {.IN}}}
	linux.poll(fd[:], ms)
	if .IN in fd[0].revents {
		if wl.display_read_events(S.display) < 0 do return false
	} else {
		wl.display_cancel_read(S.display)
		if fd[0].revents & {.HUP, .ERR} != {} do return false
	}
	return wl.display_dispatch_pending(S.display) >= 0
}

// Free what callbacks closed during this iteration.
@(private)
reap :: proc() {
	for i := len(S.windows) - 1; i >= 0; i -= 1 {
		w := S.windows[i]
		if !w.dead || w.exiting do continue
		ordered_remove(&S.windows, i)
		window_free(w)
		if S.running do trim_later()
	}
	for i := len(S.watches) - 1; i >= 0; i -= 1 {
		w := S.watches[i]
		if !w.dead do continue
		unordered_remove(&S.watches, i)
		free(w)
	}
	for i := len(S.outputs) - 1; i >= 0; i -= 1 {
		o := S.outputs[i]
		if !o.dead do continue
		ordered_remove(&S.outputs, i)
		output_free(o)
	}
}

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	@(private) malloc_trim :: proc(pad: uint) -> i32 ---
}

// A window can need many megabytes for a moment (the launcher decodes icons),
// and glibc keeps what is freed inside its heap. Give it back to the system,
// once, shortly after windows closed.
//
// ThorVG keeps window-sized buffers, for drawing translucent images, until it
// gets another target. A daemon with no window left would never set one, so
// give it a dummy; render() sets the real one before it draws.
@(private)
trim_later :: proc() {
	if S.trim_pending do return
	S.trim_pending = true
	later(time.Second, proc(_: rawptr) {
		S.trim_pending = false
		@(static) dummy: [1]u32
		tvg.swcanvas_set_target(S.canvas, &dummy[0], 1, 1, 1, .ARGB8888)
		malloc_trim(0)
	})
}

@(private)
cleanup :: proc() {
	for w in S.windows do window_close(w)
	processes_stop()
	reap()
	ipc_close()
	fonts_destroy()
	fcft.fini()
	tvg.canvas_destroy(S.canvas)
	tvg.engine_term()
	seat_destroy()
	wl.display_disconnect(S.display)
}

// microui's text callbacks run outside our own procs; keep a context handy.
@(private)
mu_ctx_init :: proc(ctx: ^mu.Context) {
	mu.init(ctx)
	ctx.text_width = mu_text_width
	ctx.text_height = mu_text_height
	ctx.style.font = mu.Font(S.default_font)
}
