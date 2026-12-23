class_name ServerLog
extends RefCounted
## Structured log lines on stdout (journald picks them up), logfmt style:
##   t=12.345 lvl=info evt=peer_connected peer=123 addr=192.168.1.20
## One event per line; values with spaces are quoted. Tests grep these.

enum { DEBUG, INFO, WARN }

static var level := INFO
static var quiet := false          ## tests: suppress everything
## Tests: `func(lvl: String, evt: String, fields: Dictionary)` that sees every
## warn / info / debug event, also while `quiet`.
static var tap := Callable()
static var _t0 := Time.get_ticks_msec()


static func set_level(name: String) -> void:
	match name.to_lower():
		"debug": level = DEBUG
		"warn": level = WARN
		_: level = INFO


static func debug(evt: String, fields: Dictionary = {}) -> void:
	if tap.is_valid():
		tap.call("debug", evt, fields)
	if level <= DEBUG and not quiet:
		_emit("debug", evt, fields)


static func info(evt: String, fields: Dictionary = {}) -> void:
	if tap.is_valid():
		tap.call("info", evt, fields)
	if level <= INFO and not quiet:
		_emit("info", evt, fields)


static func warn(evt: String, fields: Dictionary = {}) -> void:
	if tap.is_valid():
		tap.call("warn", evt, fields)
	if quiet:
		return
	_emit("warn", evt, fields)


static func _emit(lvl: String, evt: String, fields: Dictionary) -> void:
	var line := "t=%.3f lvl=%s evt=%s" % [(Time.get_ticks_msec() - _t0) * 0.001, lvl, evt]
	for k: Variant in fields:
		var v: Variant = fields[k]
		var s := ("%.3f" % v) if typeof(v) == TYPE_FLOAT else str(v)
		if s.contains(" ") or s.contains("=") or s.contains("\"") or s.is_empty():
			s = "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", " ") + "\""
		line += " %s=%s" % [k, s]
	print(line)
