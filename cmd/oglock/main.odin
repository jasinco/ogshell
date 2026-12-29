// oglock — a screen locker on shell/, for compositors with ext-session-lock-v1.
//
//   oglock            lock the screen; returns once it is locked (so it can be
//                     used before suspending), and stays in the background
//   oglock --check    try your password in the terminal, without locking
//   oglock msg locked   "yes" or "no"
//
// Three processes: the one you started, which waits for the lock and exits; a
// supervisor, which starts the locker again if it crashes, because the session
// stays locked then; and the locker itself.
package main

import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

import "../../shell"
import "../../shell/pam"

// How long to wait for a locker, before it counts as failed. Shorter than the
// 5 seconds that logind gives us before it suspends anyway.
TIMEOUT :: 4 * time.Second

// how the locker ended
UNLOCKED :: 0 // also: the compositor ended the lock
LOST     :: 1 // could not start, or lost the compositor
REFUSED  :: 3 // the compositor can't lock, or another locker is running
STOPPED  :: 4 // by a signal; the session stays locked

app_id:   string // one per compositor: another session's lock doesn't lock this one
service:  string // PAM's
ready_fd: linux.Fd = -1 // tells the first process that the screen is locked

main :: proc() {
	if pam.is_helper() do pam.helper_main()

	app_id = session_app_id()
	args := os.args[1:]
	if len(args) > 0 && args[0] == "msg" do os.exit(shell.run({app_id = app_id})) // only sends it
	check := false
	for a in args {
		switch a {
		case "-h", "--help":
			fmt.println("usage: oglock           lock the screen; returns once it is locked\n       oglock --check   try your password here, without locking")
			return
		case "--check":
			check = true
		case "-f", "--daemonize": // what it always does; for swaylock's users
		case:
			fmt.eprintfln("oglock: unknown argument %q", a)
			os.exit(2)
		}
	}

	service = pam.find_service(config.pam_services)
	if service == "" {
		fmt.eprintfln("oglock: not locking: none of the PAM services %v exists, so no password would be accepted", config.pam_services)
		os.exit(2)
	}
	if check do os.exit(check_password())
	when #config(PAM_TEST_DIR, "") != "" {
		// a test build accepts test passwords
		if os.get_env("VK_NESTED", context.temp_allocator) == "" {
			fmt.eprintln("oglock: this is a test build")
			os.exit(2)
		}
	}

	switch wait_for_running() {
	case .Locked:
		return // already
	case .Stuck:
		fmt.eprintln("oglock: another oglock is running, but doesn't answer; the screen may NOT be locked")
		os.exit(LOST)
	case .None:
	}

	fds: [2]linux.Fd
	// a socket, not a pipe: writing to a pipe nobody reads any more kills
	if linux.socketpair(.UNIX, .STREAM, .HOPOPT, &fds) != nil do os.exit(LOST)
	for fd in fds do posix.fcntl(posix.FD(fd), .SETFD, i32(1)) // FD_CLOEXEC
	pid := posix.fork()
	if pid < 0 {
		fmt.eprintln("oglock: cannot fork")
		os.exit(LOST)
	}
	if pid > 0 {
		linux.close(fds[1])
		b: [1]u8
		started := time.tick_now()
		for {
			left := TIMEOUT - time.tick_since(started)
			if left <= 0 {
				// It may still do it. Whoever locks first wins, so another locker
				// can be tried now.
				fmt.eprintln("oglock: locking takes too long; the screen may NOT be locked")
				os.exit(LOST)
			}
			p := [1]linux.Poll_Fd{{fd = fds[0], events = {.IN}}}
			ready, perr := linux.poll(p[:], i32(left / time.Millisecond) + 1)
			if perr == .EINTR || (perr == nil && ready == 0) do continue
			n, err := linux.read(fds[0], b[:])
			if err == .EINTR do continue
			if n == 1 do return
			if wait_for_running() == .Locked do return // another one was started at the same time
			fmt.eprintln("oglock: the screen is NOT locked")
			os.exit(LOST)
		}
	}
	linux.close(fds[0])
	ready_fd = fds[1]
	posix.setsid() // closing the terminal must not end it
	supervise()
}

// The name of our socket. Sessions of the same user share XDG_RUNTIME_DIR, so
// it has to tell their compositors apart.
session_app_id :: proc() -> string {
	name := compositor_socket()
	dir := fmt.tprintf("%s/", os.get_env("XDG_RUNTIME_DIR", context.temp_allocator))
	if strings.has_prefix(name, dir) && !strings.contains(name[len(dir):], "/") {
		return fmt.aprintf("oglock-%s", name[len(dir):])
	}
	return fmt.aprintf("oglock-%016x", hash.fnv64a(transmute([]u8)name)) // paths can be too long
}

