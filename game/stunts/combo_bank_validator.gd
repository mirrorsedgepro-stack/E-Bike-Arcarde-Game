class_name ComboBankValidator
extends RefCounted
## Server-side plausibility check for one banked combo. Pure and engine
## independent: no nodes, no save; it only needs the stunt catalog, so the
## dedicated server can run it on what a client submits:
##
##   submit_combo_bank(stunt_ids, duration, mode_tag, claimed_xp, claimed_cash)
##
##   var v := ComboBankValidator.new()
##   var r := v.validate(stunt_ids, duration, mode_tag, claimed_xp, claimed_cash,
##           {"heat": session_heat, "bike_tier": tier_of(session.bike_id)})
##   if not r.ok: reject(r.reason)
##
## It does not replay the ride. It computes the most the listed stunts could
## have paid - every one-shot stunt at its best landing, the per-second stunts
## filling the whole duration at the best listed rate, the combo multiplier
## the list itself earns, the mode / bike / heat multipliers the SERVER knows -
## and refuses claims above that, lists that could not fit in the duration,
## unknown ids and finishers that were not earned.
##
## `context` (all optional, all server-side knowledge):
##   heat: int 0..5            the player's heat while the combo ran (the
##                             maximum over that time); default 0
##   bike_tier: int 1..4       class of the bike in the session; 0 / missing =
##                             unknown, the most generous class is assumed
##   wet_possible: bool        the map can be wet; default true
##   bonus_cash: int           purses / escape rewards the server itself
##                             granted for this combo; default 0
##   cash_payout_multiplier: float   pursuit-escape multiplier the server
##                             granted (StuntScorer.bank_now); default 1.0
##   max_air_s: float          longest single flight the server saw from this
##                             rider while the combo ran (airborne flag of the
##                             relayed bike state). When given, a flip / 360
##                             entry counts floor(max_air_s / min_rotation_seconds)
##                             rotations (1..max_rotations) instead of the
##                             blanket max_rotations. Missing = not watched.
##   air_total_s: float        all the air time seen in that window. When
##                             given and below `min_air_seconds`, a list with
##                             one-shot air stunts is refused (`no_air_time`).
##
## Result: { ok, reason (StringName, &"ok" when accepted), detail (String),
##           max_xp, max_cash, multiplier }

const OK := &"ok"
const R_EMPTY := &"empty"
const R_TOO_MANY := &"too_many_stunts"
const R_UNKNOWN := &"unknown_stunt"
const R_BAD_MODE := &"bad_mode"
const R_BAD_DURATION := &"bad_duration"
const R_NEGATIVE := &"negative_claim"
const R_TOO_FAST := &"too_fast"
const R_FINISHER := &"finisher_not_earned"
const R_XP := &"xp_too_high"
const R_CASH := &"cash_too_high"
const R_NO_AIR := &"no_air_time"

## Ids that are bonuses, not stunts (flat value, no multipliers).
const BONUS_IDS: Array[StringName] = [&"near_miss", &"time_trial", &"pursuit_escape"]
## One-shot stunts that can be done more than once per performance (double
## flips, 720s) and the most rotations accepted.
const MULTI_IDS: Array[StringName] = [&"backflip", &"frontflip", &"spin_360", &"spin"]

var catalog: StuntCatalog
var tuning: StuntTuning
## Rounding slack on the totals (share of the bound, plus one unit).
var tolerance := 0.02
var max_stunts := 96
var max_duration := 1800.0
var max_rotations := 3
## Shortest believable time for one full rotation of the bike in the air:
## 360 deg in 0.5 s is a sustained 12.6 rad/s, about twice what the bike's
## air-control authority reaches (game/stunts/README.md, "What real physics
## produces today"), so a 1.2 s flight carries at most a double.
var min_rotation_seconds := 0.5
## The shortest flight any one-shot air stunt of the catalog accepts is 0.4 s
## (one-footer); below this much observed air time none can have happened.
var min_air_seconds := 0.3
## Even a chain of instant events needs this long per listed stunt.
var min_seconds_per_stunt := 0.15
## Latency / clock slack added to the duration before the time checks.
var duration_slack := 0.5


