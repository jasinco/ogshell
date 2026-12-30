package launcher

// odin test launcher

import "core:mem/virtual"
import "core:slice"
import "core:testing"

@(test)
matching :: proc(t: ^testing.T) {
	score :: proc(title: string, terms: ..string) -> int {
		s, _ := match(title, "web browser internet", terms)
		return s
	}
	testing.expect(t, score("firefox", "fire") > score("open firefox", "fire"))
	testing.expect(t, score("open firefox", "fire") > score("campfire", "fire"))
	testing.expect(t, score("visual studio code", "vsc") > 0)
	testing.expect(t, score("firefox", "brow") > 0, "keywords")
	testing.expect(t, score("firefox", "ffx") > 0, "scattered letters")
	testing.expect(t, score("firefox", "fire", "web") > 0, "several terms")
	testing.expect(t, score("firefox", "fire", "zzz") == 0, "every term must match")
	testing.expect(t, score("", "a") > 0 || score("", "q") == 0)
	_, ok := match("anything", "", nil)
	testing.expect(t, ok, "nothing typed matches all")
}

@(test)
exec_lines :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, exec: string, want: ..string) {
		it := Item{exec = exec, title = "My App", icon = "app", path = "/a.desktop"}
		got := exec_argv(&it)
		testing.expectf(t, slice.equal(got, want), "%q -> %q, want %q", exec, got, want)
	}
	check(t, "firefox %u", "firefox")
	check(t, `sh -c "echo \"a b\" \$HOME" %F`, "sh", "-c", `echo "a b" $HOME`)
	check(t, `app --name=%c 100%% ""`, "app", "--name=My App", "100%", "")
	check(t, "app %i --x", "app", "--icon", "app", "--x")
	check(t, "app %", "app", "%")
	check(t, "")
}

@(test)
desktop_files :: proc(t: ^testing.T) {
	a: virtual.Arena
	defer virtual.arena_destroy(&a)
	al := virtual.arena_allocator(&a)
	it, st := parse_desktop_text("[Desktop Entry]\nType=Application\nName=Files\nName[xx]=Nope\nExec=files %U\nKeywords=dir;\nTerminal=true\n[Desktop Action new]\nName=New Window\nExec=files --new\n", "/x", al)
	testing.expect_value(t, st, Desktop_Status.Ok)
	testing.expect_value(t, it.title, "Files")
	testing.expect_value(t, it.exec, "files %U")
	testing.expect(t, it.terminal)
	for bad in ([]string{
		"[Desktop Entry]\nType=Application\nName=A\nExec=a\nNoDisplay=true\n",
		"[Desktop Entry]\nType=Link\nName=A\nURL=x\n",
		"[Desktop Entry]\nType=Application\nName=A\nExec=a\nTryExec=/no/such/program\n",
		"[Desktop Entry]\nType=Application\nName=A\nExec=a\nOnlyShowIn=NoSuchDesktop;\n",
		"", "[", "=", "[Desktop Entry]\n[x]=\n",
	}) {
		_, s := parse_desktop_text(bad, "/x", al)
		testing.expectf(t, s == .Hidden, "%q", bad)
	}
}

@(test)
list_output :: proc(t: ^testing.T) {
	v := new(View)
	defer view_free(v)
	parse_list(v, "plain\n\ntitle\tsub\targ\t★\n{\"title\": \"J\", \"arg\": 5, \"exec\": \"true\"}\n{broken\nlast")
	testing.expect_value(t, len(v.items), 4)
	testing.expect_value(t, v.items[0].arg, "plain")
	testing.expect_value(t, v.items[1].subtitle, "sub")
	testing.expect_value(t, v.items[1].icon, "★")
	testing.expect_value(t, v.items[2].arg, "5")
	testing.expect(t, v.message != "", "the broken line is reported")
}

@(test)
usage :: proc(t: ^testing.T) {
	testing.expect(t, usage_value({5, 1000}, 1001) > usage_value({5, 1000}, 1000 + 90 * 86400))
	testing.expect(t, usage_value({1000, 1000}, 1001) <= 101)
}

@(test)
prefixes :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, s, prefix, want: string, want_ok: bool) {
		rest, ok := cut_prefix(s, prefix)
		testing.expectf(t, rest == want && ok == want_ok, "%q - %q -> %q %v", s, prefix, rest, ok)
	}
	check(t, "=2+2", "=", "2+2", true)
	check(t, "＝2+2", "=", "2+2", true)
	check(t, "？中文", "?", "中文", true)
	check(t, "win x", "win", " x", true)
	check(t, "wi", "win", "wi", false)
	check(t, "", "?", "", false)
	check(t, "中", "?", "中", false)
}

@(test)
scrolling :: proc(t: ^testing.T) {
	// down through 20 rows, 8 at a time, and up again
	scroll := 0
	for sel in 0 ..< 20 {
		scroll = scroll_for(scroll, sel, 20, 8, 2)
		testing.expect_value(t, sel - scroll, sel if sel <= 5 else 5 if sel <= 17 else sel - 12)
	}
	for sel := 19; sel >= 0; sel -= 1 {
		scroll = scroll_for(scroll, sel, 20, 8, 2)
		testing.expect_value(t, sel - scroll, sel - 12 if sel >= 14 else 2 if sel >= 2 else sel)
	}
	testing.expect_value(t, scroll_for(12, 0, 20, 8, 2), 0)  // from the last to the first
	testing.expect_value(t, scroll_for(0, 19, 20, 8, 2), 12) // and back
	testing.expect_value(t, scroll_for(0, 4, 5, 8, 2), 0)    // all of them fit
	testing.expect_value(t, scroll_for(0, 7, 20, 8, 0), 0)   // no margin
	testing.expect_value(t, scroll_for(0, 8, 20, 8, 0), 1)

	testing.expect_value(t, selected_for(1, 0, 20, 8, 2), 3) // the wheel takes it along
	testing.expect_value(t, selected_for(1, 5, 20, 8, 2), 5)
	testing.expect_value(t, selected_for(5, 19, 20, 8, 2), 10)
	testing.expect_value(t, selected_for(0, 0, 20, 8, 2), 0) // the ends can be reached
	testing.expect_value(t, selected_for(12, 19, 20, 8, 2), 19)
	testing.expect_value(t, selected_for(0, 4, 5, 8, 2), 4)
}
