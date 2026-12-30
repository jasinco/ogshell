package weather

// odin test shell/weather
//
// The answer below is made up after CWA's documentation of F-D0047 (2024-12-10).

import "core:encoding/json"
import "core:testing"
import "core:time"

@(test)
places :: proc(t: ^testing.T) {
	county, town, id, ok := cwa_place("台北市 信義區")
	testing.expect(t, ok)
	testing.expect_value(t, county, "臺北市")
	testing.expect_value(t, town, "信義區")
	testing.expect_value(t, id, 61)
	_, town, id, ok = cwa_place("臺東縣臺東市")
	testing.expect(t, ok && town == "臺東市" && id == 37)
	for s in ([]string{"", "臺北市", "信義區", "Taipei", "臺北市信義", "臺北市區", "臺北市\"區x"}) {
		_, _, _, ok = cwa_place(s)
		testing.expect(t, !ok, s)
	}
}

ANSWER :: `{"success":"true","records":{"Locations":[
{"LocationsName":"臺北市","Location":[{"LocationName":"信義區","WeatherElement":[
 {"ElementName":"溫度","Time":[
  {"DataTime":"2026-12-29T22:00:00+08:00","ElementValue":[{"Temperature":"17"}]},
  {"DataTime":"2026-12-29T23:00:00+08:00","ElementValue":[{"Temperature":"16"}]},
  {"DataTime":"2026-12-30T00:00:00+08:00","ElementValue":[{"Temperature":"15"}]},
  {"DataTime":"2026-12-30T03:00:00+08:00","ElementValue":[{"Temperature":"14"}]}]},
 {"ElementName":"體感溫度","Time":[{"DataTime":"2026-12-29T23:00:00+08:00","ElementValue":[{"ApparentTemperature":"13"}]}]},
 {"ElementName":"相對濕度","Time":[{"DataTime":"2026-12-29T23:00:00+08:00","ElementValue":[{"RelativeHumidity":"88"}]}]},
 {"ElementName":"風速","Time":[{"DataTime":"2026-12-29T21:00:00+08:00","ElementValue":[{"WindSpeed":">= 5","BeaufortScale":"3"}]}]},
 {"ElementName":"3小時降雨機率","Time":[
  {"StartTime":"2026-12-29T21:00:00+08:00","EndTime":"2026-12-30T00:00:00+08:00","ElementValue":[{"ProbabilityOfPrecipitation":"70"}]},
  {"StartTime":"2026-12-30T00:00:00+08:00","EndTime":"2026-12-30T03:00:00+08:00","ElementValue":[{"ProbabilityOfPrecipitation":"0"}]},
  {"StartTime":"2026-12-30T03:00:00+08:00","EndTime":"2026-12-30T06:00:00+08:00","ElementValue":[{"ProbabilityOfPrecipitation":"-"}]}]},
 {"ElementName":"風向","Time":[{"DataTime":"2026-12-29T21:00:00+08:00","ElementValue":[{"WindDirection":"東北風"}]}]},
 {"ElementName":"天氣現象","Time":[
  {"StartTime":"2026-12-29T21:00:00+08:00","EndTime":"2026-12-30T00:00:00+08:00","ElementValue":[{"Weather":"短暫雨","WeatherCode":"08"}]},
  {"StartTime":"2026-12-30T00:00:00+08:00","EndTime":"2026-12-30T03:00:00+08:00","ElementValue":[{"Weather":"陰天","WeatherCode":"07"}]}]}
]}]},
{"LocationsName":"臺北市","Location":[{"LocationName":"信義區","WeatherElement":[
 {"ElementName":"最高溫度","Time":[
  {"StartTime":"2026-12-29T18:00:00+08:00","EndTime":"2026-12-30T06:00:00+08:00","ElementValue":[{"MaxTemperature":"18"}]},
  {"StartTime":"2026-12-30T06:00:00+08:00","EndTime":"2026-12-30T18:00:00+08:00","ElementValue":[{"MaxTemperature":"21"}]},
  {"StartTime":"2026-12-30T18:00:00+08:00","EndTime":"2026-12-31T06:00:00+08:00","ElementValue":[{"MaxTemperature":"19"}]}]},
 {"ElementName":"12小時降雨機率","Time":[
  {"StartTime":"2026-12-29T18:00:00+08:00","EndTime":"2026-12-30T06:00:00+08:00","ElementValue":[{"ProbabilityOfPrecipitation":"60"}]},
  {"StartTime":"2026-12-30T06:00:00+08:00","EndTime":"2026-12-30T18:00:00+08:00","ElementValue":[{"ProbabilityOfPrecipitation":"20"}]},
  {"StartTime":"2026-12-30T18:00:00+08:00","EndTime":"2026-12-31T06:00:00+08:00","ElementValue":[{"ProbabilityOfPrecipitation":"-"}]}]},
 {"ElementName":"最低溫度","Time":[
  {"StartTime":"2026-12-29T18:00:00+08:00","EndTime":"2026-12-30T06:00:00+08:00","ElementValue":[{"MinTemperature":"14"}]},
  {"StartTime":"2026-12-30T06:00:00+08:00","EndTime":"2026-12-30T18:00:00+08:00","ElementValue":[{"MinTemperature":"15"}]},
  {"StartTime":"2026-12-30T18:00:00+08:00","EndTime":"2026-12-31T06:00:00+08:00","ElementValue":[{"MinTemperature":"12"}]}]},
 {"ElementName":"天氣現象","Time":[
  {"StartTime":"2026-12-29T18:00:00+08:00","EndTime":"2026-12-30T06:00:00+08:00","ElementValue":[{"WeatherCode":"08"}]},
  {"StartTime":"2026-12-30T06:00:00+08:00","EndTime":"2026-12-30T18:00:00+08:00","ElementValue":[{"WeatherCode":"01"}]},
  {"StartTime":"2026-12-30T18:00:00+08:00","EndTime":"2026-12-31T06:00:00+08:00","ElementValue":[{"WeatherCode":"15"}]}]}
]}]}]}}`