func _init(p_catalog: StuntCatalog = null) -> void:
	catalog = p_catalog if p_catalog != null else StuntCatalog.shared()
	tuning = catalog.tuning


## &"realistic" / &"arcade" from a mode tag ("[SIM]", "[ARCADE]"), a mode id
## or the wire value (0 / 1). &"" = not a mode.
func parse_mode(mode_tag: Variant) -> StringName:
	if mode_tag is int:
		return [&"realistic", &"arcade"][mode_tag] if mode_tag >= 0 and mode_tag <= 1 else &""
	var text := str(mode_tag).strip_edges()
	for mode: StringName in tuning.mode_xp:
		if text == String(mode) or text == tuning.mode_tag(mode):
			return mode
	return &""


## The highest XP per second any combo can earn in this context: the best
## per-second stunt at every multiplier's cap. A coarse guard for logging and
## for a first cheap rejection.
func max_xp_per_second(mode: StringName, heat: int, bike_tier: int) -> float:
	var best := 0.0
	for def: StuntDefinition in catalog.by_id.values():
		if def.per_second:
			var style := tuning.style_multiplier_max() if def.category == tuning.style_category else 1.0
			best = maxf(best, def.base_xp * _bike_max(bike_tier, def.category) * style)
	return best * tuning.combo_multiplier_max() * tuning.mode_xp_for(mode) \
			* tuning.risk_multiplier(clampi(heat, 0, tuning.heat_max), true, true)


