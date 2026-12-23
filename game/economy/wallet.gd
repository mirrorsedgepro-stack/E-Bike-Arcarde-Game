extends Node
## Autoload `Wallet`: the player's banked cash. Unbanked combo / pursuit money
## lives in the scoring systems and only arrives here through deposit().

signal cash_changed(cash: int, delta: int, reason: String)

const SECTION := "wallet"
const STARTING_CASH := 500

var cash: int = STARTING_CASH
var lifetime_earned: int = 0


func _ready() -> void:
	SaveGame.loaded.connect(_load)
	_load()


func deposit(amount: int, reason: String = "") -> void:
	if amount <= 0:
		return
	cash += amount
	lifetime_earned += amount
	_store()
	cash_changed.emit(cash, amount, reason)


func can_afford(amount: int) -> bool:
	return amount <= cash


## Returns false (and changes nothing) when the player cannot afford it.
func spend(amount: int, reason: String = "") -> bool:
	if amount < 0 or amount > cash:
		return false
	cash -= amount
	_store()
	cash_changed.emit(cash, -amount, reason)
	return true


func _load() -> void:
	var s := SaveGame.get_section(SECTION)
	cash = int(s.get("cash", STARTING_CASH))
	lifetime_earned = int(s.get("lifetime_earned", 0))


func _store() -> void:
	var s := SaveGame.get_section(SECTION)
	s["cash"] = cash
	s["lifetime_earned"] = lifetime_earned
	SaveGame.mark_dirty()
