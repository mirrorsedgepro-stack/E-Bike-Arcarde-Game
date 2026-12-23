class_name ServerConfig
extends RefCounted
## Dedicated-server configuration. Precedence (last wins):
##   defaults < server.cfg ([server] section) < environment EBIKE_<KEY> < CLI --key=value
## CLI arguments go after `--`:
##   godot --headless --path game res://server/server_main.tscn -- --port=42421 --name="Shed" --max-players=8
## Keys use dashes or underscores interchangeably. `--config=/path/server.cfg`
## (or EBIKE_CONFIG) selects the file; default is <state_dir>/server.cfg.

const DEFAULTS := {
	# network
	"port": NetProtocol.DEFAULT_PORT,
	"bind_ip": "*",                  # * = all interfaces, auto = this machine's LAN address, or one address
	"name": "E-Bike LAN Server",
	"max_players": 8,
	"lan_interface": "auto",         # auto = the interface with the default route (never docker*/br-*/veth*/tailscale*/...), or a name
	"lan_cidrs": "auto",             # auto = that interface's subnet only; any = every RFC 1918 range; or a list "192.168.4.0/22,10.1.0.0/16"
	"allow_link_local": false,       # 169.254/16, fe80::/10
	"allow_ula": false,              # fc00::/7
	"allow_cidrs": "",               # extra IPv4 CIDRs, comma separated (breaks LAN-only if public)
	"require_game_version": true,
	"hello_timeout_s": 5.0,
	# discovery
	"discovery": true,
	"discovery_port": NetProtocol.DISCOVERY_PORT,
	"discovery_interval_s": 1.5,
	"beacon_targets": "",            # comma separated broadcast addresses; empty = auto
	# simulation
	"tick_hz": 60,
	"npc_hz": 30,
	"interest_hz": 5,
	"npc_mode": "inprocess",         # inprocess | agent | off
	"npc_per_chunk": 13,
	"npc_global_cap": 240,
	"npc_far_divisor": 2,            # NPCs beyond npc_lod_near_m are sent every Nth NPC tick, beyond npc_lod_far_m every 2Nth
	"npc_lod_near_m": 150.0,         # NPCs nearer than this to the player: every NPC tick. 0 = chunk rule (own chunk full rate, neighbours 1/N)
	"npc_lod_far_m": 400.0,
	"bike_lod_near_m": 120.0,        # other players nearer than this: every tick; up to bike_lod_far_m every 2nd; beyond every 4th. 0 = always every tick
	"bike_lod_far_m": 350.0,
	"npc_linger_s": 3.0,
	"npc_hibernate_keep_s": 30.0,
	"agent_allow_lan": false,        # agent clients from non-loopback LAN addresses
	"spawn_agent": false,            # npc_mode=agent: start the agent worker process ourselves
	"map": "",                       # living world: "" = demo cars only, "grid" = procedural test city, or a map id with a sim bundle (tokyo)
	"map_select": "first_player",    # first_player = boot without a map (lobby), the first player to join chooses from the maps this server can run (`map` is the highlighted default); fixed = always run `map`
	"lobby_grace_s": 60.0,           # map_select=first_player: seconds an empty server keeps its map before it returns to the lobby
	"sim_bundle": "",                # path to <map>.simmap.json; empty = res://assets/sim/<map>.simmap.json, then user://sim/
	"rail_dir": "res://assets/map_data",   # map data directory holding chunks/rails/index.json (rail spot records; read-only, only the spot table is loaded)
	"rail_map": "",                  # rail spot table to use while NO map is loaded in fixed mode (demo population / npc_mode=off, tests); a loaded map always uses its own
	"world_seed": 20240229,
	"time_of_day": 43200.0,
	"day_rate": 24.0,
	"weather": 0,
	# sanity checks
	"max_speed": 120.0,              # m/s
	"max_accel": 400.0,              # m/s^2 between consecutive snapshots
	"teleport_slack_m": 6.0,         # metres a bike may move beyond 1.5 x what its speed allows without BF_TELEPORT (clients flag from 1 m: NetProtocol.TELEPORT_FLAG_SLACK_M)
	"teleport_burst": 3.0,           # flagged teleports a player may send in quick succession; the bucket refills at one per second
	"strike_limit": 240,             # violations per 10 s before a kick
	# stunt combos and progression (docs/NETWORK.md 12c, 12d)
	"combo_purse_cap": 5000,         # most cash one `time_trial` entry of a banked combo may add (venue purses are paid by the client)
	"progression": true,             # keep a progression ledger per player id in <state_dir>/players/
	"progression_max_players": 4096, # ledger files kept; further new player ids play unrecorded
	# Spot Builder (docs/NETWORK.md 12f)
	"spot_builder": true,            # players may place Spot Builder pieces; they are saved per map in <state_dir>/spots/
	"spot_pieces_per_player": 16,    # pieces one player (player id, and LAN address) may have on a map
	"spot_pieces_per_map": 96,       # pieces on one map; when full, the oldest piece of a player who is not connected makes room
	# housekeeping
	"state_dir": "user://server",
	"stats_interval_s": 10.0,
	"save_interval_s": 60.0,
	"debug_commands": false,         # chat commands /heat /weather /time (tests, LAN parties)
	"quit_after_s": 0.0,             # > 0: shut down after this long (tests)
	"log_level": "info",             # debug | info | warn
}

