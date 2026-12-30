# ogshell

A Wayland desktop shell written in Odin, and the small toolkit it is built on. In the spirit of [Quickshell](https://quickshell.org), a shell is written as code, and `shell/` handles Wayland, input, rendering and the event loop.

| Program | What it is |
|---|---|
| [`ogbar`](#ogbar) | a status bar with menus, notifications, a tray and on-screen display, modelled on [ashell](https://github.com/MalpenZibo/ashell) |
| [`oglaunch`](#the-launcher) | an app launcher that you can extend with your own folders; ogbar has it built in |
| [`oglock`](#the-screen-locker) | a screen locker |
| [`minibar`](#writing-a-shell) | a small example bar in one file, to read and copy from |

Everything is drawn on the CPU, without a GPU context: **microui** runs the widgets, **ThorVG** draws shapes and icons, and **fcft** draws text, with fallback fonts, shaping and color emoji.

Used and tested on niri. The toolkit needs a compositor with `zwlr_layer_shell_v1`, such as Sway or Hyprland, and `oglock` also needs `ext-session-lock-v1`. Workspaces, window titles, keyboard layouts and screencast detection come from niri only.

## Comparison

What was tried for drawing the bar, measured on niri at 1.5×:

| Drawing | Total resident | Fair share (PSS) | GPU memory |
|---|---|---|---|
| SDL3 | ~107 MB | ~37 MB | ~25 MB |
| stb_truetype, no UI library | ~4.7 MB | ~2 MB | – |
| Blend2D + microui | ~8.5 MB | ~5.9 MB | – |
| ThorVG + microui, text by ThorVG | ~7–9 MB | ~2.3–4.4 MB | – |
| ThorVG + fcft + microui, the same small bar | ~16 MB | ~5 MB | – |
| **ThorVG + fcft + microui, today's `ogbar`** after 45 minutes of use | ~30 MB | ~16 MB | – |
| ashell 0.12.1, for reference | ~58 MB | ~33 MB | ~70 MB |

The first five are the same kind of simple bar; `ogbar` does much more. ThorVG's own text was smaller, but it has no fallback fonts and no color emoji. Much of the total with fcft is fontconfig's cache, which other programs share.

## Install

You need:

- Odin `dev-2026-12a`; with [mise](https://mise.jdx.dev), `mise install` gets it
- make, and clang, which Odin links with
- libwayland-client, libxkbcommon, fcft, libsystemd (D-Bus) and libpam
- only without the prebuilt ThorVG, i.e. not on x86-64 or without AVX2: meson, ninja and a C++ compiler
- a [Nerd Font](https://www.nerdfonts.com) for the icons; the default font is `CommitMonoAlt1,MartianMono Nerd Font Propo`
- for the modules that use them: `pactl` (audio), `ip` (network addresses), `curl` (weather), NetworkManager, BlueZ, UPower, logind and power-profiles-daemon

On Arch:

```sh
sudo pacman -S wayland libxkbcommon fcft systemd-libs pam make clang \
  noto-fonts noto-fonts-cjk noto-fonts-emoji libpulse networkmanager iproute2 curl upower bluez
```

```sh
git clone https://github.com/jasinco/ogshell.git
cd ogshell
make                        # everything, into this folder; the first run also fetches the submodules
make ogbar                  # just one program
make ogbar mode=debug       # debug build
make run app=minibar        # build one and run it (default: ogbar; args="..." for its arguments)
```

Only programs whose sources, flags or compiler have changed are built again. `make -j4` builds them at the same time.

With [just](https://just.systems), `just reload` builds ogbar and restarts it, `just install-oglock` builds and installs the [screen locker](#the-screen-locker), and `just test` runs all tests.

The examples below expect the programs in your `PATH`, e.g. `ln -s $PWD/ogbar $PWD/oglaunch ~/.local/bin/`.

## ogbar

```kdl
// niri
spawn-at-startup "ogbar"
binds {
    XF86AudioRaiseVolume  allow-when-locked=true { spawn "ogbar" "msg" "volume-up"; }
    XF86AudioLowerVolume  allow-when-locked=true { spawn "ogbar" "msg" "volume-down"; }
    XF86AudioMute         allow-when-locked=true { spawn "ogbar" "msg" "volume-toggle-mute"; }
    XF86MonBrightnessUp   allow-when-locked=true { spawn "ogbar" "msg" "brightness-up"; }
    XF86MonBrightnessDown allow-when-locked=true { spawn "ogbar" "msg" "brightness-down"; }
    Mod+D { spawn "ogbar" "msg" "launcher"; }
}
```

### Configuration

Colours and display options are in `~/.config/ogbar/config.dln`; saving the file applies them. To start from a file with every setting and its current value:

```sh
mkdir -p ~/.config/ogbar
ogbar --print-config > /tmp/config.dln && mv /tmp/config.dln ~/.config/ogbar/
```

Or write only what you want to change:

```
colors.primary: "#E46876"   # colours need quotes: # starts a comment
bar: {
  height: 34
  radius: 0
}
modules.right: ["SystemInfo", "Tray", ["Notifications", "Privacy", "Settings"]]   # [a, b] = one pill
display.thresholds.cpu: [50, 90]
```

- The format is [DeLiN](https://delin-lang.github.io/delin/), a superset of JSON. [`examples/ogbar/config.dln`](examples/ogbar/config.dln) lists all settings and their defaults.
- A wrong value or unknown name is skipped, and the rest still applies. `ogbar msg reload` shows what is wrong. If the file can't be parsed at all, the bar keeps what it had.
- If the file is a symlink, run `ogbar msg reload` after changing what it points to.
- `bar.icon_theme` is the icon theme for the launcher, the tray and notifications: a folder in `/usr/share/icons`, such as `"Papirus-Dark"`.
- Commands, custom modules, time zones and weather (except CWA's, see below) are set in `cmd/ogbar/config.odin`; rebuild after changing it.
- The colours also apply to the launcher that ogbar opens, but not to the other programs.

### Modules

The default is `Workspaces` on the left, `Tempo` in the middle, and `SystemInfo`, `Tray` and `[Privacy, Settings]` on the right.

| Module | Shows | Interaction |
|---|---|---|
| `Workspaces` | niri's workspaces | click switches, scroll moves up/down |
| `WindowTitle` | the focused window's title or app id | – |
| `SystemInfo` | CPU, memory, swap, disks, IP, network rates and temperature, coloured by thresholds | click: details, with a block per CPU core |
| `KeyboardLayout` | the current layout, if there are several | click or scroll switches |
| `Tray` | tray icons | left: menu, right: activate, middle: secondary activate |
| `Tempo` | clock, optionally with time zone and weather | click: calendar (`week_start`: `"Monday"` or `"Sunday"`) and forecast, right-click: next format, scroll: next time zone |
| `Privacy` | microphone, camera or screencast in use | – |
| `Settings` | idle inhibitor, power profile, volume, Bluetooth, network, VPN, battery and more | click: settings panel, scroll: volume |
| `MediaPlayer` | the playing track (MPRIS) | click: players, middle: play/pause, right: next, scroll: volume |
| `Notifications` | a bell and the number of notifications | click: list, right-click: do not disturb |
| `Updates` | the number of updates that your command reports | click: list, update, check now |
| `Custom` | your own icon, text or command output (Waybar-style JSON lines) | your commands |

- The **settings panel** has volume, microphone and brightness sliders, Wi-Fi, VPN, Bluetooth, power profiles, airplane mode, do not disturb, and the lock and power menu. The lock button runs `oglock`, or swaylock if that fails.
- **Notifications** need the `Notifications` module in the bar, and no other daemon (mako, dunst, swaync) running. They show as popups, and critical ones stay until dismissed.
- **Weather** is off by default, because it makes network requests: set `weather_location` to `{city = "Taipei"}`, `{lat = 25.03, lon = 121.56}` or `{current = true}`. The last one looks up your position by IP address, over unencrypted HTTP.
- **Weather for Taiwan** can come from the Central Weather Administration (CWA) instead: set `weather.cwa: "臺北市信義區"` in `config.dln`, and put a key from [opendata.cwa.gov.tw](https://opendata.cwa.gov.tw) (free, for members) alone in `~/.config/ogbar/cwa-key`. No rebuild needed. The current values are the forecast for this hour, not measurements. `"auto"` follows your IP address, and `"auto 臺北市信義區"` shows that town when the position is unknown or abroad. It is often only right about the city, `ipinfo.io` sees your address, and the National Land Surveying and Mapping Center the position.

To see every module at once, with harmless stand-in commands: `odin build cmd/ogbar -define:OGBAR_DEMO=true -out:ogbar-demo`.

### Commands

| `ogbar msg …` | Does |
|---|---|
| `volume-up`, `volume-down`, `volume-toggle-mute` | default output |
| `microphone-up`, `microphone-down`, `microphone-toggle-mute` | default input |
| `brightness-up`, `brightness-down` | screen backlight |
| `toggle-airplane-mode`, `toggle-idle-inhibitor` | |
| `menu settings\|sysinfo\|tempo\|media\|notifications\|updates [page]` | open a menu; `page` for settings: `output`, `input`, `wifi`, `bluetooth`, `vpn` or `power` |
| `launcher [folder [query]]` | open the [launcher](#the-launcher) |
| `toggle-visibility`, `set-visibility true\|false` | hide or show the bars |
| `reload` | read `config.dln` again and list its mistakes |
| `outputs`, `ping`, `quit` | |

## The launcher

`ogbar msg launcher` and `oglaunch` have the same features; `oglaunch` works without a bar.

```sh
oglaunch                 # open it; run again to close it
oglaunch power           # open straight into a folder
oglaunch calc "2+2"      # ... with something typed already
oglaunch --daemon        # optional: stay in the background
oglaunch msg quit        # stop that
```

| Key | |
|---|---|
| Enter | run or open |
| Tab | open a folder, otherwise next item |
| Up/Down, Ctrl+P/N, Ctrl+K/J, Page Up/Down | move; the list scrolls two rows before the edge (`scroll_margin`) |
| Esc | back, then close |
| Backspace with nothing typed | back |

What you use often moves up. If nothing else fits, the typed text can be run as a command. Input methods work in the search box. Only the arrow keys repeat when held, to avoid slips.

### Your own folders

Put a folder, or a symlink to one, in `~/.config/oglaunch/`. It is read each time the launcher opens. Scripts in it run, `.desktop` files launch, subfolders open, and other files open with `xdg-open`.

```sh
mkdir -p ~/.config/oglaunch
ln -s ~/scripts ~/.config/oglaunch/scripts
cp -r examples/oglaunch/calc ~/.config/oglaunch/
```

To decide yourself what a folder shows and does, add any of these:

- **`list`** (executable): prints the items, one per line, as `title`, as `title<TAB>subtitle<TAB>arg<TAB>icon`, or as JSON with the keys `title`, `subtitle`, `arg`, `icon` and `exec`.
- **`run`** (executable): called with the chosen item's `arg` (its title if it has none) and the typed text. Without `run`, the item's `exec` is run.
- **`folder.json`**:

| Key | |
|---|---|
| `name`, `description`, `icon` | how it looks; `icon` is a theme name, a path or a character |
| `keywords` | more words to find it by |
| `prefix` | typing this at the top level opens the folder, like `=` |
| `live` | `list` gets the typed text as `$1` and runs again as you type |
| `stay` | stay open after running an item, and refresh the list |
| `terminal` | run its scripts in a terminal (`$TERMINAL`, or the first known one) |

Scripts run with the folder as their working directory. Opening a folder runs its `list`, so only add folders you trust.

`examples/oglaunch/` has a calculator (`=`, needs `qalc` and `wl-copy`), web search (`?`), niri windows, a power menu and a plain folder of scripts.

## The screen locker

`oglock` returns once the screen is really locked, so it can be used before suspending, and stays in the background until you unlock. It checks your password with PAM.

```sh
sudo install -m755 oglock /usr/local/bin/oglock   # where no other program of yours can replace it
oglock --check      # first: does it accept your password? Doesn't lock anything
oglock              # lock
oglock msg locked   # "yes" or "no" (over ssh, set WAYLAND_DISPLAY and XDG_RUNTIME_DIR to those of the session)
```

Enter submits, Esc or Ctrl+U clears, and Esc also gives up on a check that hangs; the next one then waits two seconds. The wallpaper, colours, fonts and PAM services are set in `cmd/oglock/config.odin`; rebuild after changing it.

For [swayidle](https://github.com/swaywm/swayidle), with swaylock in case `oglock` fails:

```
timeout 300 'systemd-run --user --scope --collect --quiet sh -c "oglock || swaylock -f" || swaylock -f'
before-sleep 'systemd-run --user --scope --collect --quiet sh -c "oglock || swaylock -f" || swaylock -f'
```

`systemd-run` matters if swayidle is a systemd service: stopping or restarting that also kills what it started, and then nobody is left to ask for the password.

- The compositor does the locking. If `oglock` dies, the session stays locked and shows nothing of your windows. Only a password that PAM accepted unlocks it.
- If it crashes, it starts again by itself, then without the wallpaper, in case that is the reason.
- If you `kill` it, nobody is left to ask for the password. From another TTY (Ctrl+Alt+F3), start a new one, with the names of your session: `WAYLAND_DISPLAY=wayland-1 XDG_RUNTIME_DIR=/run/user/$UID oglock`.
- Each session has its own lock. If `oglock` isn't sure within 4 seconds that the screen is locked, it returns an error, so that you can start another locker.
- It uses `/etc/pam.d/oglock` if you make one, else swaylock's, `system-auth` or `login`. If none of them exists it refuses to lock, because no password would work.
- Each password is checked by a short-lived helper process and erased from memory once it was handed over. Other programs of yours can't read the locker's memory or open the socket to the helper.
- PAM counts wrong passwords: with `pam_faillock`'s defaults, three lock the account for ten minutes, for `sudo` as well.

## Writing a shell

A shell is a `Config` of callbacks. Everything runs on one thread, and `draw` is immediate-mode microui code that runs whenever the window redraws. `cmd/minibar/main.odin` is a complete example: workspaces, window title, clock with a calendar, load, memory, battery and the launcher.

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

| Area | What you get |
|---|---|
| **Lifecycle** (`shell.odin`) | `run(Config)`, `quit()`, `redraw_all()`, `outputs()`, `windows()`, `watch_fd(fd, cb)` / `unwatch` |
| **Outputs** (`output.odin`) | `Output`, announced through `output_added` / `output_removed`; `output_by_name` |
| **Windows** (`window.odin`) | `window_open(Window_Desc)` for layer-shell surfaces, `window_update`, `window_close`, `window_redraw`; `popup_open` for popups placed by the compositor |
| **Input** (`input.odin`, `textinput.odin`) | mouse and keyboard go to microui; a window's `key` hook sees keys first. `text_field` is a text box that works with input methods |
| **Text and widgets** (`text.odin`, `widgets.odin`) | `font_create`, `text_width`, `label`, `button`, `row` for bars that fill from both ends, and all of microui's widgets |
| **Images** (`image.odin`) | SVG, PNG and raw pixels, and icon-theme lookup |
| **Animation** (`anim.odin`) | `animate`, `animate_color`, `fade`; `enter_ms`, `exit_ms` and `slide` for windows. `SHELL_ANIMATION=0` turns it off |
| **Sources** (`sources.odin`) | `timer_start`, `process_run`, `exec`, `exec_shell`, `read_file`, `unix_connect`, `Line_Reader` |
| **IPC** (`ipc.odin`) | `<app> msg …` through `$XDG_RUNTIME_DIR/<app_id>.sock` |
| **Locking** (`lock.odin`, `pam/`) | `session_lock`, `session_unlock`, `session_locked`; `pam.verify` checks a password |
| **Services** (`shell/<name>/`) | `niri`, `audio`, `network`, `bluetooth`, `power`, `mpris`, `tray`, `notifd`, `sysinfo`, `privacy`, `weather`, and `dbus` for your own |

- **Redraws are explicit.** Windows redraw on input and scale changes. When something else that you show changed, call `redraw_all()` or `window_redraw()`; `niri.start()` does so by default.
- **Closing is safe anywhere.** `window_close`, `timer_stop` and `unwatch` may be called from any callback, including the window's own `draw`.
- **Coordinates are logical pixels.** The toolkit renders at the output's real scale.

## Development

```
cmd/         the programs
launcher/    the launcher, shared by ogbar, minibar and oglaunch
shell/       the toolkit, with one folder per service
bindings/    hand-written bindings: ThorVG, fcft, pixman, xkbcommon, sd-bus, PAM
protocols/   Wayland protocols and the bindings generated from them
examples/    ogbar's config file and launcher folders
deps/        submodules: odin-wayland, odin_delin (the config parser), thorvg; and thorvg-prebuilt
```

```sh
odin test cmd/ogbar; odin test launcher; odin test shell/sysinfo; odin test shell/weather

SHELL_PROFILE=1 ./ogbar     # every 10 s: frames drawn and time spent
# live allocations every 10 s, and what is left at exit
odin build cmd/ogbar -debug -define:OGBAR_TRACK=true -out:ogbar-track
# use-after-free, overflows and leaks, in the C libraries too
odin build cmd/ogbar -debug -sanitize:address -out:ogbar-asan
```

### Drawing

- Each window has two shared-memory buffers, its own microui context and an input queue. It is drawn only when something changed; the event loop is one `poll()` and uses no CPU when idle.
- microui's commands are split into layers, one per root container. ThorVG draws a layer's shapes, then fcft its text, so a panel covers the text below it.
- **ThorVG must be built with `partial=false`** and used without `SMART_RENDER`. Otherwise a later pass clears the area around each new shape, or leaves old pixels behind. The `Makefile` sets this up.
- **`deps/thorvg-prebuilt`** is ThorVG as a static library for x86-64 with AVX2, built from the submodule by `make thorvg-prebuilt`. Run that after moving the submodule to another commit, and commit both; until then `make` builds ThorVG itself. If the library doesn't link on an older system (it needs glibc 2.38), use `make thorvg=source`.
- ThorVG's `ARGB8888` is premultiplied, the same as `wl_shm`'s, so it draws straight into the window's buffer.
- Fonts are created per output scale, on first use. Glyphs belong to fcft and must not be freed; text runs must be.
- Wayland listeners must fill every event field: libwayland crashes on a missing handler.

### Memory

The launcher needs 10 to 20 MB more while it is open, mostly to decode icons. A second after a window closes, the toolkit gives freed memory back to the system (`trim_later` in `shell/shell.odin`). The `Makefile` also makes Odin's scratch blocks 256 KB instead of 4 MB, because every page touched in them stays resident; a plain `odin build` doesn't. `oglock` keeps the large ones, since Odin wipes the block it keeps but not the ones it frees.

### Regenerating the protocol bindings

```sh
odin build deps/odin-wayland/scanner -out:/tmp/wl-scanner
cd protocols/wpfs   # run it in the output folder
/tmp/wl-scanner ../fractional-scale-v1.xml fractional_scale.odin wpfs false false ../../deps/odin-wayland
```

| Protocol | Output | From |
|---|---|---|
| `wlr-layer-shell-unstable-v1` | `wlr/layer_shell.odin` | [wlr-protocols](https://gitlab.freedesktop.org/wlroots/wlr-protocols) |
| `fractional-scale-v1` | `wpfs/fractional_scale.odin` | [wayland-protocols](https://gitlab.freedesktop.org/wayland/wayland-protocols), staging |
| `cursor-shape-v1` | `wpcs/cursor_shape.odin` | wayland-protocols, staging |
| `ext-session-lock-v1` | `extlock/session_lock.odin` | wayland-protocols, staging |
| `idle-inhibit-unstable-v1` | `zwpii/idle_inhibit.odin` | wayland-protocols, unstable |
| `text-input-unstable-v3` | `zwpti/text_input.odin` | wayland-protocols, unstable |

Two of them refer to types of other protocols, which needs a fix in the output folder:

```sh
# wlr
sed -i 's/&popup_interface,/\&xdg.popup_interface,/; s/popup_: \^popup)/popup_: ^xdg.popup)/' layer_shell.odin
# wpcs
sed -i 's/&tablet_tool_v2_interface,/\&wp.tablet_tool_v2_interface,/; s/tablet_tool_: \^tablet_tool_v2)/tablet_tool_: ^wp.tablet_tool_v2)/' cursor_shape.odin
sed -i '0,/^package wpcs$/s//package wpcs\nimport wp "..\/..\/deps\/odin-wayland\/wp"/' cursor_shape.odin
```

The current scanner makes `bit_set`s of flags, which the committed `wlr` and `zwpti` don't have yet. After regenerating those two, adapt their uses in `shell/`.

## Known limitations

- No touch or tablet input, only the first seat, and no clipboard in text boxes.
- Dead keys and compose sequences don't work, so `oglock` can't take a password that needs them. It asks for one password only: no one-time codes, no fingerprint. `loginctl unlock-session` doesn't unlock it.
- Input methods don't get the text around the caret, so features that rewrite finished text don't work.
- ogbar has no tooltips, and long lists in menus are cut off rather than scrolled. Menus have a fixed width, so large fonts cut off labels.
- The on-screen display only shows changes made with `ogbar msg`.
- New Wi-Fi networks take a password only. Enterprise networks (802.1X, such as eduroam) need a connection made elsewhere.
- Camera detection only sees programs of your own user.
- The launcher shows at most 5000 items per folder.

## License

MIT, see [LICENSE](LICENSE). The protocol files in `protocols/` and the submodules in `deps/` have licenses of their own.
