extends SceneTree
## godot --headless --path game -s res://world/hero_spots/export_hero_rails.gd
## Writes hero_rails.json: the hero zones' rails in global coordinates, in the
## chunk rail JSON's record format, for tools/extract_oran_park_rails.py.


func _init() -> void:
	var rails: Array = []
	for rec: Dictionary in HeroSpots.records():
		rails.append(RailCatalog.record_to_json(rec))
	var doc := {"schema": 1, "generated_by": "res://world/hero_spots/export_hero_rails.gd", "rails": rails}
	var path := ProjectSettings.globalize_path(HeroSpots.RAILS_PATH)
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(doc, "", false) + "\n")
	f.close()
	print("hero rails: %d rails from %d sites -> %s" % [rails.size(), HeroSpots.sites().size(), path])
	quit(0)
