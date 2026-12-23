class_name PlayerProgressStore
extends RefCounted
## Server-side progression ledger (docs/NETWORK.md 12c): one small JSON file
## per player id in `<state_dir>/players/`, holding what THIS server has seen
## that player bank in validated combos - XP, level, mastery, cash earned,
## titles. It is not an account system: the id is a random 128-bit number the
## client generated and keeps in its own save, sent in HELLO and never relayed
## to other players. Anyone on the LAN who learns an id can add to its ledger;
## LAN trust is assumed (docs/NETWORK.md 14).
##
## Bounds: the file name is built from the 16 id BYTES as 32 hex digits (never
## from client text), a file larger than MAX_FILE_BYTES is ignored, at most
## `max_players` files are kept (further new ids play unrecorded), every
## number is clamped on load and on save. Writes are atomic (temp file +
## rename): a crash leaves the old file or the new one, never half of one.

const VERSION := 1
const MAX_FILE_BYTES := 4096
const MAX_XP := 2_000_000_000

var dir := ""                       ## "" = nothing is persisted (tests, state_dir not writable)
var max_players := 4096
var tuning: StuntTuning
var catalog: StuntCatalog
var known := 0                      ## record files on disk
var saved := 0                      ## files written since start
var load_errors := 0                ## damaged / oversized files skipped
var _dirty: Dictionary = {}         ## hex -> record waiting for save_dirty()
var _live: Dictionary = {}          ## hex -> WeakRef(record) of every ledger handed out


class Record:
	extends RefCounted
	var hex := ""                   ## "" = anonymous: lives for the session only
	var name := ""
	var first_seen := 0             ## unix seconds
	var last_seen := 0
	var visits := 0
	var cash := 0
	var combos := 0
	var best_combo := 0
	var first_visit := false
	var prog: RiderProgression


func _init(p_catalog: StuntCatalog = null) -> void:
	catalog = p_catalog if p_catalog != null else StuntCatalog.shared()
	tuning = catalog.tuning


## Points the store at `<state_dir>/players` (created). False = not writable:
## the ledgers then live in memory only.
func open(state_dir: String) -> bool:
	dir = ""
	known = 0
	if state_dir.is_empty():
		return false
	var d := state_dir.path_join("players")
	if DirAccess.make_dir_recursive_absolute(d) != OK and not DirAccess.dir_exists_absolute(d):
		return false
	dir = d
	for f: String in DirAccess.get_files_at(d):
		if f.ends_with(".json") and hex_ok(f.trim_suffix(".json")):
			known += 1
	return true


## 32 lower-case hex digits of a 16-byte id, "" for anything else and for the
## all-zero (anonymous) id.
static func uid_hex(uid: PackedByteArray) -> String:
	if uid.size() != NetProtocol.PLAYER_UID_BYTES or NetMessages.uid_is_anonymous(uid):
		return ""
	return uid.hex_encode()


static func hex_ok(hex: String) -> bool:
	if hex.length() != NetProtocol.PLAYER_UID_BYTES * 2:
		return false
	for i: int in hex.length():
		var c := hex.unicode_at(i)
		if not ((c >= 0x30 and c <= 0x39) or (c >= 0x61 and c <= 0x66)):
			return false
	return true


func path_of(hex: String) -> String:
	return dir.path_join(hex + ".json") if not dir.is_empty() and hex_ok(hex) else ""


## The ledger of `uid` (a fresh one when there is no usable file). Anonymous
## ids, and new ids beyond `max_players`, get a record that is never saved.
func load_player(uid: PackedByteArray, name: String, now_unix: int) -> Record:
	var rec := Record.new()
	rec.prog = RiderProgression.new(tuning)
	rec.name = name
	rec.first_seen = now_unix
	rec.last_seen = now_unix
	rec.first_visit = true
	var hex := uid_hex(uid)
	var p := path_of(hex)
	if p.is_empty():
		return rec
	var live: WeakRef = _live.get(hex)
	if live != null and live.get_ref() != null:
		rec = live.get_ref()           # still held by a session (same save on two PCs, or a quick rejoin): one ledger, not two
		rec.first_visit = false
	elif _dirty.has(hex):
		rec = _dirty[hex]              # left and came back before the save
		rec.first_visit = false
	elif FileAccess.file_exists(p):
		rec.hex = hex
		if not _read(p, rec):
			load_errors += 1
			ServerLog.warn("progress_damaged", {"file": hex + ".json", "action": "starting a fresh ledger"})
	elif known >= max_players:
		ServerLog.warn("progress_full", {"players": known, "limit": max_players})
		return rec
	else:
		known += 1
	rec.hex = hex
	rec.name = name
	rec.last_seen = now_unix
	rec.visits += 1
	_dirty[hex] = rec
	_live[hex] = weakref(rec)
	if _live.size() > 256:
		for k: String in _live.keys():
			if (_live[k] as WeakRef).get_ref() == null:
				_live.erase(k)
	return rec


