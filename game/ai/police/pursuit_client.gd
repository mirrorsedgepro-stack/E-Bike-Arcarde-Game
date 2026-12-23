class_name PursuitClient
extends Node
## Client-side glue between the heat system and everything the local player
## sees and earns: the HUD (HeatHud reads get_pursuit_view() and the signals),
## the StuntScorer (banking blocked while wanted, escape bonus, busted
## forfeit), the Wallet (fine) and the helicopter searchlight VFX.
##
## Two sources, same output:
##  * single-player / listen host: bind_heat_system(heat, player_id) reads the
##    authoritative HeatSystem in process (exact values);
##  * multiplayer client: bind_net_client(net_client) or apply_net_heat(dict)
##    feeds MSG_HEAT. The message today carries only heat + group state, so the
##    timers, the stake and the outcome (escaped or busted) are ESTIMATED from
##    PoliceTuning until the fields listed in docs/POLICE.md exist; when the
##    dictionary has them ("status", "unseen_s", "evade_total_s", "last_seen",
##    "stake", "peak_heat", "outcome", "cash", "mult", "fine") they are used
##    as sent.
##
## The view Dictionary (keys are StringNames, reused, do not keep it):
##   heat, peak_heat, group, group_heat, status (HeatSystem.Status), seen,
##   unseen_s, evade_total_s, evade_progress (0..1), last_seen (Vector3, world),
##   stake (cash if you get away now), fine (if busted now), pursuit_time,
##   units, in_safehouse, shared (other riders in the same pursuit).

signal pursuit_started
signal heat_changed(old_heat: int, new_heat: int)
signal status_changed(status: int)
signal escaped(cash: int, multiplier: float)
signal busted(fine: int)

const GROUP := &"pursuit_client"
const S := HeatSystem.Status

@export var local_player_id := 1
## Apply StuntScorer / Wallet side effects (off on a pure spectator).
@export var apply_scoring := true
## Attach HeliSearchlight to helicopter proxies and aim it at `bike`.
@export var attach_searchlights := true
var tuning := PoliceTuning.new()
## Local bike (searchlight target). Optional.
var bike: Node3D

var _heat_sys: HeatSystem
var _mirror: HeatMirror
var _view: Dictionary = {}
var _scorer: Node
var _wallet: Node
var _net := false
var _net_exact := false
var _peak := 0
var _time := 0.0
var _unseen := 0.0
var _scan_t := 0.0


func _init() -> void:
	add_to_group(GROUP)
	_reset_view()


func _reset_view() -> void:
	_view[&"heat"] = 0
	_view[&"peak_heat"] = 0
	_view[&"group"] = 0
	_view[&"group_heat"] = 0
	_view[&"status"] = S.NONE
	_view[&"seen"] = false
	_view[&"unseen_s"] = 0.0
	_view[&"evade_total_s"] = 0.0
	_view[&"evade_progress"] = 0.0
	_view[&"last_seen"] = Vector3.ZERO
	_view[&"stake"] = 0
	_view[&"fine"] = 0
	_view[&"pursuit_time"] = 0.0
	_view[&"units"] = 0
	_view[&"in_safehouse"] = false
	_view[&"shared"] = 0


func set_scorer(scorer: Node) -> void:
	_scorer = scorer


## Wallet to fine / pay (defaults to the Wallet autoload). Needs `cash`,
## spend(amount, reason) and deposit(amount, reason).
func set_wallet(wallet: Node) -> void:
	_wallet = wallet


func _wallet_node() -> Node:
	if _wallet != null and is_instance_valid(_wallet):
		return _wallet
	return get_node_or_null(^"/root/Wallet") if is_inside_tree() else null


## Single-player / listen host: read the authoritative system directly.
func bind_heat_system(heat: HeatSystem, player_id: int) -> void:
	unbind()
	_heat_sys = heat
	local_player_id = player_id
	tuning = heat.tuning
	heat.pursuit_started.connect(_on_started)
	heat.heat_changed.connect(_on_heat)
	heat.status_changed.connect(_on_status)
	heat.escaped.connect(_on_escaped)
	heat.busted.connect(_on_busted)


## Single player with the sim on its own thread (WorldSimHost): `mirror` is a
## HeatMirror - the same five signals, re-emitted on the main thread, and
## `view`, the rider's get_view() snapshot of the last collected tick.
func bind_heat_mirror(mirror: HeatMirror, player_id: int) -> void:
	unbind()
	_mirror = mirror
	local_player_id = player_id
	if mirror.tuning != null:
		tuning = mirror.tuning
	mirror.pursuit_started.connect(_on_started)
	mirror.heat_changed.connect(_on_heat)
	mirror.status_changed.connect(_on_status)
	mirror.escaped.connect(_on_escaped)
	mirror.busted.connect(_on_busted)


