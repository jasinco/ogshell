package ogbar

// odin test cmd/ogbar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../../shell"

@(private="file")
load :: proc(t: ^testing.T, src: string) -> (c: Config, th: Theme, problems: []string, ok: bool) {
	context.allocator = context.temp_allocator
	c, th = config, theme
	problems, ok = config_parse(src, &c, &th)
	return
}

@(test)
example_is_the_default :: proc(t: ^testing.T) {
	example := #load("../../examples/ogbar/config.dln", string)
	testing.expect_value(t, config_print(config, theme), example)
	c, th, problems, ok := load(t, example)
	testing.expect(t, ok)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, config_print(c, th), example)
	testing.expect_value(t, c.menu_backdrop, config.menu_backdrop)
	testing.expect_value(t, c.bar_opacity, config.bar_opacity)
}

@(test)
overrides :: proc(t: ^testing.T) {
	c, th, problems, ok := load(t, `
colors: { primary: "#e46876", bg: "#14171d80", workspaces: ["#FFFFFF", "#000000"] }
bar.position: "bottom"
bar.height: 34
bar.font_size: 12.5
modules: {
  left: []
  right: ["Tray", ["Privacy", "Settings"]]
}
display.thresholds.cpu: [50, 90]
display.clock_formats: ["%H:%M"]
`)
	testing.expect(t, ok)
	testing.expectf(t, len(problems) == 0, "%v", problems)
	testing.expect_value(t, th.primary, hex(0xe46876))
	testing.expect_value(t, th.bg, hex(0x14171d, 0x80))
	testing.expect_value(t, th.text, theme.text)
	testing.expect_value(t, len(th.workspaces), 2)
	testing.expect_value(t, c.position, Position.Bottom)
	testing.expect_value(t, c.height, 34)
	testing.expect_value(t, c.font_size, 12.5)
	testing.expect_value(t, len(c.left), 0)
	testing.expect_value(t, len(c.center), len(config.center))
	testing.expect_value(t, len(c.right), 2)
	testing.expect_value(t, len(c.right[1]), 2)
	testing.expect_value(t, c.right[1][1].kind, Module.Settings)
	testing.expect_value(t, c.cpu_warn, 50)
	testing.expect_value(t, c.cpu_alert, 90)
	testing.expect_value(t, len(c.clock_formats), 1)
}

@(test)
mistakes_are_skipped :: proc(t: ^testing.T) {
	c, th, problems, ok := load(t, `colors.primary: "blue"
colors.text: "#FFFFFF"
bar.height: 5
bar.radius: "6"
bar.heigth: 30
bar.spacing: 1.5
modules.left: ["Workspaces", "Clock"]
display.thresholds.cpu: [90, 50]
display.osd: 1
opacity: 0.5
colours.text: "#000000"
bar.position: "Left"
`)
	testing.expect(t, ok)
	testing.expect_value(t, th.primary, theme.primary)
	testing.expect_value(t, th.text, hex(0xffffff))
	testing.expect_value(t, c.height, config.height)
	testing.expect_value(t, len(c.left), len(config.left))
	want := [?]string{
		`:1: colors.primary must be a colour`,
		`:3: bar.height must be a whole number from 16 to 200`,
		`:4: bar.radius must be a number from 0 to 24`,
		`:5: there is no setting bar.heigth`,
		`:6: bar.spacing must be a whole number`,
		`:7: modules.left must be a list of modules: Workspaces,`,
		`:8: display.thresholds.cpu must be two numbers`,
		`:9: display.osd must be true or false`,
		`:10: opacity must be a group`,
		`:11: there is no setting colours`,
		`:12: bar.position must be one of: Top, Bottom`,
	}
	testing.expectf(t, len(problems) == len(want), "%v", problems)
	all := strings.join(problems, "\n", context.temp_allocator)
	for w in want do testing.expectf(t, strings.contains(all, w), "%q is missing in\n%s", w, all)
}

@(test)
broken_files_change_nothing :: proc(t: ^testing.T) {
	c, _, problems, ok := load(t, "bar.height: 40\ncolors: {\n  primary: #7FB4CA\n  text: \"#FFFFFF\"\n}\n")
	testing.expect(t, !ok)
	testing.expect_value(t, c.height, config.height)
	testing.expect(t, len(problems) == 2 && strings.contains(problems[1], ":3: colours need quotes"), "the hint")
	for src in ([]string{"bar: {", "[1, 2]", `"text"`, "bar.height 30", "a: 1\na: 2"}) {
		_, _, _, ok = load(t, src)
		testing.expect(t, !ok, src)
	}
	_, _, problems, ok = load(t, "# nothing\n")
	testing.expect(t, ok && len(problems) == 0, "empty")
}

@(test)
margin_leaves_room :: proc(t: ^testing.T) {
	c, _, problems, _ := load(t, "bar: { height: 20, pill_margin: 30 }")
	testing.expect_value(t, c.pill_margin, 5)
	testing.expect_value(t, len(problems), 1)
}

@(test)
icon_theme_setting :: proc(t: ^testing.T) {
	c, _, problems, ok := load(t, `bar: { icon_theme: "WhiteSur-dark" }`)
	testing.expect(t, ok && len(problems) == 0)
	testing.expect_value(t, c.icon_theme, "WhiteSur-dark")

	context.allocator = context.temp_allocator
	th := theme
	problems, ok = config_parse(`bar.icon_theme: ""`, &c, &th) // over the one above
	testing.expectf(t, ok && len(problems) == 0, "%v", problems)
	testing.expect_value(t, c.icon_theme, "")

	c, _, problems, _ = load(t, "bar.font: \"\"\nbar.icon_theme: 5\n")
	testing.expect_value(t, c.font, config.font)
	testing.expect_value(t, c.icon_theme, config.icon_theme)
	testing.expectf(t, len(problems) == 2, "%v", problems)
}

