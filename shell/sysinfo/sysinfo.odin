// sysinfo — CPU, memory, swap, temperature, disks and network, polled from
// /proc and /sys.
//
//   sysinfo.start(5 * time.Second)
//   sysinfo.state.cpu    // 0..1
//   sysinfo.state.cores  // the same per core
package shell_sysinfo // core:sys/info is already "sysinfo"

import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"

import shell ".."

Sensor :: enum {Cpu, Gpu, Acpi, Nvme}

Disk :: struct {
	mount:       string,
	used, total: u64, // bytes
}

Core :: struct {
	id:          int, // N in cpuN; offline cores are missing
	usage:       f32, // busy fraction since the last poll
	busy, total: u64, // counters at the last poll
}

State :: struct {
	cpu:         f32, // busy fraction since the last poll
	cores:       [dynamic]Core, // logical cores, in the kernel's order
	cpu_ghz:     f32, // average current frequency
	mem_used:    u64, // bytes
	mem_total:   u64,
	swap_used:   u64,
	swap_total:  u64,
	temp:        f32, // °C, 0 = no sensor
	disks:       [dynamic]Disk,
	iface:       string, // default-route interface
	ip:          string,
	rx_bps:      f64,    // bytes per second
	tx_bps:      f64,
}

state: State

@(private) opts: struct {
	mounts:  []string, // only these mount points; nil = all real filesystems
	sensor:  Sensor,
	changed: proc(),
}
@(private) prev: struct {
	busy, total: u64,
	rx, tx:      u64,
	at:          time.Tick,
	ip_at:       time.Tick,
}

start :: proc(interval := 5 * time.Second, mounts: []string = nil, sensor := Sensor.Cpu, changed: proc() = nil) {
	opts.mounts = mounts
	opts.sensor = sensor
	opts.changed = changed if changed != nil else shell.redraw_all
	refresh()
	shell.timer_start(interval, proc(t: ^shell.Timer) {
		refresh()
		opts.changed()
	})
}

refresh :: proc() {
	read_cpu()
	read_mem()
	read_temp()
	read_disks()
	read_net()
}

// --- cpu ---

@(private)
read_cpu :: proc() {
	parse_stat(shell.read_file("/proc/stat"))

	sum: f64
	n: int
	for i in 0 ..< 512 {
		s := shell.read_file(strings.concatenate({"/sys/devices/system/cpu/cpu", itoa(i), "/cpufreq/scaling_cur_freq"}, context.temp_allocator))
		if s == "" do break
		v, _ := strconv.parse_f64(s)
		sum += v
		n += 1
	}
	state.cpu_ghz = f32(sum / f64(n) / 1e6) if n > 0 else 0
}

// The "cpu" (all cores) and "cpuN" lines of /proc/stat, which come first.
@(private)
parse_stat :: proc(stat: string) {
	stat := stat
	n := 0
	for line in strings.split_lines_iterator(&stat) {
		if !strings.has_prefix(line, "cpu") do break
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 5 do continue
		total, idle: u64
		for v, i in f[1:] {
			t, _ := strconv.parse_u64(v)
			total += t
			if i == 3 || i == 4 do idle += t // idle, iowait
		}
		busy := total - idle
		if f[0] == "cpu" {
			state.cpu = usage(state.cpu, prev.busy, prev.total, busy, total)
			prev.busy, prev.total = busy, total
			continue
		}
		id, ok := strconv.parse_int(f[0][3:])
		if !ok do continue
		if n == len(state.cores) do append(&state.cores, Core{id = id})
		c := &state.cores[n]
		if c.id != id do c^ = {id = id} // a core went on- or offline: start over
		c.usage = usage(c.usage, c.busy, c.total, busy, total)
		c.busy, c.total = busy, total
		n += 1
	}
	resize(&state.cores, n)
}

// The busy fraction between two readings; `old` if they can't tell (the first
// one, or no time passed). iowait may go backwards, hence the checks.
@(private)
usage :: proc(old: f32, busy0, total0, busy, total: u64) -> f32 {
	if total0 == 0 || total <= total0 || busy < busy0 do return old
	return min(f32(busy - busy0) / f32(total - total0), 1)
}

// --- memory ---

@(private)
read_mem :: proc() {
	total, avail, stotal, sfree: u64
	mi := shell.read_file("/proc/meminfo")
	for line in strings.split_lines_iterator(&mi) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 2 do continue
		v, _ := strconv.parse_u64(f[1])
		v *= 1024
		switch f[0] {
		case "MemTotal:":     total = v
		case "MemAvailable:": avail = v
		case "SwapTotal:":    stotal = v
		case "SwapFree:":     sfree = v
		}
	}
	state.mem_total, state.mem_used = total, total - avail
	state.swap_total, state.swap_used = stotal, stotal - sfree
}

// --- temperature (hwmon) ---

