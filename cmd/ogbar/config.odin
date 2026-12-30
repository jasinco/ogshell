package ogbar

// The defaults, as code. ~/.config/ogbar/config.dln changes the colours and
// most of the display options without a rebuild (config_file.odin); commands,
// weather, time zones and custom modules are only set here. They mirror
// ~/.config/ashell/config.toml (Kanso palette, CommitMonoAlt1, Workspaces |
// Tempo | SystemInfo Tray [Privacy Settings]).

import mu "vendor:microui"

import "../../shell/sysinfo"
import "../../shell/weather"

Position :: enum {Top, Bottom}
Outputs_Mode :: enum {All, Active, Targets}

Module :: enum {
	Workspaces, WindowTitle, SystemInfo, KeyboardLayout, KeyboardSubmap, Tray,
	Tempo, Privacy, Settings, MediaPlayer, Notifications, Updates, Custom,
}

// One bar slot: a module, or several grouped into one pill.
Slot :: []Mod
Mod :: struct {
	kind:   Module,
	custom: string, // Custom: the name of a Custom_Module
}

Workspace_Visibility :: enum {All, MonitorSpecific, MonitorSpecificExclusive}
Title_Mode :: enum {Title, Class}
Indicator :: enum {Cpu, Memory, MemorySwap, Disk, IpAddress, DownloadSpeed, UploadSpeed, Temperature}
Settings_Indicator :: enum {IdleInhibitor, PowerProfile, Audio, Microphone, Bluetooth, Network, Vpn, Battery, Brightness, PeripheralBattery}
Battery_Format :: enum {Icon, Percentage, IconAndPercentage, IconAndTime}
Weekday :: enum {Sunday, Monday} // the days a week can start with; as day_of_week counts
Media_Action :: enum {None, Menu, Prev, PlayPause, Next}
Toast_Position :: enum {TopLeft, TopCenter, TopRight, BottomLeft, BottomCenter, BottomRight}

Custom_Kind :: enum {Button, Text}
Custom_Module :: struct {
	name:            string,
	kind:            Custom_Kind,
	icon:            string,
	command:         string, // left click
	on_right_click:  string,
	on_middle_click: string,
	on_scroll_up:    string,
	on_scroll_down:  string,
	listen_cmd:      string, // prints Waybar-style JSON lines: {"text", "alt", "tooltip"}
	icons:           []struct {pattern, icon: string}, // regex on alt -> icon
	alert:           string, // regex on alt -> red dot
}

Custom_Button :: struct {
	name, icon, command: string,
	status_command:      string, // exit 0 = on: makes it a toggle
}

