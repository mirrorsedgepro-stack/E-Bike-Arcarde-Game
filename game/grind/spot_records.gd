class_name SpotRecords
extends Node
## "King of the rail": records of the named rail spots, for the local player.
##
## Listens to the bike's GrindController (group "grind_controller"; re-bound
## when the bike is replaced), turns every finished grind on a NAMED spot into
## a candidate result tagged with the handling mode it was ridden in, and
##   online   sends it (NetClient.send_spot_result) and mirrors the server's
##            record table (MSG_SPOT_RECORDS): who holds what;
##   offline  keeps personal records per map / spot / mode in the SaveGame
##            section "spot_records" (user://save.json), holder "YOU".
## Two boards per spot and mode: BOARD_DISTANCE (longest grind, metres) and
## BOARD_XP (highest XP of a combo that contained a grind on the spot).
##
##   var records := SpotRecords.create("oran_park")
##   add_child(records)                       # finds everything else itself
##   layer.add_child(RailKingBanner.create(records))
##
## On entering the tree it looks up, by group and at 1 Hz until found: the
## grind controller, the stunt scorer ("stunt_scorer", optional: its
## grind_scored signal delivers the combo XP after the combo banks), the
## HandlingControl ("handling_control"; Realistic without one) and the
## LivingWorld's NetClient ("living_world".client). bind_net() / unbind_net()
## wire the client explicitly instead.
##
## Personal bests are tracked online too, but record_taken then only reports
## records confirmed by the server.

## You took a record: online the server's (confirmed), offline a personal best.
## `value`: metres for BOARD_DISTANCE, XP for BOARD_XP.
signal record_taken(spot_id: StringName, board: StringName, value: float, mode: int)
## Anything get_record() returns may have changed (also: went online / offline).
signal records_changed

const GROUP := &"spot_records"
const BOARD_DISTANCE := &"distance"
const BOARD_XP := &"xp"
const SAVE_SECTION := "spot_records"
const LOCAL_HOLDER := "YOU"
## A shorter slide is not a record attempt (the server's minimum too).
const MIN_DISTANCE_M := 1.0
## The banner's range: this far from the rail (its mid + half its length).
const NEAR_RANGE_M := 45.0
## Results go out at most this often (the server allows 1 per 0.5 s, burst 4).
const SEND_INTERVAL_S := 0.6
const RECENT_KEEP_MS := 180_000
const RECENT_PER_SPOT := 4
const FALLBACK_TAGS: PackedStringArray = ["[SIM]", "[ARCADE]"]

var map_id := ""
var catalog: RailCatalog
## Offline floating origin: global = scene + origin (online NetClient.origin is used).
var world_origin := Vector3.ZERO
## False: personal records stay in memory (tests).
var use_save := true
## Bumped whenever a record, the mode source or the connection changes.
var revision := 0

var _controller: Node
var _scorer: Node
var _handling: Node
var _client: NetClient
var _auto_net := true
var _rebind_t := 0.0
var _grinding := false
var _grind_mode := 0
var _peak := 0.0
var _personal: Dictionary = {}         ## spot id (String) -> { "realistic": { distance_m, xp }, "arcade": {...} }
var _recent: Dictionary = {}           ## spot id (String) -> the last few grinds there, newest last: [{ distance_m, duration_s, entry, peak, mode, at }]
var _queue: Array[Dictionary] = []     ## results waiting for the send interval
var _send_t := 0.0
var _seen: Dictionary = {}             ## "spot|mode|board" -> value last received from the server
var _pending: Dictionary = {}          ## "spot|mode|board" -> value we sent and expect to come back as ours
var _server_name := ""                 ## our name as the server files it (it may have made it unique)
var _spot_ids: Array[StringName] = []
var _spot_mid := PackedVector3Array()
var _spot_half := PackedFloat32Array()


static func create(p_map_id: String) -> SpotRecords:
	var n := SpotRecords.new()
	n.name = "SpotRecords"
	n.map_id = p_map_id
	return n


func _init() -> void:
	add_to_group(GROUP)
	process_mode = Node.PROCESS_MODE_ALWAYS


