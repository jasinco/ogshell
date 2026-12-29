package ogbar

// odin test cmd/ogbar

import "core:strings"
import "core:testing"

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
