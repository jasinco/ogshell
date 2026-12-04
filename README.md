# ogbar

A small Wayland status bar written in Odin, drawn entirely on the CPU:

- **microui** (`vendor:microui`) runs the widgets: hover, click, and a list of draw commands.
- **ThorVG** turns those commands into a vector scene (shapes, text, clip groups) and rasterizes it with its software engine straight into a shared-memory buffer (`wl_shm`).
- **odin-wayland** plus generated protocol bindings handle the window: layer-shell to dock it, fractional-scale for sharp HiDPI, and cursor-shape for the mouse cursor.

No SDL, EGL or GPU. ThorVG is linked statically. It's C++, so the shared libraries are libwayland-client, libc and libstdc++.

Branches:

| Branch | Rendering |
|---|---|
| `main` | SDL3 |
| `cpu-render` | stb_truetype, no UI library |
| `blend2d-microui` | Blend2D + microui |
| `thorvg-microui` | ThorVG + microui (this one) |

After switching branches, run `git submodule update --init`, because each branch uses different submodules.

Tested on niri. It should also work on other compositors that support `zwlr_layer_shell_v1`, such as Sway and Hyprland.

## Dependencies

- Odin (built with `dev-2026-12`)
- libwayland-client
- meson, ninja and a C++ compiler, to build ThorVG
- The font set in `FONT_PATH` in `main.odin` (default: Noto Sans Medium)

On Arch:

```sh
sudo pacman -S wayland noto-fonts meson ninja gcc
```

Clone with submodules, or initialize them afterwards. `build.sh` does this for you.

```sh
git clone --recursive <repo>
# or: git submodule update --init
```

## Build & run

```sh
./build.sh          # builds ThorVG on first run, then ogbar (release)
./build.sh debug    # debug build
./build.sh run      # build and run
```

On first run, `build.sh` builds `build/thorvg/src/libthorvg-1.a` (~600 KB) from the `deps/thorvg` submodule, pinned to tag **v1.1.4**, with these settings:

- `engines=cpu`: software rasterizer only.
- `loaders=ttf`: only the font loader; no SVG, Lottie or images.
- `bindings=capi`: the C API that the Odin binding uses.
- `threads=false`, `extra=`: no task scheduler, no OpenMP; rendering is synchronous.
- `default_library=static`, `static=true`

After that, plain `odin build . -out:ogbar` works too. To rebuild ThorVG (after moving the submodule to another tag), run `rm -rf build/thorvg` and then `./build.sh`. To enable SVG icons later, add `svg` to `-Dloaders` and bind `tvg_picture_*`.

Ctrl-C (SIGINT) kills it without cleanup, which is harmless because the compositor removes the surface when the connection closes.

## Using it

- **Click the clock** to toggle the date. Buttons highlight on hover, and the cursor changes to a hand over them.

## Layout

```
main.odin                                  the bar
build.sh                                   builds ThorVG (once), then ogbar
bindings/thorvg/thorvg.odin                HAND-WRITTEN minimal ThorVG C bindings
deps/odin-wayland/                         submodule: yasinkaraaslan/odin-wayland
deps/thorvg/                               submodule: thorvg/thorvg (tag v1.1.4)
build/thorvg/                              ThorVG build output (gitignored)
protocols/wlr-layer-shell-unstable-v1.xml  protocol XML from wlr-protocols
protocols/wlr/layer_shell.odin             GENERATED bindings (package wlr)
protocols/fractional-scale-v1.xml          protocol XML from wayland-protocols (staging)
protocols/wpfs/fractional_scale.odin       GENERATED bindings (package wpfs)
protocols/cursor-shape-v1.xml              protocol XML from wayland-protocols (staging)
protocols/wpcs/cursor_shape.odin           GENERATED bindings (package wpcs)
```

`wp_viewporter` comes ready-made from `deps/odin-wayland/wp`.

## ThorVG bindings

`bindings/thorvg/thorvg.odin` is written by hand from `deps/thorvg/src/bindings/capi/thorvg_capi.h` and covers only what ogbar uses. It uses `link_prefix = "tvg_"`, so `tvg_shape_new` becomes `tvg.shape_new`.

