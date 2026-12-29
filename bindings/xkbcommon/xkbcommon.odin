// Minimal hand-written libxkbcommon binding: just enough to turn wl_keyboard
// key codes into keysyms + UTF-8 text.
package xkbcommon

import "core:c"

foreign import lib "system:xkbcommon"

Context :: struct {}
Keymap  :: struct {}
State   :: struct {}

Keysym  :: distinct u32
Keycode :: u32 // evdev code + 8

KEYMAP_FORMAT_TEXT_V1 :: 1
STATE_MODS_EFFECTIVE  :: 1 << 3

MOD_SHIFT :: "Shift"
MOD_CTRL  :: "Control"
MOD_ALT   :: "Mod1"
MOD_LOGO  :: "Mod4"
MOD_CAPS  :: "Lock"

STATE_LAYOUT_EFFECTIVE :: 1 << 7

// A few keysyms (xkbcommon-keysyms.h)
KEY_BackSpace :: Keysym(0xff08)
KEY_Tab       :: Keysym(0xff09)
KEY_Return    :: Keysym(0xff0d)
KEY_Escape    :: Keysym(0xff1b)
KEY_Delete    :: Keysym(0xffff)
KEY_Home      :: Keysym(0xff50)
KEY_Left      :: Keysym(0xff51)
KEY_Up        :: Keysym(0xff52)
KEY_Right     :: Keysym(0xff53)
KEY_Down      :: Keysym(0xff54)
KEY_End       :: Keysym(0xff57)
KEY_KP_Enter  :: Keysym(0xff8d)
KEY_Page_Up   :: Keysym(0xff55)
KEY_Page_Down :: Keysym(0xff56)
KEY_ISO_Left_Tab :: Keysym(0xfe20) // Shift+Tab

@(default_calling_convention = "c", link_prefix = "xkb_")
foreign lib {
	context_new   :: proc(flags: c.int) -> ^Context ---
	context_unref :: proc(ctx: ^Context) ---

	keymap_new_from_string :: proc(ctx: ^Context, str: cstring, format: c.int, flags: c.int) -> ^Keymap ---
	keymap_unref           :: proc(keymap: ^Keymap) ---
	keymap_key_repeats     :: proc(keymap: ^Keymap, key: Keycode) -> c.int ---

	keymap_num_layouts     :: proc(keymap: ^Keymap) -> u32 ---
	keymap_layout_get_name :: proc(keymap: ^Keymap, idx: u32) -> cstring ---

	state_new   :: proc(keymap: ^Keymap) -> ^State ---
	state_unref :: proc(state: ^State) ---
	state_update_mask :: proc(state: ^State, depressed, latched, locked, depressed_layout, latched_layout, locked_layout: u32) -> c.int ---
	state_key_get_one_sym :: proc(state: ^State, key: Keycode) -> Keysym ---
	// Returns the length the string needs (without NUL); writes at most size bytes.
	state_key_get_utf8 :: proc(state: ^State, key: Keycode, buffer: [^]u8, size: c.size_t) -> c.int ---
	state_serialize_layout :: proc(state: ^State, components: c.int) -> u32 ---
	state_mod_name_is_active :: proc(state: ^State, name: cstring, type: c.int) -> c.int ---
}
