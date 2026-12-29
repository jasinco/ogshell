// DeLiN (.dln) 0.1.0: https://delin-lang.github.io/delin/spec.html
//
//   v, err := delin.parse(text)
//   if e, bad := err.?; bad do fmt.eprintfln("%d:%d: %s", e.line, e.col, e.msg)
//
// A superset of JSON: the outer braces, quotes around simple keys and commas
// between lines are optional, `#` starts a comment, `a.b: 1` nests, and lines
// that start with \\ are raw text.
package delin

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 128

// nil is null.
Value :: union {
	bool,
	i128,
	f64,
	string,
	[]Value,
	^Object,
}

// Entries keep the order of the file.
Object :: struct {
	entries: [dynamic]Entry,
}

Entry :: struct {
	key:      string,
	value:    Value,
	offset:   int,  // of the key, for position()
	implicit: bool, // made by a dotted path: later paths may add to it
}

Error :: struct {
	line, col: int, // from 1; col counts characters
	msg:       string,
}

// Everything is allocated with `allocator`; use an arena or the temp allocator,
// there is no destroy. Strings without escapes point into `src`.
parse :: proc(src: string, allocator := context.allocator) -> (v: Value, err: Maybe(Error)) {
	context.allocator = allocator
	p := Parser{src = src, fresh = true}
	ok: bool
	if v, ok = document(&p); !ok {
		line, col := position(src, p.err_at)
		return nil, Error{line, col, p.err}
	}
	return v, nil
}

get :: proc(o: ^Object, key: string) -> ^Entry {
	if o == nil do return nil
	for &e in o.entries do if e.key == key do return &e
	return nil
}

position :: proc(src: string, offset: int) -> (line, col: int) {
	before := src[:clamp(offset, 0, len(src))]
	start := strings.last_index_byte(before, '\n') + 1
	return strings.count(before, "\n") + 1, utf8.rune_count_in_string(before[start:]) + 1
}

// Writes s as a quoted string.
write_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		switch c := s[i]; c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\t': strings.write_string(b, `\t`)
		case '\r': strings.write_string(b, `\r`)
		case 0 ..= 0x1f: fmt.sbprintf(b, "\\u%04x", c)
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// ---------------------------------------------------------------------------

@(private)
Parser :: struct {
	src:    string,
	i:      int,
	fresh:  bool, // only blanks since the start of this line: a \\ string may start
	err:    string,
	err_at: int,
}

@(private)
fail :: proc(p: ^Parser, at: int, format: string, args: ..any) -> bool {
	p.err, p.err_at = fmt.aprintf(format, ..args), at
	return false
}

// The byte at i + ahead; 0 at the end (a real NUL is never valid either).
@(private)
at :: proc(p: ^Parser, ahead := 0) -> u8 {
	return p.src[p.i + ahead] if p.i + ahead < len(p.src) else 0
}

// The length of the line break at the cursor, or 0.
@(private)
line_break :: proc(p: ^Parser) -> int {
	if at(p) == '\n' do return 1
	if at(p) == '\r' && at(p, 1) == '\n' do return 2
	return 0
}

// The rest of the line, for comments and \\ strings.
@(private)
rest_of_line :: proc(p: ^Parser) -> (s: string, ok: bool) {
	start := p.i
	for p.i < len(p.src) && line_break(p) == 0 {
		if c := at(p); (c < 0x20 && c != '\t') || c == 0x7f do return "", fail(p, p.i, "control character U+%04X", c)
		p.i += 1
	}
	return p.src[start:p.i], true
}

// Skips blanks, line breaks and comments.
@(private)
space :: proc(p: ^Parser) -> (newline, ok: bool) {
	for p.i < len(p.src) {
		if n := line_break(p); n > 0 {
			p.i += n
			p.fresh, newline = true, true
			continue
		}
		switch at(p) {
		case ' ', '\t', '\r': p.i += 1
		case '#':             rest_of_line(p) or_return
		case:                 return newline, true
		}
	}
	return newline, true
}

@(private)
describe :: proc(p: ^Parser) -> string {
	if p.i >= len(p.src) do return "the end of the file"
	r, _ := utf8.decode_rune_in_string(p.src[p.i:])
	return fmt.tprintf("U+%04X", r) if r < 0x20 || r == 0x7f else fmt.tprintf("%q", utf8.runes_to_string({r}, context.temp_allocator))
}

@(private)
document :: proc(p: ^Parser) -> (v: Value, ok: bool) {
	if strings.has_prefix(p.src, "\ufeff") do return nil, fail(p, 0, "byte-order mark")
	for i := 0; i < len(p.src); {
		r, n := utf8.decode_rune_in_string(p.src[i:])
		if r == utf8.RUNE_ERROR && n <= 1 do return nil, fail(p, i, "invalid UTF-8")
		i += n
	}
	space(p) or_return
	if !is_root_value(p) {
		o := new(Object)
		members(p, o, 1, false) or_return
		return o, true
	}
	v = value(p, 0) or_return
	space(p) or_return
	if p.i < len(p.src) do return nil, fail(p, p.i, "unexpected %s after the value", describe(p))
	return v, true
}