Config :: struct {
	position:         Position,
	layer:            enum {Background, Bottom, Top, Overlay},
	outputs:          Outputs_Mode,
	targets:          []string,
	height:           i32,
	font:             string,
	icon_theme:       string, // for apps, files and the tray; "" = the usual ones
	font_size:        f32,

	left, center, right: []Slot,

	// workspaces
	ws_visibility:    Workspace_Visibility,
	ws_group_by_monitor: bool,
	ws_filling:       bool, // show empty slots up to ws_max
	ws_max:           int,
	ws_names:         []string,
	ws_invert_scroll: bool,

	// window title
	title_mode:       Title_Mode,
	title_max_len:    int,

	// system info
	indicators:       []Indicator,
	sysinfo_interval: int, // seconds
	temp_sensor:      sysinfo.Sensor,
	fahrenheit:       bool,
	disk_mounts:      []string, // nil = all
	cpu_warn, cpu_alert:   f32,
	mem_warn, mem_alert:   f32,
	disk_warn, disk_alert: f32,
	temp_warn, temp_alert: f32,

	// keyboard layout
	layout_labels:    []struct {name, label: string},

	// tempo (clock + weather)
	clock_formats:    []string, // strftime-like; right click cycles
	week_start:       Weekday, // the calendar's first column
	timezones:        []string, // IANA names; scroll cycles ("" = local)
	weather_location: Maybe(weather.Location), // nil = clock only, no network
	weather_cwa:      string, // a township in Taiwan or "auto", from CWA; used instead if set
	wind_unit:        weather.Wind_Unit,

	// tray
	tray_blocklist:   []string, // regexes on the item id/title

	// settings
	settings_indicators: []Settings_Indicator,
	battery_format:   Battery_Format,
	battery_hide_when_full: bool,
	volume_step:      f32,
	max_volume:       f32,
	lock_cmd, suspend_cmd, hibernate_cmd, reboot_cmd, shutdown_cmd, logout_cmd: string,
	wifi_more_cmd, vpn_more_cmd, bluetooth_more_cmd, audio_sinks_more_cmd, audio_sources_more_cmd: string,
	audio_sink_post_switch_cmd, audio_source_post_switch_cmd: string,
	keyboard_backlight_slider: bool,
	custom_buttons:   []Custom_Button,
	remove_airplane_btn, remove_idle_btn, remove_dnd_btn: bool,

	// media player
	media_max_len:    int,
	media_left, media_middle, media_right: Media_Action,
	media_scroll_volume: bool,

	// notifications (only when Notifications is in the bar and no other daemon runs)
	toast:            bool,
	toast_position:   Toast_Position,
	toast_timeout_ms: int,
	toast_limit:      int,

	// updates (hidden unless both are set)
	updates_check_cmd: string,
	updates_cmd:       string,
	updates_interval:  int, // seconds

	custom_modules:   []Custom_Module,

	// osd
	osd:              bool,
	osd_timeout_ms:   int,

	// appearance
	radius:           f32, // of pills and buttons; menus and toasts scale with it
	spacing:          i32, // between pills
	pill_padding:     i32, // inside each pill, left and right
	pill_margin:      i32, // above and below each pill
	menu_backdrop:    f32, // 0..1 dim behind open menus
	bar_opacity:      f32,
	menu_opacity:     f32,
	animation:        f32, // multiplies every duration: 1 = normal, 2 = slower, 0 = none
	osd_opacity:      f32,
	toast_opacity:    f32,
}

config := Config {
	position  = .Top,
	layer     = .Bottom,
	outputs   = .All,
	height    = 30,
	font      = "CommitMonoAlt1,MartianMono Nerd Font Propo",
	icon_theme = "",
	font_size = 13,

	left   = {{{.Workspaces, ""}}},
	center = {{{.Tempo, ""}}},
	right  = {{{.SystemInfo, ""}}, {{.Tray, ""}}, {{.Privacy, ""}, {.Settings, ""}}},

	ws_visibility = .All,
	ws_max        = 0,

	title_mode    = .Title,
	title_max_len = 150,

	indicators       = {.Cpu, .Memory, .Temperature},
	sysinfo_interval = 5,
	temp_sensor      = .Cpu,
	cpu_warn = 60, cpu_alert = 80,
	mem_warn = 70, mem_alert = 85,
	disk_warn = 80, disk_alert = 90,
	temp_warn = 60, temp_alert = 80,

	clock_formats = {"%a %d %b %H:%M", "%H:%M:%S", "%Y-%m-%d %H:%M"},
	week_start    = .Monday,
	timezones     = {""},
	weather_location = nil,
	wind_unit     = .Kmh,

	settings_indicators = {.IdleInhibitor, .PowerProfile, .Audio, .Microphone, .Bluetooth, .Network, .Vpn, .Battery},
	battery_format = .IconAndPercentage,
	volume_step    = 0.05,
	max_volume     = 1.0,
	lock_cmd       = "oglock || swaylock -f",
	suspend_cmd    = "systemctl suspend",
	reboot_cmd     = "systemctl reboot",
	shutdown_cmd   = "shutdown now",
	logout_cmd     = "niri msg action quit --skip-confirmation",
	keyboard_backlight_slider = true,

	media_max_len = 60,
	media_left    = .Menu,
	media_middle  = .PlayPause,
	media_right   = .Next,
	media_scroll_volume = true,

	toast            = true,
	toast_position   = .TopRight,
	toast_timeout_ms = 5000,
	toast_limit      = 5,

	updates_check_cmd = "",
	updates_cmd       = "",
	updates_interval  = 3600,

	osd            = true,
	osd_timeout_ms = 1500,

	radius        = 6,
	spacing       = 6,
	pill_padding  = 4,
	pill_margin   = 3,
	menu_backdrop = 0.25,
	bar_opacity   = 1.0,
	menu_opacity  = 0.92,
	animation     = 1,
	osd_opacity   = 0.9,
	toast_opacity = 0.95,
}

