package pam

// Checking the user's password with PAM, for screen lockers.
//
// PAM modules block (a wrong password takes about two seconds) and run code of
// other libraries, so `verify` has it done by a helper: this same program,
// started once per attempt. The program's main must therefore begin with
//
//   if pam.is_helper() do pam.helper_main()
//
// The password goes to the helper through a socket, never on a command line or
// in the environment. Only exit code 0 *and* the line "ok" mean success.

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

import "../../bindings/libpam"
import ".."

MAX_PASSWORD :: 512 // bytes; PAM's own limit

// For tests only: a folder with PAM services to use instead of /etc/pam.d.
// Fixed when the program is built, so it can't be used to get past the lock.
@(private) TEST_DIR :: #config(PAM_TEST_DIR, "")
@(private) HELPER_ARG :: "--pam-helper"

Result :: enum {
	Ok,
	Denied,
	Error, // could not be checked at all
}

// The first of these services that is configured. "" if none is: PAM would then
// use its "other" service, which refuses everyone, so don't lock.
find_service :: proc(names: []string) -> string {
	for n in names {
		if TEST_DIR != "" {
			if os.exists(fmt.tprintf("%s/%s", TEST_DIR, n)) do return n
			continue
		}
		if os.exists(fmt.tprintf("/etc/pam.d/%s", n)) || os.exists(fmt.tprintf("/usr/lib/pam.d/%s", n)) do return n
	}
	return ""
}

// Keeps this process's memory out of core dumps, and other programs of the
// same user from reading it.
protect_memory :: proc() {
	when .Address not_in ODIN_SANITIZER_FLAGS { // LeakSanitizer needs ptrace
		PR_SET_DUMPABLE :: 4
		linux.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) // the wrapper reads four arguments
	}
	none: linux.RLimit
	linux.setrlimit(.CORE, &none)
}

// Checks the current user's password. Blocks. on_message gets what PAM modules
// have to say, e.g. that the account is locked for some minutes.
authenticate :: proc(service: string, password: []u8, on_message: proc(text: string)) -> Result {
	Ctx :: struct {
		password:   []u8,
		on_message: proc(text: string),
		ctx:        runtime.Context,
	}
	converse :: proc "c" (n: c.int, msg: [^]^libpam.Message, resp: ^[^]libpam.Response, user: rawptr) -> c.int {
		cx := cast(^Ctx)user
		context = cx.ctx
		if n <= 0 || n > libpam.MAX_NUM_MSG do return libpam.CONV_ERR
		r := cast([^]libpam.Response)libc.calloc(uint(n), size_of(libpam.Response))
		if r == nil do return libpam.BUF_ERR
		for i in 0 ..< int(n) {
			switch msg[i].style {
			case .PROMPT_ECHO_OFF, .PROMPT_ECHO_ON:
				p := cast([^]u8)libc.calloc(len(cx.password) + 1, 1)
				if p != nil do copy(p[:len(cx.password)], cx.password)
				r[i].resp = cstring(p)
			case .ERROR_MSG, .TEXT_INFO:
				if msg[i].msg != nil do cx.on_message(string(msg[i].msg))
			}
		}
		resp^ = r
		return libpam.SUCCESS
	}

	pw := posix.getpwuid(posix.getuid())
	if pw == nil do return .Error
	cx := Ctx{password, on_message, context}
	conv := libpam.Conv{converse, &cx}
	h: ^libpam.Handle
	cs := strings.clone_to_cstring(service, context.temp_allocator)
	when TEST_DIR != "" {
		rc := libpam.start_confdir(cs, pw.pw_name, &conv, TEST_DIR, &h)
	} else {
		rc := libpam.start(cs, pw.pw_name, &conv, &h)
	}
	if rc != libpam.SUCCESS || h == nil do return .Error
	rc = libpam.authenticate(h, 0)
	if rc == libpam.SUCCESS do libpam.setcred(h, libpam.REFRESH_CRED) // e.g. Kerberos tickets; may fail
	libpam.end(h, rc)
	return .Ok if rc == libpam.SUCCESS else .Denied
}

// --- the helper ------------------------------------------------------------

is_helper :: proc() -> bool {
	return len(os.args) == 3 && os.args[1] == HELPER_ARG
}

helper_main :: proc() -> ! {
	protect_memory()
	buf: [MAX_PASSWORD + 1]u8
	linux.mlock(&buf[0], len(buf))
	n := 0
	for n < len(buf) {
		got, err := linux.read(0, buf[n:])
		if err == .EINTR do continue
		if err != nil || got <= 0 do break
		n += got
	}
	res := Result.Error
	if n > 0 && n <= MAX_PASSWORD {
		res = authenticate(os.args[2], buf[:n], proc(text: string) {
			t := text
			for line in strings.split_lines_iterator(&t) do fmt.printfln("message %s", line)
		})
	}
	mem.zero_explicit(&buf[0], len(buf))
	if res == .Ok do fmt.println("ok")
	os.exit(int(res))
}

// --- the caller's side -----------------------------------------------------

Check :: struct {
	done:    proc(c: ^Check, result: Result, message: string),
	process: ^shell.Process,
	said_ok: bool,
	message: strings.Builder,
}

// Starts checking a password; `done` is called later, once, and the Check is
// freed after it. nil if it could not be started. The password is copied, so
// the caller can (and should) erase it.
verify :: proc(service: string, password: []u8, done: proc(c: ^Check, result: Result, message: string)) -> ^Check {
	if len(password) == 0 || len(password) > MAX_PASSWORD do return nil
	c := new(Check)
	c.done = done
	// not argv[0]: the file may have been replaced since we started
	c.process = shell.process_run({"/proc/self/exe", HELPER_ARG, service}, on_line = proc(p: ^shell.Process, line: string) {
		c := cast(^Check)p.user
		if line == "ok" do c.said_ok = true
		if strings.has_prefix(line, "message ") && strings.builder_len(c.message) < 1024 {
			if strings.builder_len(c.message) > 0 do strings.write_string(&c.message, " ")
			strings.write_string(&c.message, shell.clip_text(line[len("message "):], 256))
		}
	}, on_exit = proc(p: ^shell.Process, code: int) {
		c := cast(^Check)p.user
		res := Result.Error
		if code == 0 && c.said_ok do res = .Ok
		else if code == int(Result.Denied) && !c.said_ok do res = .Denied
		if c.done != nil do c.done(c, res, strings.to_string(c.message))
		strings.builder_destroy(&c.message)
		free(c)
	}, user = c, stdin = password)
	if c.process == nil {
		free(c)
		return nil
	}
	return c
}

// Gives up on a check: `done` is not called any more, whatever its result.
cancel :: proc(c: ^Check) {
	if c == nil do return
	c.done = nil
	shell.process_kill(c.process)
}