// A file is one value, or the entries of an object without its braces. `true`
// or "text" could start either: an entry goes on with `.` or `:`.
@(private)
is_root_value :: proc(p: ^Parser) -> bool {
	c := at(p)
	switch c {
	case '{', '[', '\\', '-', '0' ..= '9': return true
	case '"':
	case:
		w := word(p.src[p.i:])
		if w != "true" && w != "false" && w != "null" do return false
	}
	look := p^
	if _, ok := key(&look); !ok do return true // reports the error again
	if at(&look) == '.' do return false
	if _, ok := space(&look); !ok do return true
	return at(&look) != ':'
}

@(private)
value :: proc(p: ^Parser, depth: int) -> (v: Value, ok: bool) {
	start := p.i
	fresh := p.fresh
	p.fresh = false
	switch c := at(p); c {
	case '{', '[':
		if depth >= MAX_DEPTH do return nil, fail(p, start, "nested deeper than %d levels", MAX_DEPTH)
		p.i += 1
		if c == '[' do return array(p, depth + 1)
		o := new(Object)
		members(p, o, depth + 1, true) or_return
		return o, true
	case '"':
		return quoted(p)
	case '\\':
		if at(p, 1) != '\\' do return nil, fail(p, start, "expected a value, not \"\\\"")
		if !fresh do return nil, fail(p, start, "a \\\\ string must start on its own line")
		return block(p)
	case '-', '0' ..= '9':
		return number(p)
	}
	w := word(p.src[p.i:])
	p.i += len(w)
	switch w {
	case "":      return nil, fail(p, start, "expected a value, not %s", describe(p))
	case "true":  return true, true
	case "false": return false, true
	case "null":  return nil, true
	}
	return nil, fail(p, start, "expected a value, not %s (text needs quotes)", w)
}

// The entries of an object, up to its } or the end of the file.
@(private)
members :: proc(p: ^Parser, o: ^Object, depth: int, braces: bool) -> bool {
	done :: proc(p: ^Parser, braces: bool) -> bool {
		if !braces do return p.i >= len(p.src)
		if at(p) != '}' do return false
		p.i += 1
		return true
	}
	space(p) or_return
	for !done(p, braces) {
		p.fresh = false
		// the path: every key but the last names an object to go into
		into := o
		segments := 0
		name: string
		start: int
		for {
			start = p.i
			name = key(p) or_return
			segments += 1
			if at(p) != '.' do break
			if depth + segments > MAX_DEPTH do return fail(p, start, "nested deeper than %d levels", MAX_DEPTH)
			p.i += 1
			e := get(into, name)
			if e == nil {
				append(&into.entries, Entry{name, new(Object), start, true})
				e = &into.entries[len(into.entries) - 1]
			} else if !e.implicit {
				return fail(p, start, "%q is already set", name)
			}
			into = e.value.(^Object)
		}
		if get(into, name) != nil do return fail(p, start, "%q is already set", name)

		space(p) or_return
		if at(p) != ':' do return fail(p, p.i, "expected \":\" after %q, not %s", name, describe(p))
		p.i += 1
		p.fresh = false
		space(p) or_return
		v := value(p, depth + segments - 1) or_return
		append(&into.entries, Entry{name, v, start, false})

		newline := space(p) or_return
		if at(p) == ',' {
			p.i += 1
			p.fresh = false
			space(p) or_return
		} else if !newline && p.i < len(p.src) && !(braces && at(p) == '}') {
			return fail(p, p.i, "expected a comma or a new line, not %s", describe(p))
		}
	}
	return true
}

@(private)
array :: proc(p: ^Parser, depth: int) -> (v: Value, ok: bool) {
	list: [dynamic]Value
	space(p) or_return
	for at(p) != ']' {
		append(&list, value(p, depth) or_return)
		space(p) or_return
		if at(p) == ']' do break
		if at(p) != ',' do return nil, fail(p, p.i, "expected \",\" or \"]\", not %s", describe(p))
		p.i += 1
		p.fresh = false
		space(p) or_return
	}
	p.i += 1
	return list[:], true
}

// The bare word at the start of s: letters, digits, _ $ and -, not starting
// with a digit or -.
@(private)
word :: proc(s: string) -> string {
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '_', '$':
		case '0' ..= '9', '-': if i == 0 do return ""
		case: return s[:i]
		}
	}
	return s
}

@(private)
key :: proc(p: ^Parser) -> (k: string, ok: bool) {
	if at(p) == '"' do return quoted(p)
	k = word(p.src[p.i:])
	if k == "" do return "", fail(p, p.i, "expected a name, not %s", describe(p))
	p.i += len(k)
	return k, true
}

