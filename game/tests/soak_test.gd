extends SceneTree
## Entry point of the soak runs (tests/soak_test.sh). A main-loop script is
## compiled before the autoloads exist, so the runner is a node
## (tests/soak_runner.gd) loaded once the tree is up.

func _initialize() -> void:
	_start.call_deferred()


func _start() -> void:
	var runner: Node = (load("res://tests/soak_runner.gd") as GDScript).new()
	runner.name = "SoakRunner"
	root.add_child(runner)