## Multiplayer client: NetClient.heat_changed(Dictionary) drives the view.
func bind_net_client(client: Node) -> void:
	unbind()
	client.connect(&"heat_changed", apply_net_heat)


func unbind() -> void:
	if _heat_sys != null:
		_heat_sys.pursuit_started.disconnect(_on_started)
		_heat_sys.heat_changed.disconnect(_on_heat)
		_heat_sys.status_changed.disconnect(_on_status)
		_heat_sys.escaped.disconnect(_on_escaped)
		_heat_sys.busted.disconnect(_on_busted)
	_heat_sys = null
	if _mirror != null:
		_mirror.pursuit_started.disconnect(_on_started)
		_mirror.heat_changed.disconnect(_on_heat)
		_mirror.status_changed.disconnect(_on_status)
		_mirror.escaped.disconnect(_on_escaped)
		_mirror.busted.disconnect(_on_busted)
	_mirror = null


func get_pursuit_view() -> Dictionary:
	if _heat_sys != null:
		var v := _heat_sys.get_view(local_player_id)
		if not v.is_empty():
			var g := _heat_sys.pursuit.get_group(int(v[&"group"]))
			v[&"shared"] = maxi(0, g.members.size() - 1) if g != null else 0
			return v
	if _mirror != null and not _mirror.view.is_empty():
		return _mirror.view
	return _view


func is_wanted() -> bool:
	return int(get_pursuit_view()[&"heat"]) > 0


# ------------------------------------------------------------- net source ---

## One decoded MSG_HEAT (NetMessages.decode_heat) about any player; only the
## local player's is used.
func apply_net_heat(d: Dictionary) -> void:
	if d.is_empty() or int(d.get("id", -1)) != local_player_id:
		return
	_net = true
	var v := _view
	var old := int(v[&"heat"])
	var heat := int(d.get("heat", 0))
	var old_status := int(v[&"status"])
	_net_exact = d.has("status")
	var status := S.NONE
	if heat > 0:
		if _net_exact:
			status = int(d["status"])
		else:
			match int(d.get("group_state", 0)):
				PursuitState.GroupState.SEARCH: status = S.SEARCHING
				PursuitState.GroupState.COOLDOWN: status = S.COOLDOWN
				_: status = S.SEEN
	if old == 0 and heat > 0:
		_peak = 0
		_time = 0.0
		_unseen = 0.0
	_peak = maxi(_peak, int(d.get("peak_heat", heat)))
	v[&"heat"] = heat
	v[&"peak_heat"] = _peak
	v[&"group"] = int(d.get("group", 0))
	v[&"group_heat"] = int(d.get("group_heat", heat))
	v[&"status"] = status
	v[&"seen"] = status == S.SEEN
	var members: PackedInt32Array = d.get("members", PackedInt32Array())
	var units: PackedInt32Array = d.get("units", PackedInt32Array())
	v[&"shared"] = maxi(0, members.size() - 1)
	v[&"units"] = units.size()
	v[&"fine"] = int(d.get("fine", tuning.fine_for(heat)))
	if _net_exact:
		_unseen = float(d.get("unseen_s", 0.0))
		v[&"evade_total_s"] = float(d.get("evade_total_s", tuning.evade_total_s(heat)))
		v[&"last_seen"] = d.get("last_seen", Vector3.ZERO)
		v[&"stake"] = int(d.get("stake", 0))
	else:
		# Estimate: the unseen clock restarts whenever the group is in PURSUIT
		# and is at least as far along as the state the server reports.
		if status == S.SEEN:
			_unseen = 0.0
		elif status == S.SEARCHING and old_status != S.SEARCHING:
			_unseen = maxf(_unseen, tuning.by_heat_f(tuning.lose_s, heat))
		elif status == S.COOLDOWN and old_status != S.COOLDOWN:
			_unseen = maxf(_unseen, tuning.by_heat_f(tuning.lose_s, heat) + tuning.by_heat_f(tuning.search_s, heat) * maxf(tuning.difficulty, 0.25))
		v[&"evade_total_s"] = tuning.evade_total_s(heat)
		if status == S.SEEN and bike != null:
			v[&"last_seen"] = bike.global_position
	_refresh_estimates()
	if old == 0 and heat > 0:
		_on_started(local_player_id, int(v[&"group"]))
	if heat != old:
		_on_heat(local_player_id, old, heat, &"net")
	if status != old_status:
		_on_status(local_player_id, status)
	if old > 0 and heat == 0:
		var outcome := String(d.get("outcome", ""))
		if outcome == "":
			# Without an outcome field: a pursuit that ends from COOLDOWN was
			# evaded, anything else was a bust.
			outcome = "escaped" if old_status == S.COOLDOWN else "busted"
		if outcome == "escaped":
			_on_escaped(local_player_id, int(d.get("cash", tuning.escape_bonus(_peak, _time))),
					float(d.get("mult", tuning.by_heat_f(tuning.escape_multiplier, _peak))))
		elif outcome == "busted":
			_on_busted(local_player_id, int(d.get("fine", tuning.fine_for(old))))
		v[&"stake"] = 0
		v[&"pursuit_time"] = 0.0


