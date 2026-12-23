class_name PoliceRoadblock
extends PoliceUnit
## One parked car of a roadblock (NPC_ROADBLOCK). Static, lights on; it still
## senses (a witness) and counts for the bust rules. Placed and removed by the
## PursuitCoordinator.

var block_index := -1


func _tick(_dt: float, _world: NpcWorld) -> void:
	if on_duty:
		v = 0.0
		lights = true
		_write()
