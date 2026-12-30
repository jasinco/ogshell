// weather — current conditions and forecast from Open-Meteo (no API key), or
// for Taiwan from CWA (cwa.odin), fetched with curl every 30 minutes. Off unless
// start() or start_cwa() is called; calling one again replaces what was before.
//
// Location: coordinates, a city name (Open-Meteo geocoding), or the
// current one from IP geolocation (ip-api.com). Each of these sends a
// request to that service. ip-api.com is only free over plain HTTP, so others on
// the network can see or change its answer: prefer a city or coordinates.
//
//   weather.start(weather.Location{city = "Taipei"})
//   weather.state.current.temp
package weather

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import shell ".."

Location :: struct {
	lat, lon: f64,    // used when city == "" and !current
	city:     string, // looked up with Open-Meteo geocoding
	current:  bool,   // IP geolocation
}

Unit :: enum {Celsius, Fahrenheit}
Wind_Unit :: enum {Kmh, Mph, Ms}

Hour :: struct {
	at:   string, // "2026-12-29T15:00"
	temp: f32,
	code: int,
	rain: f32, // the chance in %, -1 = not known
}

Day :: struct {
	date:          string, // "2026-12-29"
	code:          int,
	t_min, t_max:  f32,
	wind_max:      f32,
	wind_dir:      f32,
	humidity_mean: f32,
	rain:          f32, // the highest chance in %, -1 = not known
}

State :: struct {
	ok:        bool,
	city:      string,
	updated:   time.Time,
	current:   struct {
		temp, feels_like, humidity, wind, wind_dir: f32,
		code:   int,
		is_day: bool,
	},
	hourly:    [dynamic]Hour, // next 24 hours
	daily:     [dynamic]Day,  // 7 days
}

state: State

@(private) svc: struct {
	changed: proc(),
	lat, lon: f64,
	unit:    Unit,
	wind:    Wind_Unit,
	loc:     Location,
	timer:   ^shell.Timer,
	gen:     int, // answers to requests from an earlier one are dropped

	// CWA
	place, key_file: string,
	auto:            bool,   // place follows the IP address
	fallback:        string, // and this is for when it can't
}

start :: proc(loc: Location, unit := Unit.Celsius, wind := Wind_Unit.Kmh, changed: proc() = nil) {
	begin(unit, wind, changed)
	delete(svc.loc.city)
	svc.loc = loc
	svc.loc.city = strings.clone(loc.city)
	locate()
}

// No more requests, and nothing to show.
stop :: proc() {
	begin(svc.unit, svc.wind, svc.changed)
	svc.changed()
}

@(private)
begin :: proc(unit: Unit, wind: Wind_Unit, changed: proc()) {
	svc.changed = changed if changed != nil else shell.redraw_all
	svc.unit, svc.wind = unit, wind
	svc.gen += 1
	svc.auto = false
	shell.timer_stop(svc.timer)
	svc.timer = nil
	state.ok = false
}

@(private) generation :: proc() -> rawptr {return rawptr(uintptr(svc.gen))}
@(private) stale :: proc(user: rawptr) -> bool {return user != generation()}

RETRY :: 2 * time.Minute // e.g. the network isn't up yet

@(private)
locate :: proc() {
	loc := svc.loc
	switch {
	case loc.current:
		shell.run_capture({"curl", "-fsS", "--max-filesize", "1000000", "--max-time", "10", "http://ip-api.com/json/?fields=lat,lon,city"}, proc(out: string, code: int, user: rawptr) {
			if stale(user) do return
			ok := false
			defer if !ok do shell.later(RETRY, proc(user: rawptr) {if !stale(user) do locate()}, user)
			v, err := json.parse_string(out, .JSON, true, context.temp_allocator)
			if err != nil do return
			o, _ := v.(json.Object)
			if o["lat"] == nil do return
			ok = true
			set_location(num(o["lat"]), num(o["lon"]), str(o["city"]))
		}, generation())
	case loc.city != "":
		url := fmt.tprintf("https://geocoding-api.open-meteo.com/v1/search?count=1&name=%s", percent_encode(loc.city))
		shell.run_capture({"curl", "-fsS", "--max-filesize", "1000000", "--max-time", "10", url}, proc(out: string, code: int, user: rawptr) {
			if stale(user) do return
			ok := false
			defer if !ok do shell.later(RETRY, proc(user: rawptr) {if !stale(user) do locate()}, user)
			v, err := json.parse_string(out, .JSON, true, context.temp_allocator)
			if err != nil do return
			o, _ := v.(json.Object)
			res, _ := o["results"].(json.Array)
			if len(res) == 0 do return
			r, _ := res[0].(json.Object)
			ok = true
			set_location(num(r["latitude"]), num(r["longitude"]), str(r["name"]))
		}, generation())
	case:
		set_location(loc.lat, loc.lon, "")
	}
}

// WMO weather code -> short description.
describe :: proc(code: int) -> string {
	switch code {
	case 0:           return "Clear sky"
	case 1:           return "Mainly clear"
	case 2:           return "Partly cloudy"
	case 3:           return "Overcast"
	case 45, 48:      return "Fog"
	case 51, 53, 55:  return "Drizzle"
	case 56, 57:      return "Freezing drizzle"
	case 61, 63, 65:  return "Rain"
	case 66, 67:      return "Freezing rain"
	case 71, 73, 75:  return "Snow"
	case 77:          return "Snow grains"
	case 80, 81, 82:  return "Rain showers"
	case 85, 86:      return "Snow showers"
	case 95:          return "Thunderstorm"
	case 96, 99:      return "Thunderstorm, hail"
	}
	return "Unknown"
}

