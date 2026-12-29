#+build linux
package zwpii
@(private)
idle_inhibit_unstable_v1_types := []^interface {
	&idle_inhibitor_v1_interface,
	&wl.surface_interface,
}
/* 
      This interface permits inhibiting the idle behavior such as screen
      blanking, locking, and screensaving.  The client binds the idle manager
      globally, then creates idle-inhibitor objects for each surface.

      Warning! The protocol described in this file is experimental and
      backward incompatible changes may be made. Backward compatible changes
      may be added together with the corresponding interface version bump.
      Backward incompatible changes are done by bumping the version number in
      the protocol and interface names and resetting the interface version.
      Once the protocol is to be declared stable, the 'z' prefix and the
      version number in the protocol and interface names are removed and the
      interface version number is reset.
     */
idle_inhibit_manager_v1 :: struct {}
idle_inhibit_manager_v1_set_user_data :: proc "contextless" (idle_inhibit_manager_v1_: ^idle_inhibit_manager_v1, user_data: rawptr) {
   proxy_set_user_data(cast(^proxy)idle_inhibit_manager_v1_, user_data)
}

idle_inhibit_manager_v1_get_user_data :: proc "contextless" (idle_inhibit_manager_v1_: ^idle_inhibit_manager_v1) -> rawptr {
   return proxy_get_user_data(cast(^proxy)idle_inhibit_manager_v1_)
}

/* 
	Destroy the inhibit manager.
       */
IDLE_INHIBIT_MANAGER_V1_DESTROY :: 0
idle_inhibit_manager_v1_destroy :: proc "contextless" (idle_inhibit_manager_v1_: ^idle_inhibit_manager_v1) {
	proxy_marshal_flags(cast(^proxy)idle_inhibit_manager_v1_, IDLE_INHIBIT_MANAGER_V1_DESTROY, nil, proxy_get_version(cast(^proxy)idle_inhibit_manager_v1_), 1)
}

/* 
	Create a new inhibitor object associated with the given surface.
       */
IDLE_INHIBIT_MANAGER_V1_CREATE_INHIBITOR :: 1
idle_inhibit_manager_v1_create_inhibitor :: proc "contextless" (idle_inhibit_manager_v1_: ^idle_inhibit_manager_v1, surface_: ^wl.surface) -> ^idle_inhibitor_v1 {
	ret := proxy_marshal_flags(cast(^proxy)idle_inhibit_manager_v1_, IDLE_INHIBIT_MANAGER_V1_CREATE_INHIBITOR, &idle_inhibitor_v1_interface, proxy_get_version(cast(^proxy)idle_inhibit_manager_v1_), 0, nil, surface_)
	return cast(^idle_inhibitor_v1)ret
}

@(private)
idle_inhibit_manager_v1_requests := []message {
	{"destroy", "", raw_data(idle_inhibit_unstable_v1_types)[0:]},
	{"create_inhibitor", "no", raw_data(idle_inhibit_unstable_v1_types)[0:]},
}

idle_inhibit_manager_v1_interface : interface

/* 
      An idle inhibitor prevents the output that the associated surface is
      visible on from being set to a state where it is not visually usable due
      to lack of user interaction (e.g. blanked, dimmed, locked, set to power
      save, etc.)  Any screensaver processes are also blocked from displaying.

      If the surface is destroyed, unmapped, becomes occluded, loses
      visibility, or otherwise becomes not visually relevant for the user, the
      idle inhibitor will not be honored by the compositor; if the surface
      subsequently regains visibility the inhibitor takes effect once again.
      Likewise, the inhibitor isn't honored if the system was already idled at
      the time the inhibitor was established, although if the system later
      de-idles and re-idles the inhibitor will take effect.
     */
idle_inhibitor_v1 :: struct {}
idle_inhibitor_v1_set_user_data :: proc "contextless" (idle_inhibitor_v1_: ^idle_inhibitor_v1, user_data: rawptr) {
   proxy_set_user_data(cast(^proxy)idle_inhibitor_v1_, user_data)
}

idle_inhibitor_v1_get_user_data :: proc "contextless" (idle_inhibitor_v1_: ^idle_inhibitor_v1) -> rawptr {
   return proxy_get_user_data(cast(^proxy)idle_inhibitor_v1_)
}

/* 
	Remove the inhibitor effect from the associated wl_surface.
       */
IDLE_INHIBITOR_V1_DESTROY :: 0
idle_inhibitor_v1_destroy :: proc "contextless" (idle_inhibitor_v1_: ^idle_inhibitor_v1) {
	proxy_marshal_flags(cast(^proxy)idle_inhibitor_v1_, IDLE_INHIBITOR_V1_DESTROY, nil, proxy_get_version(cast(^proxy)idle_inhibitor_v1_), 1)
}

@(private)
idle_inhibitor_v1_requests := []message {
	{"destroy", "", raw_data(idle_inhibit_unstable_v1_types)[0:]},
}

idle_inhibitor_v1_interface : interface

@(private)
@(init)
init_interfaces_idle_inhibit_unstable_v1 :: proc "contextless" () {
	idle_inhibit_manager_v1_interface.name = "zwp_idle_inhibit_manager_v1"
	idle_inhibit_manager_v1_interface.version = 1
	idle_inhibit_manager_v1_interface.method_count = 2
	idle_inhibit_manager_v1_interface.event_count = 0
	idle_inhibit_manager_v1_interface.methods = raw_data(idle_inhibit_manager_v1_requests)
	idle_inhibitor_v1_interface.name = "zwp_idle_inhibitor_v1"
	idle_inhibitor_v1_interface.version = 1
	idle_inhibitor_v1_interface.method_count = 1
	idle_inhibitor_v1_interface.event_count = 0
	idle_inhibitor_v1_interface.methods = raw_data(idle_inhibitor_v1_requests)
}

// Functions from libwayland-client
import wl "../../deps/odin-wayland"
fixed_t :: wl.fixed_t
proxy :: wl.proxy
message :: wl.message
interface :: wl.interface
array :: wl.array
generic_c_call :: wl.generic_c_call
proxy_add_listener :: wl.proxy_add_listener
proxy_get_listener :: wl.proxy_get_listener
proxy_get_user_data :: wl.proxy_get_user_data
proxy_set_user_data :: wl.proxy_set_user_data
proxy_get_version :: wl.proxy_get_version
proxy_marshal :: wl.proxy_marshal
proxy_marshal_flags :: wl.proxy_marshal_flags
proxy_marshal_constructor :: wl.proxy_marshal_constructor
proxy_destroy :: wl.proxy_destroy