// The only test that touches `state`: tests run in parallel.
@(test)
answers :: proc(t: ^testing.T) {
	now, _ := time.components_to_time(2026, 12, 29, 15, 20, 0) // UTC; 23:20 there
	svc.wind = .Kmh
	for _ in 0 ..< 2 do testing.expect(t, cwa_read(ANSWER, now)) // twice: it replaces what was there

	c := state.current
	testing.expect_value(t, c.temp, 16)
	testing.expect_value(t, c.feels_like, 13)
	testing.expect_value(t, c.humidity, 88)
	testing.expect_value(t, c.wind, 18)
	testing.expect_value(t, c.wind_dir, 45)
	testing.expect_value(t, c.code, 80)
	testing.expect(t, !c.is_day)

	testing.expect_value(t, len(state.hourly), 24)
	testing.expect_value(t, state.hourly[0], Hour{"2026-12-29T23:00", 16, 80, 70})
	testing.expect_value(t, state.hourly[3], Hour{"2026-12-30T02:00", 15, 3, 0}) // the last one before it
	testing.expect_value(t, state.hourly[4].temp, 14)
	testing.expect_value(t, state.hourly[4].rain, -1) // not known

	testing.expect_value(t, len(state.daily), 2)
	a, b := state.daily[0], state.daily[1]
	testing.expect(t, a.date == "2026-12-29" && a.t_min == 14 && a.t_max == 18 && a.code == 80 && a.rain == 60)
	testing.expect(t, b.date == "2026-12-30" && b.t_min == 12 && b.t_max == 21 && b.code == 0 && b.rain == 20) // the day's, not the night's

	for bad in ([]string{"", "{}", "[]", `{"records":{"Locations":[]}}`, `{"records":{"Locations":[{"Location":[]}]}}`, "<html>"}) {
		testing.expect(t, !cwa_read(bad, now), bad)
	}
	testing.expect_value(t, len(state.hourly), 24) // kept

	for x in state.hourly do delete(x.at)
	for x in state.daily do delete(x.date)
	delete(state.hourly)
	delete(state.daily)
	state = {}
}

@(test)
values :: proc(t: ^testing.T) {
	for s, i in ([]string{"北風", "偏東風", "東南風", "偏南風", "西南風", "西風", "西北風"}) {
		want := [?]f32{0, 90, 135, 180, 225, 270, 315}
		testing.expect_value(t, wind_degrees(s), want[i])
	}
	testing.expect_value(t, chance(json.Float(35)), 35)
	for none in ([]json.Value{nil, json.Null{}, json.String("-"), json.String("")}) do testing.expect_value(t, chance(none), -1)
	for code in 1 ..= 42 do testing.expect(t, code == 40 || describe(wmo_code(code)) != "Unknown")
}

@(test)
automatic :: proc(t: ^testing.T) {
	Case :: struct {s: string, auto: bool, place: string, ok: bool}
	for c in ([]Case{
		{"auto", true, "", true}, {" auto  台北市信義區", true, "台北市信義區", true}, {"臺北市信義區", false, "臺北市信義區", true},
		{"auto Taipei", true, "Taipei", false}, {"automatic", false, "automatic", false}, {"", false, "", false},
	}) {
		auto, place, ok := cwa_setting(c.s)
		testing.expect(t, auto == c.auto && place == c.place && ok == c.ok, c.s)
	}

	lat, lon, country, ok := read_position(`{"ip":"192.0.2.1","country":"TW","loc":"25.0478,121.5319"}`)
	testing.expect(t, ok && lat == 25.0478 && lon == 121.5319 && country == "TW")
	for bad in ([]string{"", "[]", "{}", `{"country":"TW"}`, `{"country":"TW","loc":"x,1"}`, `{"country":"TW","loc":"25"}`, `{"country":"TW","loc":"925,1"}`, `{"loc":"25,121"}`}) {
		_, _, _, ok = read_position(bad)
		testing.expect(t, !ok, bad)
	}

	testing.expect_value(t, read_town("<townVillageItem>\n<ctyName>花蓮縣</ctyName>\n<townCode>U03</townCode><townName>玉里鎮</townName></townVillageItem>"), "花蓮縣玉里鎮")
	for bad in ([]string{"", "<error><message>查無地號</message></error>", "<ctyName>花蓮縣", "<ctyName>花蓮縣</ctyName>"}) do testing.expect_value(t, read_town(bad), "")
}
