# ogbar

A small Wayland status bar written in Odin, drawn entirely on the CPU:

- **microui** (`vendor:microui`) runs the widgets: hover, click, and a list of draw commands.
- **Blend2D** draws those commands into a shared-memory buffer (`wl_shm`) with anti-aliased shapes and shaped text.
- **odin-wayland** plus generated protocol bindings handle the window: layer-shell to dock it, fractional-scale for sharp HiDPI, and cursor-shape for the mouse cursor.

No SDL, EGL or GPU. Blend2D is linked statically, so the only shared libraries are libwayland-client and libc.

Branches: `main` has the SDL3 version, and `cpu-render` has the stb_truetype version without a UI library.

Tested on niri. It should also work on other compositors that support `zwlr_layer_shell_v1`, such as Sway and Hyprland.

## Dependencies

- Odin (built with `dev-2026-12`)
- libwayland-client
- cmake, ninja and a C++ compiler, to build Blend2D
- The font set in `FONT_PATH` in `main.odin` (default: Noto Sans Medium)

On Arch:

```sh
sudo pacman -S wayland noto-fonts cmake ninja gcc
```

Clone with submodules, or initialize them afterwards. `build.sh` does this for you.

```sh
git clone --recursive <repo>
# or: git submodule update --init
```

## Build & run

```sh
./build.sh          # builds Blend2D on first run, then ogbar (release)
./build.sh debug    # debug build
./build.sh run      # build and run
```

On first run, `build.sh` builds `build/blend2d/libblend2d.a` with these settings:

- `BLEND2D_STATIC=ON`
- `BLEND2D_NO_JIT=ON`: no asmjit; the generic pipelines are plenty fast for a bar.
- `BLEND2D_NO_STDCXX=ON`: no libstdc++.

After that, plain `odin build . -out:ogbar` works too. To rebuild Blend2D (after updating the submodule), run `rm -rf build/blend2d` and then `./build.sh`.

Ctrl-C (SIGINT) kills it without cleanup, which is harmless because the compositor removes the surface when the connection closes.

## Using it

- **Click the clock** to toggle the date. Buttons highlight on hover, and the cursor changes to a hand over them.

## Layout

```
main.odin                                  the bar
build.sh                                   builds Blend2D (once), then ogbar
bindings/blend2d/blend2d.odin              HAND-WRITTEN minimal Blend2D C bindings
deps/odin-wayland/                         submodule: yasinkaraaslan/odin-wayland
deps/blend2d/                              submodule: blend2d/blend2d (v0.21.x)
build/blend2d/                             Blend2D build output (gitignored)
protocols/wlr-layer-shell-unstable-v1.xml  protocol XML from wlr-protocols
protocols/wlr/layer_shell.odin             GENERATED bindings (package wlr)
protocols/fractional-scale-v1.xml          protocol XML from wayland-protocols (staging)
protocols/wpfs/fractional_scale.odin       GENERATED bindings (package wpfs)
protocols/cursor-shape-v1.xml              protocol XML from wayland-protocols (staging)
protocols/wpcs/cursor_shape.odin           GENERATED bindings (package wpcs)
```

`wp_viewporter` comes ready-made from `deps/odin-wayland/wp`.

## Blend2D bindings

`bindings/blend2d/blend2d.odin` is written by hand and covers only the functions ogbar uses. Blend2D ≥ 0.21 uses **snake_case** C names (`bl_context_fill_utf8_text_d_rgba32`), so many examples you find online use old names (`blContextFillUtf8TextD`). The binding uses `link_prefix = "bl_"`.

To add a function:

1. Find it in `deps/blend2d/blend2d/core/*.h`. Use `/usr/bin/grep`; `ugrep` skips these files.
2. Copy the signature into the `foreign lib` block, without the `bl_` prefix.
3. Mirror any new struct exactly. To check sizes, compile a small C file that prints `sizeof(BLWhatever)`:

```c
#define BL_STATIC
#include <blend2d/blend2d.h>
#include <stdio.h>
int main(void) { printf("%zu\n", sizeof(BLFontMetrics)); }
// cc -Ideps/blend2d check.c && ./a.out
```

