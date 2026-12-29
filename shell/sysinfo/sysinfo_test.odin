package shell_sysinfo

import "core:testing"

@(test)
test_parse_stat :: proc(t: ^testing.T) {
	defer {
		delete(state.cores)
		state, prev = {}, {}
	}
	near :: proc(a, b: f32) -> bool {return abs(a - b) < 0.001}

	// the first reading has nothing to compare with
	parse_stat("cpu  10 0 10 180 0 0 0 0 0 0\ncpu0 5 0 5 90 0 0 0 0 0 0\ncpu1 5 0 5 90 0 0 0 0 0 0\nintr 1 2 3")
	testing.expect_value(t, len(state.cores), 2)
	testing.expect_value(t, state.cpu, 0)
	testing.expect_value(t, state.cores[0].usage, 0)

	// cpu0 fully busy, cpu1 a quarter; iowait counts as idle
	parse_stat("cpu  135 0 10 235 20 0 0 0 0 0\ncpu0 105 0 5 90 0 0 0 0 0 0\ncpu1 30 0 5 145 20 0 0 0 0 0\nintr 1 2 3")
	testing.expect(t, near(state.cpu, 125.0 / 200))
	testing.expect(t, near(state.cores[0].usage, 1))
	testing.expect(t, near(state.cores[1].usage, 0.25))

	// cpu0 goes offline: cpu1 takes its place without its counters
	parse_stat("cpu  135 0 10 335 20 0 0 0 0 0\ncpu1 30 0 5 245 20 0 0 0 0 0")
	testing.expect_value(t, len(state.cores), 1)
	testing.expect_value(t, state.cores[0].id, 1)
	testing.expect_value(t, state.cores[0].usage, 0)
}
