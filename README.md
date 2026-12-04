# ogbar

A small Wayland status bar written in Odin, drawn entirely on the CPU. It renders into a shared-memory buffer (`wl_shm`), rasterizes text with `stb_truetype`, and uses odin-wayland plus generated `wlr-layer-shell` bindings to dock it to the top of the screen. No SDL, EGL or GPU. The only shared libraries are libwayland-client and libc.

(The `main` branch has the earlier SDL3 version.)

Tested on niri. It should also work on other compositors that support `zwlr_layer_shell_v1`, such as Sway and Hyprland.

## Dependencies

- Odin (built with `dev-2026-12`)
- libwayland-client
- The font set in `FONT_PATH` in `main.odin` (default: Noto Sans Mono Bold)

On Arch:

```sh
sudo pacman -S wayland noto-fonts
```

**One-time setup:** Odin's `vendor:stb` ships as C sources. Compile them once per Odin install, or the build stops with "Could not find the compiled STB libraries":

```sh
sh "$(odin root)/vendor/stb/src/build_stb.sh"
```

## Build & run

```sh
odin build . -out:ogbar
./ogbar
```

Add `-debug` for debug symbols, or `-o:speed` for a release build.

Ctrl-C (SIGINT) kills it without cleanup, which is harmless because the compositor removes the surface when the connection closes.

## Layout

```
main.odin                                  the bar
deps/odin-wayland/                         git clone of yasinkaraaslan/odin-wayland
protocols/wlr-layer-shell-unstable-v1.xml  protocol XML from wlr-protocols
protocols/wlr/layer_shell.odin             GENERATED bindings (package wlr)
protocols/fractional-scale-v1.xml          protocol XML from wayland-protocols (staging)
protocols/wpfs/fractional_scale.odin       GENERATED bindings (package wpfs)
```

`wp_viewporter` comes ready-made from `deps/odin-wayland/wp`.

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

### Fractional-scale bindings

These need no manual fixes:

```sh
curl -fsSL -o protocols/fractional-scale-v1.xml \
  https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/staging/fractional-scale/fractional-scale-v1.xml
cd protocols/wpfs
/tmp/wl-scanner ../fractional-scale-v1.xml fractional_scale.odin wpfs false false ../../deps/odin-wayland
cd ../..
odin check protocols/wpfs -no-entry-point
```

### Scanner arguments

The scanner takes its arguments by position:
`<input.xml> <output.odin> <package> <verbose> <dont_emit_libwayland> <wayland_dir>`

- `dont_emit_libwayland` must be `false`. That makes the scanner add the `import wl` and the `proxy_*` aliases at the bottom of the file. With `true`, you get "Undeclared name: interface" errors.
- `wayland_dir` is the path from the output file to `deps/odin-wayland`.

The same steps work for any other protocol (for example `ext-workspace` or `wlr-foreign-toplevel-management`): put the XML in `protocols/`, generate it into its own package directory, and fix any references to types from other protocols the same way as step 4.

## How it works

1. **Globals.** Bind `wl_compositor`, `wl_shm`, `zwlr_layer_shell_v1`, and, if available, `wp_viewporter` and `wp_fractional_scale_manager_v1`.
2. **Surface and role.** Create a `wl_surface`, then:
   - Give it a viewport and a fractional-scale object.
   - Call `get_layer_surface` and set the anchor (top, left, right), size `0 × 28` and exclusive zone 28.
   - Commit it empty and call `wl_display_roundtrip` until niri sends `configure`.
3. **Scale.** `preferred_scale` arrives as scale × 120 (180 = 1.5×).
   - The buffer is `round(logical × scale)` pixels.
   - `viewport.set_destination(logical w, h)` maps it back to logical size, so text is drawn at native resolution: sharp at 1.5×, not upscaled.
   - Don't use `wl_surface.set_buffer_scale` together with the viewport.
4. **Buffers.** Two `wl_shm` buffers, each a `memfd_create` + `mmap` region in ARGB8888 with premultiplied alpha.
   - A buffer is `busy` from commit until niri sends `wl_buffer.release`.
   - Always draw into a free one. If both are busy, stay dirty and retry after the next release.
5. **Drawing.**
   - `fill_rect` writes premultiplied pixels.
   - Text uses a glyph cache (`map[rune]Glyph`) filled by `stbtt_MakeCodepointBitmap`, alpha-blended with a premultiplied "over".
   - The cache is rebuilt when the pixel size changes (scale change).
6. **Event loop.** `poll()` waits on the Wayland connection and a `timerfd` that fires on each wall-clock second.
   - Use the standard read sequence: `prepare_read` → `flush` → `poll` → `read_events`/`cancel_read` → `dispatch_pending`.
   - A redraw happens on a timer tick, a configure, or a scale change. When idle, the process uses no CPU.

Measured on niri at 1.5×: **~4.7 MB total resident, ~2 MB fair share (PSS)**, no GPU memory, flat over time. The SDL version was ~107 MB resident, ~37 MB PSS, plus ~25 MB GPU.

## Known limitations / TODO

- Text uses stb_truetype: no shaping, no font fallback, no color emoji. Latin text and digits are fine. CJK text, ligatures and emoji would need fcft (fontconfig + FreeType + HarfBuzz).
- No subpixel positioning or hinting: glyphs are placed at whole pixels.
- There is one bar, on whichever output niri picks. For one bar per monitor, bind each `wl_output` and create one window and layer surface per output.
- Modules: clock, load (`/proc/loadavg`), memory (`/proc/meminfo`), battery (`BAT0`). Workspaces via niri IPC (`$NIRI_SOCKET`) would be next.
