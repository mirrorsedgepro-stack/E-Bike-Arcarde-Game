class_name ExitWatchdog
extends RefCounted
## Makes sure the process ends once a quit has begun. Godot 4.8's Wayland
## driver can wait forever at shutdown for its "Wayland Events" thread (the
## thread sits in poll() while the main thread waits to join it; seen in 2 of
## 12 quits from a ride under `kwin_wayland --virtual`, see docs/SHELL.md
## "Quitting"). Everything of ours is saved before quit() is called, so a
## helper process simply kills this one if it is still there after a few
## seconds.
##
##   ExitWatchdog.arm()          # then get_tree().quit()
##
## Linux with a display only; `--no-exit-watchdog` turns it off. This script
## depends on nothing else in the project (the input autoload uses it, and
## that one is also part of the dedicated server's pack).

## Seconds the engine gets to shut down before the process is ended.
const DEFAULT_S := 4

static var armed := false


## Returns true when a watchdog was started (once per process).
static func arm(seconds: int = DEFAULT_S) -> bool:
	if armed or OS.get_name() != "Linux" or DisplayServer.get_name() == "headless" \
			or OS.get_cmdline_user_args().has("--no-exit-watchdog") or not FileAccess.file_exists("/bin/sh"):
		return false
	var pid := OS.get_process_id()
	# Only kill a process that is still this game (same start time), never a recycled pid.
	var guard := "s=$(cut -d' ' -f22 /proc/%d/stat 2>/dev/null); sleep %d; [ -n \"$s\" ] && [ \"$(cut -d' ' -f22 /proc/%d/stat 2>/dev/null)\" = \"$s\" ] && kill -9 %d" % [pid, seconds, pid, pid]
	armed = OS.create_process("/bin/sh", PackedStringArray(["-c", guard])) > 0
	return armed
