class_name GlbGeometry
extends RefCounted
## Minimal reader of the triangle geometry in the map's .glb files, for
## COLLISION: positions and indices straight from the binary chunk, with the
## material's name and its glTF `extras` (collision, surface).
##
## Why not the imported meshes: reading vertex data back from a GPU mesh
## (Mesh.get_faces(), surface_get_arrays()) is a synchronous RenderingServer
## call, which from a worker thread stalls until the main thread's next sync
## point (and deadlocks a blocking load). This reader touches no server, needs
## no Godot import, and so also works on the headless server.
##
## Supports what the Oran Park pipeline writes: one buffer, float32 VEC3
## positions, uint16 / uint32 indices, triangle lists, no node transforms.


## [{name, material, surface (-1 = none), collision, verts: PackedVector3Array, indices: PackedInt32Array}]
static func read(path: String) -> Array:
	var out: Array = []
	if not FileAccess.file_exists(path):
		return out
	var b := FileAccess.get_file_as_bytes(path)
	if b.size() < 28 or b.decode_u32(0) != 0x46546C67:          # "glTF"
		return out
	var json_len := b.decode_u32(12)
	var doc: Variant = JSON.parse_string(b.slice(20, 20 + json_len).get_string_from_utf8())
	if typeof(doc) != TYPE_DICTIONARY:
		return out
	var bin_at := 20 + json_len + 8
	if bin_at > b.size():
		return out
	var accessors: Array = doc.get("accessors", [])
	var views: Array = doc.get("bufferViews", [])
	var materials: Array = doc.get("materials", [])
	for mesh: Dictionary in doc.get("meshes", []):
		for prim: Dictionary in mesh.get("primitives", []):
			if int(prim.get("mode", 4)) != 4 or not prim.has("indices"):
				continue
			var attrs: Dictionary = prim.get("attributes", {})
			if not attrs.has("POSITION"):
				continue
			var pa: Dictionary = accessors[int(attrs["POSITION"])]
			var ia: Dictionary = accessors[int(prim["indices"])]
			if int(pa.get("componentType", 0)) != 5126:
				continue
			var pv: Dictionary = views[int(pa["bufferView"])]
			var iv: Dictionary = views[int(ia["bufferView"])]
			if int(pv.get("byteStride", 12)) != 12:
				continue
			var p0 := bin_at + int(pv.get("byteOffset", 0)) + int(pa.get("byteOffset", 0))
			var verts := b.slice(p0, p0 + int(pa["count"]) * 12).to_vector3_array()
			var i0 := bin_at + int(iv.get("byteOffset", 0)) + int(ia.get("byteOffset", 0))
			var n := int(ia["count"])
			var indices := PackedInt32Array()
			match int(ia.get("componentType", 0)):
				5125:
					indices = b.slice(i0, i0 + n * 4).to_int32_array()
				5123:
					indices.resize(n)
					for k in n:
						indices[k] = b.decode_u16(i0 + k * 2)
				_:
					continue
			var row := {"name": String(mesh.get("name", "")), "material": "", "surface": -1, "collision": true,
				"verts": verts, "indices": indices}
			if prim.has("material"):
				var m: Dictionary = materials[int(prim["material"])]
				row["material"] = String(m.get("name", ""))
				var extras: Dictionary = m.get("extras", {})
				row["collision"] = bool(extras.get("collision", false))
				row["surface"] = int(extras.get("surface", -1)) if row["collision"] else -1
			out.append(row)
	return out