func validate(stunt_ids: Array, duration: float, mode_tag: Variant, claimed_xp: int, claimed_cash: int,
		context: Dictionary = {}) -> Dictionary:
	if stunt_ids.is_empty():
		return _reject(R_EMPTY, "no stunts listed")
	if stunt_ids.size() > max_stunts:
		return _reject(R_TOO_MANY, "%d stunts listed, limit %d" % [stunt_ids.size(), max_stunts])
	if claimed_xp < 0 or claimed_cash < 0:
		return _reject(R_NEGATIVE, "negative claim")
	if is_nan(duration) or duration < 0.0 or duration > max_duration:
		return _reject(R_BAD_DURATION, "duration %s s" % duration)
	var mode := parse_mode(mode_tag)
	if mode == &"":
		return _reject(R_BAD_MODE, "mode '%s'" % mode_tag)
	var heat := clampi(int(context.get("heat", 0)), 0, tuning.heat_max)
	var tier := int(context.get("bike_tier", 0))
	var risk := tuning.risk_multiplier(heat, heat > 0, bool(context.get("wet_possible", true)))
	var time := duration + duration_slack
	var rotations := float(max_rotations)
	if context.has("max_air_s"):
		rotations = float(clampi(int(floor((float(context["max_air_s"]) + 0.05) / min_rotation_seconds)), 1, max_rotations))

	# Pass 1: resolve ids, count what the list itself earns.
	var defs: Array[StuntDefinition] = []
	var distinct := {}
	var categories := {}
	var flow := 0
	var last_domain: StringName = &""
	var finishers := 0
	var near_misses := 0
	for raw: Variant in stunt_ids:
		var id := StringName(str(raw))
		if BONUS_IDS.has(id):
			if id == &"near_miss":
				near_misses += 1
			continue
		var def := catalog.def_for_event(id)
		if def == null:
			return _reject(R_UNKNOWN, "unknown stunt '%s'" % id)
		defs.append(def)
		if def.id == StuntTable.COMBO_FINISHER:
			finishers += 1
			continue
		if def.counts_for_combo:
			distinct[def.id] = true
			categories[def.category] = true
		var domain := def.domain()
		if domain != &"":
			if last_domain != &"" and domain != last_domain:
				flow += 1
			last_domain = domain
	if stunt_ids.size() * min_seconds_per_stunt > time:
		return _reject(R_TOO_FAST, "%d stunts in %.1f s" % [stunt_ids.size(), duration])
	var fdef := catalog.get_def(StuntTable.COMBO_FINISHER)
	if finishers > 1 or (finishers == 1 and (fdef == null or categories.size() < int(fdef.param("min_categories", 3.0)))):
		return _reject(R_FINISHER, "combo finisher with %d categories" % categories.size())
	var combo := tuning.combo_multiplier(distinct.size(), flow)

	# Pass 2: the most each entry can be worth. Freshness is replayed from a
	# fresh start (history can only make it staler).
	var fresh_level := {}
	var fresh_others := {}
	var xp := 0.0
	var cash := 0.0
	var best_rate_xp := 0.0
	var best_rate_cash := 0.0
	var mode_xp := tuning.mode_xp_for(mode)
	var mode_cash := tuning.mode_cash_for(mode)
	for def in defs:
		var fresh := tuning.freshness(int(fresh_level.get(def.id, 0)))
		for other: StringName in fresh_level:
			if other != def.id:
				fresh_others[other][def.id] = true
				if (fresh_others[other] as Dictionary).size() >= tuning.freshness_reset_distinct:
					fresh_level[other] = 0
					(fresh_others[other] as Dictionary).clear()
		fresh_level[def.id] = int(fresh_level.get(def.id, 0)) + 1
		fresh_others[def.id] = {}
		var landing := tuning.landing_stomped if def.domain() == StuntDefinition.DOMAIN_AIR else tuning.landing_clean
		var common := landing * combo * _bike_max(tier, def.category) * risk * fresh
		if def.per_second:
			# Ridden in the best-paying wheelie stance the whole time (M_style).
			if def.category == tuning.style_category:
				common *= tuning.style_multiplier_max()
			best_rate_xp = maxf(best_rate_xp, def.base_xp * common * mode_xp)
			best_rate_cash = maxf(best_rate_cash, def.base_cash * common * mode_cash)
			continue
		var units := 1.0
		if def.id == StuntTable.COMBO_FINISHER:
			units += def.param("extra_per_category", 0.25) * maxi(categories.size() - int(def.param("min_categories", 3.0)), 0)
		elif MULTI_IDS.has(def.id):
			units = rotations
		if def.domain() == StuntDefinition.DOMAIN_AIR and context.has("air_total_s") \
				and float(context["air_total_s"]) < min_air_seconds:
			return _reject(R_NO_AIR, "'%s' listed, %.2f s of air time seen" % [def.id, float(context["air_total_s"])])
		xp += def.base_xp * units * common * mode_xp
		cash += def.base_cash * units * common * mode_cash
	xp += best_rate_xp * time
	cash += best_rate_cash * time
	cash *= maxf(float(context.get("cash_payout_multiplier", 1.0)), 1.0)
	xp += tuning.near_miss_bonus_xp * near_misses
	cash += tuning.near_miss_bonus_cash * near_misses + maxi(int(context.get("bonus_cash", 0)), 0)

	var max_xp := ceili(xp * (1.0 + tolerance)) + 1
	var max_cash := ceili(cash * (1.0 + tolerance)) + 1
	var out := {"ok": true, "reason": OK, "detail": "", "max_xp": max_xp, "max_cash": max_cash, "multiplier": combo}
	if claimed_xp > max_xp:
		out.ok = false
		out.reason = R_XP
		out.detail = "claimed %d XP, at most %d plausible" % [claimed_xp, max_xp]
	elif claimed_cash > max_cash:
		out.ok = false
		out.reason = R_CASH
		out.detail = "claimed $%d, at most $%d plausible" % [claimed_cash, max_cash]
	return out


func _bike_max(tier: int, category: StringName) -> float:
	if tier >= 1 and tuning.bike_class.has(tier):
		return tuning.bike_multiplier(tier, category)
	var best := 1.0
	for t: Variant in tuning.bike_class:
		best = maxf(best, tuning.bike_multiplier(int(t), category))
	return best


func _reject(reason: StringName, detail: String) -> Dictionary:
	return {"ok": false, "reason": reason, "detail": detail, "max_xp": 0, "max_cash": 0, "multiplier": 1.0}
