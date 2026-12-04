# ogbar

A small Wayland status bar written in Odin. SDL3 does the drawing (`SDL_Renderer` + SDL3_ttf), and odin-wayland plus generated `wlr-layer-shell` bindings turn the SDL window into a bar docked to the top of the screen.

Tested on niri. It should also work on other compositors that support `zwlr_layer_shell_v1`, such as Sway and Hyprland.

## Dependencies

- Odin (built with `dev-2026-12`)
- SDL3, SDL3_ttf, libwayland-client
- The font set in `FONT_PATH` in `main.odin` (default: Noto Sans Mono Bold)

On Arch:

```sh
sudo pacman -S sdl3 sdl3_ttf wayland noto-fonts
```

## Build & run

```sh
odin build . -out:ogbar
./ogbar
```

Add `-debug` for debug symbols, or `-o:speed` for a release build.

## Layout

```
main.odin                                  the bar
deps/odin-wayland/                         git clone of yasinkaraaslan/odin-wayland
protocols/wlr-layer-shell-unstable-v1.xml  protocol XML from wlr-protocols
protocols/wlr/layer_shell.odin             GENERATED bindings (package wlr)
```

## Regenerating the layer-shell bindings

Regenerate when you update `deps/odin-wayland` or the protocol XML.

```sh
# 1. (optional) update the inputs
git -C deps/odin-wayland pull
curl -fsSL -o protocols/wlr-layer-shell-unstable-v1.xml \
  https://gitlab.freedesktop.org/wlroots/wlr-protocols/-/raw/master/unstable/wlr-layer-shell-unstable-v1.xml

# 2. build odin-wayland's scanner
odin build deps/odin-wayland/scanner -out:/tmp/wl-scanner

# 3. generate (run from protocols/wlr so the relative wayland path resolves)
cd protocols/wlr
/tmp/wl-scanner ../wlr-layer-shell-unstable-v1.xml layer_shell.odin wlr false false ../../deps/odin-wayland

# 4. manual fix: layer-shell refers to xdg_popup, but the scanner doesn't import xdg
sed -i 's/&popup_interface,/\&xdg.popup_interface,/; s/popup_: \^popup)/popup_: ^xdg.popup)/' layer_shell.odin
sed -i '0,/^package wlr$/s//package wlr\nimport xdg "..\/..\/deps\/odin-wayland\/xdg"/' layer_shell.odin
cd ../..

# 5. check it
odin check protocols/wlr -no-entry-point
```

The scanner takes its arguments by position:
`<input.xml> <output.odin> <package> <verbose> <dont_emit_libwayland> <wayland_dir>`

- `dont_emit_libwayland` must be `false`. That makes the scanner add the `import wl` and the `proxy_*` aliases at the bottom of the file. With `true`, you get "Undeclared name: interface" errors.
- `wayland_dir` is the path from the output file to `deps/odin-wayland`.

The same steps work for any other protocol (for example `ext-workspace` or `wlr-foreign-toplevel-management`): put the XML in `protocols/`, generate it into its own package directory, and fix any references to types from other protocols the same way as step 4.

## How the SDL ↔ layer-shell glue works

Use these steps if you start a new bar or redo this one:

1. Create the window with `PROP_WINDOW_CREATE_WAYLAND_SURFACE_ROLE_CUSTOM_BOOLEAN = true`. SDL creates the `wl_surface` but doesn't make it an ordinary app window.
2. Get the display and surface from SDL:
   - `PROP_GLOBAL_VIDEO_WAYLAND_WL_DISPLAY_POINTER` (from `GetGlobalProperties()`)
   - `PROP_WINDOW_WAYLAND_SURFACE_POINTER` (from `GetWindowProperties(window)`)
3. Bind `zwlr_layer_shell_v1` on that same display, then call `get_layer_surface` and set the anchor, size, exclusive zone and keyboard interactivity.
4. Commit the empty surface, then call `wl_display_roundtrip` until niri sends `configure`. In the `configure` handler, call `ack_configure` and `SDL_SetWindowSize(w, h)`. SDL only learns the window's size from you.
5. `SDL_ShowWindow`.
6. **Only now** call `SDL_CreateRenderer`. If you create the renderer earlier, the first frames are drawn into a buffer sized for the placeholder width. The compositor then stretches it and cuts off the right side, so the bar looks wrong for about a second at startup.
7. From here on, the normal SDL event loop also delivers niri's layer-surface messages, because SDL processes the same Wayland connection. No separate Wayland loop is needed.

## Known limitations / TODO

- The display scale is read only once at startup, so moving the bar between monitors with different scales won't update it.
- There is one bar, on whichever output niri picks. For one bar per monitor, bind each `wl_output` and create one window and layer surface per output.
- If niri resizes the bar later (for example, the monitor changes resolution), the first frame after the resize can still be stretched. To avoid that, skip drawing for one frame after a resize.
- Modules: clock, load (`/proc/loadavg`), memory (`/proc/meminfo`), battery (`BAT0`). Workspaces via niri IPC (`$NIRI_SOCKET`) would be next.
