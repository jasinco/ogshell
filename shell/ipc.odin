package shell

// IPC: a unix socket at $XDG_RUNTIME_DIR/<app_id>.sock.
//
//   <app> msg launcher toggle      -> Config.ipc({"launcher", "toggle"})
//
// One request per connection: arguments separated by '\t', ended by '\n'.
// The reply is whatever the handler returns, then the server closes.
// Bind compositor keys to `<app> msg ...` to drive the shell.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:time"

@(private)
Ipc :: struct {
	path:   string,
	fd:     linux.Fd,
	watch:  ^Watch,
}
@(private)
ipc: Ipc

@(private)
Ipc_Conn :: struct {
	fd:    linux.Fd,
	watch: ^Watch,
	buf:   [dynamic]u8,
}

@(private)
ipc_socket_path :: proc(app_id: string, allocator := context.allocator) -> string {
	dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	// never /tmp: another user could put their own socket there first
	if dir == "" do dir = fmt.tprintf("/run/user/%d", linux.getuid())
	return fmt.aprintf("%s/%s.sock", dir, app_id, allocator = allocator)
}

@(private)
ipc_listen :: proc() -> bool {
	path := ipc_socket_path(S.cfg.app_id)
	if fd, ok := unix_connect(path); ok {
		linux.close(fd)
		fmt.eprintfln("shell: %s is already running (%s)", S.cfg.app_id, path)
		delete(path)
		return false
	}
	// stale socket from a crashed instance
	linux.unlink(strings.clone_to_cstring(path, context.temp_allocator))

	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .HOPOPT)
	if err != nil do return false
	addr := linux.Sock_Addr_Un{sun_family = .UNIX}
	copy(addr.sun_path[:len(addr.sun_path) - 1], path)
	if linux.bind(fd, &addr) != nil || linux.listen(fd, 8) != nil {
		fmt.eprintfln("shell: cannot listen on %s", path)
		linux.close(fd)
		delete(path)
		return false
	}
	ipc = {path = path, fd = fd}
	ipc.watch = watch_fd(fd, ipc_accept)
	return true
}

@(private)
ipc_close :: proc() {
	if ipc.fd <= 0 do return
	unwatch(ipc.watch)
	linux.close(ipc.fd)
	linux.unlink(strings.clone_to_cstring(ipc.path, context.temp_allocator))
	delete(ipc.path)
	ipc = {}
}

@(private)
ipc_accept :: proc(w: ^Watch, rev: linux.Fd_Poll_Events) {
	addr: linux.Sock_Addr_Un
	fd, err := linux.accept(ipc.fd, &addr, {.CLOEXEC, .NONBLOCK})
	if err != nil do return
	c := new(Ipc_Conn)
	c.fd = fd
	c.watch = watch_fd(fd, ipc_conn_readable, c)
}

@(private)
ipc_conn_readable :: proc(w: ^Watch, rev: linux.Fd_Poll_Events) {
	c := cast(^Ipc_Conn)w.user
	chunk: [1024]u8
	n, err := linux.read(c.fd, chunk[:])
	if err == .EAGAIN || err == .EINTR do return
	if n > 0 do append(&c.buf, ..chunk[:n])

	nl := -1
	for b, i in c.buf do if b == '\n' {
		nl = i
		break
	}
	if nl < 0 && n > 0 && len(c.buf) < 64 * 1024 do return // wait for the rest

	if nl >= 0 {
		args := strings.split(string(c.buf[:nl]), "\t", context.temp_allocator)
		reply := ipc_handle(args)
		write_all(c.fd, reply)
		if !strings.has_suffix(reply, "\n") do write_all(c.fd, "\n")
	}
	unwatch(c.watch)
	linux.close(c.fd)
	delete(c.buf)
	free(c)
}

@(private)
ipc_handle :: proc(args: []string) -> string {
	if len(args) == 0 || (len(args) == 1 && args[0] == "") do return "error: empty request"
	switch args[0] {
	case "quit":
		if S.cfg.no_quit do return "error: not allowed"
		quit()
		return "ok"
	case "ping":
		return "pong"
	}
	if S.cfg.ipc == nil do return fmt.tprintf("error: unknown command %q", args[0])
	return S.cfg.ipc(args)
}

// Sends a request to a running shell (any app_id) and waits for its reply,
// which is temp-allocated. running = false: nobody is listening. With a
// timeout, a shell that hangs gives running = true and an empty reply.
ipc_call :: proc(app_id: string, args: []string, timeout: time.Duration = 0) -> (reply: string, running: bool) {
	fd, cerr := unix_connect_timeout(ipc_socket_path(app_id, context.temp_allocator), timeout)
	if cerr == .EAGAIN do return "", true
	if cerr != nil do return "", false
	defer linux.close(fd)
	req := strings.concatenate({strings.join(args, "\t", context.temp_allocator), "\n"}, context.temp_allocator)
	if !write_all(fd, req) do return "error: could not send the request", true

	buf := make([dynamic]u8, context.temp_allocator)
	chunk: [4096]u8
	for {
		n, err := linux.read(fd, chunk[:])
		if err == .EINTR do continue
		if err != nil || n <= 0 do break
		append(&buf, ..chunk[:n])
	}
	return string(buf[:]), true
}

// `<app> msg args...`: send, print the reply.
@(private)
ipc_client :: proc(args: []string) -> int {
	s, ok := ipc_call(S.cfg.app_id, args)
	if !ok {
		fmt.eprintfln("%s is not running (no %s)", S.cfg.app_id, ipc_socket_path(S.cfg.app_id, context.temp_allocator))
		return 1
	}
	fmt.print(s)
	return 1 if strings.has_prefix(s, "error") else 0
}