// A folder with these (empty) files; remove it with os.remove_all.
@(private="file")
icon_tree :: proc(t: ^testing.T, files: ..string) -> string {
	root, err := os.make_directory_temp("", "ogbar-icons-*", context.temp_allocator)
	testing.expect_value(t, err, nil)
	for f in files {
		p := fmt.tprintf("%s/%s", root, f)
		os.make_directory_all(p[:strings.last_index_byte(p, '/')])
		testing.expect_value(t, os.write_entire_file(p, ""), nil)
	}
	return root
}

@(test)
icon_order :: proc(t: ^testing.T) {
	root := icon_tree(t,
		"user/hicolor/scalable/apps/app.svg",
		"user/hicolor/scalable/apps/other.svg",
		"user/loose.png",
		"system/Mine/apps/scalable/app.svg",
		"system/Mine/apps/scalable/loose.svg",
		"system/Mine/mimes/scalable/text-x-generic.svg",
		"system/Adwaita/scalable/mimetypes/text-x-generic.svg",
		"tray/hicolor/22x22/apps/app.png",
	)
	defer os.remove_all(root)
	dirs := []string{fmt.tprintf("%s/user", root), fmt.tprintf("%s/system", root)}
	tray := fmt.tprintf("%s/tray", root)
	check :: proc(t: ^testing.T, got, root, want: string, loc := #caller_location) {
		testing.expect_value(t, strings.trim_prefix(got, root), want, loc)
	}
	find :: shell.icon_find
	// the theme wins, wherever it is; then the fallbacks
	check(t, find("app", "Mine", dirs), root, "/system/Mine/apps/scalable/app.svg")
	check(t, find("loose", "Mine", dirs), root, "/system/Mine/apps/scalable/loose.svg")
	check(t, find("other", "Mine", dirs), root, "/user/hicolor/scalable/apps/other.svg")
	check(t, find("nothing", "Mine", dirs), root, "")
	// a tray app's own folder comes before it
	check(t, find("app", "Mine", dirs, tray), root, "/tray/hicolor/22x22/apps/app.png")
	check(t, find("other", "Mine", dirs, tray), root, "/user/hicolor/scalable/apps/other.svg")
	// WhiteSur's name for mimetypes
	check(t, find("text-x-generic", "Mine", dirs), root, "/system/Mine/mimes/scalable/text-x-generic.svg")
	// no theme, or one that isn't there: as before
	for theme in ([]string{"", "Missing"}) {
		check(t, find("app", theme, dirs), root, "/user/hicolor/scalable/apps/app.svg")
		check(t, find("loose", theme, dirs), root, "/user/loose.png")
		check(t, find("text-x-generic", theme, dirs), root, "/system/Adwaita/scalable/mimetypes/text-x-generic.svg")
	}
}

// The only test that uses the shell's own theme and cache: tests run in parallel.
@(test)
icon_theme_change :: proc(t: ^testing.T) {
	root := icon_tree(t, "A/apps/48/app.png", "B/apps/48/app.png", "B/apps/48/only-b.png")
	defer os.remove_all(root)
	name := strings.clone("A")
	testing.expect(t, shell.set_icon_theme(name))
	delete(name) // the shell has its own copy
	testing.expect(t, !shell.set_icon_theme("A"), "no change")
	testing.expect_value(t, shell.icon_lookup("app", root), fmt.tprintf("%s/A/apps/48/app.png", root))
	testing.expect_value(t, shell.icon_lookup("only-b", root), "")
	testing.expect(t, shell.set_icon_theme("B"))
	testing.expect_value(t, shell.icon_lookup("app", root), fmt.tprintf("%s/B/apps/48/app.png", root))
	testing.expect_value(t, shell.icon_lookup("only-b", root), fmt.tprintf("%s/B/apps/48/only-b.png", root))
	testing.expect(t, shell.set_icon_theme("")) // frees all, or the test reports a leak
}

@(test)
cwa_setting :: proc(t: ^testing.T) {
	c, _, problems, ok := load(t, `weather.cwa: "台北市信義區"`)
	testing.expect(t, ok && len(problems) == 0)
	testing.expect_value(t, c.weather_cwa, "台北市信義區")
	c, _, problems, ok = load(t, `weather.cwa: "auto 臺北市信義區"`)
	testing.expect(t, ok && len(problems) == 0 && c.weather_cwa == "auto 臺北市信義區")
	c, _, problems, ok = load(t, `weather.cwa: "Taipei"`)
	testing.expect_value(t, c.weather_cwa, "")
	testing.expect(t, len(problems) == 1 && strings.contains(problems[0], "a county and a town"))
}

@(test)
week_start :: proc(t: ^testing.T) {
	c, _, problems, ok := load(t, `display.week_start: "Sunday"`)
	testing.expect(t, ok && len(problems) == 0)
	testing.expect_value(t, c.week_start, Weekday.Sunday)
	c, _, problems, _ = load(t, `display.week_start: "Funday"`)
	testing.expect_value(t, c.week_start, config.week_start)
	testing.expect(t, len(problems) == 1)

	// 1 Dec 2026 is a Tuesday, 1 Nov a Sunday
	testing.expect_value(t, first_column(2026, 12, .Monday), 1)
	testing.expect_value(t, first_column(2026, 12, .Sunday), 2)
	testing.expect_value(t, first_column(2026, 11, .Monday), 6)
	testing.expect_value(t, first_column(2026, 11, .Sunday), 0)
}
