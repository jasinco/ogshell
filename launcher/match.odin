package launcher

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// Every term must match. Better: the start of the title, the start of a
// word, inside the title, the initials ("vsc"), scattered letters; then the
// description and keywords. All arguments are lower case.
@(private)
match :: proc(title, extra: string, terms: []string) -> (score: int, ok: bool) {
	for t in terms {
		s := match_term(title, extra, t)
		if s == 0 do return 0, false
		score += s
	}
	return score, true
}

@(private)
match_term :: proc(title, extra, t: string) -> int {
	if title == t do return 1200
	if strings.has_prefix(title, t) do return 1000 - min(len(title) - len(t), 90)
	if i := strings.index(title, t); i >= 0 {
		// any occurrence at a word start counts
		for j := i; j >= 0; {
			if word_start(title, j) do return 800 - min(j, 90)
			k := strings.index(title[j + 1:], t)
			j = j + 1 + k if k >= 0 else -1
		}
		return 600 - min(i, 90)
	}
	if initials(title, t) do return 500
	if i := strings.index(extra, t); i >= 0 do return 400 if word_start(extra, i) else 250
	if len(t) >= 2 {
		if gaps := subsequence(title, t); gaps >= 0 do return max(200 - gaps * 5, 1)
	}
	return 0
}

@(private)
word_start :: proc(s: string, i: int) -> bool {
	if i == 0 do return true
	switch s[i - 1] {
	case ' ', '-', '_', '.', '/', '(', ';', ':': return true
	}
	return false
}

@(private)
initials :: proc(s, t: string) -> bool {
	n := 0
	for i in 0 ..< len(s) {
		if n < len(t) && s[i] != ' ' && word_start(s, i) {
			if s[i] != t[n] do return false
			n += 1
		}
	}
	return n == len(t) && n > 1
}

// Letters skipped between the first and last one matched, or -1.
@(private)
subsequence :: proc(s, t: string) -> int {
	n, first := 0, -1
	for i in 0 ..< len(s) {
		if s[i] != t[n] do continue
		if first < 0 do first = i
		n += 1
		if n == len(t) do return i - first + 1 - len(t)
	}
	return -1
}

// ---------------------------------------------------------------------------
// Usage history: what was used often and recently ranks higher.
// $XDG_STATE_HOME/oglaunch/history, lines of "count unix-time key".
// ---------------------------------------------------------------------------

@(private)
Usage :: struct {count: int, last: i64}

@(private)
history_path :: proc() -> string {
	t := context.temp_allocator
	d := os.get_env("XDG_STATE_HOME", t)
	if d == "" do d = fmt.tprintf("%s/.local/state", os.get_env("HOME", t))
	return fmt.tprintf("%s/oglaunch/history", d)
}

@(private)
history_load :: proc() {
	data, err := os.read_entire_file(history_path(), context.temp_allocator)
	if err != nil do return
	text := string(data)
	for l in strings.split_lines_iterator(&text) {
		f := strings.split_n(l, " ", 3, context.temp_allocator)
		if len(f) < 3 do continue
		n, _ := strconv.parse_int(f[0])
		last, _ := strconv.parse_i64(f[1])
		if n > 0 do st.history[strings.clone(f[2], arena())] = {n, last}
	}
}

@(private)
usage_score :: proc(key: string) -> int {
	u, ok := st.history[key]
	if key == "" || !ok do return 0
	return usage_value(u, time.time_to_unix(time.now()))
}

@(private)
usage_value :: proc(u: Usage, now: i64) -> int {
	age := now - u.last
	w := 40 if age < 3600 else 20 if age < 86400 else 10 if age < 7 * 86400 else 4 if age < 30 * 86400 else 1
	return min(u.count, 10) * w / 4 + 1 // at most 101: never outweighs a clearly better match
}

@(private)
usage_add :: proc(key: string) {
	if key == "" || strings.contains(key, "\n") do return
	u := st.history[key]
	u.count += 1
	u.last = time.time_to_unix(time.now())
	if key in st.history do st.history[key] = u
	else do st.history[strings.clone(key, arena())] = u

	b := strings.builder_make(context.temp_allocator)
	for k, h in st.history {
		if u.last - h.last > 180 * 86400 do continue // forget what's unused for half a year
		fmt.sbprintf(&b, "%d %d %s\n", h.count, h.last, k)
	}
	path := history_path()
	os.make_directory_all(os.dir(path), {.Read_User, .Write_User, .Execute_User})
	tmp := fmt.tprintf("%s.new", path)
	if os.write_entire_file(tmp, strings.to_string(b), {.Read_User, .Write_User}) == nil do os.rename(tmp, path)
}