var values: Dictionary = DEFAULTS.duplicate()
var sources: Dictionary = {}       ## key -> "cfg" | "env" | "cli"
var errors: PackedStringArray = []
var config_path := ""


func get_value(key: String) -> Variant:
	return values[key]


func i(key: String) -> int:
	return values[key]


func f(key: String) -> float:
	return values[key]


func s(key: String) -> String:
	return values[key]


func b(key: String) -> bool:
	return values[key]


## Loads everything. `args` defaults to OS.get_cmdline_user_args().
func load_all(args: PackedStringArray = OS.get_cmdline_user_args(), use_env: bool = true) -> void:
	var cli := parse_args(args)
	var env_state := OS.get_environment("EBIKE_STATE_DIR") if use_env else ""
	if cli.has("state_dir"):
		values["state_dir"] = cli["state_dir"]
	elif not env_state.is_empty():
		values["state_dir"] = env_state
	config_path = str(cli.get("config", OS.get_environment("EBIKE_CONFIG") if use_env else ""))
	if config_path.is_empty():
		config_path = str(values["state_dir"]).path_join("server.cfg")
	_load_cfg(config_path)
	if use_env:
		for key: String in DEFAULTS:
			var v := OS.get_environment("EBIKE_" + key.to_upper())
			if not v.is_empty():
				_apply(key, v, "env")
	for key: String in cli:
		if key != "config":
			_apply(key, cli[key], "cli")
	_clamp()


## "--max-players=8 --discovery" -> { "max_players": "8", "discovery": "true" }
static func parse_args(args: PackedStringArray) -> Dictionary:
	var out: Dictionary = {}
	for a: String in args:
		if not a.begins_with("--"):
			continue
		var body := a.substr(2)
		var eq := body.find("=")
		var key := (body if eq < 0 else body.substr(0, eq)).replace("-", "_").to_lower()
		out[key] = "true" if eq < 0 else body.substr(eq + 1)
	return out


func _load_cfg(path: String) -> void:
	if not FileAccess.file_exists(path):
		return
	var cf := ConfigFile.new()
	if cf.load(path) != OK:
		errors.append("cannot parse %s" % path)
		return
	for key: String in cf.get_section_keys("server") if cf.has_section("server") else PackedStringArray():
		_apply(key.replace("-", "_").to_lower(), cf.get_value("server", key), "cfg")


func _apply(key: String, raw: Variant, source: String) -> void:
	if not DEFAULTS.has(key):
		errors.append("unknown option '%s' (%s)" % [key, source])
		return
	var def: Variant = DEFAULTS[key]
	var text := str(raw)
	match typeof(def):
		TYPE_BOOL:
			var t := text.to_lower()
			if t in ["true", "1", "yes", "on"]:
				values[key] = true
			elif t in ["false", "0", "no", "off"]:
				values[key] = false
			else:
				errors.append("option '%s': '%s' is not a boolean" % [key, text])
				return
		TYPE_INT:
			if not text.is_valid_int():
				errors.append("option '%s': '%s' is not an integer" % [key, text])
				return
			values[key] = text.to_int()
		TYPE_FLOAT:
			if not text.is_valid_float():
				errors.append("option '%s': '%s' is not a number" % [key, text])
				return
			values[key] = text.to_float()
		_:
			values[key] = text
	sources[key] = source


