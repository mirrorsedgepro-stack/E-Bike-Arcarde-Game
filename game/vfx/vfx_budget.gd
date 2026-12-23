class_name VfxBudget
extends RefCounted
## Central particle budget arbiter.
##
## Every effect owns one Slot and states a `demand` (live particles it would
## like). arbitrate() hands the global cap out in priority order, so when the
## cap is exceeded the LOWEST priority slots lose their grant first. Each slot
## then scales its emitters' `amount_ratio` by `grant`.
##
## `live` is an estimate of particles actually alive on the GPU. Lowering
## amount_ratio does not kill particles that already exist, so a shed slot
## keeps counting against the cap while it drains (linearly over its lifetime,
## which is exact for a step change of a steady emitter), a one-shot burst
## counts in full until its lifetime is over, and a rising slot may only grow
## into the headroom that is really free. That makes `total_live <= cap` an
## invariant rather than a hope.

class Slot:
	extends RefCounted
	var name: StringName = &""
	var priority := 0          ## higher = more important
	var max_particles := 0     ## sum of the slot's emitter amounts
	var lifetime := 1.0        ## longest particle lifetime in the slot, seconds
	var max_share := 1.0       ## max fraction of the global cap this slot may hold
	var demand := 0.0          ## requested steady-state live particles (set by owner)
	var target := 0.0          ## granted steady-state live particles
	var live := 0.0            ## estimated particles alive right now (flow + burst)
	var flow := 0.0            ## ... from continuous emission
	var burst := 0.0           ## ... from one-shot bursts
	var burst_left := 0.0      ## seconds until the burst particles are gone
	var drain_rate := 0.0      ## particles/s the flow is currently dying off at
	var grant := 0.0           ## target / demand, 0..1: multiply amount_ratio by this

const CAP_MIN := 1500
const CAP_MAX := 3000

var cap := 2200:
	set(v):
		cap = clampi(v, CAP_MIN, CAP_MAX)
var total_live := 0.0
var slots: Array[Slot] = []     ## sorted by priority, highest first


func add_slot(slot_name: StringName, priority: int, max_particles: int, lifetime: float, max_share: float = 1.0) -> Slot:
	var s := Slot.new()
	s.name = slot_name
	s.priority = priority
	s.max_particles = max_particles
	s.lifetime = maxf(lifetime, 0.05)
	s.max_share = clampf(max_share, 0.01, 1.0)
	var at := slots.size()
	for i: int in slots.size():
		if slots[i].priority < priority:
			at = i
			break
	slots.insert(at, s)
	return s


func remove_slot(s: Slot) -> void:
	slots.erase(s)


func arbitrate(dt: float) -> void:
	var cap_f := float(cap)
	# Pass 1: ideal grants, highest priority first.
	var remaining := cap_f
	for s: Slot in slots:
		var want := minf(s.demand, minf(float(s.max_particles), s.max_share * cap_f))
		s.target = clampf(want, 0.0, remaining)
		remaining -= s.target
	# Pass 2: bursts expire; slots above their grant drain.
	var total := 0.0
	for s: Slot in slots:
		if s.burst > 0.0:
			s.burst_left -= dt
			if s.burst_left <= 0.0:
				s.burst = 0.0
		if s.flow > s.target:
			s.drain_rate = maxf(s.drain_rate, (s.flow - s.target) / s.lifetime)
			s.flow = maxf(s.target, s.flow - s.drain_rate * dt)
		else:
			s.drain_rate = 0.0
		total += s.flow + s.burst
	# Pass 3: slots below their grant grow, highest priority first, but only
	# into headroom that draining slots have actually released.
	for s: Slot in slots:
		if s.target > s.flow:
			var allowed := minf(s.target, s.flow + maxf(0.0, cap_f - total))
			s.target = allowed
			var grown := minf(allowed, s.flow + float(s.max_particles) * dt / s.lifetime)
			total += grown - s.flow
			s.flow = grown
		s.live = s.flow + s.burst
		s.grant = clampf(s.target / s.demand, 0.0, 1.0) if s.demand > 0.001 else 0.0
	total_live = total


## One-shot bursts (landing ring): returns how many particles may be spawned
## right now. They are booked as live immediately, for one full lifetime.
func request_burst(s: Slot, count: float) -> float:
	var granted := minf(count, float(s.max_particles) - s.burst)
	granted = clampf(granted, 0.0, maxf(0.0, float(cap) - total_live))
	if granted <= 0.0:
		return 0.0
	s.burst += granted
	s.burst_left = s.lifetime
	s.live = s.flow + s.burst
	total_live += granted
	return granted
