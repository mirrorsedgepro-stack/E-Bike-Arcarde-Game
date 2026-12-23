class_name SpotPieceStore
extends RefCounted
## Spot Builder pieces on the server (protocol 5, docs/NETWORK.md 12f): what
## the players have placed on the loaded map, the rules a new piece must pass,
## and the per-map file they are kept in.
##
## One map is in memory at a time (the loaded one). Per map:
##   <dir>/<map id>.json   { version, next_id, pieces: [ { id, type, owner, addr, name, pos, rot, t } ] }
## `type` is stored as the piece's string id (the wire index may be renumbered
## by a later protocol), `owner` is the placing player's stable id (hex, ""
## for an anonymous player), `addr` their LAN address at the time.
##
## Authority: a client only ASKS (SPOT_PIECE_ADD / _REMOVE). The server decides
## from its own state: the rider's last validated position, the other riders'
## positions, the pieces already there. Nothing a client sends is stored
## unchecked, and nothing is drawn on the other clients except one of the
## allow-listed pieces at a checked transform.

const P := preload("res://net/net_protocol.gd")
const VERSION := 1


class Piece:
	extends RefCounted
	var id := 0
	var type := 0                  ## P.SPOT_PIECE_IDS index
	var owner := ""                ## player uid hex, "" = anonymous
	var addr := ""
	var name := ""
	var pos := Vector3.ZERO        ## global metres
	var rot := Quaternion.IDENTITY
	var placed := 0                ## unix time


var enabled := true
var per_player := 16
var per_map := 96
## Directory of the per-map files; "" = memory only (tests).
var dir := ""
var map_id := ""
var pieces: Array[Piece] = []
var dirty := false
var next_id := 1
var stat_added := 0
var stat_removed := 0
var stat_refused := 0
var stat_evicted := 0
var _by_id: Dictionary = {}


func count() -> int:
	return pieces.size()


func get_piece(id: int) -> Piece:
	return _by_id.get(id)


func path_of(p_map: String) -> String:
	return dir.path_join(p_map.validate_filename() + ".json")


## Makes `p_map` the current map: saves the old one when dirty, then loads the
## new one's file. "" unloads. Returns the number of pieces now in memory.
func open_map(p_map: String) -> int:
	if dirty:
		save()
	pieces.clear()
	_by_id.clear()
	map_id = p_map
	next_id = 1
	dirty = false
	if p_map.is_empty() or dir.is_empty() or not FileAccess.file_exists(path_of(p_map)):
		return 0
	var json := JSON.new()
	if json.parse(FileAccess.get_file_as_string(path_of(p_map))) != OK or not (json.data is Dictionary):
		return 0
	var data: Dictionary = json.data
	var list: Variant = data.get("pieces")
	if not (list is Array):
		return 0
	for e: Variant in list:
		if not (e is Dictionary) or pieces.size() >= P.SPOT_PIECE_HARD_PER_MAP:
			continue
		var piece := _from_json(e)
		if piece != null and not _by_id.has(piece.id):
			pieces.append(piece)
			_by_id[piece.id] = piece
			next_id = maxi(next_id, piece.id + 1)
	var nid: Variant = data.get("next_id")
	if nid is float or nid is int:
		next_id = clampi(maxi(next_id, int(nid)), 1, 0x7FFFFFFF)
	return pieces.size()


# A stored row is checked like a received one: a hand-edited file cannot put
# an unknown type or a broken transform into the world.
func _from_json(e: Dictionary) -> Piece:
	var type := P.SPOT_PIECE_IDS.find(StringName(str(e.get("type", ""))))
	var pos: Variant = e.get("pos")
	var rot: Variant = e.get("rot")
	var id: Variant = e.get("id")
	if type < 0 or not (pos is Array) or (pos as Array).size() != 3 or not (rot is Array) or (rot as Array).size() != 4 \
			or not (id is float or id is int) or int(id) <= 0 or int(id) > 0x7FFFFFFF:
		return null
	for v: Variant in (pos as Array) + (rot as Array):
		if not (v is float or v is int) or not is_finite(float(v)):
			return null
	var piece := Piece.new()
	piece.id = int(id)
	piece.type = type
	piece.pos = Vector3(float(pos[0]), float(pos[1]), float(pos[2]))
	var q := Quaternion(float(rot[0]), float(rot[1]), float(rot[2]), float(rot[3]))
	if q.length_squared() < 0.5 or not _in_world(piece.pos):
		return null
	piece.rot = q.normalized()
	if (Basis(piece.rot) * Vector3.UP).y < P.SPOT_PIECE_MIN_UP:
		return null
	piece.owner = str(e.get("owner", "")).substr(0, 64)
	piece.addr = str(e.get("addr", "")).substr(0, 64)
	piece.name = NetReader.sanitize(str(e.get("name", "")), P.MAX_NAME_BYTES)
	var t: Variant = e.get("t")
	piece.placed = int(t) if (t is float or t is int) else 0
	return piece