// --- theme: Kanso Dark (Ink) ----------------------------------------------

Theme :: struct {
	primary, primary_text: mu.Color,
	bg, weak, neutral, strong, stronger: mu.Color,
	text, dim, success, warning, danger: mu.Color,
	workspaces: []mu.Color, // per output, cycled
}

theme := Theme {
	primary      = hex(0x7FB4CA),
	primary_text = hex(0x14171d),
	bg           = hex(0x14171d),
	weak         = hex(0x1f1f26),
	neutral      = hex(0x22262D),
	strong       = hex(0x393B44),
	stronger     = hex(0x4b4e57),
	text         = hex(0xC5C9C7),
	dim          = hex(0x8a8e8c),
	success      = hex(0x98BB6C),
	warning      = hex(0xDCA561),
	danger       = hex(0xC34043),
	workspaces   = {hex(0x98BB6C)},
}

hex :: proc "contextless" (rgb: u32, a: u8 = 255) -> mu.Color {
	return {u8(rgb >> 16), u8(rgb >> 8), u8(rgb), a}
}

with_alpha :: proc(c: mu.Color, opacity: f32) -> mu.Color {
	return {c.r, c.g, c.b, u8(f32(c.a) * clamp(opacity, 0, 1))}
}

backdrop :: proc() -> u8 {
	return u8(config.menu_backdrop * 255 + 0.5)
}

// --- icons (Nerd Font, Material Design range) ------------------------------

ICON := struct {
	volume_high, volume_medium, volume_low, volume_off: string,
	mic, mic_off: string,
	wifi_off: string, wifi: [4]string,
	ethernet, vpn, airplane: string,
	bt, bt_connected, bt_off: string,
	battery: [11]string, battery_charging, battery_alert: string,
	brightness, keyboard: string,
	coffee, speedometer, leaf, flash: string,
	lock, power, restart, sleep, logout, snowflake: string,
	cpu, memory, swap, thermometer, disk, download, upload, ip: string,
	bell, bell_off: string,
	music, play, pause, next, prev: string,
	pkg, refresh, cog, check, close: string,
	chevron_right, chevron_down, chevron_left, chevron_up: string,
	headphones, speaker, mouse, gamepad, phone, pen, touchpad: string,
	webcam, screen_share: string,
	sunny, partly_cloudy, cloudy, fog, rain, pouring, snowy, lightning, night, windy, humidity: string,
}{
	volume_high = "\U000F057E", volume_medium = "\U000F0580", volume_low = "\U000F057F", volume_off = "\U000F0581",
	mic = "\U000F036C", mic_off = "\U000F036D",
	wifi_off = "\U000F092D", wifi = {"\U000F091F", "\U000F0922", "\U000F0925", "\U000F0928"},
	ethernet = "\U000F0200", vpn = "\U000F0582", airplane = "\U000F001D",
	bt = "\U000F00AF", bt_connected = "\U000F00B1", bt_off = "\U000F00B2",
	battery = {"\U000F008E", "\U000F007A", "\U000F007B", "\U000F007C", "\U000F007D", "\U000F007E", "\U000F007F", "\U000F0080", "\U000F0081", "\U000F0082", "\U000F0079"},
	battery_charging = "\U000F0084", battery_alert = "\U000F0083",
	brightness = "\U000F00DE", keyboard = "\U000F030C",
	coffee = "\U000F0176", speedometer = "\U000F04C5", leaf = "\U000F032A", flash = "\U000F0241",
	lock = "\U000F033E", power = "\U000F0425", restart = "\U000F0709", sleep = "\U000F04B2", logout = "\U000F0343", snowflake = "\U000F0717",
	cpu = "\U000F0EE0", memory = "\U000F035B", swap = "\U000F04E1", thermometer = "\U000F050F", disk = "\U000F02CA",
	download = "\U000F01DA", upload = "\U000F0552", ip = "\U000F0A60",
	bell = "\U000F009A", bell_off = "\U000F009B",
	music = "\U000F075A", play = "\U000F040A", pause = "\U000F03E4", next = "\U000F04AD", prev = "\U000F04AE",
	pkg = "\U000F03D3", refresh = "\U000F0450", cog = "\U000F0493", check = "\U000F012C", close = "\U000F0156",
	chevron_right = "\U000F0142", chevron_down = "\U000F0140", chevron_left = "\U000F0141", chevron_up = "\U000F0143",
	headphones = "\U000F02CB", speaker = "\U000F04C3", mouse = "\U000F037D", gamepad = "\U000F0296", phone = "\U000F011C",
	pen = "\U000F03EB", touchpad = "\U000F0D8E",
	webcam = "\U000F05A0", screen_share = "\U000F1483",
	sunny = "\U000F0599", partly_cloudy = "\U000F0595", cloudy = "\U000F0590", fog = "\U000F0591", rain = "\U000F0597",
	pouring = "\U000F0596", snowy = "\U000F0598", lightning = "\U000F0593", night = "\U000F0594",
	windy = "\U000F059D", humidity = "\U000F058E",
}

