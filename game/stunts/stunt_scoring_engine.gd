class_name StuntScoringEngine
extends RefCounted
## The risk / reward formula and the unbanked combo pot. Pure logic: no nodes,
## no save, no wallet. StuntScorer feeds it finished stunts and banks or bails.
##
##   Banked XP   = BaseXP   x units x M_landing x M_combo x M_mode(xp)   x M_bike x M_risk x M_freshness
##   Banked cash = BaseCash x units x M_landing x M_combo x M_mode(cash) x M_bike x M_risk x M_freshness
##
## Per-second balance stunts ridden in a wheelie stance also take M_style
## (StuntTuning.style_modifiers, 1.0 otherwise; "style" in the breakdown).
##
## `units` is 1 per performance, or the qualifying seconds of a per-second
## stunt. M_combo is the same for the whole pot and is applied when it banks;
## every other multiplier is fixed when the stunt is added and kept in that
## stunt's breakdown Dictionary:
##
##   { id, event, name, category, units, base_xp, base_cash,
##     landing, landing_grade, combo, mode, mode_xp, mode_cash, bike, risk,
##     freshness, heat, wet, xp, cash }      # xp / cash include every factor
##
## A bail (crash, loop-out, landing mid-trick, busted) empties the pot.
## Freshness is remembered across combos: farming one stunt stays stale until
## two other distinct stunts have been done.

var catalog: StuntCatalog
var tuning: StuntTuning

# ---- context: the owner keeps these current before add_stunt() ----
var mode: StringName = &"realistic"
var bike_tier := 2
## Police heat level 0..5 and whether a unit has line of sight right now.
var heat := 0
var police_los := false

# ---- the pot ----
var entries: Array[Dictionary] = []
var bonus_xp := 0.0
var bonus_cash := 0
var bonus_events: Array[StringName] = []

var _distinct := {}                 # stunt id -> performances in this combo (combo-credit stunts only)
var _categories := {}               # category -> true
var _flow := 0
var _last_domain: StringName = &""
var _fresh_level := {}              # stunt id -> consecutive repeats so far
var _fresh_others := {}             # stunt id -> {other stunt id: true} since its last performance


func _init(p_catalog: StuntCatalog = null) -> void:
	catalog = p_catalog if p_catalog != null else StuntCatalog.shared()
	tuning = catalog.tuning


# ---------------------------------------------------------------- formula ---

## One stunt's full breakdown for the given multipliers. Pure: changes nothing.
func compute(def: StuntDefinition, units: float, landing_grade: StringName, combo: float,
		p_mode: StringName, p_tier: int, p_heat: int, p_los: bool, wet: bool, freshness: float,
		style: float = 1.0) -> Dictionary:
	var landing := tuning.landing_multiplier(landing_grade)
	var mode_xp := tuning.mode_xp_for(p_mode)
	var mode_cash := tuning.mode_cash_for(p_mode)
	var bike := tuning.bike_multiplier(p_tier, def.category)
	var risk := tuning.risk_multiplier(p_heat, p_los, wet)
	var common := units * landing * combo * bike * risk * freshness * style
	return {
		"id": def.id, "event": def.id, "name": def.display_name, "category": def.category,
		"units": units, "base_xp": def.base_xp, "base_cash": def.base_cash,
		"landing": landing, "landing_grade": landing_grade, "combo": combo,
		"mode": p_mode, "mode_xp": mode_xp, "mode_cash": mode_cash,
		"bike": bike, "bike_tier": p_tier, "risk": risk, "heat": p_heat if p_los else 0, "wet": wet,
		"freshness": freshness, "style": style,
		"xp": def.base_xp * common * mode_xp,
		"cash": def.base_cash * common * mode_cash,
	}