Compare the result with `size_of(bl.Font_Metrics)` in Odin. Known sizes:

| Type | Size |
|---|---|
| `Context_Create_Info` | 32 |
| `Context_Cookie` | 16 |
| `Font_Metrics` | 64 |
| `Text_Metrics` | 80 |
| `*_Core` objects | 16 |
| `Glyph_Buffer_Core` | 8 |
| `Round_Rect` | 48 |

Watch out for these:

- Every `BL*Core` (image, context, font, font face) is a 16-byte opaque `BLObjectDetail`. Call its `*_init` before use and `*_destroy` after.
- C enums are 32-bit, so Odin enums are `u32`.
- The `*_rgba32` drawing calls take `0xAARRGGBB` with **straight** alpha. Blend2D premultiplies internally.
- Image format `PRGB32` is premultiplied ARGB, byte-identical to `wl_shm` `ARGB8888`. That's why Blend2D can draw directly into the shm buffer through `image_init_as_from_data`.

## Regenerating the protocol bindings

Regenerate when you update `deps/odin-wayland` or a protocol XML.

```sh
# build odin-wayland's scanner once
odin build deps/odin-wayland/scanner -out:/tmp/wl-scanner
```

The scanner takes its arguments by position:
`<input.xml> <output.odin> <package> <verbose> <dont_emit_libwayland> <wayland_dir>`

- `dont_emit_libwayland` must be `false`. That makes the scanner add the `import wl` and the `proxy_*` aliases. With `true`, you get "Undeclared name: interface" errors.
- `wayland_dir` is the path from the output file to `deps/odin-wayland`.
- Run it from inside the output directory so the relative path resolves.
- If a protocol mentions a type from another protocol, the scanner emits it without an import. Fix that by hand with `sed`, as shown below.

### wlr-layer-shell (references `xdg_popup`)

```sh
curl -fsSL -o protocols/wlr-layer-shell-unstable-v1.xml \
  https://gitlab.freedesktop.org/wlroots/wlr-protocols/-/raw/master/unstable/wlr-layer-shell-unstable-v1.xml
cd protocols/wlr
/tmp/wl-scanner ../wlr-layer-shell-unstable-v1.xml layer_shell.odin wlr false false ../../deps/odin-wayland
sed -i 's/&popup_interface,/\&xdg.popup_interface,/; s/popup_: \^popup)/popup_: ^xdg.popup)/' layer_shell.odin
sed -i '0,/^package wlr$/s//package wlr\nimport xdg "..\/..\/deps\/odin-wayland\/xdg"/' layer_shell.odin
cd ../.. && odin check protocols/wlr -no-entry-point
```

### fractional-scale (no fixes needed)

```sh
curl -fsSL -o protocols/fractional-scale-v1.xml \
  https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/staging/fractional-scale/fractional-scale-v1.xml
cd protocols/wpfs
/tmp/wl-scanner ../fractional-scale-v1.xml fractional_scale.odin wpfs false false ../../deps/odin-wayland
cd ../.. && odin check protocols/wpfs -no-entry-point
```

### cursor-shape (references `zwp_tablet_tool_v2`)

```sh
curl -fsSL -o protocols/cursor-shape-v1.xml \
  https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/staging/cursor-shape/cursor-shape-v1.xml
cd protocols/wpcs
/tmp/wl-scanner ../cursor-shape-v1.xml cursor_shape.odin wpcs false false ../../deps/odin-wayland
sed -i 's/&tablet_tool_v2_interface,/\&wp.tablet_tool_v2_interface,/; s/tablet_tool_: \^tablet_tool_v2)/tablet_tool_: ^wp.tablet_tool_v2)/' cursor_shape.odin
sed -i '0,/^package wpcs$/s//package wpcs\nimport wp "..\/..\/deps\/odin-wayland\/wp"/' cursor_shape.odin
cd ../.. && odin check protocols/wpcs -no-entry-point
```

## How it works