func _clamp() -> void:
	values["port"] = clampi(values["port"], 1, 65535)
	values["discovery_port"] = clampi(values["discovery_port"], 1, 65535)
	values["max_players"] = clampi(values["max_players"], 1, NetProtocol.MAX_PLAYERS_HARD)
	values["tick_hz"] = clampi(values["tick_hz"], 10, 120)
	values["npc_hz"] = clampi(values["npc_hz"], 1, values["tick_hz"])
	values["interest_hz"] = clampi(values["interest_hz"], 1, 30)
	values["npc_per_chunk"] = clampi(values["npc_per_chunk"], 0, NetProtocol.NPC_SLOTS_PER_CHUNK)
	values["npc_global_cap"] = clampi(values["npc_global_cap"], 0, 2000)
	values["npc_far_divisor"] = clampi(values["npc_far_divisor"], 1, 6)
	values["spot_pieces_per_player"] = clampi(values["spot_pieces_per_player"], 0, NetProtocol.SPOT_PIECE_HARD_PER_PLAYER)
	values["spot_pieces_per_map"] = clampi(values["spot_pieces_per_map"], 0, NetProtocol.SPOT_PIECE_HARD_PER_MAP)
	for key: String in ["npc_lod_near_m", "npc_lod_far_m", "bike_lod_near_m", "bike_lod_far_m"]:
		values[key] = clampf(values[key], 0.0, 3000.0)
	values["discovery_interval_s"] = clampf(values["discovery_interval_s"], 1.0, 2.0)
	values["name"] = NetReader.sanitize(str(values["name"]), NetProtocol.MAX_SERVER_NAME_BYTES)
	values["map"] = NetReader.sanitize(str(values["map"]).strip_edges().to_lower(), NetProtocol.MAX_MAP_ID_BYTES)
	values["rail_map"] = NetReader.sanitize(str(values["rail_map"]).strip_edges().to_lower(), NetProtocol.MAX_MAP_ID_BYTES)
	values["lobby_grace_s"] = clampf(values["lobby_grace_s"], 0.0, 86400.0)
	values["teleport_burst"] = clampf(values["teleport_burst"], 1.0, 10.0)
	values["combo_purse_cap"] = clampi(values["combo_purse_cap"], 0, 1000000)
	values["progression_max_players"] = clampi(values["progression_max_players"], 0, 100000)
	values["rail_dir"] = resolve_map_data_dir(str(values["rail_dir"]).strip_edges())
	values["map_select"] = str(values["map_select"]).strip_edges().to_lower().replace("-", "_")
	if not (values["map_select"] in ["first_player", "fixed"]):
		errors.append("map_select must be first_player or fixed")
		values["map_select"] = "first_player"
	if not (values["npc_mode"] in ["inprocess", "agent", "off"]):
		errors.append("npc_mode must be inprocess, agent or off")
		values["npc_mode"] = "inprocess"


const MAP_DATA_DEFAULT := "res://assets/map_data"
## What marks a directory as server-side map data (either is enough).
const MAP_DATA_MARKERS: PackedStringArray = ["chunks/rails/index.json", "server/heightfields/index.json"]
## How load_all() arrived at `rail_dir`: "config" (set explicitly), "project"
## (the default, data is there: a development tree), "beside_pack" (the
## default has no data, `map_data/` next to the pack has), "none".
var map_data_source := "config"


static func has_map_data(dir: String) -> bool:
	for m: String in MAP_DATA_MARKERS:
		if FileAccess.file_exists(dir.path_join(m)):
			return true
	return false


## The map data directory to use. An explicit setting is taken as it is. The
## default (`res://assets/map_data`) is right in a development tree; the
## exported server pack leaves map data out (it is large and git-ignored), so
## there the server-side subset that scripts/server-sync.sh puts NEXT TO the
## pack is used: `<working dir>/map_data`, else `<engine binary dir>/map_data`.
func resolve_map_data_dir(configured: String) -> String:
	if configured.is_empty():
		configured = MAP_DATA_DEFAULT
	if configured != MAP_DATA_DEFAULT:
		map_data_source = "config"
		return configured
	if has_map_data(configured):
		map_data_source = "project"
		return configured
	for base: String in [OS.get_environment("PWD"), ".", OS.get_executable_path().get_base_dir()]:
		if base.is_empty():
			continue
		var d := base.path_join("map_data").simplify_path()
		if has_map_data(d):
			map_data_source = "beside_pack"
			return d
	map_data_source = "none"
	return configured


## Absolute state directory (created if missing).
func state_dir_abs() -> String:
	var d := str(values["state_dir"])
	var abs_path := ProjectSettings.globalize_path(d) if d.begins_with("user://") or d.begins_with("res://") else d
	DirAccess.make_dir_recursive_absolute(abs_path)
	return abs_path


## The LAN network chosen by lan_interface ({} if none was found):
## { iface, cidr, broadcast, ... } — see LanDiscovery.lan_networks().
var lan: Dictionary = {}
var lan_cidr_list := PackedStringArray()   ## what the filter was narrowed to; empty = any RFC 1918


func resolve_lan(route_table: String = "") -> void:
	lan = LanDiscovery.pick_lan(route_table, str(values["lan_interface"]))
	if lan.is_empty() and str(values["lan_interface"]) != "auto":
		errors.append("lan_interface: no private on-link network on '%s'" % values["lan_interface"])


func make_filter() -> LanFilter:
	var f := LanFilter.new()
	lan_cidr_list = PackedStringArray()
	var lc := str(values["lan_cidrs"]).strip_edges()
	if lc == "auto":
		if lan.is_empty():
			resolve_lan()
		if not lan.is_empty():
			lan_cidr_list.append(lan.cidr)
	elif lc != "any" and not lc.is_empty():
		for c: String in lc.split(",", false):
			lan_cidr_list.append(c.strip_edges())
	for c: String in lan_cidr_list:
		if not f.add_lan_cidr(c):
			errors.append("lan_cidrs: '%s' is not an RFC 1918 IPv4 subnet (ignored)" % c)
	if values["allow_link_local"]:
		f.flags |= LanFilter.ALLOW_LINK_LOCAL
	if values["allow_ula"]:
		f.flags |= LanFilter.ALLOW_ULA
	for c: String in str(values["allow_cidrs"]).split(",", false):
		if not f.add_allowed_cidr(c.strip_edges()):
			errors.append("allow_cidrs: '%s' is not an IPv4 CIDR" % c)
	return f