The ThorVG C API is mostly opaque handles (`Tvg_Canvas`, `Tvg_Paint`), so there are few struct layouts to get wrong. The only structs are `Text_Metrics` (4 floats), `Glyph_Metrics` (2 floats + 2 points) and `Point`. Enums are C `int`.

To add a function, copy its signature from the header into the `foreign lib` block without the `tvg_` prefix.

### ThorVG behavior to know

These were checked against v1.1.4 with a small C test program:

- **Font name.** `tvg_font_load(path)` registers the font under its **file name without extension** (`NotoSans-Medium`). Pass that name to `tvg_text_set_font`.
- **Font size is in points.** Pixels = points × 96/72. Use `tvg.px_to_pt`.
- **Text origin is the top of the line box,** at the ascent, not the baseline. That's the same as microui's `Command_Text.pos`, so text can be translated there directly.
- **Measuring.** `tvg_text_get_glyph_metrics` walks a UTF-8 string one character at a time and returns each `advance`. It works without a canvas, and summing the advances gives the width. `tvg_paint_get_aabb` only gives correct values after `tvg_canvas_update`.
- **`tvg_text_get_text_metrics`** gives ascent (positive) and descent (**negative**), so line height = `ascent - descent`.
- **Ownership.** Paints added to a scene or canvas are owned by it. `tvg_canvas_remove(canvas, NULL)` removes and frees everything. A paint you never add, like the `measurer`, must be freed with `tvg_paint_rel`.
- **Colorspace.** `TVG_COLORSPACE_ARGB8888` is premultiplied, byte-identical to `wl_shm` `ARGB8888`. The software canvas renders straight into the mmapped shm buffer.
- **Clipping.** `tvg_paint_set_clip(scene, shape)` (since 1.0) clips a whole scene to a shape. Before 1.0 this was `set_composite(CLIP_PATH)`.
- **The API changed a lot between 0.15 and 1.0.** Many older examples on the web use the 0.x C API and won't match this binding.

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
   - The root ThorVG scene gets `tvg_paint_scale(scale)`, so microui and all drawing code stay in **logical** pixels while vector shapes and text are rasterized at native resolution.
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
   - ThorVG provides microui's `text_width` (sum of `tvg_text_get_glyph_metrics` advances) and `text_height` (`ascent - descent`).
7. **Render** (`render`). ThorVG keeps a scene graph (retained mode), and ogbar rebuilds it from microui's command list every frame. Each frame:
   - Remove all paints from the last frame and point the software canvas at the free shm buffer.
   - Create a root scene scaled to the output, with a background rect and the accent line.
   - Walk microui's command list:
     - `Clip` → a new sub-scene clipped to that rect (`tvg_paint_set_clip`); the following commands go into it.
     - `Rect` → round-rect shape (button background)
     - `Text` → text paint translated to `pos`
   - Call `canvas_update`, then `canvas_draw(clear = true)` (buffers are reused), then `canvas_sync`.
   - Rebuilding a dozen paints once a second is negligible. A busier UI could keep the paints and only update the ones that changed.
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
| Blend2D + microui (`blend2d-microui`) | ~8.5 MB | ~5.9 MB |
| ThorVG + microui (this branch) | ~7–9 MB | ~2.3–4.4 MB |

## Known limitations / TODO

- No per-glyph font fallback. Characters missing from `FONT_PATH` (CJK, emoji) don't render. Fallback would mean loading several fonts and splitting text by which font has each glyph, or switching the text layer to fcft.
- No kerning or shaping queries in the ThorVG API. Widths are summed glyph advances, which match ThorVG's own simple layout.
- No keyboard input. The bar uses `keyboard_interactivity = none`, so microui only gets the mouse.
- No scroll input.
- There is one bar, on whichever output niri picks. For one bar per monitor, bind each `wl_output` and create one layer surface per output.
- Modules: clock, load (`/proc/loadavg`), memory (`/proc/meminfo`), battery (`BAT0`). Workspaces via niri IPC (`$NIRI_SOCKET`) would be next. They map naturally onto microui buttons.