1. **Globals.** Bind:
   - `wl_compositor`, `wl_shm`, `wl_seat` (v5) and `zwlr_layer_shell_v1`
   - if available: `wp_viewporter`, `wp_fractional_scale_manager_v1` and `wp_cursor_shape_manager_v1`
2. **Surface and role.** Create a `wl_surface`, then:
   - Give it a viewport and a fractional-scale object.
   - Call `get_layer_surface` and set the anchor (top, left, right), size `0 × 28` and exclusive zone 28.
   - Commit it empty and call `wl_display_roundtrip` until niri sends `configure`.
3. **Scale.** `preferred_scale` arrives as scale × 120 (180 = 1.5×).
   - The buffer is `round(logical × scale)` pixels.
   - `viewport.set_destination(logical w, h)` maps it back to logical size.
   - Blend2D draws with a `SCALE` transform, so microui and all drawing code stay in **logical** pixels while the output is at native resolution.
   - Don't use `wl_surface.set_buffer_scale` together with the viewport.
4. **Buffers.** Two `wl_shm` buffers, each a `memfd_create` + `mmap` region.
   - A buffer is `busy` from commit until niri sends `wl_buffer.release`.
   - Draw only into a free one. If both are busy, the loop blocks until a release arrives.
5. **Input.**
   - `wl_pointer` events are queued and marked dirty on `wl_pointer.frame`.
   - Each frame feeds them to `mu.input_mouse_*`.
   - The cursor is set through `wp_cursor_shape_device_v1`: `default`, or `pointer` while `ui.hover_id != 0`.
   - The listener must fill **every** pointer event field. libwayland crashes on a nil handler if the compositor sends that event.
6. **UI frame** (`ui_frame`). microui runs in logical pixels.
   - One window with `NO_FRAME | NO_TITLE | …` covers the bar.
   - Widgets are placed with `layout_set_next(rect, relative = false)`, because microui's row layout can't center.
   - Per-widget text colors work by swapping `style.colors[.TEXT]` around the call.
   - Blend2D provides microui's `text_width` and `text_height`: a glyph buffer goes through `font_shape` and then `font_get_text_metrics`.
7. **Render** (`render`). Wrap the shm memory as a `PRGB32` image (no copy), then:
   - Clear with `SRC_COPY`, because buffers are reused.
   - Walk microui's command list:
     - `Clip` → `clip_to_rect_d`
     - `Rect` → round rect (button background)
     - `Text` → `fill_utf8_text_d` at `pos.y + ascent` (microui positions are top-left, Blend2D's are the baseline)
   - The Blend2D context is created and destroyed each frame. That's cheap and keeps no state.
8. **Event loop.** `poll()` waits on the Wayland connection and a `timerfd` that fires on each wall-clock second, using the standard read sequence: `prepare_read` → `flush` → `poll` → `read_events`/`cancel_read` → `dispatch_pending`.
   - A redraw happens on a timer tick, a configure, a scale change, or input.
   - microui works out hover from the *previous* frame, so after input it draws one extra frame (`settle`).
   - When idle, the process uses no CPU.

## Memory

Measured on niri at 1.5×; flat over time, no GPU memory:

| Version | Total resident | Fair share (PSS) |
|---|---|---|
| SDL3 (`main`) | ~107 MB | ~37 MB, plus ~25 MB GPU |
| stb_truetype (`cpu-render`) | ~4.7 MB | ~2 MB |
| Blend2D + microui (this branch) | ~8.5 MB | ~5.9 MB |

## Known limitations / TODO

- Blend2D does no font fallback. Characters missing from `FONT_PATH` (CJK, emoji) don't render. Fallback would mean loading several faces and splitting text by which font has each glyph, or switching the text layer to fcft.
- No keyboard input. The bar uses `keyboard_interactivity = none`, so microui only gets the mouse.
- No scroll input.
- There is one bar, on whichever output niri picks. For one bar per monitor, bind each `wl_output` and create one layer surface per output.
- Modules: clock, load (`/proc/loadavg`), memory (`/proc/meminfo`), battery (`BAT0`). Workspaces via niri IPC (`$NIRI_SOCKET`) would be next. They map naturally onto microui buttons.
