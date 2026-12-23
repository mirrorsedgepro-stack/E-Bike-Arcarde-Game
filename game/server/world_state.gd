class_name WorldState
extends RefCounted
## Server-owned shared world state: time of day and weather / road wetness.
## Clients receive it in WELCOME and in MSG_WORLD_STATE (on change and every
## `resync_s`), then advance time_of_day locally with `day_rate`.

enum Weather { CLEAR, OVERCAST, LIGHT_RAIN, HEAVY_RAIN, FOG }

var time_of_day := 12.0 * 3600.0   ## seconds since midnight, 0..86400
var day_rate := 24.0               ## game seconds per real second (24 = a day per hour)
var weather := Weather.CLEAR
var rain := 0.0                    ## 0..1 current intensity
var wetness := 0.0                 ## 0..1 road wetness (lags rain; VfxDirector.rain / wet surfaces)
var wet_rate := 1.0 / 120.0        ## per second at full rain
var dry_rate := 1.0 / 600.0
var resync_s := 30.0
var dirty := true                  ## needs a MSG_WORLD_STATE broadcast
var _since_sync := 0.0


func tick(dt: float) -> void:
	time_of_day = fposmod(time_of_day + day_rate * dt, 86400.0)
	var target_rain := 0.0
	match weather:
		Weather.LIGHT_RAIN: target_rain = 0.4
		Weather.HEAVY_RAIN: target_rain = 1.0
	rain = move_toward(rain, target_rain, dt * 0.1)
	if rain > 0.05:
		wetness = minf(1.0, wetness + rain * wet_rate * dt)
	else:
		wetness = maxf(0.0, wetness - dry_rate * dt)
	_since_sync += dt
	if _since_sync >= resync_s:
		dirty = true


func set_weather(w: int) -> void:
	w = clampi(w, 0, Weather.size() - 1)
	if w != weather:
		weather = w as Weather
		dirty = true


func set_time_of_day(seconds: float) -> void:
	time_of_day = fposmod(seconds, 86400.0)
	dirty = true


func mark_sent() -> void:
	dirty = false
	_since_sync = 0.0


func to_dict() -> Dictionary:
	return {"time_of_day": time_of_day, "day_rate": day_rate, "weather": int(weather),
		"rain": rain, "wetness": wetness}


func from_dict(d: Dictionary) -> void:
	time_of_day = clampf(float(d.get("time_of_day", time_of_day)), 0.0, 86400.0)
	day_rate = clampf(float(d.get("day_rate", day_rate)), 0.0, 3600.0)
	weather = clampi(int(d.get("weather", weather)), 0, Weather.size() - 1) as Weather
	rain = clampf(float(d.get("rain", rain)), 0.0, 1.0)
	wetness = clampf(float(d.get("wetness", wetness)), 0.0, 1.0)


static func weather_name(w: int) -> String:
	return ["clear", "overcast", "light rain", "heavy rain", "fog"][clampi(w, 0, 4)]


## "14:05" style clock text.
static func clock_text(seconds: float) -> String:
	var m := int(seconds / 60.0) % 1440
	return "%02d:%02d" % [int(m / 60.0), m % 60]
