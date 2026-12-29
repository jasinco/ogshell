// oglaunch — the launcher as its own program, for use without ogbar.
//
//   oglaunch [folder [query]]   open it (run again to close it)
//   oglaunch --daemon           stay in the background, so it opens faster;
//                               `oglaunch` then talks to it
//   oglaunch msg quit           stop the daemon
//
// What it shows is described in ../../launcher/folders.odin and the README.
package oglaunch

import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"

import "../../launcher"
import "../../shell"

APP_ID :: "oglaunch"

daemon: bool
request: []string // [folder [query]]
code: int

main :: proc() {
	args := os.args[1:]
	is_msg := len(args) > 0 && args[0] == "msg"
	if len(args) > 0 && !is_msg {
		switch args[0] {
		case "-h", "--help":
			fmt.println("usage: oglaunch [folder [query]] | --daemon | msg quit\n\nRegister folders in ~/.config/oglaunch; see the README.")
			return
		case "--daemon":
			daemon = true
		case:
			if strings.has_prefix(args[0], "-") {
				fmt.eprintfln("oglaunch: unknown option %s", args[0])
				os.exit(2)
			}
		}
	}
	if !daemon && !is_msg {
		request = args
		// already running (the daemon, or an open launcher): hand it over
		msg := make([dynamic]string, context.temp_allocator)
		append(&msg, "toggle")
		append(&msg, ..request)
		if reply, running := shell.ipc_call(APP_ID, msg[:]); running {
			if strings.has_prefix(reply, "error") {
				fmt.eprint(reply)
				os.exit(1)
			}
			return
		}
	}
	res := shell.run({app_id = APP_ID, font = "sans-serif", font_size = 14, setup = setup, ipc = ipc})
	res = res if res != 0 else code
	// os.exit skips atexit handlers, and with them LeakSanitizer's report
	when .Address in ODIN_SANITIZER_FLAGS do libc.exit(i32(res))
	else do os.exit(res)
}

setup :: proc() {
	launcher.init({closed = nil if daemon else shell.quit})
	if !daemon && !open_request(request) do code = 1
}

// Opens it, or closes it if it is open.
open_request :: proc(args: []string) -> bool {
	folder := args[0] if len(args) > 0 else ""
	if launcher.toggle(folder, args[1] if len(args) > 1 else "") do return true
	fmt.eprintfln("oglaunch: no folder %q", folder)
	if !daemon do shell.quit()
	return false
}

ipc :: proc(args: []string) -> string {
	if args[0] != "toggle" do return "error: toggle [folder [query]], quit or ping"
	return "ok" if open_request(args[1:]) else fmt.tprintf("error: no folder %q", args[1])
}