func _ready() -> void:
	if catalog == null:
		set_catalog(RailCatalog.for_map(map_id))
	_load_personal()
	set_physics_process(false)
	_rebind()


func _exit_tree() -> void:
	_set_controller(null)
	_disconnect_net()


## Replaces the rail catalog (the spot positions the banner uses).
func set_catalog(c: RailCatalog) -> void:
	catalog = c
	_spot_ids.clear()
	_spot_mid.clear()
	_spot_half.clear()
	if c == null:
		return
	for id: StringName in c.spots:
		var info: Dictionary = c.spots[id]
		_spot_ids.append(id)
		_spot_mid.append(info.get("mid", Vector3.ZERO))
		_spot_half.append(float(info.get("length_m", 0.0)) * 0.5)
	revision += 1


# ================================================================== queries ==

func is_online() -> bool:
	return _client != null and is_instance_valid(_client) and _client.is_online()


## The player's handling mode right now (HandlingMode.REALISTIC without a source).
func current_mode() -> int:
	if _handling != null and is_instance_valid(_handling):
		return clampi(int(_handling.get(&"mode")), 0, HandlingMode.COUNT - 1)
	if _client != null and is_instance_valid(_client):
		return clampi(_client.handling_mode, 0, HandlingMode.COUNT - 1)
	return HandlingMode.REALISTIC


## { distance_m, distance_holder, xp, xp_holder } of a spot in one handling
## mode: the server's record online, the personal best (holder "YOU") offline.
## Zero / "" where there is no record. A fresh Dictionary: keep or change it freely.
func get_record(spot_id: StringName, mode: int) -> Dictionary:
	if is_online():
		var r := _client.spot_record(String(spot_id), mode)
		if r.is_empty():
			return {"distance_m": 0.0, "distance_holder": "", "xp": 0, "xp_holder": ""}
		return r.duplicate()
	var p := get_personal(spot_id, mode)
	return {"distance_m": p.distance_m, "distance_holder": LOCAL_HOLDER if float(p.distance_m) > 0.0 else "",
		"xp": p.xp, "xp_holder": LOCAL_HOLDER if int(p.xp) > 0 else ""}


## { distance_m, xp }: this player's own best on the spot, online or not.
func get_personal(spot_id: StringName, mode: int) -> Dictionary:
	var modes: Dictionary = _personal.get(String(spot_id), {})
	var p: Dictionary = modes.get(HandlingMode.IDS[clampi(mode, 0, HandlingMode.COUNT - 1)], {})
	return {"distance_m": float(p.get("distance_m", 0.0)), "xp": int(p.get("xp", 0))}


## True when the record on that board is the local player's (offline: any).
func is_mine(spot_id: StringName, mode: int, board: StringName) -> bool:
	var rec := get_record(spot_id, mode)
	var holder: String = rec.distance_holder if board == BOARD_DISTANCE else rec.xp_holder
	if holder.is_empty():
		return false
	if not is_online():
		return true
	return holder == _server_name or (_server_name.is_empty() and holder == _client.player_name)


## The player's bike position in global (map) coordinates. `has_player()` first.
func player_position() -> Vector3:
	var bike := _bike()
	if bike == null:
		return Vector3.ZERO
	return bike.global_position + (_client.origin if is_online() else world_origin)


func has_player() -> bool:
	return _bike() != null


## The named spot whose rail is nearest to `pos` (global) and within
## NEAR_RANGE_M of it, &"" when there is none. No allocations.
func nearest_spot(pos: Vector3) -> StringName:
	var best := &""
	var best_d := NEAR_RANGE_M
	for i: int in _spot_ids.size():
		var m := _spot_mid[i]
		var dx := pos.x - m.x
		var dz := pos.z - m.z
		var reach := best_d + _spot_half[i]
		var d2 := dx * dx + dz * dz
		if d2 <= reach * reach and absf(pos.y - m.y) < 40.0:
			var d := sqrt(d2) - _spot_half[i]
			if d <= best_d:
				best_d = d
				best = _spot_ids[i]
	return best


