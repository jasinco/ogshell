package weather

// Taiwan's Central Weather Administration as the source: the forecast for one
// of the 368 townships, https://opendata.cwa.gov.tw. It fills the same `state`.
//
//   weather.start_cwa("臺北市信義區", "/home/me/.config/myshell/cwa-key")
//
// "auto" follows the computer's IP address, "auto 臺北市信義區" shows that town
// if there is no answer or it is abroad. This asks ipinfo.io for the position and
// the National Land Surveying and Mapping Center for the town there, with every
// forecast and on relocate().
//
// It needs a key, free for members of that site, alone in a file. What is
// "current" here is the forecast for this hour, not a measurement.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import shell ".."

// Other servers, for tests.
@(private) CWA_URL      :: #config(CWA_URL, "https://opendata.cwa.gov.tw")
@(private) POSITION_URL :: #config(POSITION_URL, "https://ipinfo.io/json")
@(private) TOWN_URL     :: #config(TOWN_URL, "https://api.nlsc.gov.tw/other/TownVillagePointQuery")

// The dataset with a county's 3-day forecast; the one for a week is 2 further.
@(private) COUNTIES := [?]struct {name: string, id: int} {
	{"宜蘭縣", 1},  {"桃園市", 5},  {"新竹縣", 9},  {"苗栗縣", 13}, {"彰化縣", 17}, {"南投縣", 21},
	{"雲林縣", 25}, {"嘉義縣", 29}, {"屏東縣", 33}, {"臺東縣", 37}, {"花蓮縣", 41}, {"澎湖縣", 45},
	{"基隆市", 49}, {"新竹市", 53}, {"嘉義市", 57}, {"臺北市", 61}, {"高雄市", 65}, {"新北市", 69},
	{"臺中市", 73}, {"臺南市", 77}, {"連江縣", 81}, {"金門縣", 85},
}

start_cwa :: proc(place, key_file: string, unit := Unit.Celsius, wind := Wind_Unit.Kmh, changed: proc() = nil) {
	begin(unit, wind, changed)
	delete(svc.place)
	delete(svc.key_file)
	delete(svc.fallback)
	auto, town, _ := cwa_setting(place)
	svc.auto, svc.fallback, svc.key_file = auto, strings.clone(town), strings.clone(key_file)
	svc.place = strings.clone("" if auto else town)
	cwa_fetch()
	svc.timer = shell.timer_start(30 * time.Minute, proc(t: ^shell.Timer) {cwa_refresh()})
}

// Call it when the network has changed: "auto" may be somewhere else now.
relocate :: proc() {
	if !svc.auto do return
	svc.gen += 1
	// a new connection needs a moment; more changes until then start over
	shell.later(RELOCATE_DELAY, proc(user: rawptr) {if !stale(user) do cwa_fetch()}, generation())
}

@(private) RELOCATE_DELAY :: 5 * time.Second

// What start_cwa takes as a place: "auto", "auto " and a town, or a town.
cwa_setting :: proc(s: string) -> (auto: bool, place: string, ok: bool) {
	place = strings.trim_space(s)
	if place == "auto" do return true, "", true
	if strings.has_prefix(place, "auto ") do auto, place = true, strings.trim_space(place[len("auto "):])
	_, _, _, ok = cwa_place(place)
	return
}

// "臺北市信義區" or "台北市 信義區" -> "臺北市", "信義區", 61. The names are
// CWA's; whether there is such a town only shows when asking for it.
cwa_place :: proc(s: string) -> (county, town: string, id: int, ok: bool) {
	name, _ := strings.replace_all(s, "台", "臺", context.temp_allocator)
	name, _ = strings.remove_all(name, " ", context.temp_allocator)
	for c in COUNTIES {
		if !strings.has_prefix(name, c.name) do continue
		town = name[len(c.name):]
		for end in ([]string{"鄉", "鎮", "市", "區"}) {
			if len(town) > len(end) && strings.has_suffix(town, end) do return c.name, town, c.id, true
		}
	}
	return "", "", 0, false
}

// The key in that file; "" if there is none, or something else.
cwa_key :: proc(file: string) -> string {
	st, serr := os.stat(file, context.temp_allocator)
	if serr != nil || st.type != .Regular || st.size > 4096 do return ""
	data, err := os.read_entire_file(file, context.temp_allocator)
	if err != nil do return ""
	key := strings.trim_space(string(data))
	for c in transmute([]u8)key {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-':
		case: return ""
		}
	}
	return key
}