@(private)
read_temp :: proc() {
	want: []string
	switch opts.sensor {
	case .Cpu:  want = {"coretemp", "k10temp", "zenpower", "cpu_thermal", "acpitz"}
	case .Gpu:  want = {"amdgpu", "nouveau", "radeon", "i915", "xe"}
	case .Acpi: want = {"acpitz"}
	case .Nvme: want = {"nvme"}
	}
	for name in want {
		for i in 0 ..< 32 {
			base := strings.concatenate({"/sys/class/hwmon/hwmon", itoa(i)}, context.temp_allocator)
			if !os.exists(base) do break
			if shell.read_file(strings.concatenate({base, "/name"}, context.temp_allocator)) != name do continue
			s := shell.read_file(strings.concatenate({base, "/temp1_input"}, context.temp_allocator))
			v, ok := strconv.parse_f64(s)
			if ok {
				state.temp = f32(v / 1000)
				return
			}
		}
	}
	state.temp = 0
}

// --- disks ---

@(private)
read_disks :: proc() {
	for d in state.disks do delete(d.mount)
	clear(&state.disks)
	REAL :: []string{"ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "vfat", "exfat", "ntfs", "ntfs3", "zfs", "bcachefs", "jfs"}
	seen := make(map[string]bool, context.temp_allocator)
	mounts := shell.read_file("/proc/mounts")
	for line in strings.split_lines_iterator(&mounts) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 3 || !strings.has_prefix(f[0], "/dev/") do continue
		real := false
		for t in REAL do if f[2] == t do real = true
		if !real || f[0] in seen do continue
		mount := unescape_mount(f[1])
		if opts.mounts != nil {
			wanted := false
			for m in opts.mounts do if m == mount do wanted = true
			if !wanted do continue
		}
		seen[f[0]] = true
		sfs: linux.Stat_FS
		if linux.statfs(strings.clone_to_cstring(mount, context.temp_allocator), &sfs) != nil do continue
		bs := u64(sfs.frsize if sfs.frsize > 0 else sfs.bsize)
		total := u64(sfs.blocks) * bs
		if total == 0 do continue
		append(&state.disks, Disk{mount = strings.clone(mount), total = total, used = total - u64(sfs.bavail) * bs})
	}
}

@(private)
unescape_mount :: proc(s: string) -> string {
	// /proc/mounts escapes space, tab, newline and backslash as \ooo
	if !strings.contains(s, "\\") do return s
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 4 <= len(s) {
			v, ok := strconv.parse_uint(s[i + 1:i + 4], 8)
			if ok {
				strings.write_byte(&b, u8(v))
				i += 3
				continue
			}
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

// --- network ---

@(private)
read_net :: proc() {
	iface := ""
	route := shell.read_file("/proc/net/route")
	for line in strings.split_lines_iterator(&route) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) > 2 && f[1] == "00000000" {
			iface = f[0]
			break
		}
	}
	if iface != state.iface {
		delete(state.iface)
		state.iface = strings.clone(iface)
		prev.rx, prev.tx, prev.ip_at = 0, 0, {}
	}
	if iface == "" {
		delete(state.ip)
		state.ip = ""
		state.rx_bps, state.tx_bps = 0, 0
		return
	}

	rx, tx: u64
	dev := shell.read_file("/proc/net/dev")
	for line in strings.split_lines_iterator(&dev) {
		colon := strings.index_byte(line, ':')
		if colon < 0 || strings.trim_space(line[:colon]) != iface do continue
		f := strings.fields(line[colon + 1:], context.temp_allocator)
		if len(f) >= 9 {
			rx, _ = strconv.parse_u64(f[0])
			tx, _ = strconv.parse_u64(f[8])
		}
	}
	now := time.tick_now()
	if prev.rx > 0 {
		dt := time.duration_seconds(time.tick_diff(prev.at, now))
		if dt > 0 {
			state.rx_bps = f64(rx - prev.rx) / dt if rx >= prev.rx else 0
			state.tx_bps = f64(tx - prev.tx) / dt if tx >= prev.tx else 0
		}
	}
	prev.rx, prev.tx, prev.at = rx, tx, now

	// the address rarely changes: ask `ip` once a minute or on a new interface
	if prev.ip_at == {} || time.tick_since(prev.ip_at) > time.Minute {
		prev.ip_at = now
		shell.run_capture({"ip", "-4", "-o", "addr", "show", "dev", iface}, proc(out: string, code: int, user: rawptr) {
			f := strings.fields(out, context.temp_allocator)
			ip := ""
			for v, i in f do if v == "inet" && i + 1 < len(f) {
				ip = f[i + 1]
				if slash := strings.index_byte(ip, '/'); slash >= 0 do ip = ip[:slash]
				break
			}
			delete(state.ip)
			state.ip = strings.clone(ip)
		})
	}
}

@(private)
itoa :: proc(i: int) -> string {
	buf := make([]u8, 24, context.temp_allocator)
	return strconv.write_int(buf, i64(i), 10)
}

// Human-readable sizes: 1.2 GB, 340 MB, ...
format_bytes :: proc(b: f64) -> (f64, string) {
	units := []string{"B", "KB", "MB", "GB", "TB"}
	v := b
	i := 0
	for v >= 1000 && i < len(units) - 1 {
		v /= 1000
		i += 1
	}
	return v, units[i]
}