## "oran_podium_kink_01" -> "Oran Podium Kink 01"
static func spot_title(spot_id: StringName) -> String:
	return String(spot_id).capitalize()


## "[SIM]" / "[ARCADE]": the stunt system's own tag (StuntTuning.mode_tag via
## the scorer's catalog) so the HUDs agree; the same text without a scorer.
func mode_tag(mode: int) -> String:
	mode = clampi(mode, 0, HandlingMode.COUNT - 1)
	if _scorer != null and is_instance_valid(_scorer):
		var cat: Variant = _scorer.get(&"catalog")
		if cat is Object and is_instance_valid(cat):
			var tuning: Variant = (cat as Object).get(&"tuning")
			if tuning is Object and (tuning as Object).has_method(&"mode_tag"):
				return str((tuning as Object).call(&"mode_tag", StringName(HandlingMode.IDS[mode])))
	return FALLBACK_TAGS[mode]


## What RailKingBanner shows for a spot in one mode:
##   { show, kind (&"king" | &"best"), spot_id, title, heading, holder,
##     distance_m, xp, xp_holder, tag, mode }
## Online: show = somebody ELSE holds the distance or the XP record ("KING OF
## THE RAIL"; a record of yours reads "YOU"). Offline: show = you have a
## personal best there ("YOUR BEST").
func banner_state(spot_id: StringName, mode: int) -> Dictionary:
	var rec := get_record(spot_id, mode)
	var dist := float(rec.distance_m)
	var xp := int(rec.xp)
	var out := {"show": false, "kind": &"best", "spot_id": spot_id, "title": spot_title(spot_id),
		"heading": "YOUR BEST", "holder": LOCAL_HOLDER, "distance_m": dist, "xp": xp, "xp_holder": "",
		"tag": mode_tag(mode), "mode": mode}
	if spot_id == &"":
		return out
	if not is_online():
		out.show = dist > 0.0 or xp > 0
		return out
	var d_mine := is_mine(spot_id, mode, BOARD_DISTANCE)
	var x_mine := is_mine(spot_id, mode, BOARD_XP)
	out.kind = &"king"
	out.heading = "KING OF THE RAIL"
	out.show = (dist > 0.0 and not d_mine) or (xp > 0 and not x_mine)
	var d_holder: String = LOCAL_HOLDER if d_mine else rec.distance_holder
	var x_holder: String = LOCAL_HOLDER if x_mine else rec.xp_holder
	out.holder = d_holder if dist > 0.0 else x_holder
	# The XP holder is only named when it is somebody other than the king.
	out.xp_holder = x_holder if xp > 0 and dist > 0.0 and x_holder != d_holder else ""
	return out


# ================================================================== results ==

## A finished grind on a named spot (what grind_ended reports). Public so
## other sources and tests can feed it.
func submit_grind(spot_id: StringName, distance_m: float, duration_s: float, entry_speed: float,
		peak_speed: float, mode: int) -> void:
	var spot := String(spot_id)
	if not NetMessages.spot_id_ok(spot) or distance_m < MIN_DISTANCE_M or not is_finite(distance_m):
		return
	mode = clampi(mode, 0, HandlingMode.COUNT - 1)
	var now := Time.get_ticks_msec()
	var list: Array = _recent.get(spot, [])
	list.append({"distance_m": distance_m, "duration_s": duration_s, "entry": entry_speed,
		"peak": peak_speed, "mode": mode, "at": now})
	if list.size() > RECENT_PER_SPOT:
		list.pop_front()
	_recent[spot] = list
	if _recent.size() > 32:
		_prune_recent(now)
	var online := is_online()
	if _improve_personal(spot, mode, "distance_m", distance_m) and not online:
		record_taken.emit(spot_id, BOARD_DISTANCE, distance_m, mode)
	if online and distance_m > float(_client.spot_record(spot, mode).get("distance_m", 0.0)) + 0.004:
		_pending[_key(spot, mode, BOARD_DISTANCE)] = roundi(distance_m * 100.0)
		_enqueue(spot, mode, distance_m, duration_s, entry_speed, peak_speed, 0)