// Drops what is still under way, retries included.
@(private)
cwa_refresh :: proc() {
	svc.gen += 1
	cwa_fetch()
}

@(private)
cwa_fetch :: proc() {
	// without a key there is no use in telling anyone where we are
	if svc.auto && cwa_key(svc.key_file) != "" do cwa_locate()
	else do cwa_request()
}

@(private)
cwa_locate :: proc() {
	shell.run_capture({"curl", "-fsS", "--max-filesize", "100000", "--max-time", "10", POSITION_URL}, proc(out: string, code: int, user: rawptr) {
		if stale(user) do return
		lat, lon, country, ok := read_position(out)
		if code != 0 || !ok || country != "TW" {
			cwa_located("", abroad = code == 0 && ok)
			return
		}
		url := fmt.tprintf("%s/%.4f/%.4f", TOWN_URL, lon, lat)
		shell.run_capture({"curl", "-fsS", "--max-filesize", "100000", "--max-time", "10", url}, proc(out: string, code: int, user: rawptr) {
			if stale(user) do return
			cwa_located(read_town(out) if code == 0 else "", abroad = false)
		}, user)
	}, generation())
}

// Without an answer it stays where it was last; abroad, or if it never knew,
// it is the town from the settings.
@(private)
cwa_located :: proc(place: string, abroad: bool) {
	next := place
	if next == "" && !abroad do next = svc.place
	if next == "" do next = svc.fallback
	if next != svc.place {
		next = strings.clone(next)
		delete(svc.place)
		svc.place = next
		if next == "" { // the last town's weather isn't ours
			state.ok = false
			svc.changed()
		}
	}
	switch {
	case svc.place != "": cwa_request()
	case abroad:          fmt.eprintln("weather: not in Taiwan, and no town set to show instead")
	case:                 shell.later(RETRY, proc(user: rawptr) {if !stale(user) do cwa_fetch()}, generation())
	}
}

// ipinfo.io: {"country": "TW", "loc": "25.0478,121.5319", ...}
@(private)
read_position :: proc(text: string) -> (lat, lon: f64, country: string, ok: bool) {
	root, err := json.parse_string(text, .JSON, true, context.temp_allocator)
	if err != nil do return
	o, _ := root.(json.Object)
	country = str(o["country"])
	loc := str(o["loc"])
	comma := strings.index_byte(loc, ',')
	if country == "" || comma < 0 do return
	lat = strconv.parse_f64(loc[:comma]) or_return
	lon = strconv.parse_f64(loc[comma + 1:]) or_return
	return lat, lon, country, abs(lat) <= 90 && abs(lon) <= 180
}

// <ctyName>臺北市</ctyName> ... <townName>信義區</townName>; "" if it isn't on land
@(private)
read_town :: proc(xml: string) -> string {
	between :: proc(s, a, b: string) -> string {
		i := strings.index(s, a)
		if i < 0 do return ""
		rest := s[i + len(a):]
		return rest[:max(strings.index(rest, b), 0)]
	}
	name := strings.concatenate({between(xml, "<ctyName>", "</ctyName>"), between(xml, "<townName>", "</townName>")}, context.temp_allocator)
	county, town, _, ok := cwa_place(name)
	return strings.concatenate({county, town}, context.temp_allocator) if ok else ""
}

@(private)
cwa_request :: proc() {
	county, town, id, ok := cwa_place(svc.place)
	key := cwa_key(svc.key_file)
	if !ok || key == "" {
		fmt.eprintfln("weather: %s", fmt.tprintf("no CWA key in %s", svc.key_file) if key == "" else fmt.tprintf("%q is not a county and a town", svc.place))
		return
	}
	// on stdin: other users can see command lines
	request := fmt.tprintf("url = \"%s/api/v1/rest/datastore/F-D0047-093?Authorization=%s&format=JSON&locationId=F-D0047-%03d,F-D0047-%03d&LocationName=%s\"\n",
		CWA_URL, key, id, id + 2, percent_encode(town))
	argv := []string{"curl", "-sS", "--max-filesize", "4000000", "--max-time", "20", "-w", "\n%{http_code}", "-K", "-"}
	shell.run_capture(argv, proc(out: string, code: int, user: rawptr) {
		if stale(user) do return
		out := strings.trim_space(out)
		cut := strings.last_index_byte(out, '\n')
		status := out[cut + 1:]
		if code == 0 && status == "401" { // asking again soon won't help
			fmt.eprintfln("weather: CWA doesn't accept the key in %s", svc.key_file)
			return
		}
		if code != 0 || status != "200" || cut < 0 { // keep the last good reading
			shell.later(RETRY, proc(user: rawptr) {if !stale(user) do cwa_fetch()}, user)
			return
		}
		if !cwa_read(out[:cut], time.now()) {
			fmt.eprintfln("weather: CWA has no forecast for %q", svc.place)
			return
		}
		county, town, _, _ := cwa_place(svc.place)
		delete(state.city)
		state.city = fmt.aprintf("%s%s · CWA", county, town)
		state.ok = true
		state.updated = time.now()
		svc.changed()
	}, generation(), stdin = transmute([]u8)request)
}

