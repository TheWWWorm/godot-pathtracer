extends RefCounted
## First-fit ranges of a fixed-size buffer (vertices, corners). Freed ranges
## merge with their free neighbours, and a range ending at the top lowers it,
## so a scene whose objects come and go keeps reusing the same space.
##
## Origin: Demiurges (ELPathTracing.Ranges). Apache-2.0.

var capacity := 0
## Units held by live ranges.
var used := 0
## The end of the highest live range.
var high := 0
var _holes: Array[Vector2i] = []   # free [start, size] below `high`, by start

func _init(units: int) -> void:
	capacity = units

func clear() -> void:
	used = 0
	high = 0
	_holes.clear()

## The start of `size` free units, or -1 when no free run is that long.
func allocate(size: int) -> int:
	if size <= 0: return 0
	for i in _holes.size():
		var hole := _holes[i]
		if hole.y < size: continue
		if hole.y == size: _holes.remove_at(i)
		else: _holes[i] = Vector2i(hole.x + size, hole.y - size)
		used += size
		return hole.x
	if high + size > capacity: return -1
	var start := high
	high += size
	used += size
	return start

func release(start: int, size: int) -> void:
	if size <= 0: return
	used -= size
	var at := 0
	while at < _holes.size() and _holes[at].x < start: at += 1
	var hole := Vector2i(start, size)
	# Merge with the free run after it, then the one before it.
	if at < _holes.size() and hole.x + hole.y == _holes[at].x:
		hole.y += _holes[at].y
		_holes.remove_at(at)
	if at > 0 and _holes[at - 1].x + _holes[at - 1].y == hole.x:
		at -= 1
		hole = Vector2i(_holes[at].x, _holes[at].y + hole.y)
		_holes.remove_at(at)
	if hole.x + hole.y >= high: high = hole.x
	else: _holes.insert(at, hole)

## Whether `size` more units would fit once the live ranges were packed.
func fits_packed(size: int) -> bool:
	return used + size <= capacity

func largest_free() -> int:
	var best := capacity - high
	for hole in _holes: best = maxi(best, hole.y)
	return best

func report() -> Dictionary:
	return {"used": used, "allocated": high, "capacity": capacity, "holes": _holes.size()}