## The XP of the combo that contained a grind on `spot_id` (StuntScorer.grind_scored,
## emitted when the combo banks - possibly long after the grind ended).
func submit_xp(spot_id: StringName, distance_m: float, combo_xp: int) -> void:
	var spot := String(spot_id)
	if not NetMessages.spot_id_ok(spot) or combo_xp <= 0:
		return
	# The grind this XP belongs to: the recent one on that spot whose length
	# matches what the scorer reports (the newest when none does).
	var now := Time.get_ticks_msec()
	var g: Dictionary = {}
	var best_err := INF
	for c: Dictionary in _recent.get(spot, []):
		if now - int(c.at) > RECENT_KEEP_MS:
			continue
		var err := absf(float(c.distance_m) - distance_m)
		if err <= best_err + 0.05:
			best_err = minf(err, best_err)
			g = c
	var mode: int = int(g.mode) if not g.is_empty() else current_mode()
	var online := is_online()
	if _improve_personal(spot, mode, "xp", combo_xp) and not online:
		record_taken.emit(spot_id, BOARD_XP, float(combo_xp), mode)
	# Online the XP travels with the numbers of the grind it belongs to (the
	# server caps XP by distance); without them there is nothing to send.
	if online and not g.is_empty() and combo_xp > int(_client.spot_record(spot, mode).get("xp", 0)):
		_pending[_key(spot, mode, BOARD_XP)] = combo_xp
		_enqueue(spot, mode, float(g.distance_m), float(g.duration_s), float(g.entry), float(g.peak), combo_xp)


func _enqueue(spot: String, mode: int, distance_m: float, duration_s: float, entry: float, peak: float, xp: int) -> void:
	for q: Dictionary in _queue:
		if q.spot == spot and int(q.mode) == mode:
			if distance_m > float(q.distance_m):
				q.distance_m = distance_m
				q.duration_s = duration_s
				q.entry = entry
				q.peak = peak
			q.xp = maxi(int(q.xp), xp)
			return
	if _queue.size() >= 16:
		_queue.pop_front()
	_queue.append({"spot": spot, "mode": mode, "distance_m": distance_m, "duration_s": duration_s,
		"entry": entry, "peak": peak, "xp": xp})
	if _send_t <= 0.0:
		_flush_one()


func _flush_one() -> void:
	if _queue.is_empty():
		return
	if not is_online():
		_queue.clear()
		return
	var q: Dictionary = _queue.pop_front()
	_client.send_spot_result(q.spot, q.distance_m, q.xp, q.duration_s, q.entry, q.peak, q.mode)
	_send_t = SEND_INTERVAL_S


func _prune_recent(now: int) -> void:
	for spot: String in _recent.keys():
		var list: Array = _recent[spot]
		if list.is_empty() or now - int(list[list.size() - 1].at) > RECENT_KEEP_MS:
			_recent.erase(spot)


static func _key(spot: String, mode: int, board: StringName) -> String:
	return "%s|%d|%s" % [spot, mode, board]


# ============================================================ grind sources ==

func _process(delta: float) -> void:
	if _send_t > 0.0:
		_send_t -= delta
		if _send_t <= 0.0:
			_flush_one()
	_rebind_t -= delta
	if _rebind_t <= 0.0:
		_rebind_t = 1.0
		_rebind()


# Peak speed of the running grind (only ticks while one is running).
func _physics_process(_delta: float) -> void:
	if not _grinding or _controller == null or not is_instance_valid(_controller):
		_grinding = false
		set_physics_process(false)
		return
	var st: Variant = _controller.call(&"get_grind_state")
	if st is Dictionary:
		_peak = maxf(_peak, absf(float((st as Dictionary).get("speed", 0.0))))


