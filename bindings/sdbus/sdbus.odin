// Minimal hand-written sd-bus (libsystemd) binding. Only the non-variadic
// message API is bound: arguments are appended and read one at a time.
package sdbus

import "core:c"

foreign import lib "system:systemd"

Bus     :: struct {}
Message :: struct {}
Slot    :: struct {}

Error :: struct {
	name:       cstring,
	message:    cstring,
	_need_free: c.int,
}

Message_Handler :: #type proc "c" (m: ^Message, userdata: rawptr, ret_error: ^Error) -> c.int

MESSAGE_METHOD_CALL   :: 1
MESSAGE_METHOD_RETURN :: 2
MESSAGE_METHOD_ERROR  :: 3
MESSAGE_SIGNAL        :: 4

NAME_REPLACE_EXISTING  :: 1 << 0
NAME_ALLOW_REPLACEMENT :: 1 << 1
NAME_QUEUE             :: 1 << 2

@(default_calling_convention = "c", link_prefix = "sd_bus_")
foreign lib {
	open_user   :: proc(ret: ^^Bus) -> c.int ---
	open_system :: proc(ret: ^^Bus) -> c.int ---
	unref       :: proc(bus: ^Bus) -> ^Bus ---
	flush_close_unref :: proc(bus: ^Bus) -> ^Bus ---
	get_fd      :: proc(bus: ^Bus) -> c.int ---
	process     :: proc(bus: ^Bus, ret: ^^Message) -> c.int ---
	flush       :: proc(bus: ^Bus) -> c.int ---
	is_open     :: proc(bus: ^Bus) -> c.int ---
	get_timeout :: proc(bus: ^Bus, usec: ^u64) -> c.int --- // absolute CLOCK_MONOTONIC
	get_unique_name :: proc(bus: ^Bus, unique: ^cstring) -> c.int ---

	call_async  :: proc(bus: ^Bus, ret_slot: ^^Slot, m: ^Message, callback: Message_Handler, userdata: rawptr, usec: u64) -> c.int ---
	send        :: proc(bus: ^Bus, m: ^Message, ret_cookie: ^u64) -> c.int ---
	add_match   :: proc(bus: ^Bus, ret_slot: ^^Slot, match: cstring, callback: Message_Handler, userdata: rawptr) -> c.int ---
	add_object  :: proc(bus: ^Bus, ret_slot: ^^Slot, path: cstring, callback: Message_Handler, userdata: rawptr) -> c.int ---
	add_fallback :: proc(bus: ^Bus, ret_slot: ^^Slot, prefix: cstring, callback: Message_Handler, userdata: rawptr) -> c.int ---
	request_name :: proc(bus: ^Bus, name: cstring, flags: u64) -> c.int ---
	release_name :: proc(bus: ^Bus, name: cstring) -> c.int ---
	slot_unref  :: proc(slot: ^Slot) -> ^Slot ---

	message_new_method_call   :: proc(bus: ^Bus, ret: ^^Message, destination, path, interface, member: cstring) -> c.int ---
	message_new_signal        :: proc(bus: ^Bus, ret: ^^Message, path, interface, member: cstring) -> c.int ---
	message_new_method_return :: proc(call: ^Message, ret: ^^Message) -> c.int ---
	message_new_method_error  :: proc(call: ^Message, ret: ^^Message, e: ^Error) -> c.int ---
	message_ref     :: proc(m: ^Message) -> ^Message ---
	message_unref   :: proc(m: ^Message) -> ^Message ---
	message_get_type :: proc(m: ^Message, ret: ^u8) -> c.int ---
	message_get_member    :: proc(m: ^Message) -> cstring ---
	message_get_interface :: proc(m: ^Message) -> cstring ---
	message_get_path      :: proc(m: ^Message) -> cstring ---
	message_get_sender    :: proc(m: ^Message) -> cstring ---
	message_get_destination :: proc(m: ^Message) -> cstring ---
	message_get_error     :: proc(m: ^Message) -> ^Error ---
	message_is_method_error :: proc(m: ^Message, name: cstring) -> c.int ---

	message_append_basic    :: proc(m: ^Message, type: c.char, p: rawptr) -> c.int ---
	message_append_array    :: proc(m: ^Message, type: c.char, ptr: rawptr, size: c.size_t) -> c.int ---
	message_open_container  :: proc(m: ^Message, type: c.char, contents: cstring) -> c.int ---
	message_close_container :: proc(m: ^Message) -> c.int ---

	message_read_basic      :: proc(m: ^Message, type: c.char, ret: rawptr) -> c.int ---
	message_read_array      :: proc(m: ^Message, type: c.char, ptr: ^rawptr, size: ^c.size_t) -> c.int ---
	message_enter_container :: proc(m: ^Message, type: c.char, contents: cstring) -> c.int ---
	message_exit_container  :: proc(m: ^Message) -> c.int ---
	message_peek_type       :: proc(m: ^Message, ret_type: ^c.char, ret_contents: ^cstring) -> c.int ---
	message_skip            :: proc(m: ^Message, types: cstring) -> c.int ---
	message_at_end          :: proc(m: ^Message, complete: c.int) -> c.int ---
	message_rewind          :: proc(m: ^Message, complete: c.int) -> c.int ---
}