// If a locker is running, waits until it has locked.
wait_for_running :: proc() -> enum {None, Locked, Stuck} {
	started := time.tick_now()
	for {
		left := TIMEOUT - time.tick_since(started)
		if left <= 0 do return .Stuck
		reply, running := shell.ipc_call(app_id, {"locked"}, left)
		if !running do return .None
		if strings.has_prefix(reply, "yes") do return .Locked
		time.sleep(50 * time.Millisecond)
	}
}

supervise :: proc() -> ! {
	early := 0
	for {
		started := time.tick_now()
		pid := posix.fork()
		if pid == 0 {
			code := run_locker()
			when .Address in ODIN_SANITIZER_FLAGS do libc.exit(c.int(code))
			else do os.exit(code)
		}
		status: c.int
		waited := false
		if pid > 0 {
			waited = true
			for posix.waitpid(pid, &status, {}) < 0 {
				if posix.errno() != .EINTR {
					waited = false
					break
				}
			}
		}
		// by hand: core's WIFSIGNALED is also true after a normal exit
		signal, code := int(status & 0x7f), int(status >> 8 & 0xff)
		if waited && signal == 0 && code != LOST do os.exit(code)
		if !compositor_alive() do os.exit(LOST)
		// another locker may have taken over
		if _, running := shell.ipc_call(app_id, {"ping"}, TIMEOUT); running do os.exit(LOST)

		// The session may be locked with nobody left to unlock it: try again.
		// Only if it never worked, give up.
		fmt.eprintfln("oglock: the locker ended unexpectedly (%s %d), restarting it",
			"signal" if signal != 0 else "exit code", signal if signal != 0 else code)
		shared.crashed = true
		if !shared.locked {
			early += 1
			if early == 3 do os.exit(LOST)
		}
		if time.tick_since(started) < 2 * time.Second do time.sleep(500 * time.Millisecond)
	}
}

// Memory the supervisor and the lockers have in common.
Shared :: struct {
	locked:  bool, // some locker of ours has locked the session
	crashed: bool, // one ended unexpectedly: do without the wallpaper, it may be why
	failed:  i32,  // wrong passwords so far
}
@(private = "file") fallback: Shared
shared: ^Shared = &fallback

@(init)
shared_init :: proc "contextless" () {
	p, err := linux.mmap(0, size_of(Shared), {.READ, .WRITE}, {.SHARED, .ANONYMOUS}, -1, 0)
	if err == nil do shared = cast(^Shared)p
}

// The path of the compositor's socket.
compositor_socket :: proc() -> string {
	name := os.get_env("WAYLAND_DISPLAY", context.temp_allocator)
	if name == "" do name = "wayland-0"
	if name[0] != '/' do name = fmt.tprintf("%s/%s", os.get_env("XDG_RUNTIME_DIR", context.temp_allocator), name)
	return name
}

compositor_alive :: proc() -> bool {
	fd, ok := shell.unix_connect(compositor_socket())
	if ok do linux.close(fd)
	return ok
}

run_locker :: proc() -> int {
	pam.protect_memory()
	linux.mlock(&st.password[0], len(st.password))
	res := shell.run({
		app_id   = app_id,
		font     = config.font,
		font_size = 15,
		no_quit  = true,
		setup    = setup,
		ipc      = proc(args: []string) -> string {
			if args[0] == "locked" do return "yes" if shell.session_locked() else "no"
			return "error: unknown command (try: locked, ping)"
		},
	})
	mem.zero_explicit(&st.password[0], len(st.password))
	if st.ended do return UNLOCKED
	if st.refused do return REFUSED
	return res if res != 0 else STOPPED
}

// `oglock --check`
check_password :: proc() -> int {
	pam.protect_memory()
	old, new: posix.termios
	tty := posix.tcgetattr(0, &old) == .OK
	if tty {
		new = old
		new.c_lflag -= {.ECHO}
		posix.tcsetattr(0, .TCSAFLUSH, &new)
	}
	fmt.eprintf("Password (PAM service %q): ", service)
	buf: [pam.MAX_PASSWORD + 1]u8
	n, _ := linux.read(0, buf[:])
	if tty {
		posix.tcsetattr(0, .TCSAFLUSH, &old)
		fmt.eprintln()
	}
	if n > 0 && buf[n - 1] == '\n' do n -= 1
	if n <= 0 {
		fmt.eprintln("Nothing entered.")
		return 1
	}
	res := pam.authenticate(service, buf[:n], proc(text: string) {fmt.eprintln(text)})
	mem.zero_explicit(&buf[0], len(buf))
	switch res {
	case .Ok:     fmt.eprintln("Correct: oglock will accept it.")
	case .Denied: fmt.eprintln("Refused.")
	case .Error:  fmt.eprintln("PAM could not check it.")
	}
	return 0 if res == .Ok else 1
}