func _rebind() -> void:
	var tree := get_tree()
	if tree == null:
		return
	if _controller == null or not is_instance_valid(_controller) or not _controller.is_inside_tree():
		_set_controller(tree.get_first_node_in_group(&"grind_controller"))
	if _scorer == null or not is_instance_valid(_scorer):
		_scorer = tree.get_first_node_in_group(&"stunt_scorer")
		if _scorer != null:
			# grind_scored(spot_id, distance_m, combo_xp): absent on an older
			# scorer -> distance records only, XP stays 0.
			if _scorer.has_signal(&"grind_scored"):
				_scorer.connect(&"grind_scored", _on_grind_scored)
			revision += 1
	if _handling == null or not is_instance_valid(_handling):
		_handling = tree.get_first_node_in_group(&"handling_control")
		if _handling != null:
			if _handling.has_signal(&"mode_changed"):
				_handling.connect(&"mode_changed", _on_mode_changed)
			revision += 1
	if _auto_net and (_client == null or not is_instance_valid(_client)):
		var living := tree.get_first_node_in_group(&"living_world")
		if living != null and living.get(&"client") is NetClient:
			_bind(living.get(&"client"))


func _set_controller(c: Node) -> void:
	if c == _controller:
		return
	if _controller != null and is_instance_valid(_controller):
		if _controller.is_connected(&"grind_started", _on_grind_started):
			_controller.disconnect(&"grind_started", _on_grind_started)
		if _controller.is_connected(&"grind_ended", _on_grind_ended):
			_controller.disconnect(&"grind_ended", _on_grind_ended)
	_controller = null
	_grinding = false
	if c == null or not c.has_signal(&"grind_started") or not c.has_signal(&"grind_ended") \
			or not c.has_method(&"get_grind_state"):
		return
	_controller = c
	c.connect(&"grind_started", _on_grind_started)
	c.connect(&"grind_ended", _on_grind_ended)


func _bike() -> Node3D:
	if _controller != null and is_instance_valid(_controller) and _controller.is_inside_tree():
		return _controller.get_parent() as Node3D
	return null


func _on_grind_started(state: Dictionary) -> void:
	_grinding = true
	_grind_mode = current_mode()
	_peak = maxf(absf(float(state.get("entry_speed", 0.0))), absf(float(state.get("speed", 0.0))))
	set_physics_process(true)


func _on_grind_ended(state: Dictionary, reason: StringName) -> void:
	var was := _grinding
	_grinding = false
	set_physics_process(false)
	var spot: StringName = state.get("spot_id", &"")
	if spot == &"" or reason == &"reset":
		return
	# A grind counts for ONE handling mode: switching mid-rail voids it.
	var mode := current_mode()
	if was and mode != _grind_mode:
		return
	var entry := absf(float(state.get("entry_speed", 0.0)))
	var peak := maxf(maxf(_peak if was else 0.0, entry), absf(float(state.get("speed", 0.0))))
	peak = maxf(peak, absf(float(state.get("max_speed", 0.0))))    # the controller's own peak, when it reports one
	var dist := float(state.get("distance_m", 0.0))
	var dur := float(state.get("time", 0.0))
	if dur > 0.0:
		peak = maxf(peak, dist / dur)          # the average is a lower bound of the peak
	submit_grind(spot, dist, dur, entry, peak, mode)


func _on_grind_scored(spot_id: Variant = &"", distance_m: Variant = 0.0, combo_xp: Variant = 0) -> void:
	submit_xp(StringName(str(spot_id)), float(distance_m), int(combo_xp))


func _on_mode_changed(_mode: int) -> void:
	revision += 1


# ====================================================================== net ==

## Uses this client for records while it is online (and stops looking for one).
func bind_net(client: NetClient) -> void:
	_auto_net = false
	_bind(client)


## Back to personal records only; the LivingWorld's client is not picked up again.
func unbind_net() -> void:
	_auto_net = false
	_disconnect_net()
	_net_reset()


func _bind(client: NetClient) -> void:
	if client == _client:
		return
	_disconnect_net()
	_client = client
	if client != null:
		client.spot_records_updated.connect(_on_net_records)
		client.state_changed.connect(_on_net_state)
	_net_reset()


