package shell

// Data sources: timers, child processes, files, unix sockets.
// They run on the shell's loop; call redraw_all()/window_redraw() from their
// callbacks when what you show has changed.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

// ---------------------------------------------------------------------------
// Timers
// ---------------------------------------------------------------------------

Timer :: struct {
	callback: proc(t: ^Timer),
	user:     rawptr,
	fd:       linux.Fd,
	watch:    ^Watch,
}

// Calls `callback` every `interval`. With align, ticks land on wall-clock
// multiples of the interval (a 1 s clock ticks exactly on the second).
// With repeat = false it fires once; it then stays allocated until timer_stop.
timer_start :: proc(interval: time.Duration, callback: proc(t: ^Timer), user: rawptr = nil, align := false, repeat := true) -> ^Timer {
	fd, err := linux.timerfd_create(.REALTIME if align else .MONOTONIC, {.CLOEXEC, .NONBLOCK})
	if err != nil do return nil
	t := new(Timer)
	t^ = {callback = callback, user = user, fd = fd}

	iv := max(i64(interval), 1)
	first := iv
	if align do first = iv - time.to_unix_nanoseconds(time.now()) % iv
	spec := linux.ITimer_Spec {
		value = {time_sec = uint(first / 1e9), time_nsec = uint(first % 1e9)},
	}
	if repeat do spec.interval = {time_sec = uint(iv / 1e9), time_nsec = uint(iv % 1e9)}
	linux.timerfd_settime(fd, {}, &spec, nil)
	t.watch = watch_fd(fd, timer_fire, t)
	return t
}

timer_stop :: proc(t: ^Timer) {
	if t == nil do return
	unwatch(t.watch)
	linux.close(t.fd)
	free(t)
}

