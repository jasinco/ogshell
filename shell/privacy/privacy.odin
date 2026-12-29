// privacy — is a camera open? (Microphone use comes from shell/audio,
// screen sharing from shell/niri.)
//
// inotify reports every open and close of /dev/video*, so counting them
// tells whether a camera is held open. Devices already open at start are
// found once by scanning /proc (again only if the event queue overflows).
// Apps that probe cameras (open, then close) cost nothing. Nothing is polled.
//
//   privacy.start()
//   privacy.state.camera
package privacy

import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:time"

import shell ".."

State :: struct {
	camera: bool, // some process has a /dev/video* device open
}

state: State

@(private) svc: struct {
	changed: proc(),
	fd:      linux.Fd,
	pending: bool,
	opens:   int, // opens minus closes since the last scan
	base:    bool, // what the last scan found
}

start :: proc(changed: proc() = nil) {
	svc.changed = changed if changed != nil else shell.redraw_all
	fd, err := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if err != nil do return
	svc.fd = fd
	// new cameras (hotplug) appear in /dev
	linux.inotify_add_watch(fd, "/dev", {.CREATE})
	devs, derr := os.read_all_directory_by_path("/dev", context.temp_allocator)
	if derr == nil {
		for d in devs do if strings.has_prefix(d.name, "video") do watch_device(d.name)
	}
	shell.watch_fd(fd, on_events)
	scan()
}

@(private)
watch_device :: proc(name: string) {
	path := strings.clone_to_cstring(strings.concatenate({"/dev/", name}, context.temp_allocator), context.temp_allocator)
	linux.inotify_add_watch(svc.fd, path, {.OPEN, .CLOSE_WRITE, .CLOSE_NOWRITE})
}

@(private)
on_events :: proc(w: ^shell.Watch, rev: linux.Fd_Poll_Events) {
	buf: [4096]u8 = ---
	for {
		n, err := linux.read(svc.fd, buf[:])
		if err != nil || n <= 0 do break
		for off := 0; off + size_of(linux.Inotify_Event) <= n; {
			ev := cast(^linux.Inotify_Event)&buf[off]
			name_len := int(ev.len)
			if .OPEN in ev.mask do svc.opens += 1
			if .CLOSE_WRITE in ev.mask || .CLOSE_NOWRITE in ev.mask do svc.opens -= 1
			if .Q_OVERFLOW in ev.mask do svc.opens = -1 << 30 // lost count: rescan
			if .CREATE in ev.mask && name_len > 0 {
				raw := buf[off + size_of(linux.Inotify_Event):][:name_len]
				name := strings.trim_right_null(string(raw))
				if strings.has_prefix(name, "video") do watch_device(name)
			}
			off += size_of(linux.Inotify_Event) + name_len
		}
	}
	// opens and closes come in bursts (apps probe every device): settle first
	if svc.pending do return
	svc.pending = true
	shell.later(400 * time.Millisecond, proc(_: rawptr) {
		svc.pending = false
		was := state.camera
		switch {
		case svc.opens < -(1 << 20): // overflowed
			scan()
		case svc.opens < 0:
			// something open since before the last scan was closed; others may
			// still hold a camera, so look again
			scan()
		case:
			state.camera = svc.base || svc.opens > 0
		}
		if state.camera != was do svc.changed()
	})
}

// Looks through /proc/*/fd for open video devices. Only processes we may
// inspect (our own user's) are seen, which covers desktop apps.
@(private)
scan :: proc() {
	// what is queued happened before this scan: don't count it again
	drop: [4096]u8 = ---
	for {
		n, derr := linux.read(svc.fd, drop[:])
		if derr != nil || n <= 0 do break
	}
	svc.opens = 0
	svc.base = false
	defer svc.base = state.camera
	state.camera = false
	procs, err := os.read_all_directory_by_path("/proc", context.temp_allocator)
	if err != nil do return
	buf: [64]u8
	for p in procs {
		if len(p.name) == 0 || p.name[0] < '0' || p.name[0] > '9' do continue
		fd_dir := strings.concatenate({"/proc/", p.name, "/fd"}, context.temp_allocator)
		fds, ferr := os.read_all_directory_by_path(fd_dir, context.temp_allocator)
		if ferr != nil do continue
		for fd in fds {
			path := strings.concatenate({fd_dir, "/", fd.name}, context.temp_allocator)
			n, rerr := linux.readlink(strings.clone_to_cstring(path, context.temp_allocator), buf[:])
			if rerr != nil do continue
			if strings.has_prefix(string(buf[:n]), "/dev/video") {
				state.camera = true
				return
			}
		}
	}
}