func _disconnect_net() -> void:
	if _client != null and is_instance_valid(_client):
		if _client.spot_records_updated.is_connected(_on_net_records):
			_client.spot_records_updated.disconnect(_on_net_records)
		if _client.state_changed.is_connected(_on_net_state):
			_client.state_changed.disconnect(_on_net_state)
	_client = null


func _net_reset() -> void:
	_queue.clear()
	_pending.clear()
	_seen.clear()
	_server_name = ""
	_send_t = 0.0
	if _client != null and is_instance_valid(_client):
		for spot: String in _client.spot_table:
			for mode: int in HandlingMode.COUNT:
				var r := _client.spot_record(spot, mode)
				if not r.is_empty():
					_seen[_key(spot, mode, BOARD_DISTANCE)] = roundi(float(r.distance_m) * 100.0)
					_seen[_key(spot, mode, BOARD_XP)] = int(r.xp)
	revision += 1
	records_changed.emit()


func _on_net_state(_state: int) -> void:
	_net_reset()


func _on_net_records(records: Array, whole: bool) -> void:
	if whole:
		_seen.clear()
	for rec: Dictionary in records:
		var spot: String = rec.spot
		var mode: int = rec.mode
		_note_board(spot, mode, BOARD_DISTANCE, roundi(float(rec.distance_m) * 100.0), rec.distance_holder,
				float(rec.distance_m), whole)
		_note_board(spot, mode, BOARD_XP, int(rec.xp), rec.xp_holder, float(rec.xp), whole)
	revision += 1
	records_changed.emit()


# One board of a received record: did it change, and is the new holder us?
func _note_board(spot: String, mode: int, board: StringName, value: int, holder: String, shown: float, whole: bool) -> void:
	var key := _key(spot, mode, board)
	var before := int(_seen.get(key, 0))
	_seen[key] = value
	if whole or value <= 0 or value == before:
		return
	if _pending.has(key):
		if int(_pending[key]) == value:
			_server_name = holder          # our result came back: this is what the server calls us
		if value >= int(_pending[key]):
			_pending.erase(key)
	var me := _server_name if not _server_name.is_empty() else (_client.player_name if _client != null else "")
	if holder == me:
		record_taken.emit(StringName(spot), board, shown, mode)


# ===================================================================== save ==

func _save() -> Node:
	return get_node_or_null(^"/root/SaveGame") if use_save and is_inside_tree() else null


func _load_personal() -> void:
	_personal = {}
	var save := _save()
	if save == null or map_id.is_empty() or not save.has_method(&"get_section"):
		return
	var section: Dictionary = save.call(&"get_section", SAVE_SECTION)
	var mine: Variant = section.get(map_id)
	if not (mine is Dictionary):
		return
	# Sanitised copy: the save file is hand-editable.
	for spot: Variant in mine:
		if not (mine[spot] is Dictionary) or not NetMessages.spot_id_ok(str(spot)):
			continue
		var modes := {}
		for id: String in HandlingMode.IDS:
			var p: Variant = mine[spot].get(id)
			if p is Dictionary:
				modes[id] = {"distance_m": maxf(float(p.get("distance_m", 0.0)), 0.0), "xp": maxi(int(p.get("xp", 0)), 0)}
		_personal[str(spot)] = modes


# True when `value` beats the stored personal best on that field (and stores it).
func _improve_personal(spot: String, mode: int, field: String, value: float) -> bool:
	var id := HandlingMode.IDS[mode]
	var modes: Dictionary = _personal.get(spot, {})
	var p: Dictionary = modes.get(id, {"distance_m": 0.0, "xp": 0})
	if value <= float(p.get(field, 0.0)) + (0.004 if field == "distance_m" else 0.0):
		return false
	p[field] = snappedf(value, 0.01) if field == "distance_m" else int(value)
	modes[id] = p
	_personal[spot] = modes
	revision += 1
	var save := _save()
	if save != null and not map_id.is_empty() and save.has_method(&"get_section"):
		(save.call(&"get_section", SAVE_SECTION) as Dictionary)[map_id] = _personal
		save.call(&"mark_dirty")
		if save.has_method(&"save_if_dirty"):
			save.call(&"save_if_dirty")
	records_changed.emit()
	return true