unit_symbol :: proc() -> string {return "°F" if svc.unit == .Fahrenheit else "°C"}
wind_symbol :: proc() -> string {
	switch svc.wind {
	case .Mph: return "mph"
	case .Ms:  return "m/s"
	case .Kmh: return "km/h"
	}
	return ""
}

// ---------------------------------------------------------------------------

@(private)
set_location :: proc(lat, lon: f64, city: string) {
	svc.lat, svc.lon = lat, lon
	delete(state.city)
	state.city = strings.clone(city)
	fetch()
	svc.timer = shell.timer_start(30 * time.Minute, proc(t: ^shell.Timer) {fetch()})
}

@(private)
fetch :: proc() {
	url := fmt.tprintf(
		"https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f&timezone=auto&forecast_days=7" +
		"&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,wind_direction_10m,is_day" +
		"&hourly=temperature_2m,weather_code,precipitation_probability" +
		"&daily=weather_code,temperature_2m_max,temperature_2m_min,wind_speed_10m_max,wind_direction_10m_dominant,relative_humidity_2m_mean,precipitation_probability_max" +
		"&temperature_unit=%s&wind_speed_unit=%s",
		svc.lat, svc.lon, "fahrenheit" if svc.unit == .Fahrenheit else "celsius",
		wind_param())
	shell.run_capture({"curl", "-fsS", "--max-filesize", "1000000", "--max-time", "15", url}, proc(out: string, code: int, user: rawptr) {
		if stale(user) do return
		if code != 0 { // keep the last good reading
			shell.later(RETRY, proc(user: rawptr) {if !stale(user) do fetch()}, user)
			return
		}
		v, err := json.parse_string(out, .JSON, true, context.temp_allocator)
		if err != nil do return
		o, _ := v.(json.Object)
		c, _ := o["current"].(json.Object)
		state.current.temp = f32(num(c["temperature_2m"]))
		state.current.feels_like = f32(num(c["apparent_temperature"]))
		state.current.humidity = f32(num(c["relative_humidity_2m"]))
		state.current.wind = f32(num(c["wind_speed_10m"]))
		state.current.wind_dir = f32(num(c["wind_direction_10m"]))
		state.current.code = int(num(c["weather_code"]))
		state.current.is_day = num(c["is_day"]) != 0

		now_hour := str(c["time"])
		for h in state.hourly do delete(h.at)
		clear(&state.hourly)
		hr, _ := o["hourly"].(json.Object)
		times, _ := hr["time"].(json.Array)
		temps, _ := hr["temperature_2m"].(json.Array)
		codes, _ := hr["weather_code"].(json.Array)
		rains, _ := hr["precipitation_probability"].(json.Array)
		for t, i in times {
			ts := str(t)
			if len(now_hour) >= 13 && ts < now_hour[:13] do continue
			if len(state.hourly) == 24 || i >= len(temps) || i >= len(codes) do break
			append(&state.hourly, Hour{at = strings.clone(ts), temp = f32(num(temps[i])), code = int(num(codes[i])), rain = chance(rains[i] if i < len(rains) else nil)})
		}

		for d in state.daily do delete(d.date)
		clear(&state.daily)
		dl, _ := o["daily"].(json.Object)
		days, _ := dl["time"].(json.Array)
		day_rains, _ := dl["precipitation_probability_max"].(json.Array)
		for t, i in days {
			at :: proc(o: json.Object, k: string, i: int) -> f64 {
				a, _ := o[k].(json.Array)
				return num(a[i]) if i < len(a) else 0
			}
			append(&state.daily, Day{
				date = strings.clone(str(t)), code = int(at(dl, "weather_code", i)),
				t_min = f32(at(dl, "temperature_2m_min", i)), t_max = f32(at(dl, "temperature_2m_max", i)),
				wind_max = f32(at(dl, "wind_speed_10m_max", i)), wind_dir = f32(at(dl, "wind_direction_10m_dominant", i)),
				humidity_mean = f32(at(dl, "relative_humidity_2m_mean", i)),
				rain = chance(day_rains[i] if i < len(day_rains) else nil),
			})
		}
		state.ok = true
		state.updated = time.now()
		svc.changed()
	}, generation())
}

@(private) str :: proc(v: json.Value) -> string {s, _ := v.(json.String); return s}
@(private)
num :: proc(v: json.Value) -> f64 {
	#partial switch x in v {
	case json.Float:   return x
	case json.Integer: return f64(x)
	}
	return 0
}

@(private)
percent_encode :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)s {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '_', '.', '~':
			strings.write_byte(&b, c)
		case:
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}


@(private)
wind_param :: proc() -> string {
	switch svc.wind {
	case .Mph: return "mph"
	case .Ms:  return "ms"
	case .Kmh: return "kmh"
	}
	return "kmh"
}

// A percentage; -1 if there is none, which is null, "-" or nothing at all.
@(private)
chance :: proc(v: json.Value) -> f32 {
	if _, null := v.(json.Null); null do return -1
	n, ok := number(v)
	return clamp(n, 0, 100) if ok else -1
}