func save() -> bool:
	if dir.is_empty() or map_id.is_empty():
		dirty = false
		return false
	DirAccess.make_dir_recursive_absolute(dir)
	var list: Array = []
	for piece: Piece in pieces:
		list.append({"id": piece.id, "type": String(P.SPOT_PIECE_IDS[piece.type]), "owner": piece.owner, "addr": piece.addr,
			"name": piece.name, "pos": [piece.pos.x, piece.pos.y, piece.pos.z],
			"rot": [piece.rot.x, piece.rot.y, piece.rot.z, piece.rot.w], "t": piece.placed})
	var tmp := path_of(map_id) + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify({"version": VERSION, "map": map_id, "next_id": next_id, "pieces": list}, "\t"))
	f.close()
	if DirAccess.rename_absolute(tmp, path_of(map_id)) != OK:
		return false
	dirty = false
	return true


static func _in_world(pos: Vector3) -> bool:
	return pos.is_finite() and pos.x >= P.WORLD_MIN and pos.x <= P.WORLD_MAX and pos.z >= P.WORLD_MIN \
			and pos.z <= P.WORLD_MAX and absf(pos.y) <= P.SPOT_PIECE_MAX_Y_M


## Loopback peers (tests, a client on the server machine) do not share one
## address cap; everybody else on the LAN is also counted per address, so a
## client cannot reset its share by inventing a new player id.
static func addr_counts(addr: String) -> bool:
	return not addr.is_empty() and not LanFilter.is_loopback(addr)


## How many pieces `owner` (uid hex) or `addr` already has here.
func owned(owner: String, addr: String) -> int:
	var by_owner := 0
	var by_addr := 0
	var use_addr := addr_counts(addr)
	for piece: Piece in pieces:
		if not owner.is_empty() and piece.owner == owner:
			by_owner += 1
		if use_addr and piece.addr == addr:
			by_addr += 1
		elif owner.is_empty() and not use_addr and piece.owner.is_empty() and piece.addr == addr:
			by_owner += 1          # anonymous on loopback: by address after all
	return maxi(by_owner, by_addr)


func is_owner(piece: Piece, owner: String, addr: String) -> bool:
	if not owner.is_empty() and piece.owner == owner:
		return true
	if addr_counts(addr) and piece.addr == addr:
		return true
	return owner.is_empty() and piece.owner.is_empty() and piece.addr == addr


## May this piece be placed? P.SPR_OK or the reason. `d` is a decoded
## SPOT_PIECE_ADD (type and transform are already range-checked by the
## decoder; they are checked again here because this is the gate).
##   has_pos / player_pos   the placing rider's last validated position
##   riders                 global positions of every rider with a state (the placer included)
##   ground_y               terrain height under the piece where the server has one, else NAN
##   connected              keys: uid hex and "addr:<address>" of everyone connected (their pieces are never evicted)
func check_add(d: Dictionary, has_map: bool, has_pos: bool, player_pos: Vector3, owner: String, addr: String,
		riders: Array, ground_y: float = NAN, connected: Dictionary = {}) -> int:
	if not enabled or per_player <= 0 or per_map <= 0:
		return P.SPR_DISABLED
	if not has_map:
		return P.SPR_NO_MAP
	if not has_pos:
		return P.SPR_NO_STATE
	var type := int(d.get("type", -1))
	var pos: Vector3 = d.get("pos", Vector3.INF)
	var rot: Quaternion = d.get("rot", Quaternion.IDENTITY)
	if type < 0 or type >= P.SPOT_PIECE_IDS.size() or not _in_world(pos) or not rot.is_finite():
		return P.SPR_BOUNDS
	if pos.distance_to(player_pos) > P.SPOT_PIECE_RANGE_M:
		return P.SPR_RANGE
	# Where the server knows the terrain: not buried, and no higher above it
	# than a roof or a bridge deck can be. Elsewhere the range check bounds it.
	if not is_nan(ground_y) and (pos.y < ground_y - 3.0 or pos.y > ground_y + 40.0):
		return P.SPR_BOUNDS
	if (Basis(rot.normalized()) * Vector3.UP).y < P.SPOT_PIECE_MIN_UP:
		return P.SPR_TILT
	for r: Vector3 in riders:
		var dx := r.x - pos.x
		var dz := r.z - pos.z
		if dx * dx + dz * dz < P.SPOT_PIECE_CLEAR_M * P.SPOT_PIECE_CLEAR_M and absf(r.y - pos.y) < 8.0:
			return P.SPR_TOO_CLOSE
	for piece: Piece in pieces:
		if piece.pos.distance_squared_to(pos) < P.SPOT_PIECE_MIN_GAP_M * P.SPOT_PIECE_MIN_GAP_M:
			return P.SPR_OVERLAP
	if owned(owner, addr) >= per_player:
		return P.SPR_PLAYER_CAP
	if pieces.size() >= per_map and _evictable(connected) == null:
		return P.SPR_MAP_CAP
	return P.SPR_OK