@(private)
quoted :: proc(p: ^Parser) -> (s: string, ok: bool) {
	open := p.i
	p.i += 1
	start := p.i
	b: strings.Builder // only once there is an escape
	escaped := false
	for {
		if p.i >= len(p.src) do return "", fail(p, open, "this string is not closed")
		c := at(p)
		switch {
		case c == '"':
			s = strings.to_string(b) if escaped else p.src[start:p.i]
			p.i += 1
			return s, true
		case c == '\n' || c == '\r':
			return "", fail(p, open, "this string is not closed")
		case c < 0x20:
			return "", fail(p, p.i, "control character U+%04X in a string", c)
		case c == '\\':
			if !escaped {
				escaped = true
				b = strings.builder_make()
				strings.write_string(&b, p.src[start:p.i])
			}
			escape(p, &b) or_return
		case:
			if escaped do strings.write_byte(&b, c)
			p.i += 1
		}
	}
}

@(private)
escape :: proc(p: ^Parser, b: ^strings.Builder) -> bool {
	hex4 :: proc(p: ^Parser) -> (n: rune, ok: bool) {
		if p.i + 6 > len(p.src) || at(p) != '\\' || at(p, 1) != 'u' do return
		for c in p.src[p.i + 2:][:4] {
			switch c {
			case '0' ..= '9': n = n * 16 + c - '0'
			case 'a' ..= 'f': n = n * 16 + c - 'a' + 10
			case 'A' ..= 'F': n = n * 16 + c - 'A' + 10
			case: return 0, false
			}
		}
		p.i += 6
		return n, true
	}
	start := p.i
	c: u8
	switch at(p, 1) {
	case '"', '\\', '/': c = at(p, 1)
	case 'b': c = '\b'
	case 'f': c = '\f'
	case 'n': c = '\n'
	case 'r': c = '\r'
	case 't': c = '\t'
	case 'u':
		r, ok := hex4(p)
		if !ok do return fail(p, start, "\\u needs four hex digits")
		if r >= 0xd800 && r < 0xdc00 { // the first half of a pair
			low, low_ok := hex4(p)
			if !low_ok || low < 0xdc00 || low > 0xdfff do return fail(p, start, "half a surrogate pair")
			r = 0x10000 + (r - 0xd800) << 10 + (low - 0xdc00)
		} else if r >= 0xdc00 && r <= 0xdfff {
			return fail(p, start, "half a surrogate pair")
		}
		strings.write_rune(b, r)
		return true
	case:
		return fail(p, start, "unknown escape in a string (a backslash is written \\\\)")
	}
	strings.write_byte(b, c)
	p.i += 2
	return true
}

// Lines that start with \\, joined with \n. The cursor stays at the last
// one's line break.
@(private)
block :: proc(p: ^Parser) -> (s: string, ok: bool) {
	b := strings.builder_make()
	for {
		p.i += 2
		strings.write_string(&b, rest_of_line(p) or_return)
		look := p^
		look.i += line_break(p)
		if look.i == p.i do break // the end of the file
		for line_break(&look) == 0 && (at(&look) == ' ' || at(&look) == '\t' || at(&look) == '\r') do look.i += 1
		if at(&look) != '\\' || at(&look, 1) != '\\' do break
		p.i = look.i
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b), true
}

@(private)
number :: proc(p: ^Parser) -> (v: Value, ok: bool) {
	digits :: proc(p: ^Parser) -> int {
		n := 0
		for at(p) >= '0' && at(p) <= '9' {
			p.i += 1
			n += 1
		}
		return n
	}
	start := p.i
	negative := at(p) == '-'
	if negative do p.i += 1
	int_start := p.i
	n := digits(p)
	if n == 0 do return nil, fail(p, start, "expected digits after \"-\"")
	if n > 1 && p.src[int_start] == '0' do return nil, fail(p, start, "a number can't start with 0")
	whole := p.src[int_start:p.i]
	is_float := false
	if at(p) == '.' {
		is_float = true
		p.i += 1
		if digits(p) == 0 do return nil, fail(p, start, "expected digits after \".\"")
	}
	if at(p) == 'e' || at(p) == 'E' {
		is_float = true
		p.i += 1
		if at(p) == '+' || at(p) == '-' do p.i += 1
		if digits(p) == 0 do return nil, fail(p, start, "expected digits in the exponent")
	}
	if is_float {
		f, _ := strconv.parse_f64(p.src[start:p.i])
		if math.is_inf(f) || math.is_nan(f) do return nil, fail(p, start, "this number is too large")
		return f, true
	}
	limit := u128(max(i128)) + (1 if negative else 0)
	m: u128
	for c in transmute([]u8)whole {
		d := u128(c - '0')
		if m > (limit - d) / 10 do return nil, fail(p, start, "this number is too large")
		m = m * 10 + d
	}
	return i128(0 - m) if negative else i128(m), true
}
