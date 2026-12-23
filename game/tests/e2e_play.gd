extends SceneTree
## Entry point of the end-to-end play session (tests/e2e_play.sh). A main-loop
## script is compiled before the autoloads exist, so the player itself is a
## node (tests/e2e_player.gd) that is loaded once the tree is up.

func _initialize() -> void:
	_start.call_deferred()


func _start() -> void:
	var player: Node = (load("res://tests/e2e_player.gd") as GDScript).new()
	player.name = "E2EPlayer"
	root.add_child(player)
