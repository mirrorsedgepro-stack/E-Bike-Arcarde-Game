class_name MouseCapture
extends RefCounted
## The one owner of Input.mouse_mode. Nothing else in the game sets it.
##
## It is a request stack, re-evaluated every frame by the InputDeviceManager
## autoload:
##   * gameplay asks for the pointer to be CAPTURED (riding, drone cam);
##   * every menu / screen asks for it to be VISIBLE while it is open;
##   * any live VISIBLE request beats every CAPTURED request;
##   * no requests, no window focus, or a headless run = VISIBLE.
## A request is (owner, kind, optional condition). Requests whose owner was
## freed, or whose condition is false, simply do not count - so a screen that
## forgets to release (or is freed while open) cannot leave the cursor stuck.
##
##   MouseCapture.watch_menu(self, is_open)          # in a menu's _ready()
##   var id := MouseCapture.capture(self, func(): return riding)
##   MouseCapture.release(id)
##
## The static helpers find the autoload; without it (script-run tests) they
## do nothing.

const VISIBLE := 0
const CAPTURED := 1
## Like CAPTURED but still counts while the tree is paused (photo / drone cam
## pauses the game and keeps the pointer).
const CAPTURED_PAUSED := 2

## Applied mode (VISIBLE / CAPTURED) after the last evaluate().
var mode := VISIBLE
## False (headless, tests): the stack is tracked but Input.mouse_mode is not touched.
var apply_to_os := true
## Window focus; without it nothing is captured.
var focused := true
## Tree paused: plain CAPTURED requests do not count (a paused game shows the
## pointer even if no menu asked for it).
var paused := false
## Counts real Input.mouse_mode changes (tests / diagnostics).
var os_changes := 0

var _requests: Array[Dictionary] = []
var _next_id := 1


func request(owner: Object, kind: int, condition: Callable = Callable()) -> int:
	var id := _next_id
	_next_id += 1
	_requests.append({"id": id, "owner": weakref(owner) if owner != null else null,
			"owned": owner != null, "kind": kind, "cond": condition})
	return id


func release(id: int) -> void:
	for i in _requests.size():
		if int(_requests[i].id) == id:
			_requests.remove_at(i)
			return


func release_owner(owner: Object) -> void:
	for i in range(_requests.size() - 1, -1, -1):
		var ref: WeakRef = _requests[i].owner
		if ref != null and ref.get_ref() == owner:
			_requests.remove_at(i)


func request_count() -> int:
	return _requests.size()


## What the stack asks for right now (ignoring focus / headless).
func wanted() -> int:
	var want_capture := false
	for i in range(_requests.size() - 1, -1, -1):
		var r: Dictionary = _requests[i]
		if bool(r.owned):
			var ref: WeakRef = r.owner
			var obj: Object = ref.get_ref() if ref != null else null
			if obj == null or (obj is Node and (obj as Node).is_queued_for_deletion()):
				_requests.remove_at(i)        # owner is gone: the request dies with it
				continue
		var cond: Callable = r.cond
		if cond.is_valid() and not bool(cond.call()):
			continue
		if int(r.kind) == VISIBLE:
			return VISIBLE
		if int(r.kind) == CAPTURED and paused:
			continue
		want_capture = true
	return CAPTURED if want_capture else VISIBLE


## True while a live VISIBLE request exists (some menu is open).
func menu_open() -> bool:
	for r: Dictionary in _requests:
		if int(r.kind) != VISIBLE:
			continue
		var ref: WeakRef = r.owner
		if bool(r.owned) and (ref == null or ref.get_ref() == null):
			continue
		var cond: Callable = r.cond
		if not cond.is_valid() or bool(cond.call()):
			return true
	return false


## Recomputes the mode and applies it when it changed. Returns the mode.
func evaluate() -> int:
	var want := wanted() if focused else VISIBLE
	mode = want
	if apply_to_os:
		var os_mode := Input.MOUSE_MODE_CAPTURED if want == CAPTURED else Input.MOUSE_MODE_VISIBLE
		if Input.mouse_mode != os_mode:
			Input.mouse_mode = os_mode
			os_changes += 1
	return mode


## Esc / focus loss: drop to VISIBLE right now, whatever the stack says. The
## next evaluate() decides again (by then the pause menu holds a request).
func force_visible() -> void:
	mode = VISIBLE
	if apply_to_os and Input.mouse_mode != Input.MOUSE_MODE_VISIBLE:
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		os_changes += 1


# ---------------------------------------------------------------- helpers ---

static func instance() -> MouseCapture:
	var loop := Engine.get_main_loop() as SceneTree
	if loop == null or loop.root == null:
		return null
	var mgr := loop.root.get_node_or_null(^"InputDeviceManager")
	return mgr.get(&"mouse") as MouseCapture if mgr != null else null


## A menu: the pointer is VISIBLE while `is_open` returns true.
static func watch_menu(owner: Object, is_open: Callable) -> int:
	var m := instance()
	return m.request(owner, VISIBLE, is_open) if m != null else 0


## Gameplay: the pointer is CAPTURED while `active` returns true.
static func capture(owner: Object, active: Callable = Callable(), while_paused := false) -> int:
	var m := instance()
	return m.request(owner, CAPTURED_PAUSED if while_paused else CAPTURED, active) if m != null else 0


static func drop(id: int) -> void:
	var m := instance()
	if m != null and id != 0:
		m.release(id)