@(private)
timer_fire :: proc(w: ^Watch, rev: linux.Fd_Poll_Events) {
	t := cast(^Timer)w.user
	exp: [8]u8
	linux.read(t.fd, exp[:])
	t.callback(t) // last: it may stop (free) the timer
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------

Process :: struct {
	on_line:   proc(p: ^Process, line: string), // each stdout line, without '\n'
	on_exit:   proc(p: ^Process, code: int),    // after the last line
	user:      rawptr,
	pid:       int,

	handle:    os.Process,
	out:       ^os.File,
	out_watch: ^Watch,
	pid_watch: ^Watch,
	buf:       [dynamic]u8,
	exited:    bool,
	code:      int,
}

// Runs argv[0] (looked up in PATH) and streams its stdout line by line.
// Pass nil for on_line to ignore the output. The Process is freed after
// on_exit returns. dir: working directory ("" = ours). stdin: at most 4 KB
// that the program can read there, followed by the end of the file.
process_run :: proc(argv: []string, on_line: proc(p: ^Process, line: string) = nil, on_exit: proc(p: ^Process, code: int) = nil, user: rawptr = nil, dir := "", stdin: []u8 = nil) -> ^Process {
	p := new(Process)
	p^ = {on_line = on_line, on_exit = on_exit, user = user}

	desc := os.Process_Desc{command = argv, working_dir = dir}
	wr: ^os.File
	if on_line != nil {
		r, w, err := os.pipe()
		if err != nil {
			free(p)
			return nil
		}
		p.out, wr = r, w
		desc.stdout = w
	}
	if len(stdin) > 0 {
		// A socket, not a pipe: it may be a password, and any program of the user
		// could open a pipe through /proc/<pid>/fd. Sockets can't be opened there.
		ends: [2]linux.Fd
		if linux.socketpair(.UNIX, .STREAM, .HOPOPT, &ends) == nil {
			for fd in ends do posix.fcntl(posix.FD(fd), .SETFD, i32(1)) // FD_CLOEXEC
			// it fits into the socket's buffer, so this doesn't wait for a reader
			sent := false
			if len(stdin) <= 4096 {
				n, werr := linux.send(ends[1], stdin, {.NOSIGNAL})
				sent = werr == nil && n == len(stdin)
			}
			linux.close(ends[1])
			if sent do desc.stdin = os.new_file(uintptr(ends[0]), "stdin")
			else do linux.close(ends[0])
		}
		if desc.stdin == nil {
			if wr != nil do os.close(wr)
			if p.out != nil do os.close(p.out)
			free(p)
			return nil
		}
	}
	h, err := os.process_start(desc)
	if wr != nil do os.close(wr)
	if desc.stdin != nil do os.close(desc.stdin)
	if err != nil {
		fmt.eprintfln("shell: cannot run %v: %v", argv, err)
		if p.out != nil do os.close(p.out)
		free(p)
		return nil
	}
	p.handle, p.pid = h, h.pid
	append(&S.processes, p)
	p.pid_watch = watch_fd(linux.Fd(h.handle), process_exited, p)
	if p.out != nil do p.out_watch = watch_fd(linux.Fd(os.fd(p.out)), process_readable, p)
	return p
}

// Runs argv and hands its whole stdout to cb when it exits.
run_capture :: proc(argv: []string, cb: proc(out: string, code: int, user: rawptr), user: rawptr = nil, dir := "", stdin: []u8 = nil) -> ^Process {
	Capture :: struct {
		buf:  [dynamic]u8,
		cb:   proc(out: string, code: int, user: rawptr),
		user: rawptr,
	}
	cap := new(Capture)
	cap^ = {cb = cb, user = user}
	p := process_run(argv, proc(p: ^Process, line: string) {
		cap := cast(^Capture)p.user
		append(&cap.buf, line)
		append(&cap.buf, '\n')
	}, proc(p: ^Process, code: int) {
		cap := cast(^Capture)p.user
		cap.cb(string(cap.buf[:]), code, cap.user)
		delete(cap.buf)
		free(cap)
	}, cap, dir, stdin)
	if p == nil {
		cb("", -1, user)
		free(cap)
	}
	return p
}

// Calls cb once after delay. Use it to debounce bursts of events.
later :: proc(delay: time.Duration, cb: proc(user: rawptr), user: rawptr = nil) {
	Later :: struct {
		cb:   proc(user: rawptr),
		user: rawptr,
	}
	l := new(Later)
	l^ = {cb, user}
	timer_start(delay, proc(t: ^Timer) {
		l := cast(^Later)t.user
		timer_stop(t)
		l.cb(l.user)
		free(l)
	}, l, repeat = false)
}

// Starts a program and forgets about it (it is reaped when it exits).
exec :: proc(argv: ..string) {
	process_run(argv)
}

// Runs a command line through /bin/sh.
exec_shell :: proc(cmdline: string) {
	process_run({"/bin/sh", "-c", cmdline})
}

process_kill :: proc(p: ^Process) {
	if p != nil && !p.exited do linux.kill(linux.Pid(p.pid), .SIGTERM) // not yet reaped, so the pid is still its
}

// At exit: stop the helpers whose output we were reading (`pactl subscribe`,
// custom modules); they would run on forever. Programs merely started with
// exec() are the user's and stay.
@(private)
processes_stop :: proc() {
	for p in S.processes do if p.on_line != nil do process_kill(p)
}

@(private)
process_readable :: proc(w: ^Watch, rev: linux.Fd_Poll_Events) {
	p := cast(^Process)w.user
	chunk: [4096]u8
	n, _ := linux.read(linux.Fd(os.fd(p.out)), chunk[:])
	if n > 0 {
		append(&p.buf, ..chunk[:n])
		start := 0
		for i in 0 ..< len(p.buf) {
			if p.buf[i] != '\n' do continue
			p.on_line(p, string(p.buf[start:i]))
			start = i + 1
		}
		remove_range(&p.buf, 0, start)
		return
	}
	// EOF (or error): last partial line, then done with stdout
	if len(p.buf) > 0 do p.on_line(p, string(p.buf[:]))
	clear(&p.buf)
	unwatch(p.out_watch)
	os.close(p.out)
	p.out, p.out_watch = nil, nil
	process_finish(p)
}

@(private)
process_exited :: proc(w: ^Watch, rev: linux.Fd_Poll_Events) {
	p := cast(^Process)w.user
	state, err := os.process_wait(p.handle, 0) // reaps; closes the pidfd
	unwatch(p.pid_watch)
	p.pid_watch = nil
	p.exited = true
	p.code = state.exit_code
	if state.signal != 0 do p.code = 128 + state.signal // as in the shell
	if err != nil || !state.exited do p.code = -1 // unknown, which is not success
	process_finish(p)
}

// on_exit once both stdout is drained and the process is reaped.
@(private)
process_finish :: proc(p: ^Process) {
	if !p.exited || p.out != nil do return
	for q, i in S.processes do if q == p {
		unordered_remove(&S.processes, i)
		break
	}
	if p.on_exit != nil do p.on_exit(p, p.code)
	delete(p.buf)
	free(p)
}

// ---------------------------------------------------------------------------
// Files and sockets
// ---------------------------------------------------------------------------

// Whole file, trimmed, in the temp allocator ("" on error). Handy for /proc, /sys.
read_file :: proc(path: string, allocator := context.temp_allocator) -> string {
	data, err := os.read_entire_file(path, allocator)
	if err != nil do return ""
	return strings.trim_space(string(data))
}

// Connects a blocking, close-on-exec unix stream socket.
unix_connect :: proc(path: string) -> (linux.Fd, bool) {
	fd, err := unix_connect_timeout(path, 0)
	return fd, err == nil
}

// The same, but connecting (.EAGAIN) and each read or write fail after that
// long. 0: never.
unix_connect_timeout :: proc(path: string, timeout: time.Duration) -> (linux.Fd, linux.Errno) {
	addr := linux.Sock_Addr_Un{sun_family = .UNIX}
	if len(path) >= len(addr.sun_path) do return -1, .ENAMETOOLONG
	copy(addr.sun_path[:], path)
	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
	if err != nil do return -1, err
	if timeout > 0 {
		tv := posix.timeval{tv_sec = posix.time_t(timeout / time.Second), tv_usec = posix.suseconds_t(timeout % time.Second / time.Microsecond)}
		for opt in ([]posix.Sock_Option{.RCVTIMEO, .SNDTIMEO}) {
			posix.setsockopt(posix.FD(fd), posix.SOL_SOCKET, opt, &tv, size_of(tv))
		}
	}
	if err = linux.connect(fd, &addr); err != nil {
		linux.close(fd)
		return -1, err
	}
	return fd, nil
}

// Writes all of s to a socket (blocking). A closed peer is an error, not a
// SIGPIPE that would kill us.
write_all :: proc(fd: linux.Fd, s: string) -> bool {
	b := transmute([]u8)s
	for len(b) > 0 {
		n, err := linux.send(fd, b, {.NOSIGNAL})
		if err == .EINTR do continue
		if err != nil || n <= 0 do return false
		b = b[n:]
	}
	return true
}

// Accumulates bytes from a stream and hands out complete lines.
Line_Reader :: struct {
	buf: [dynamic]u8,
}

// Reads what is available. Calls on_line per complete line.
// Returns false on EOF or error.
line_reader_read :: proc(lr: ^Line_Reader, fd: linux.Fd, on_line: proc(line: string, user: rawptr), user: rawptr = nil) -> bool {
	chunk: [8192]u8
	n, err := linux.read(fd, chunk[:])
	if err == .EAGAIN || err == .EINTR do return true
	if err != nil || n <= 0 do return false
	append(&lr.buf, ..chunk[:n])
	start := 0
	for i in 0 ..< len(lr.buf) {
		if lr.buf[i] != '\n' do continue
		on_line(string(lr.buf[start:i]), user)
		start = i + 1
	}
	remove_range(&lr.buf, 0, start)
	return true
}

line_reader_destroy :: proc(lr: ^Line_Reader) {
	delete(lr.buf)
}
