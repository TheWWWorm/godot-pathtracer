extends SceneTree
## Verify the GPU area distribution directly, including shared geometry.
## Pass -- --bench-glow to time synchronized batches of pose updates.

const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const MAX_TRIANGLES := 1025
const FIRST := 9
const TABLE := 65541 # independent of the mesh offset, exercising both halves

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		printerr("CHECK FAIL no rendering device for posed lights")
		quit(1)
		return
	var source := RDShaderSource.new()
	source.source_compute = Effect.SHADERS.POSED_GLOW
	var code := rd.shader_compile_spirv_from_source(source)
	if not code.compile_error_compute.is_empty():
		printerr("CHECK FAIL posed lights ", code.compile_error_compute)
		rd.free()
		quit(1)
		return
	var effect := Effect.new({"glows": true})
	var shader := rd.shader_create_from_spirv(code)
	effect._rd = rd
	effect._glow_shader = shader
	effect._glow_pipeline = rd.compute_pipeline_create(shader)
	effect._corners = rd.storage_buffer_create((FIRST + MAX_TRIANGLES * 3) * 12)
	effect._glows = rd.storage_buffer_create((TABLE + MAX_TRIANGLES + 1) * 8)
	effect._light_buffer = rd.storage_buffer_create(4 * 64)
	effect._light_count = 2
	var uniforms: Array[RDUniform] = [Effect._storage(0, effect._corners), Effect._storage(1, effect._light_buffer), Effect._storage(2, effect._glows)]
	effect._glow_set = rd.uniform_set_create(uniforms, shader, 0)
	var ok := _packing(rd)
	if not ok: printerr("CHECK FAIL fragmented emitter tables")
	var bench := "--bench-glow" in OS.get_cmdline_user_args()
	for count: int in [1, 2, 31, 64, 65, 257, 1024, 1025]:
		for collapsed: bool in [true, false]:
			if not _measure(effect, count, collapsed, bench and not collapsed):
				printerr("CHECK FAIL posed glow ", count, " collapsed ", collapsed)
				ok = false
	for rid: RID in [effect._glow_set, effect._glow_pipeline, shader, effect._corners, effect._glows, effect._light_buffer]:
		rd.free_rid(rid)
	effect._rd = null
	rd.free()
	if ok: print("CHECKS passed")
	quit(0 if ok else 1)

func _packing(rd: RenderingDevice) -> bool:
	# Reserve 32, 24 and 8 entries, then release the middle one.
	# A 36-entry table fits only after moving its remaining neighbours.
	var effect := Effect.new({"glows": true, "corners": 88 * 3})
	effect._rd = rd
	effect._glows = rd.storage_buffer_create(8)
	var ok := true
	var sizes := [32, 24, 8, 36]
	for id: int in [0, 2, 1]:
		var corners: int = sizes[id] * 3
		effect._slots[id] = {"index": id, "corner": effect._corner_ranges.allocate(corners),
			"corners": corners, "dynamic": false, "skin": {}, "blas": RID(), "vertex": 0, "vertices": 0}
	for id in 4:
		var count: int = sizes[id]
		if id == 3:
			effect._free_slot(1)
			ok = ok and effect._glow_ranges.used == 40 and effect._glow_storage == 64
			effect._slots[id] = {"index": id, "corner": effect._corner_ranges.allocate(count * 3),
				"corners": count * 3, "dynamic": false, "skin": {}, "blas": RID(), "vertex": 0, "vertices": 0}
		var data := PackedByteArray()
		data.resize(count * 8)
		data.fill(id + 1)
		effect._glow(["glow", id, data, 1.0, AABB()])
	rd.submit()
	rd.sync()
	var bytes := rd.buffer_get_data(effect._glows)
	ok = ok and bytes.size() == 88 * 8 and effect._glow_ranges.used == 76
	for id: int in [0, 2, 3]:
		var slot: Dictionary = effect._slots[id]
		var start: int = slot.glow_start * 8
		for i in slot.corners / 3 * 8:
			if bytes[start + i] != id + 1: ok = false
	effect._clear_scene()
	rd.free_rid(effect._glows)
	effect._rd = null
	return ok and effect._glow_ranges.used == 0

func _measure(effect: Effect, count: int, collapsed: bool, bench: bool) -> bool:
	var rd := effect._rd
	var vertices := PackedVector3Array()
	var areas := PackedFloat32Array()
	var total := 0.0
	var stretched := 0.0
	for i in count:
		var area := 0.0 if collapsed or i % 7 == 6 else (1.0 if i == 0 else (i % 5 + 1) / 256.0)
		areas.append(area)
		total += area
		stretched += area * (6 if i % 2 == 0 else 10)
		vertices.append(Vector3.ZERO)
		vertices.append(Vector3.RIGHT * 2.0)
		vertices.append((Vector3.UP if i % 2 == 0 else Vector3.BACK) * area)
	rd.buffer_update(effect._corners, FIRST * 12, vertices.size() * 12, vertices.to_byte_array())
	var rows := PackedVector4Array()
	rows.resize(16)
	for i in 2:
		rows[i * 4 + 3] = Vector4(0, 2 + i, 5, -1)
		rows[8 + i * 4] = Vector4(1 + i, 0, 0, 7)
		rows[9 + i * 4] = Vector4(0, 1 + 2 * i, 0, 0)
		rows[10 + i * 4] = Vector4(0, 0, 1 + 4 * i, 0)
		rows[11 + i * 4] = Vector4(TABLE & 65535, TABLE >> 16, 0, 0)
	rd.buffer_update(effect._light_buffer, 0, 256, rows.to_byte_array())
	rd.buffer_clear(effect._glows, (TABLE - 1) * 8, (count + 2) * 8)
	effect._posed_glows.assign([Vector3i(FIRST, count, 0), Vector3i(FIRST, count, 1)])
	var times := []
	var repeats := 64 if bench else 1
	for trial in (7 if bench else 1):
		for j in repeats:
			effect._posed_tables.clear()
			effect._measure_glows()
		var start := Time.get_ticks_usec()
		rd.submit()
		rd.sync()
		times.append(float(Time.get_ticks_usec() - start) / repeats)
	if bench:
		times.sort()
		print("MEASURE posed light %d triangles, two instances, %.3f us" % [count, times[3]])
	rows = rd.buffer_get_data(effect._light_buffer).to_vector4_array()
	if rows[2].z != total or rows[6].z != stretched or rows[0].x != 8 or rows[4].x != 9: return false
	var table := rd.buffer_get_data(effect._glows, (TABLE - 1) * 8, (count + 2) * 8).to_vector2_array()
	var start := 1
	if table[start - 1] != Vector2.ZERO or table[start + count] != Vector2.ZERO: return false
	if count > 1024 or collapsed: return rows[3].x == 0 and rows[7].x == 0
	if rows[3].x != total or rows[7].x != total: return false
	var previous := 0.0
	for i in count:
		var bin := table[start + i]
		if not bin.is_finite() or bin.x < previous or bin.x > count or floorf(bin.y) != bin.y: return false
		if absf((bin.x - previous) / count - areas[i] / total) > 0.00001: return false
		var lo := int(bin.y) & 1023
		var hi := int(bin.y) >> 10
		if lo > hi or hi >= count or (lo > 0 and table[start + lo - 1].x > i): return false
		if table[start + lo].x <= i or table[start + hi].x < i + 1: return false
		previous = bin.x
	return previous == count