## "25 x 3.2 s x landing 1.0 x combo 1.5 x mode 1.5 x bike 1.0 x risk 1.25 x fresh 0.65 = 146 XP"
static func describe(b: Dictionary) -> String:
	var units := ""
	if not is_equal_approx(float(b.units), 1.0):
		units = " x %.2f" % float(b.units)
	var style := ""
	if not is_equal_approx(float(b.get("style", 1.0)), 1.0):
		style = " x style %.2f" % float(b.style)
	return "%s: %d%s x landing %.2f x combo %.2f x mode %.2f x bike %.2f x risk %.2f x fresh %.2f%s = %d XP / $%d" % [
		b.name, roundi(b.base_xp), units, b.landing, b.combo, b.mode_xp, b.bike, b.risk, b.freshness, style,
		roundi(b.xp), roundi(b.cash)]


# -------------------------------------------------------------------- pot ---

func is_empty() -> bool:
	return entries.is_empty() and bonus_xp <= 0.0 and bonus_cash <= 0


## Adds a finished stunt (detector event id) to the pot with the current
## context. `units` = 1, a count (double flip = 2) or qualifying seconds.
## Returns its breakdown with combo = 1.0 (the pot's multiplier is applied at
## the bank), or {} when the event is not a scored stunt. `style` = M_style
## (only applied to per-second stunts of StuntTuning.style_category, capped
## at the table's largest value).
func add_stunt(event_id: StringName, units: float = 1.0, landing_grade: StringName = &"clean",
		wet: bool = false, style: float = 1.0) -> Dictionary:
	var def := catalog.def_for_event(event_id)
	if def == null or units <= 0.0:
		return {}
	if def.per_second:
		if units < tuning.min_paid_seconds:
			return {}
		if def.max_seconds > 0.0:
			units = minf(units, def.max_seconds)
	if def.per_second and def.category == tuning.style_category:
		style = clampf(style, 1.0, tuning.style_multiplier_max())
	else:
		style = 1.0
	var b := compute(def, units, landing_grade, 1.0, mode, bike_tier, heat, police_los, wet, _use_freshness(def.id), style)
	b["event"] = event_id
	entries.append(b)
	if def.counts_for_combo:
		_distinct[def.id] = int(_distinct.get(def.id, 0)) + 1
		_categories[def.category] = true
	var domain := def.domain()
	if domain != &"":
		if _last_domain != &"" and domain != _last_domain:
			_flow += 1
		_last_domain = domain
	return b


## Flat bonus (near miss): not multiplied, banked or lost with the pot.
func add_bonus(id: StringName, xp: float, cash: int = 0) -> void:
	bonus_xp += maxf(xp, 0.0)
	bonus_cash += maxi(cash, 0)
	bonus_events.append(id)


func distinct_count() -> int:
	return _distinct.size()


func category_count() -> int:
	return _categories.size()


func flow_transitions() -> int:
	return _flow


func stunt_count() -> int:
	return entries.size()


## M_combo of the pot as it stands.
func combo_multiplier() -> float:
	return tuning.combo_multiplier(_distinct.size(), _flow)


## Sum of the entries before M_combo (the "combo score" the HUD counts up).
func pot_base_xp() -> float:
	var total := 0.0
	for b in entries:
		total += float(b.xp)
	return total


func pot_xp() -> float:
	return pot_base_xp() * combo_multiplier() + bonus_xp


func pot_cash(payout_multiplier: float = 1.0) -> float:
	var total := 0.0
	for b in entries:
		total += float(b.cash)
	return total * combo_multiplier() * payout_multiplier + bonus_cash


## What the next performance of this stunt would be worth (1.0 = fresh).
func freshness_of(stunt_id: StringName) -> float:
	return tuning.freshness(int(_fresh_level.get(stunt_id, 0)))


func finisher_due() -> bool:
	var def := catalog.get_def(StuntTable.COMBO_FINISHER)
	return def != null and _categories.size() >= int(def.param("min_categories", 3.0))