@(private)
Series :: struct {
	at:     string, // "2026-12-29T15:00"
	values: json.Object,
}

// Puts an answer into `state`. The temperatures come every hour for the first
// day and every 3 hours after it, the rest every 3 hours.
@(private)
cwa_read :: proc(text: string, now: time.Time) -> bool {
	root, err := json.parse_string(text, .JSON, true, context.temp_allocator)
	if err != nil do return false
	o, _ := root.(json.Object)
	records, _ := o["records"].(json.Object)
	groups, _ := records["Locations"].(json.Array)

	near, week: map[string][]Series
	near.allocator, week.allocator = context.temp_allocator, context.temp_allocator
	for g in groups {
		group, _ := g.(json.Object)
		towns, _ := group["Location"].(json.Array)
		if len(towns) == 0 do continue
		town, _ := towns[0].(json.Object)
		found := make(map[string][]Series, context.temp_allocator)
		elements, _ := town["WeatherElement"].(json.Array)
		for e in elements {
			element, _ := e.(json.Object)
			found[str(element["ElementName"])] = series(element["Time"])
		}
		if len(found["最高溫度"]) > 0 do week = found
		else if len(found["溫度"]) > 0 do near = found
	}
	if len(near) == 0 || len(week) == 0 do return false

	hour := taiwan_hour(now)
	value :: proc(list: []Series, at, field: string) -> (f32, bool) {
		if len(list) == 0 do return 0, false
		best := list[0]
		for s in list do if s.at <= at do best = s
		return number(best.values[field])
	}
	or_zero :: proc(v: f32, ok: bool) -> f32 {return v if ok else 0}
	rain :: proc(list: []Series, at: string) -> f32 {
		out: f32 = -1
		for s in list do if s.at <= at do out = chance(s.values["ProbabilityOfPrecipitation"])
		return out
	}
	degrees :: proc(c: f32) -> f32 {return c * 9 / 5 + 32 if svc.unit == .Fahrenheit else c}

	temp, temp_ok := value(near["溫度"], hour, "Temperature")
	if !temp_ok do return false
	feels, feels_ok := value(near["體感溫度"], hour, "ApparentTemperature")
	wind := or_zero(value(near["風速"], hour, "WindSpeed")) // m/s
	switch svc.wind {
	case .Kmh: wind *= 3.6
	case .Mph: wind *= 2.23694
	case .Ms:
	}
	direction := ""
	for s in near["風向"] do if s.at <= hour || direction == "" do direction = str(s.values["WindDirection"])
	h := atoi2(hour[11:13])
	state.current = {
		temp       = degrees(temp),
		feels_like = degrees(feels if feels_ok else temp),
		humidity   = or_zero(value(near["相對濕度"], hour, "RelativeHumidity")),
		wind       = wind,
		wind_dir   = wind_degrees(direction),
		code       = wmo_code(int(or_zero(value(near["天氣現象"], hour, "WeatherCode")))),
		is_day     = h >= 6 && h < 18,
	}

	for x in state.hourly do delete(x.at)
	clear(&state.hourly)
	for i in 0 ..< 24 {
		at := taiwan_hour(time.time_add(now, time.Duration(i) * time.Hour))
		append(&state.hourly, Hour{
			at   = strings.clone(at),
			temp = degrees(or_zero(value(near["溫度"], at, "Temperature"))),
			code = wmo_code(int(or_zero(value(near["天氣現象"], at, "WeatherCode")))),
			rain = rain(near["3小時降雨機率"], at),
		})
	}

	// half days, 6 to 18 and 18 to 6; a night belongs to the day it starts on
	for d in state.daily do delete(d.date)
	clear(&state.daily)
	daytime := false // of the last day: its weather is from the daytime
	add :: proc(at: string) -> ^Day {
		if n := len(state.daily); n > 0 && state.daily[n - 1].date == at[:10] do return &state.daily[n - 1]
		append(&state.daily, Day{date = strings.clone(at[:10]), code = -1, t_min = max(f32), t_max = min(f32), rain = -1})
		return &state.daily[len(state.daily) - 1]
	}
	for s in week["最高溫度"] {
		if s.at[:10] < hour[:10] do continue
		if len(state.daily) == 7 && state.daily[6].date != s.at[:10] do break
		d := add(s.at)
		if d.code == -1 do daytime = false
		if t, ok := number(s.values["MaxTemperature"]); ok do d.t_max = max(d.t_max, degrees(t))
		if t, ok := value(week["最低溫度"], s.at, "MinTemperature"); ok do d.t_min = min(d.t_min, degrees(t))
		d.rain = max(d.rain, rain(week["12小時降雨機率"], s.at)) // known for 3 days
		day := s.at[11:13] >= "06" && s.at[11:13] < "18"
		if d.code == -1 || (day && !daytime) {
			d.code = wmo_code(int(or_zero(value(week["天氣現象"], s.at, "WeatherCode"))))
			daytime = day
		}
	}
	return true
}