func _read(p: String, rec: Record) -> bool:
	var f := FileAccess.open(p, FileAccess.READ)
	if f == null:
		return false
	var size := f.get_length()
	if size <= 0 or size > MAX_FILE_BYTES:
		f.close()
		return false
	var text := f.get_buffer(size).get_string_from_utf8()
	f.close()
	var j := JSON.new()
	if j.parse(text) != OK or typeof(j.data) != TYPE_DICTIONARY:
		return false
	var d: Dictionary = j.data
	if int(d.get("version", 0)) < 1 or typeof(d.get("progression")) != TYPE_DICTIONARY:
		return false
	var pr: Dictionary = d["progression"]
	if typeof(pr.get("xp", 0)) not in [TYPE_INT, TYPE_FLOAT] or float(pr.get("xp", 0)) < 0.0:
		return false
	pr["xp"] = mini(int(pr.get("xp", 0)), MAX_XP)
	pr["flagship_xp"] = clampi(int(pr.get("flagship_xp", 0)), 0, MAX_XP)
	if typeof(pr.get("mastery")) == TYPE_DICTIONARY:
		for key: Variant in pr["mastery"]:
			pr["mastery"][key] = clampi(int(pr["mastery"][key]), 0, MAX_XP)
	rec.prog.from_dict(pr)
	rec.cash = clampi(int(d.get("cash", 0)), 0, MAX_XP)
	rec.combos = clampi(int(d.get("combos", 0)), 0, MAX_XP)
	rec.best_combo = clampi(int(d.get("best_combo", 0)), 0, MAX_XP)
	rec.first_seen = maxi(int(d.get("first_seen", rec.first_seen)), 0)
	rec.visits = clampi(int(d.get("visits", 0)), 0, MAX_XP)
	rec.first_visit = false
	return true


## Books one VALIDATED combo. The discipline split is rebuilt from the stunt
## list (the wire carries no breakdown): each listed stunt weighs in with its
## base XP, per-second stunts with base XP x their share of the duration.
func apply_combo(rec: Record, xp: int, cash: int, stunt_ids: Array, duration_s: float, bike_tier: int) -> void:
	xp = clampi(xp, 0, MAX_XP - rec.prog.xp_total)
	rec.cash = mini(rec.cash + maxi(cash, 0), MAX_XP)
	rec.combos = mini(rec.combos + 1, MAX_XP)
	rec.best_combo = maxi(rec.best_combo, xp)
	if xp > 0:
		rec.prog.add_xp(xp, discipline_split(xp, stunt_ids, duration_s), bike_tier == tuning.flagship_tier)
	if not rec.hex.is_empty():
		_dirty[rec.hex] = rec


## { discipline: xp } adding up to at most `xp`.
func discipline_split(xp: int, stunt_ids: Array, duration_s: float) -> Dictionary:
	var weights := {}
	var per_second := 0
	var defs: Array[StuntDefinition] = []
	for raw: Variant in stunt_ids:
		var def := catalog.def_for_event(StringName(str(raw)))
		if def != null:
			defs.append(def)
			if def.per_second:
				per_second += 1
	var total := 0.0
	for def in defs:
		var disc: StringName = tuning.discipline_of.get(def.category, &"")
		if disc == &"":
			continue
		var w := def.base_xp * (maxf(duration_s, 1.0) / per_second if def.per_second else 1.0)
		weights[disc] = float(weights.get(disc, 0.0)) + w
		total += w
	var out := {}
	if total > 0.0:
		for disc: StringName in weights:
			out[disc] = int(floor(xp * float(weights[disc]) / total))
	return out


## Bit i set = NetProtocol.TITLE_IDS[i] is unlocked in this ledger.
static func title_mask(prog: RiderProgression) -> int:
	var mask := 0
	for id: StringName in prog.titles:
		var i := NetProtocol.TITLE_IDS.find(id)
		if i > 0:
			mask |= 1 << i
	return mask


## The MSG_PROGRESSION payload of a record.
static func to_wire(rec: Record) -> Dictionary:
	var m: Array = []
	for d: StringName in RiderProgression.DISCIPLINES:
		m.append(int(rec.prog.mastery_xp.get(d, 0)))
	return {"persisted": not rec.hex.is_empty(), "first_visit": rec.first_visit, "xp": rec.prog.xp_total,
		"level": rec.prog.level, "cash": rec.cash, "combos": rec.combos, "best_combo": rec.best_combo,
		"mastery": m, "flagship_xp": rec.prog.flagship_xp, "titles": title_mask(rec.prog)}


func to_json(rec: Record) -> String:
	var pr := rec.prog.to_dict()
	pr.erase("active_title")           # the active title is the client's choice, not the ledger's
	return JSON.stringify({"version": VERSION, "id": rec.hex,
		"name": rec.name.substr(0, NetProtocol.MAX_NAME_BYTES), "first_seen": rec.first_seen,
		"last_seen": rec.last_seen, "visits": rec.visits, "cash": rec.cash, "combos": rec.combos,
		"best_combo": rec.best_combo, "level": rec.prog.level, "progression": pr}, "\t")


## Writes one record atomically. False on I/O error or when it would exceed
## MAX_FILE_BYTES (cannot happen with clamped numbers; checked all the same).
func save_player(rec: Record) -> bool:
	var p := path_of(rec.hex)
	if p.is_empty():
		return false
	var text := to_json(rec)
	if text.to_utf8_buffer().size() > MAX_FILE_BYTES:
		ServerLog.warn("progress_too_large", {"file": rec.hex + ".json", "bytes": text.length()})
		return false
	var tmp := p + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(text)
	f.close()
	if DirAccess.rename_absolute(tmp, p) != OK:
		DirAccess.remove_absolute(tmp)
		return false
	saved += 1
	return true


## The record changed outside apply_combo() (last_seen on leave).
func mark(rec: Record) -> void:
	if rec != null and not rec.hex.is_empty():
		_dirty[rec.hex] = rec


func has_dirty() -> bool:
	return not _dirty.is_empty()


## Saves every record touched since the last call (join, combo, leave).
func save_dirty() -> int:
	var n := 0
	for hex: String in _dirty.keys():
		if save_player(_dirty[hex]):
			n += 1
		_dirty.erase(hex)
	return n