// `odin build cmd/ogbar -define:OGBAR_DEMO=true`: every module, with harmless
// stand-ins for the commands (to try things out).
DEMO :: #config(OGBAR_DEMO, false)

@(private="file") demo_left    := []Slot{{{.Workspaces, ""}}, {{.WindowTitle, ""}}}
@(private="file") demo_center  := []Slot{{{.Tempo, ""}}, {{.MediaPlayer, ""}}}
@(private="file") demo_right   := []Slot{{{.Custom, "demo"}}, {{.Updates, ""}}, {{.KeyboardLayout, ""}}, {{.SystemInfo, ""}}, {{.Tray, ""}}, {{.Notifications, ""}}, {{.Privacy, ""}, {.Settings, ""}}}
@(private="file") demo_inds    := []Indicator{.Cpu, .Memory, .Temperature, .DownloadSpeed}
@(private="file") demo_zones   := []string{"", "Europe/London", "America/New_York"}
@(private="file") demo_buttons := []Custom_Button{{name = "Night light", icon = "\U000F00DE", command = "true", status_command = "false"}}
@(private="file") demo_icons   := []struct {pattern, icon: string}{{"^on$", "\U000F012C"}, {"^off$", "\U000F0156"}}
@(private="file") demo_customs := []Custom_Module{{
	name = "demo", kind = .Button, icon = "\U000F0493",
	listen_cmd = `i=0; while true; do i=$((i+1)); if [ $((i%2)) = 0 ]; then a=on; else a=off; fi; printf '{"text":"tick %d","alt":"%s"}\n' $i $a; sleep 3; done`,
	alert = "^off$",
}}

demo_config :: proc() {
	config.left, config.center, config.right = demo_left, demo_center, demo_right
	config.indicators = demo_inds
	config.timezones = demo_zones
	config.updates_check_cmd = `sleep 1; printf 'linux 6.18.1-1 -> 6.18.2-1\nmesa 1:25.3.1-1 -> 1:25.3.2-1\nniri 26.04-1 -> 26.04-2\n'`
	config.updates_cmd = "true"
	config.custom_buttons = demo_buttons
	demo_customs[0].icons = demo_icons
	config.custom_modules = demo_customs
	config.battery_format = .IconAndTime
}