# The oldest piece whose owner is not connected (a full map makes room for the
# riders who are here), or null.
func _evictable(connected: Dictionary) -> Piece:
	var best: Piece = null
	for piece: Piece in pieces:
		if _connected_id(piece, connected) != 0:
			continue
		if best == null or piece.placed < best.placed or (piece.placed == best.placed and piece.id < best.id):
			best = piece
	return best


## Stores a piece that passed check_add(). Returns { piece, evicted: PackedInt64Array }.
func add(d: Dictionary, owner: String, addr: String, name: String, unix: int, connected: Dictionary = {}) -> Dictionary:
	var evicted := PackedInt64Array()
	while pieces.size() >= per_map:
		var old := _evictable(connected)
		if old == null:
			break
		_erase(old)
		evicted.append(old.id)
		stat_evicted += 1
	var piece := Piece.new()
	piece.id = next_id
	next_id = next_id + 1 if next_id < 0x7FFFFFFF else 1
	while _by_id.has(next_id):
		next_id = next_id + 1 if next_id < 0x7FFFFFFF else 1
	piece.type = int(d.type)
	piece.pos = d.pos
	piece.rot = (d.rot as Quaternion).normalized()
	piece.owner = owner
	piece.addr = addr
	piece.name = name
	piece.placed = unix
	pieces.append(piece)
	_by_id[piece.id] = piece
	dirty = true
	stat_added += 1
	return {"piece": piece, "evicted": evicted}


## P.SPR_OK when `id` was removed; SPR_UNKNOWN / SPR_NOT_OWNER otherwise.
func remove(id: int, owner: String, addr: String) -> int:
	if not enabled:
		return P.SPR_DISABLED
	var piece: Piece = _by_id.get(id)
	if piece == null:
		return P.SPR_UNKNOWN
	if not is_owner(piece, owner, addr):
		return P.SPR_NOT_OWNER
	_erase(piece)
	stat_removed += 1
	return P.SPR_OK


func _erase(piece: Piece) -> void:
	pieces.erase(piece)
	_by_id.erase(piece.id)
	dirty = true


## Removes everything on the current map; returns the ids.
func clear_map() -> PackedInt64Array:
	var ids := PackedInt64Array()
	for piece: Piece in pieces:
		ids.append(piece.id)
	if not ids.is_empty():
		pieces.clear()
		_by_id.clear()
		dirty = true
	return ids


## Wire rows ([{ id, owner, type, pos, rot }]) of the current map. `owner_ids`:
## uid hex / "addr:<address>" -> player id of the connected owner.
func rows(owner_ids: Dictionary) -> Array:
	var out: Array = []
	for piece: Piece in pieces:
		out.append(row(piece, owner_ids))
	return out


func row(piece: Piece, owner_ids: Dictionary) -> Dictionary:
	return {"id": piece.id, "owner": _connected_id(piece, owner_ids), "type": piece.type, "pos": piece.pos, "rot": piece.rot}


# Player id of the piece's owner if they are connected, else 0: by player id,
# or by address where an address identifies a machine (not loopback) or is
# all there is (an anonymous owner). The same rule as is_owner().
static func _connected_id(piece: Piece, owner_ids: Dictionary) -> int:
	if not piece.owner.is_empty() and owner_ids.has(piece.owner):
		return int(owner_ids[piece.owner])
	if piece.owner.is_empty() or addr_counts(piece.addr):
		return int(owner_ids.get("addr:" + piece.addr, 0))
	return 0