// An element's times and values, in order; without the ones we can't read.
@(private)
series :: proc(v: json.Value) -> []Series {
	list, _ := v.(json.Array)
	out := make([dynamic]Series, context.temp_allocator)
	for x in list {
		o, _ := x.(json.Object)
		at := str(o["DataTime"])
		if at == "" do at = str(o["StartTime"])
		values, ok := o["ElementValue"].(json.Object)
		if a, is_list := o["ElementValue"].(json.Array); is_list && len(a) > 0 do values, ok = a[0].(json.Object)
		if ok && len(at) >= 16 do append(&out, Series{at[:16], values})
	}
	return out[:]
}

// Numbers come as text, a few as ">= 11"; "-" is none.
@(private)
number :: proc(v: json.Value) -> (f32, bool) {
	s, is_text := v.(json.String)
	if !is_text do return f32(num(v)), v != nil
	n, ok := strconv.parse_f64(strings.trim_left(s, "<>= "))
	return f32(n), ok && n > -90 // -99 is none, too
}

@(private)
atoi2 :: proc(s: string) -> int {return int(s[0] - '0') * 10 + int(s[1] - '0')}

// The hour there, whatever the computer's time zone: "2026-12-29T15:00".
@(private)
taiwan_hour :: proc(t: time.Time) -> string {
	local := time.time_add(t, 8 * time.Hour)
	y, m, d := time.date(local)
	h, _, _ := time.clock(local)
	return fmt.tprintf("%04d-%02d-%02dT%02d:00", y, int(m), d, h)
}

// "東北風", "偏南風" -> where it comes from, in degrees
@(private)
wind_degrees :: proc(s: string) -> f32 {
	n, e := strings.contains(s, "北"), strings.contains(s, "東")
	so, w := strings.contains(s, "南"), strings.contains(s, "西")
	switch {
	case n && e:  return 45
	case so && e: return 135
	case so && w: return 225
	case n && w:  return 315
	case e:       return 90
	case so:      return 180
	case w:       return 270
	}
	return 0
}

// CWA's weather code (預報產品天氣描述代碼表) -> the WMO code that describe() knows
@(private)
wmo_code :: proc(cwa: int) -> int {
	switch cwa {
	case 1:                       return 0  // clear
	case 2:                       return 1
	case 3, 4:                    return 2
	case 5, 6, 7:                 return 3  // overcast
	case 8 ..= 10, 19, 20, 29, 30: return 80 // occasional or local showers
	case 11 ..= 14, 31, 32, 38, 39: return 63 // rain, also with fog
	case 15 ..= 18, 21, 22, 33 ..= 36, 41: return 95 // thunderstorms
	case 24 ..= 28:               return 45 // fog
	case 23, 37:                  return 85 // rain or snow
	case 42:                      return 73 // snow
	}
	return -1
}