func _refresh_estimates() -> void:
	var v := _view
	var heat := int(v[&"heat"])
	var total := float(v[&"evade_total_s"])
	v[&"unseen_s"] = _unseen
	v[&"evade_progress"] = clampf(_unseen / total, 0.0, 1.0) if total > 0.0 and heat > 0 else 0.0
	v[&"pursuit_time"] = _time
	if not _net_exact:
		v[&"stake"] = tuning.escape_bonus(_peak, _time) if heat > 0 else 0


func _process(delta: float) -> void:
	if _net and int(_view[&"heat"]) > 0:
		# Run the clocks between messages (they arrive on change, ~1-5 Hz).
		_time += delta
		if int(_view[&"status"]) != S.SEEN:
			_unseen += delta
		_refresh_estimates()
	if attach_searchlights:
		_scan_t -= delta
		if _scan_t <= 0.0:
			_scan_t = 0.5
			_update_searchlights()


# ------------------------------------------------------------ side effects ---

func _scorer_node() -> Node:
	if _scorer == null or not is_instance_valid(_scorer):
		_scorer = get_tree().get_first_node_in_group(&"stunt_scorer") if is_inside_tree() else null
	return _scorer


func _on_started(player_id: int, _group_id: int) -> void:
	if player_id == local_player_id:
		pursuit_started.emit()


func _on_heat(player_id: int, old_heat: int, new_heat: int, _reason: StringName) -> void:
	if player_id != local_player_id:
		return
	if apply_scoring:
		var sc := _scorer_node()
		if sc != null:
			# No quiet banking mid-pursuit: the pot rides on the outcome.
			sc.set(&"banking_blocked", new_heat > 0)
	heat_changed.emit(old_heat, new_heat)


func _on_status(player_id: int, status: int) -> void:
	if player_id == local_player_id:
		status_changed.emit(status)


func _on_escaped(player_id: int, cash: int, multiplier: float) -> void:
	if player_id != local_player_id:
		return
	if apply_scoring:
		var sc := _scorer_node()
		if sc != null:
			sc.set(&"banking_blocked", false)
			sc.call(&"add_unbanked_bonus", &"pursuit_escape", cash)
			sc.call(&"bank_now", multiplier)
		else:
			var w := _wallet_node()
			if w != null and cash > 0:
				w.call(&"deposit", cash, "pursuit_escape")
	escaped.emit(cash, multiplier)


func _on_busted(player_id: int, fine: int) -> void:
	if player_id != local_player_id:
		return
	var paid := fine
	if apply_scoring:
		var sc := _scorer_node()
		if sc != null:
			sc.set(&"banking_blocked", false)
			sc.call(&"forfeit", &"busted")
		var w := _wallet_node()
		if w != null:
			# The fine never puts the wallet below zero.
			paid = mini(fine, int(w.get(&"cash")))
			if paid > 0:
				w.call(&"spend", paid, "police_fine")
	busted.emit(paid)


# ------------------------------------------------------------- searchlight ---

## Gives every helicopter proxy a HeliSearchlight (once) and switches the beam
## with NF_SPOTLIGHT. NpcProxy builds the lightbar itself; nothing to do there.
func _update_searchlights() -> void:
	if not is_inside_tree():
		return
	for n: Node in get_tree().get_nodes_in_group(&"police_units"):
		if int(n.get(&"npc_type")) != NetProtocol.NPC_POLICE_HELI:
			continue
		var lamp: Node = n.get_node_or_null(^"HeliSearchlight")
		if lamp == null:
			lamp = HeliSearchlight.new()
			lamp.name = "HeliSearchlight"
			n.add_child(lamp)
			(lamp as Node3D).position = Vector3(0.0, -0.8, 1.2)
		var on := (int(n.get(&"flags")) & NetProtocol.NF_SPOTLIGHT) != 0 and bike != null and is_instance_valid(bike)
		if on:
			lamp.call(&"set_target", bike)
		lamp.call(&"set_beam_enabled", on)
