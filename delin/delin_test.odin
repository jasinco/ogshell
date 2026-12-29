package delin

// odin test delin

import "core:fmt"
import "core:testing"

// One line of JSON, for comparing.
@(private="file")
show :: proc(v: Value) -> string {
	switch x in v {
	case nil:    return "null"
	case bool:   return fmt.tprint(x)
	case i128:   return fmt.tprint(x)
	case f64:    return fmt.tprintf("f%v", x)
	case string: return fmt.tprintf("%q", x)
	case []Value:
		s := "["
		for e, i in x do s = fmt.tprintf("%s%s%s", s, "," if i > 0 else "", show(e))
		return fmt.tprintf("%s]", s)
	case ^Object:
		s := "{"
		for e, i in x.entries do s = fmt.tprintf("%s%s%s:%s", s, "," if i > 0 else "", e.key, show(e.value))
		return fmt.tprintf("%s}", s)
	}
	return ""
}

@(test)
valid :: proc(t: ^testing.T) {
	cases := [][2]string{
		{"", "{}"},
		{"# only a comment", "{}"},
		{"a: 1\nb: [1, 2,]  # c\n", "{a:1,b:[1,2]}"},
		{"a: 1, b: { c: true\n d: null }", "{a:1,b:{c:true,d:null}}"},
		{"a.b: 1\na.c.d: 2\n\"a\".e: 3", "{a:{b:1,c:{d:2},e:3}}"},
		{`"a.b": "x\u00e9\n"`, `{a.b:"xé\n"}`},
		{`"\ud83d\ude00"`, `"😀"`},
		{"a:\n  \\\\one # two\n  \\\\\n  \\\\three\nb: 1", `{a:"one # two\n\nthree",b:1}`},
		{"[\n \\\\x\n , 1]", `["x",1]`},
		{"true", "true"},
		{"true: 1", "{true:1}"},
		{"a:\r\n1\r\nb: 2", "{a:1,b:2}"},
		{"[-0.5, 1e3, -170141183460469231731687303715884105728]", "[f-0.5,f1000,-170141183460469231731687303715884105728]"},
	}
	for c in cases {
		v, err := parse(c[0], context.temp_allocator)
		testing.expectf(t, err == nil, "%q: %v", c[0], err)
		testing.expect_value(t, show(v), c[1])
	}
}

@(test)
invalid :: proc(t: ^testing.T) {
	Case :: struct {src: string, line, col: int}
	cases := []Case{
		{"a: 1\na: 2", 2, 1},
		{"a.b: 1\na: {}", 2, 1},
		{"a: {}\na.b: 1", 2, 1},
		{"a: 1 b: 2", 1, 6},
		{"[1 2]", 1, 4},
		{"[1\n2]", 2, 1},
		{"a: \\\\x", 1, 4},
		{"a: blue", 1, 4},
		{"a: 01", 1, 4},
		{"a: 1.", 1, 4},
		{"a: \"é\\x\"", 1, 6},
		{"a: \"x\n\"", 1, 4},
		{`"\ud800"`, 1, 2},
		{"a: 170141183460469231731687303715884105728", 1, 4},
		{"a: 1e999", 1, 4},
		{"a: {", 1, 5},
		{"{}}", 1, 3},
		{"a", 1, 2},
		{"a: 1\rb: 2", 1, 6},
		{"\ufeffa: 1", 1, 1},
		{"a: \xff", 1, 4},
	}
	for c in cases {
		_, err := parse(c.src, context.temp_allocator)
		e, bad := err.?
		testing.expectf(t, bad, "%q was accepted", c.src)
		testing.expectf(t, e.line == c.line && e.col == c.col, "%q: %d:%d: %s", c.src, e.line, e.col, e.msg)
	}
}

@(test)
depth :: proc(t: ^testing.T) {
	nested :: proc(n: int) -> string {
		b := make([]u8, n * 2, context.temp_allocator)
		for i in 0 ..< n do b[i], b[n + i] = '[', ']'
		return string(b)
	}
	_, err := parse(nested(MAX_DEPTH), context.temp_allocator)
	testing.expect(t, err == nil)
	_, err = parse(nested(MAX_DEPTH + 1), context.temp_allocator)
	testing.expect(t, err != nil)
}
