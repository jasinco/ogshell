# ogbar

A small toolkit for writing Wayland desktop shells in Odin, in the spirit of [Quickshell](https://quickshell.org): you write your shell as code, and `shell/` handles Wayland, input, rendering and the event loop. Services (audio, network, Bluetooth, power, media, tray, notifications, …) live in `shell/<name>/` packages.

The programs built with it are in `cmd/`:

| Program | What it is |
|---|---|
| `cmd/ogbar` | a status bar with the features of [ashell](https://github.com/MalpenZibo/ashell) (v0.12), configured in `~/.config/ogbar/config.dln`, with the defaults taken from `~/.config/ashell/config.toml` |
| `cmd/minibar` | a small example bar in one file: workspaces, window title, clock with a calendar popup, load, memory, battery |
| `cmd/oglaunch` | the program launcher on its own |

Both bars also open the launcher themselves (`msg launcher`); the shared code is in `launcher/`.

Everything is drawn on the CPU:

- **microui** (`vendor:microui`) runs the widgets: hover, click, keyboard, and a list of draw commands.
- **ThorVG** draws the shapes (backgrounds, highlights, icons) as vector graphics with its software engine, straight into a shared-memory buffer (`wl_shm`).
- **fcft** draws the text: fontconfig finds fonts and falls back per character (CJK, symbols, color emoji), HarfBuzz shapes, and FreeType rasterizes. **pixman** composites the glyphs onto the same buffer.
- Shapes and text are drawn **layer by layer** (one layer per microui root container), so a panel's background correctly covers text underneath it.
- **odin-wayland** plus generated protocol bindings: layer-shell for bars and overlays, xdg popups, fractional-scale for sharp HiDPI, cursor-shape for the mouse cursor. **xkbcommon** turns key codes into text.

No SDL, EGL or GPU. ThorVG is linked statically (it's C++, so libstdc++ is linked too). fcft, pixman and xkbcommon come from the system.

Branches (the others are earlier stages, kept for comparison):

| Branch | Rendering |
|---|---|
| `main` | ThorVG shapes + fcft text + microui: the toolkit, both bars and the launcher |
| `38a0666` (a commit, the first version) | SDL3 |
| `cpu-render` | stb_truetype, no UI library |
| `blend2d-microui` | Blend2D + microui |
| `thorvg-microui` | ThorVG shapes + fcft text + microui, as the `shell/` toolkit, with a small example shell |
| `ashell` | the same toolkit plus services, and an ashell-style bar |

After switching branches, run `git submodule update --init`, because each branch uses different submodules.

Tested on niri. The toolkit should work on any compositor with `zwlr_layer_shell_v1` (Sway, Hyprland, …); the example config also uses niri's IPC for workspaces and windows, and falls back to a plain label without it.

## Dependencies

- Odin `dev-2026-12a`. With [mise](https://mise.jdx.dev), `mise install` gets it (`mise.toml`).
- libwayland-client, libxkbcommon
- meson, ninja and a C++ compiler, to build ThorVG
- fcft (pulls in pixman, fontconfig, FreeType, HarfBuzz and utf8proc)
- libsystemd (sd-bus, for D-Bus)
- libpam (for `oglock`)
- Fonts: `config.font` (default `CommitMonoAlt1,MartianMono Nerd Font Propo`). The icons are Nerd Font (Material Design) glyphs, so a Nerd Font must be installed. Install fonts for the fallbacks you want, e.g. noto-fonts-cjk and noto-fonts-emoji.
- Run-time tools, only for the modules that use them: `pactl` (audio, PipeWire or PulseAudio), `ip` (system info), `curl` (weather). D-Bus services used when present: NetworkManager, UPower, BlueZ, logind (brightness), power-profiles-daemon, MPRIS players, StatusNotifierItem apps. Airplane mode uses `/dev/rfkill` (writable by logged-in users on most distributions).

On Arch:

```sh
sudo pacman -S wayland libxkbcommon fcft systemd-libs pam noto-fonts noto-fonts-cjk noto-fonts-emoji meson ninja gcc \
  libpulse networkmanager iproute2 curl upower bluez
```

Clone with submodules, or initialize them afterwards. `build.sh` does this for you.

```sh
git clone --recursive <repo>
# or: git submodule update --init
```

## Build & run

```sh
./build.sh                  # builds ThorVG on first run, then everything in cmd/ (release)
./build.sh minibar          # just one program
./build.sh debug [app...]   # debug build
./build.sh run [app [args]] # build and run one (default: ogbar)
```

On first run, `build.sh` builds `build/thorvg/src/libthorvg-1.a` (~800 KB) from the `deps/thorvg` submodule, pinned to tag **v1.1.4**, with these settings:

- `engines=cpu`: software rasterizer only.
- `loaders=svg,png`: tray and notification icons. No font loader (fcft draws the text), no Lottie.
- `bindings=capi`: the C API that the Odin binding uses.
- `threads=false`, `extra=`: no task scheduler, no OpenMP; rendering is synchronous.
- `partial=false`: no partial rendering. With it, `canvas_draw(clear = false)` still clears the bounding box of every new shape, which punched transparent holes at rounded corners when drawing in several passes.
- `default_library=static`, `static=true`

After that, plain `odin build cmd/ogbar -out:ogbar` works too (`build.sh` also makes Odin's scratch memory smaller, see [Memory](#memory)). To rebuild ThorVG (after moving the submodule to another tag, after changing the options, or when meson complains that the build directory was made by another meson version), run `rm -rf build/thorvg` and then `./build.sh`.

fcft has no `pkg-config` entry that works on its own here: its `.pc` file requires `tllist`, a header-only library that isn't installed. The binding links `-lfcft -lpixman-1` directly, so this doesn't matter.

Ctrl-C (SIGINT) kills it without cleanup. The compositor removes the surfaces when the connection closes, and the next start replaces the stale IPC socket. `ogbar msg quit` exits cleanly.

## ogbar

Colours and display options are set in `~/.config/ogbar/config.dln` (or `$XDG_CONFIG_HOME/ogbar/`), and saving the file applies them. To start from a file with every setting and its current value:

```sh
mkdir -p ~/.config/ogbar
ogbar --print-config > /tmp/config.dln && mv /tmp/config.dln ~/.config/ogbar/
```

or write only what you want to change; the rest keeps its default:

```
colors.primary: "#E46876"   # colours need quotes: # starts a comment
bar: {
  height: 34
  radius: 0
}
modules.right: ["SystemInfo", "Tray", ["Privacy", "Settings"]]   # [a, b] = one pill
display.thresholds.cpu: [50, 90]
```

- The format is [DeLiN](https://delin-lang.github.io/delin/), a superset of JSON. [`examples/ogbar/config.dln`](examples/ogbar/config.dln) lists all settings with their defaults: `colors`, `opacity`, `bar` (position, height, font, rounding, spacing, animation), `modules` and `display` (indicators, clock formats, thresholds, OSD, toasts).
- A wrong value or an unknown name is skipped, and the rest of the file still applies. If the file can't be parsed at all, the bar keeps what it had. The messages go to stderr; `ogbar msg reload` applies the file again and shows them.
- If `config.dln` is a symlink, changes to the file it points to are not noticed: use `ogbar msg reload`.
- A reload closes the open menu. A service whose module was removed keeps running until ogbar restarts.
- Commands, custom modules, weather, time zones and the remaining options are set in `cmd/ogbar/config.odin` (a `Config` struct literal); rebuild after changing it. The defaults of everything are there too. They mirror your ashell config: the Kanso palette, CommitMonoAlt1, a solid bar at the top on every output, and the modules `Workspaces | Tempo | SystemInfo, Tray, [Privacy, Settings]`.
- The colours also apply to the launcher that ogbar opens, but not to `oglaunch`, `minibar` or `oglock`.

To try every module at once: `odin build cmd/ogbar -define:OGBAR_DEMO=true -out:ogbar-demo`. It uses harmless stand-in commands for updates and custom modules.

| Module | Shows | Interaction |
|---|---|---|
| `Workspaces` | niri workspaces of every output (`All`) or this one (`MonitorSpecific*`), active one filled in its monitor's colour, urgent in the danger colour; `ws_filling` + `ws_max` add empty slots; `ws_names` | click switches, scroll moves up/down (`ws_invert_scroll`) |
| `WindowTitle` | focused window's title or app id (`title_mode`), shortened to `head…tail` | — |
| `SystemInfo` | CPU, memory, swap, disks, IP, download/upload, temperature, coloured by the warn/alert thresholds | click: menu with all of them |
| `KeyboardLayout` | niri's current layout (`layout_labels` renames), hidden with one layout | click/scroll switches |
| `KeyboardSubmap` | Hyprland/MangoWC only; draws nothing on niri | — |
| `Tray` | StatusNotifierItem icons (theme icons, pixmaps, symbolic icons recoloured), attention dot; passive items and `tray_blocklist` regexes hidden | left: menu (or activate if it has none), right: activate, middle: secondary activate |
| `Tempo` | clock in `clock_formats` (strftime subset), optional time-zone label and weather | click: calendar (+ weather) menu (`week_start`: `Monday` or `Sunday`), right-click cycles formats, scroll cycles `timezones` |
| `Privacy` | microphone in use, camera open, screencast (niri), in the warning colour | — |
| `Settings` | `settings_indicators`: idle inhibitor, power profile, volume, mic muted, Bluetooth, network, VPN, battery (`battery_format`), brightness, peripheral batteries | click: settings panel, scroll: volume |
| `MediaPlayer` | MPRIS: play state, `artist - title` | `media_left/middle/right` (menu, prev, play/pause, next), scroll: player volume |
| `Notifications` | bell (crossed out in do-not-disturb) and count | click: notification centre, right-click: do not disturb |
| `Updates` | count from `updates_check_cmd` (lines `name old -> new`), every `updates_interval` | click: list, Update (`updates_cmd`) and Check now |
| `Custom` | `custom_modules`: icon/text, `listen_cmd` printing Waybar-style JSON lines (`text`, `alt`, `tooltip`), `icons` regexes on `alt`, `alert` regex shows a red dot | click `command`, right/middle/scroll commands |

**Menus** open under their module over a dimmed full-screen overlay (`menu_backdrop`); click outside or press Esc to close. Only one is open at a time.

- **Settings**: battery with time left, health and charge cycles, and peripheral batteries; lock and power buttons. Sliders for volume, microphone, screen brightness (through logind, no root needed) and the keyboard backlight; clicking the slider's icon mutes. Tiles: Wi-Fi, VPN, Bluetooth (each with a chevron to a list), wired, power profile, idle inhibitor, airplane mode, do not disturb, `custom_buttons` (with an optional `status_command` that makes them toggles). Sub-pages: output and input devices, Wi-Fi networks (connect, disconnect, rescan, password for new secured networks), VPN connections, Bluetooth devices (connect/disconnect, battery), and the power menu (`lock_cmd`, `suspend_cmd`, `hibernate_cmd`, `reboot_cmd`, `shutdown_cmd`, `logout_cmd`). Optional "More…" commands per list.
- **System info** (the CPU as one block per core, filling up with its load), **calendar** (‹ › change month, the title returns to today; Monday first) with **weather** when `weather_location` is set, **tray menus** (dbusmenu, with submenus, check and radio items), **media** (all players: prev / play-pause / next, volume, raise), **notification centre** (actions, dismiss, clear all, do not disturb), **updates**.

**Overlays**:

- **Animations**: menus, the OSD and toasts fade, menus follow the height of their contents, toasts slide in and close gaps, hover and the active workspace ease. `animation` in the config multiplies every duration (0 = off).
- **OSD** at the bottom of the screen for IPC volume, microphone, brightness, airplane-mode and idle-inhibitor changes (`osd`, `osd_timeout_ms`).
- **Toasts** for new notifications (`toast_position`, `toast_timeout_ms`, `toast_limit`). Critical ones stay until dismissed; do not disturb hides the rest.

**Notifications** only work when no other daemon (mako, dunst, swaync, …) owns `org.freedesktop.Notifications`. Otherwise the module shows a crossed-out bell, and the centre explains why. The **tray** registers as a host with an existing `StatusNotifierWatcher`, or becomes the watcher itself, and takes over if the watcher exits.

**Weather** is off by default, because it makes network requests: set `weather_location` to `{city = "Taipei"}`, `{lat = 25.03, lon = 121.56}` or `{current = true}` (IP geolocation through ip-api.com, over unencrypted HTTP). Forecasts come from Open-Meteo every 30 minutes.

**IPC**: `ogbar msg <command>`, the same commands as ashell, plus a few:

| Command | Does |
|---|---|
| `toggle-visibility`, `set-visibility true\|false` | hide or show the bars |
| `volume-up`, `volume-down`, `volume-toggle-mute` | default output, by `volume_step`, up to `max_volume` |
| `microphone-up`, `microphone-down`, `microphone-toggle-mute` | default input |
| `brightness-up`, `brightness-down` | screen backlight, 5 % |
| `toggle-airplane-mode`, `toggle-idle-inhibitor` | |
| `menu settings\|sysinfo\|tempo\|media\|notifications\|updates [page]` | open a menu without clicking; for settings, `page` is `output`, `input`, `wifi`, `bluetooth`, `vpn` or `power` |
| `launcher [folder [query]]` | the [launcher](#the-launcher) |
| `reload` | read `config.dln` again and list its mistakes |
| `outputs`, `ping`, `quit` | |

Bind them in niri's config, for example:

```kdl
binds {
    XF86AudioRaiseVolume  allow-when-locked=true { spawn "ogbar" "msg" "volume-up"; }
    XF86AudioLowerVolume  allow-when-locked=true { spawn "ogbar" "msg" "volume-down"; }
    XF86AudioMute         allow-when-locked=true { spawn "ogbar" "msg" "volume-toggle-mute"; }
    XF86MonBrightnessUp   allow-when-locked=true { spawn "ogbar" "msg" "brightness-up"; }
    XF86MonBrightnessDown allow-when-locked=true { spawn "ogbar" "msg" "brightness-down"; }
    Mod+D { spawn "ogbar" "msg" "launcher"; }
}
```

Run only one bar at a time in practice: ogbar and ashell side by side both reserve space, and only one of them can be the notification daemon or the tray watcher.

## minibar

The example shell from the `thorvg-microui` branch, for reading: all of it is in `cmd/minibar/main.odin`, colors and sizes included. `minibar msg launcher`, `minibar msg calendar` and `minibar msg outputs` work like ogbar's commands.

## The launcher

Finds installed apps and your own folders. It comes in two forms with the same
features: `msg launcher` in both bars, and `oglaunch`, a program of its own that works
next to any bar (or none).

```sh
oglaunch                 # open it; run again to close it
oglaunch power           # open straight into a folder
oglaunch calc "2+2"      # ... with something typed already
oglaunch --daemon        # optional: stay in the background
oglaunch msg quit        # stop that
```

```kdl
// niri
Mod+D { spawn "/path/to/oglaunch"; }
```

| Key | |
|---|---|
| Enter | run or open |
| Tab | open a folder, otherwise next item |
| Up/Down, Ctrl+P/N, Ctrl+K/J, Page Up/Down | move |
| Esc | back, then close |
| Backspace with nothing typed | back |

Input methods work in the search box, and a folder's prefix also matches its
full-width form (`？` for `?`).

To avoid slips, only the arrow keys repeat when held (after 250 ms, every
80 ms); any other key acts once per press. A key that bounces (pressed again within 40 ms of
its release) counts once. `key_debounce`,
`key_repeat_delay` and `key_repeat` in `launcher.Options` change the times. Text that an input method
composes is up to the input method.

What you use often moves up. If nothing else fits, the typed text can be run as
a command. Usage counts are kept in `~/.local/state/oglaunch/history`.

### Registering a folder

Put a folder, or a symlink to one, in `~/.config/oglaunch/`. That's all: it is
read each time the launcher opens. Scripts in it run, `.desktop` files launch,
subfolders open, and other files open with `xdg-open`.

```sh
mkdir -p ~/.config/oglaunch
ln -s ~/scripts ~/.config/oglaunch/scripts
cp -r examples/oglaunch/calc ~/.config/oglaunch/
```

To decide yourself what a folder shows and does, add any of these:

- **`list`** (executable): prints the items, one per line, as `title`, as
  `title<TAB>subtitle<TAB>arg<TAB>icon`, or as JSON with the keys `title`,
  `subtitle`, `arg`, `icon` and `exec`.
- **`run`** (executable): called with the chosen item's `arg` (its title if it
  has none) and the typed text. Without `run`, the item's `exec` is run.
- **`folder.json`**:

| Key | |
|---|---|
| `name`, `description`, `icon` | how it looks; `icon` is a theme name, a path or a character |
| `keywords` | more words to find it by |
| `prefix` | typing this at the top level opens the folder, like `=` |
| `live` | `list` gets the typed text as `$1` and runs again as you type |
| `stay` | stay open after running an item, and refresh the list |
| `terminal` | run its scripts in a terminal |

Scripts run with the folder as their working directory. Opening a folder runs
its `list`, so only register folders you trust.

`examples/oglaunch/` has a calculator (`=`, needs `qalc` and `wl-copy`), web
search (`?`), niri windows, a power menu and a plain folder of scripts.

`OGLAUNCH_DIR` points it at another folder than `~/.config/oglaunch`. Terminal
programs use `$TERMINAL`, or the first known terminal that is installed.

Tests: `odin test launcher`.

## The screen locker

`oglock` locks the screen through `ext-session-lock-v1` and checks your password with PAM. It returns once the screen is really locked, so it can be used before suspending, and stays in the background until you unlock.

```sh
./oglock --check    # first: does it accept your password? Doesn't lock anything
./oglock            # lock
./oglock msg locked # "yes" or "no" (over ssh, set WAYLAND_DISPLAY and XDG_RUNTIME_DIR to those of the session)
```

Configure it in `cmd/oglock/config.odin` (wallpaper: PNG or SVG; colours, fonts, clock, PAM services). Keys: Enter submits, Esc or Ctrl+U clears, and Esc also gives up on a check that hangs; the next one then waits two seconds.

For [swayidle](https://github.com/swaywm/swayidle), with swaylock in case `oglock` fails:

```
timeout 300 'systemd-run --user --scope --collect --quiet sh -c "oglock || swaylock -f" || swaylock -f'
before-sleep 'systemd-run --user --scope --collect --quiet sh -c "oglock || swaylock -f" || swaylock -f'
```

`systemd-run` matters if swayidle is a systemd service: stopping or restarting that also kills what it started, and then nobody is left to ask for the password.

Install it where only root can write, e.g. `sudo install -m755 oglock /usr/local/bin/oglock`, so that no other program of yours can replace it.

How it keeps the screen locked:

- The compositor does the locking. If `oglock` dies, the session stays locked and shows nothing of your windows. Only a password that PAM accepted unlocks it.
- A small supervisor process starts the locker again if it crashes, then without the wallpaper, in case that is the reason.
- Each session (compositor) has its own lock. If `oglock` isn't sure within 4 seconds that the screen is locked, it returns an error, so that you can start another locker.
- If you `kill` it, nobody is left to ask for the password. From another TTY (Ctrl+Alt+F3), start a new one: `WAYLAND_DISPLAY=wayland-1 XDG_RUNTIME_DIR=/run/user/$UID ./oglock`, with the names of your session. It takes over the lock.
- It refuses to lock if no PAM service from the config exists, because then no password would work. It uses `/etc/pam.d/oglock` if you make one, else swaylock's.
- Each password is checked by a short-lived helper process, and is erased from memory as soon as it was handed over. Other programs of yours can't read the locker's memory or open the socket to the helper, and it leaves no core dumps.

PAM counts wrong passwords: with `pam_faillock`'s defaults, three lock the account for ten minutes, for `sudo` as well. The locker shows PAM's message then.

## Writing a shell with `shell/`

A shell is a `Config` of callbacks. Everything runs on one thread; draw procs are immediate-mode microui code that runs whenever the window redraws.

```odin
// cmd/myshell/main.odin
import "../../shell"
import "../../shell/niri"

main :: proc() {
    os.exit(shell.run({
        app_id       = "myshell",                 // layer namespace, IPC socket name
        font         = "Noto Sans", font_size = 13,
        setup        = proc() {
            niri.start()
            shell.timer_start(time.Second, proc(t: ^shell.Timer) {shell.redraw_all()}, align = true)
        },
        output_added = proc(o: ^shell.Output) {
            shell.window_open({
                output = o, layer = .Top, anchor = {.Top, .Left, .Right},
                height = 28, exclusive_zone = 28, background = {30, 30, 46, 230},
                draw = proc(w: ^shell.Window, ctx: ^mu.Context) {
                    r := shell.row(ctx, {0, 0, w.size.x, w.size.y})
                    for ws in niri.workspaces_on(w.output.name) {
                        if .LEFT in shell.row_button(&r, .Left, fmt.tprint(ws.idx), FG, id = fmt.tprint(ws.id), active = ws.is_active) {
                            niri.focus_workspace(ws.id)
                        }
                    }
                    shell.row_label(&r, .Right, clock(), FG)
                },
            })
        },
        ipc = proc(args: []string) -> string { ... }, // `myshell msg a b` -> {"a", "b"}
    }))
}
```

### API

| Area | What you get |
|---|---|
| **Lifecycle** (`shell.odin`) | `run(Config)`, `quit()`, `redraw_all()`, `outputs()`, `windows()`, `watch_fd(fd, cb)` / `unwatch` for any fd you want polled |
| **Outputs** (`output.odin`) | `Output{name, description, x, y, width, height, scale, user}`, announced through `output_added` / `output_removed`; `output_by_name` |
| **Windows** (`window.odin`) | `window_open(Window_Desc)` for layer-shell surfaces: `layer`, `anchor`, `width`/`height` (0 = stretch along an axis anchored on both sides), `exclusive_zone`, `margin`, `keyboard` (`None`, `Exclusive`, `On_Demand`), `background`, `corner_radius`, `widget_radius`, and callbacks `draw`, `key`, `closed`, plus `user`. Change fields, then `window_update(w)`. `window_close`, `window_redraw`. |
| **Popups** | `popup_open(parent, anchor_rect, desc, placement = .Below, grab = true)`: an xdg popup placed by the compositor (it slides or flips to stay on screen). With `grab`, a click outside closes it. Opening one from a click handler gives the grab its input serial. |
| **Input** (`input.odin`) | Pointer, buttons and scroll go to microui (`ctx.scroll_delta`). Keyboard via xkbcommon: text and editing keys go to microui (so `mu.textbox` works), with key repeat; `key_debounce`, `key_repeat_delay`, `key_repeat_gap` and `only_arrows_repeat` in `Window_Desc` tame it. For input methods (fcitx5, ibus), use `text_field` instead (`textinput.odin`): it shows the text being composed, and tells the input method where the caret is and, with `purpose`, what the field is for. `text_input_composing` says whether something is being composed. A window's `key` hook sees each `Key_Event{sym, text, pressed, repeat, ctrl, shift, alt, logo}` first and can consume it. The cursor turns into a hand over anything hovered. |
| **Text** (`text.odin`) | `font_create(pattern, size)` returns a `mu.Font` to pass to widgets or set as `ctx.style.font`. Fonts are created per output scale on demand. `text_width`, `text_height` in logical px. |
| **Widgets** (`widgets.odin`) | `label`, `button` (returns which mouse buttons clicked it; a stable `id` keeps it the same widget while its text changes), `hovered`, `center`, and `row` / `row_label` / `row_button` / `row_slot` / `row_remaining` for bars that fill from both ends. All of microui's own widgets work too. |
| **Animation** (`anim.odin`) | `enter_ms`, `exit_ms` and `slide` in `Window_Desc` fade a window in and out. In a draw callback, `animate(ctx, id, target)` and `animate_color` return a value that eases to its target; `fade(ctx, rect, alpha)` sets the opacity of a part. `set_animation_scale(0)` or `SHELL_ANIMATION=0` turns it all off, `2` is half speed. Frames follow the compositor's frame callbacks, and only while something moves. |
| **Locking** (`lock.odin`) | `session_lock(Lock_Desc)` locks the session and opens a window on every output, later ones included; `session_unlock`, `session_locked`. `shell/pam` checks passwords: `pam.verify(service, password, done)`. `window_set_backdrop` puts a picture behind a lock window; `caps_lock()` and `keyboard_layout()` for its indicators. |
| **Sources** (`sources.odin`) | `timer_start(interval, cb, align, repeat)` / `timer_stop`; `process_run(argv, on_line, on_exit)` streams stdout lines (pidfd-reaped, no zombies); `exec(argv...)`, `exec_shell(cmdline)`, `process_kill`; `read_file` for `/proc` and `/sys`; `unix_connect`, `write_all`, `Line_Reader` for socket protocols. |
| **IPC** (`ipc.odin`) | `$XDG_RUNTIME_DIR/<app_id>.sock`. One request per connection: arguments joined by tabs, then a newline; the reply is the handler's return value. A second instance refuses to start while one is running. |
| **niri** (`shell/niri`) | `start(changed)` subscribes to niri's event stream. `state` holds `workspaces`, `windows`, `focused_window`, `keyboard_layouts` and `overview_open`, all kept current. Queries: `workspaces_on(output)`, `workspace(id)`, `window(id)`, `focused_window()`, `window_output(w)`, `keyboard_layout()`. Actions: `action(json)`, `focus_workspace`, `focus_workspace_up`/`down`, `focus_window`, `toggle_overview`, `spawn`. |

Rules of thumb:

- **Redraws are explicit.** Windows redraw on input, configure, scale changes and `redraw_all()` / `window_redraw()`. Call one of those from a timer or service callback when what you show changed; `niri.start()` does it for you by default.
- **Closing is safe anywhere.** `window_close`, `timer_stop` and `unwatch` may be called from any callback, including the window's own `draw` or `key`. A closed window's `closed` callback runs right away; its memory is freed at the end of the loop iteration. With `exit_ms`, only its last picture stays to fade out, without input; `window_close(w, animated = false)` skips that.
- **`draw` runs inside a full-window microui container** with no frame or padding. Use absolute rects (`shell.row`, `shell.center`) or microui's own `layout_row`.
- **Coordinates are logical pixels.** The toolkit renders at the output's real scale.
- Per-window state goes in `Window_Desc.user`; per-output state in `Output.user`.

## Layout

```
cmd/ogbar/                                 the ashell-style bar
  main.odin                                setup, bars, IPC, shared helpers
  config.odin                              the default configuration, theme and icons
  config_file.odin                         reads and reloads ~/.config/ogbar/config.dln
  bar.odin                                 the bar modules
  menus.odin                               the menus
  settings.odin                            the settings panel
  overlays.odin                            OSD and toasts
  extras.odin                              updates, custom modules, strftime
cmd/minibar/main.odin                      the small example bar
cmd/oglaunch/main.odin                     the launcher as a program
cmd/oglock/                                the screen locker: main (processes), ui, config
launcher/                                  the launcher, shared by all three
  launcher.odin                            the window, keys and drawing
  items.odin                               items, levels, searching, running an item
  folders.odin                             user folders
  apps.odin                                .desktop files
  match.odin                               fuzzy matching and usage history
examples/oglaunch/                         example launcher folders
shell/                                     the toolkit (package shell)
  shell.odin                               Config, run, event loop, registry, fd watches
  output.odin                              wl_output tracking
  window.odin                              layer-shell windows, xdg popups, shm buffers, frames
  input.odin                               seat, pointer, keyboard (xkb), key repeat, cursor
  textinput.odin                           input methods: text_field, composed text (text-input-v3)
  render.odin                              microui commands -> layers -> ThorVG + fcft
  text.odin                                fonts per scale, measuring
  widgets.odin                             label, button, row layout, slider, progress, fit_text
  image.odin                               images (SVG, PNG, raw ARGB), icon-theme lookup
  sources.odin                             timers, processes, files, unix sockets
  ipc.odin                                 the `<app> msg` socket
  lock.odin                                session lock
shell/pam/pam.odin                         checking the password, in a helper process
shell/dbus/dbus.odin                       D-Bus on sd-bus: calls, properties, signals, serving objects
shell/niri/niri.odin                       niri IPC: workspaces, windows, layouts, screencasts
shell/audio/audio.odin                     sinks/sources/volume/recording apps (pactl)
shell/network/network.odin                 Wi-Fi, wired, VPN (NetworkManager D-Bus), airplane mode (/dev/rfkill)
shell/bluetooth/bluetooth.odin             adapter and devices (BlueZ)
shell/power/power.odin                     batteries, brightness, keyboard backlight, power profiles (UPower, logind)
shell/mpris/mpris.odin                     media players (MPRIS)
shell/tray/tray.odin                       system tray host and watcher (StatusNotifierItem, dbusmenu)
shell/notifd/notifd.odin                   notification daemon
shell/sysinfo/sysinfo.odin                 CPU, memory, disks, temperature, network rates (/proc, /sys)
shell/privacy/privacy.odin                 camera in use (/proc/*/fd)
shell/weather/weather.odin                 Open-Meteo forecasts (curl)
build.sh                                   builds ThorVG (once), then the programs in cmd/
bindings/thorvg/thorvg.odin                HAND-WRITTEN minimal ThorVG C bindings
bindings/fcft/fcft.odin                    HAND-WRITTEN fcft 3.x bindings
bindings/pixman/pixman.odin                HAND-WRITTEN minimal pixman bindings
bindings/xkbcommon/xkbcommon.odin          HAND-WRITTEN minimal xkbcommon bindings
bindings/sdbus/sdbus.odin                  HAND-WRITTEN sd-bus bindings (non-variadic API only)
deps/odin-wayland/                         submodule: yasinkaraaslan/odin-wayland
deps/odin_delin/                           submodule: jasinco/odin_delin, the parser for config.dln
deps/thorvg/                               submodule: thorvg/thorvg (tag v1.1.4)
build/thorvg/                              ThorVG build output (gitignored)
protocols/wlr-layer-shell-unstable-v1.xml  protocol XML from wlr-protocols
protocols/wlr/layer_shell.odin             GENERATED bindings (package wlr)
protocols/fractional-scale-v1.xml          protocol XML from wayland-protocols (staging)
protocols/wpfs/fractional_scale.odin       GENERATED bindings (package wpfs)
protocols/cursor-shape-v1.xml              protocol XML from wayland-protocols (staging)
protocols/wpcs/cursor_shape.odin           GENERATED bindings (package wpcs)
protocols/idle-inhibit-unstable-v1.xml     protocol XML from wayland-protocols (unstable)
protocols/zwpii/idle_inhibit.odin          GENERATED bindings (package zwpii)
protocols/text-input-unstable-v3.xml       protocol XML from wayland-protocols (unstable)
protocols/zwpti/text_input.odin            GENERATED bindings (package zwpti)
```

`wp_viewporter` and `xdg_wm_base` come ready-made from `deps/odin-wayland/wp` and `deps/odin-wayland/xdg`.

## ThorVG bindings

`bindings/thorvg/thorvg.odin` is written by hand from `deps/thorvg/src/bindings/capi/thorvg_capi.h` and covers only what the toolkit uses. It uses `link_prefix = "tvg_"`, so `tvg_shape_new` becomes `tvg.shape_new`.

The ThorVG C API is mostly opaque handles (`Tvg_Canvas`, `Tvg_Paint`), so there are few struct layouts to get wrong. Enums are C `int`. The binding still declares ThorVG's text functions, but nothing uses them, and the build has no font loader for them.

To add a function, copy its signature from the header into the `foreign lib` block without the `tvg_` prefix.

### ThorVG behavior to know

These were checked against v1.1.4 with a small C test program:

- **Ownership.** Paints added to a scene or canvas are owned by it. `tvg_canvas_remove(canvas, NULL)` removes and frees everything.
- **Colorspace.** `TVG_COLORSPACE_ARGB8888` is premultiplied, byte-identical to `wl_shm` `ARGB8888`. The software canvas renders straight into the mmapped shm buffer.
- **Multiple passes on one buffer.** `canvas_draw(clear = false)` paints over what's already in the buffer, **only when ThorVG is built with `partial=false`**. With partial rendering compiled in (the default), it clears each new shape's bounding box first: a rounded rect drawn in a second pass leaves fully transparent corners. Each layer is its own ThorVG pass, and only the first one clears.
- **Use `TVG_ENGINE_OPTION_DEFAULT`,** not `SMART_RENDER`. Smart (partial) rendering only redraws regions ThorVG thinks changed, which would leave stale pixels once fcft text is drawn between passes.
- **Clipping.** `tvg_paint_set_clip(scene, shape)` (since 1.0) clips a whole scene to a shape; before 1.0 this was `set_composite(CLIP_PATH)`. The toolkit doesn't use it: microui already intersects every rect with its clip rect, and pixman clips the text.
- **The API changed a lot between 0.15 and 1.0.** Many older examples on the web use the 0.x C API and won't match this binding.

### Why ThorVG doesn't draw the text

ThorVG v1.1.4 can render text, but tests showed it can't do fallback:

| Test | Result |
|---|---|
| Missing glyph (`中` in Noto Sans) | Returns success and draws a tofu box; the API can't tell you a glyph is missing |
| Noto Sans CJK `.ttc` | Fails to load; no font-collection support |
| A single font extracted from the `.ttc` | Loads only with the separate `otf` loader (CFF outlines) |
| Noto Color Emoji | Fails to load; bitmap glyphs aren't supported |

## fcft and pixman bindings

Both are hand-written from `/usr/include/fcft/fcft.h` and `/usr/include/pixman-1/pixman.h`. `fcft_font`, `fcft_glyph`, `fcft_text_run` and `pixman_region32_t` were checked against C with `sizeof`/`offsetof`:

| Type | Size | Offsets checked |
|---|---|---|
| `fcft.Font` | 56 | `subpixel` @48 |
| `fcft.Glyph` | 56 | `pix` @16, `advance` @40, `is_color_glyph` @48 |
| `fcft.Text_Run` | 24 | |
| `px.Region32` | 24 | |
| `px.Color` | 8 | |

How the toolkit uses fcft:

- **Font.** `fcft_from_name(["Noto Sans:weight=medium"], "pixelsize=…")`. The first name is the primary font; fontconfig adds fallbacks for any character it lacks. More names can be listed as explicit fallbacks.
- **Pixel size.** fcft renders at device-pixel size, so each `font_create` font gets one fcft font per output scale, created on first use (`font_get`).
- **Measuring for microui.** `text_width` = sum of `advance.x` divided by the scale. `text_height` = `(ascent + descent) / scale`.
- **Shaping.** `fcft_rasterize_text_run_utf32` is used when `fcft_capabilities()` reports `TEXT_RUN_SHAPING` (HarfBuzz build), otherwise `fcft_rasterize_char_utf32` per character. Runs must be freed with `fcft_text_run_destroy`. Glyphs are cached by fcft and must **not** be freed.
- **Drawing a glyph.** Its top-left is at `(pen + glyph.x, baseline − glyph.y)`, where baseline = line top + `font.ascent`.
  - Normal glyphs are coverage masks: `pixman_image_composite32(OVER, solid_color, glyph.pix, dst, …)`.
  - Color emoji (`is_color_glyph`) are full images: `composite32(OVER, glyph.pix, NULL, dst, …)`.
- **Antialiasing.** `FCFT_SUBPIXEL_NONE` (grayscale). Subpixel (LCD) antialiasing assumes an opaque background and looks wrong on a translucent bar.
- **pixman colors** are 16 bits per channel and premultiplied; `px.color_from_rgba8` converts.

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

### idle-inhibit (no fixes needed)

```sh
curl -fsSL -o protocols/idle-inhibit-unstable-v1.xml \
  https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml
cd protocols/zwpii
/tmp/wl-scanner ../idle-inhibit-unstable-v1.xml idle_inhibit.odin zwpii false false ../../deps/odin-wayland
cd ../.. && odin check protocols/zwpii -no-entry-point
```

### ext-session-lock (no fixes needed)

```sh
curl -fsSL -o protocols/ext-session-lock-v1.xml \
  https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/staging/ext-session-lock/ext-session-lock-v1.xml
cd protocols/extlock
/tmp/wl-scanner ../ext-session-lock-v1.xml session_lock.odin extlock false false ../../deps/odin-wayland
cd ../.. && odin check protocols/extlock -no-entry-point
```

### text-input (no fixes needed)

```sh
curl -fsSL -o protocols/text-input-unstable-v3.xml \
  https://gitlab.freedesktop.org/wayland/wayland-protocols/-/raw/main/unstable/text-input/text-input-unstable-v3.xml
cd protocols/zwpti
/tmp/wl-scanner ../text-input-unstable-v3.xml text_input.odin zwpti false false ../../deps/odin-wayland
cd ../.. && odin check protocols/zwpti -no-entry-point
```

## How it works

1. **Globals.** `wl_compositor`, `wl_shm`, `wl_seat` (v5), every `wl_output` (v4) and `zwlr_layer_shell_v1`; if available `xdg_wm_base` (popups), `wp_viewporter`, `wp_fractional_scale_manager_v1` and `wp_cursor_shape_manager_v1`. Outputs are announced on their first `done`; `global_remove` closes their windows.
2. **Windows.** Each one has a `wl_surface` with a viewport and a fractional-scale object, plus a role:
   - **Layer surface**: `get_layer_surface`, anchor/size/margins/exclusive zone/keyboard mode, an empty commit, then draw on the first `configure`.
   - **Popup**: an `xdg_surface` + `xdg_popup` from an `xdg_positioner` (anchor rect, size, slide/flip constraints), attached to a layer-surface parent with `zwlr_layer_surface_v1.get_popup` or to a popup parent directly; optional `grab` with the last button/key serial. `popup_done` closes it.
   - Each window has its own microui context, two buffers and an input queue.
3. **Scale.** `preferred_scale` arrives as scale × 120 (180 = 1.5×).
   - The buffer is `round(logical × scale)` pixels; `viewport.set_destination(logical w, h)` maps it back.
   - Each ThorVG layer scene gets `tvg_paint_scale(scale)`, so microui and the shape code stay in **logical** pixels while shapes are rasterized at native resolution.
   - fcft works in device pixels: text positions are multiplied by the scale, and fonts are created at the scaled pixel size.
   - Without fractional-scale, an integer output scale uses `wl_surface.set_buffer_scale` instead. Never both.
4. **Buffers.** Two `wl_shm` buffers per window, each a `memfd_create` + `mmap` region. A buffer is `busy` from commit until `wl_buffer.release`. If both are busy the window stays dirty and the loop blocks until a release arrives.
5. **Input.**
   - Pointer events go to the window under the pointer; keyboard events to the window with keyboard focus. Both are queued per window and fed to microui at the start of its next frame.
   - Keys: the keymap fd is mmapped into xkbcommon; `key + 8` gives a keysym and UTF-8. The window's `key` hook runs first; otherwise editing keys map to `mu.Key` and printable text goes to `mu.input_text`. Repeat uses a `timerfd` armed with the compositor's delay and rate.
   - The cursor is set through `wp_cursor_shape_device_v1`: `default`, or `pointer` while `hover_id != 0`.
   - Listeners must fill **every** event field. libwayland crashes on a nil handler if the compositor sends that event.
6. **UI frame.** microui runs in logical pixels: the toolkit opens one `NO_FRAME | NO_TITLE | …` root container covering the window and calls `draw` inside it. fcft provides microui's `text_width` and `text_height`.
7. **Render** (`render.odin`): layers, then shapes, then text.
   - **Layers.** microui links its root containers in z order with `Jump` commands. Its own iterator follows jumps silently, so the toolkit walks the command list itself, and every `Jump` ends one layer.
   - **Collecting a layer:** `Rect` → a round-rect shape (`widget_radius`, clamped to half the rect) in the layer's ThorVG scene; `Icon` → a stroked or filled path (close, check, ▸, ▾, resize); `Clip` → stored with the following text items; `Text` → queued (string, font, position, color, clip).
   - **Flushing a layer:** ThorVG `canvas_update` → `canvas_draw(clear = first layer only)` → `canvas_sync` → `canvas_remove(NULL)`; then, for each text item, set the pixman clip region (device pixels) and composite its glyphs.
   - The window background is in the first layer, so the first ThorVG pass clears the buffer.
   - **Result:** within a layer, text is above shapes (microui draws a widget's background before its text). Across layers, a higher container's shapes cover lower containers' text.
8. **Event loop.** One `poll()` over the Wayland connection and every watched fd (timers, process pipes and pidfds, IPC sockets, niri's socket), with the standard read sequence: `prepare_read` → `flush` → `poll` → `read_events`/`cancel_read` → `dispatch_pending`, then the callbacks of ready fds.
   - Before polling, every dirty window draws. microui works out hover from the *previous* frame, so after input a window draws once more (`settle`).
   - Closed windows, watches and outputs are freed at the end of the iteration.
   - When idle, the process uses no CPU.

## Memory

Measured on niri at 1.5×; flat over time, no GPU memory:

| Version | Total resident | Fair share (PSS) |
|---|---|---|
| SDL3 (`38a0666`) | ~107 MB | ~37 MB, plus ~25 MB GPU |
| stb_truetype (`cpu-render`) | ~4.7 MB | ~2 MB |
| Blend2D + microui (`blend2d-microui`) | ~8.5 MB | ~5.9 MB |
| ThorVG + microui, ThorVG text (`e0e64f7`) | ~7–9 MB | ~2.3–4.4 MB |
| ThorVG + fcft + microui, single bar (`thorvg-microui`, before `shell/`) | ~16 MB | ~5 MB |
| Example shell on `shell/` (bar, calendar, launcher, niri) | ~24 MB | ~12 MB |
| ashell-style bar (`ashell`), your config, idle | ~25 MB | ~12 MB, plus ~0.7 MB for its `pactl subscribe` |
| for comparison: ashell 0.12.1, same config | ~58 MB | ~33 MB, plus ~70 MB GPU |

The example shell was measured after the launcher and the calendar had been opened, and stayed flat over 60 calendar open/close cycles. Compared with the single bar, it loads a second (bold) font, the fallback font for a symbol in the window title, the niri state and the list of programs in `$PATH`; I haven't measured how much each one costs.

With fcft, total resident memory is mostly fontconfig's memory-mapped font cache, which other programs share, so ogbar's own share (PSS) stays around 5 MB. Fallback fonts are only loaded when a character needs them, so showing CJK text or emoji raises memory by the size of those fonts.

The launcher needs 10 to 20 MB more while it is open, mostly to decode icons. A second after a window closes, the toolkit gives freed memory back to the system (`trim_later` in `shell/shell.odin`), and `build.sh` sets `-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144`, because every page touched in Odin's default 4 MB scratch blocks stays resident. Fair share after five launcher searches at 1.5×, in a nested niri, without and with both: `ogbar` 15 → 10 MB, `minibar` 14 → 9 MB, `oglaunch --daemon` 19 → 7 MB. `oglock` keeps the default blocks, since Odin wipes the block it keeps but not the ones it frees.

Idle CPU, same 60 s: ogbar ~0.7 %, ashell ~0.5 %. `SHELL_PROFILE=1 ./ogbar` prints frames drawn and time spent drawing every 10 s (about 2 ms a frame on this laptop, ~1.3 frames a second idle).

### Checking for leaks

```sh
# Odin allocations: live total every 10 s, bad frees, and the holders at exit
odin build cmd/ogbar -debug -define:OGBAR_TRACK=true -out:ogbar-track
# use-after-free, overflows and leaks, including inside the C libraries
odin build cmd/ogbar -debug -sanitize:address -out:ogbar-asan
```

Run it, open and close things (`ogbar msg menu ...`), then `ogbar msg quit`. The live total should level off.

The ashell-style bar runs more services (D-Bus on two buses, NetworkManager, UPower, BlueZ, the tray with its icons, a `pactl subscribe` child process) and links ThorVG's SVG and PNG loaders. After opening every menu, 120 more open/close cycles added 32 kB and then stayed flat.

## Known limitations / TODO

- `oglock`: dead keys and compose sequences don't work (as everywhere in the toolkit), so a password that needs them can't be typed. Only one password prompt per attempt (no one-time codes), no fingerprint. `loginctl unlock-session` doesn't unlock it.
- Popups (`popup_open`) fade in but not out. A dismissed notification disappears at once, because its data is gone; the others then close the gap.
- Input methods don't get the text around the caret, so features that rewrite already finished text don't work.
- The launcher shows at most 5000 items per folder.
- Text color alpha is applied to normal glyphs but not to color emoji.
- Layers are only as fine as microui's root containers. Two overlapping widgets inside the *same* container would still draw text above both shapes; microui never does that by itself.
- Rects partly cut by a clip rect lose the rounding on the cut side (microui clips them to plain rects before the toolkit sees them).
- Only the first `wl_seat` is used. No touch or tablet input, no clipboard for microui's textbox (Ctrl+C/V stay inside the textbox).
- Output changes after the first `done` (mode, scale) update the `Output` struct but don't call `output_added` again; windows follow scale changes through fractional-scale.
- Compared with ashell: no tooltips (custom modules' `tooltip` is read but not shown), no Hyprland/Sway support (workspaces, title and layouts come from niri), no `KeyboardSubmap`, no scroll on menus with very long lists (lists are capped instead), no hover menus. The OSD only shows for IPC changes, as in ashell.
- Audio goes through `pactl` child processes instead of the native PulseAudio/PipeWire API, so each audio change starts a process (sliders are rate-limited to one change per 60 ms).
- New Wi-Fi networks get a password only (WPA/WPA2/WPA3 personal); enterprise networks (802.1X, e.g. eduroam) need a saved connection made elsewhere, or a `wifi_more_cmd`.
- Camera detection only sees processes of your own user.

## License

MIT, see [LICENSE](LICENSE). The protocol files in `protocols/` and the submodules in `deps/` have licenses of their own.
