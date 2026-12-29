// Minimal hand-written libpam binding: what an application needs to check a
// password.
package libpam

import "core:c"

foreign import lib "system:pam"

Handle :: struct {}

Message :: struct {
	style: Style,
	msg:   cstring,
}

Response :: struct {
	resp:    cstring, // malloc'ed; PAM frees it
	retcode: c.int,
}

Conv :: struct {
	conv: proc "c" (n: c.int, msg: [^]^Message, resp: ^[^]Response, user: rawptr) -> c.int,
	user: rawptr,
}

Style :: enum c.int {
	PROMPT_ECHO_OFF = 1,
	PROMPT_ECHO_ON  = 2,
	ERROR_MSG       = 3,
	TEXT_INFO       = 4,
}

SUCCESS      :: 0
BUF_ERR      :: 5
CONV_ERR     :: 19
REFRESH_CRED :: 0x10
MAX_NUM_MSG  :: 32

@(default_calling_convention = "c", link_prefix = "pam_")
foreign lib {
	start         :: proc(service, user: cstring, conv: ^Conv, h: ^^Handle) -> c.int ---
	start_confdir :: proc(service, user: cstring, conv: ^Conv, confdir: cstring, h: ^^Handle) -> c.int ---
	end           :: proc(h: ^Handle, status: c.int) -> c.int ---
	authenticate  :: proc(h: ^Handle, flags: c.int) -> c.int ---
	setcred       :: proc(h: ^Handle, flags: c.int) -> c.int ---
	strerror      :: proc(h: ^Handle, err: c.int) -> cstring ---
}