## Banks the pot: awards the Combo Finisher when it is due, applies M_combo
## and returns the summary. The pot is empty afterwards.
##   { xp, cash, multiplier, entries: [breakdown], stunt_ids: [StringName],
##     by_discipline: {discipline: xp}, bonus_xp, bonus_cash, finisher: {} or
##     its breakdown, distinct, categories, flow, mode, mode_tag, bike_tier,
##     heat, duration }
## `payout_multiplier` scales the stunt cash only (pursuit escape).
func bank(payout_multiplier: float = 1.0, duration: float = 0.0) -> Dictionary:
	var finisher := {}
	var disciplines := {}
	for cat: StringName in _categories:
		var disc: StringName = tuning.discipline_of.get(cat, &"")
		if disc != &"":
			disciplines[disc] = true
	if finisher_due():
		var fdef := catalog.get_def(StuntTable.COMBO_FINISHER)
		var extra := _categories.size() - int(fdef.param("min_categories", 3.0))
		var units := 1.0 + fdef.param("extra_per_category", 0.25) * maxi(extra, 0)
		finisher = compute(fdef, units, &"clean", 1.0, mode, bike_tier, heat, police_los, false,
				_use_freshness(fdef.id))
		entries.append(finisher)
	var m := combo_multiplier()
	var xp := 0.0
	var cash := 0.0
	var by_discipline := {}
	var ids: Array[StringName] = []
	for b in entries:
		b["combo"] = m
		b["xp"] = float(b.xp) * m
		b["cash"] = float(b.cash) * m
		xp += b.xp
		cash += b.cash
		ids.append(b.id)
		var disc: StringName = tuning.discipline_of.get(b.category, &"")
		if disc != &"":
			by_discipline[disc] = float(by_discipline.get(disc, 0.0)) + float(b.xp)
		elif not disciplines.is_empty():
			# Hybrid (the finisher): shared by the tracks that took part.
			for d: StringName in disciplines:
				by_discipline[d] = float(by_discipline.get(d, 0.0)) + float(b.xp) / disciplines.size()
	for d: StringName in by_discipline:
		by_discipline[d] = roundi(by_discipline[d])
	ids.append_array(bonus_events)
	var summary := {
		"xp": roundi(xp + bonus_xp),
		"cash": roundi(cash * payout_multiplier) + bonus_cash,
		"multiplier": m, "entries": entries.duplicate(), "stunt_ids": ids,
		"by_discipline": by_discipline, "bonus_xp": roundi(bonus_xp), "bonus_cash": bonus_cash,
		"finisher": finisher, "distinct": _distinct.size(), "categories": _categories.size(),
		"flow": _flow, "mode": mode, "mode_tag": tuning.mode_tag(mode), "bike_tier": bike_tier,
		"heat": heat if police_los else 0, "duration": duration,
	}
	_clear_pot()
	return summary


## Bail / loop-out / busted: M_landing = 0 for everything, the pot is gone.
## Returns what was lost: { xp, cash }.
func bail() -> Dictionary:
	var lost := {"xp": roundi(pot_xp()), "cash": roundi(pot_cash())}
	_clear_pot()
	return lost


## Forgets the freshness history too (new session / tests).
func reset() -> void:
	_clear_pot()
	_fresh_level.clear()
	_fresh_others.clear()


func _clear_pot() -> void:
	entries = []
	bonus_xp = 0.0
	bonus_cash = 0
	bonus_events = []
	_distinct.clear()
	_categories.clear()
	_flow = 0
	_last_domain = &""


## Freshness of this performance, and the bookkeeping for the next one: a
## stunt goes stale with each repeat and is restored once
## `freshness_reset_distinct` other distinct stunts have been performed.
func _use_freshness(stunt_id: StringName) -> float:
	var value := tuning.freshness(int(_fresh_level.get(stunt_id, 0)))
	for other: StringName in _fresh_level:
		if other == stunt_id:
			continue
		var seen: Dictionary = _fresh_others[other]
		seen[stunt_id] = true
		if seen.size() >= tuning.freshness_reset_distinct:
			_fresh_level[other] = 0
			seen.clear()
	_fresh_level[stunt_id] = int(_fresh_level.get(stunt_id, 0)) + 1
	_fresh_others[stunt_id] = {}
	return value
