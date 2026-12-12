extends SceneTree
## Check the production GPU grid against direct sphere tests. Pass
## -- --bench-grid to time batches of synchronized grid rebuilds too.

const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const Shaders := Effect.SHADERS
const CELLS := Shaders.MAX_LAMP_CELLS

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		printerr("CHECK FAIL no rendering device for lamp grid")
		quit(1)
		return
	var reference := {}
	var ok := _probe(rd, 512, reference) and _probe(rd, 513, reference) and _probe(rd, 64, reference)
	rd.free()
	if ok: print("CHECKS passed")
	quit(0 if ok else 1)

func _probe(rd: RenderingDevice, capacity: int, reference: Dictionary) -> bool:
	var source := RDShaderSource.new()
	source.source_compute = Shaders.sources({"lights": capacity}).lamps
	var code := rd.shader_compile_spirv_from_source(source)
	if not code.compile_error_compute.is_empty():
		printerr("CHECK FAIL lamp grid ", code.compile_error_compute)
		return false
	var shader := rd.shader_create_from_spirv(code)
	var pipeline := rd.compute_pipeline_create(shader)
	var lights := rd.storage_buffer_create(capacity * 64)
	var output := rd.storage_buffer_create(48 + CELLS * ((capacity + 31) / 32) * 4)
	var bindings := rd.uniform_set_create([Effect._storage(0, lights), Effect._storage(1, output)], shader, 0)
	var bench := "--bench-grid" in OS.get_cmdline_user_args()
	var rng := RandomNumberGenerator.new()
	rng.seed = 48192
	var ok := true
	if bench: print("MEASURE grid budget ", capacity)
	for count: int in [5, 16, 31, 32, 33, 48, 64, 65, 96, 160, 257, 17, 6, 7, 8, 512, 513]:
		if count > capacity: break
		var rows := PackedVector4Array()
		rows.resize(count * 4)
		for i in count:
			var p := Vector3(rng.randf_range(-40, 40), rng.randf_range(-6, 6), rng.randf_range(-80, 80))
			if count == 17: p = Vector3(i * 500, 0, 0)
			if count == 5: p = Vector3.ZERO
			rows[i * 4] = Vector4(p.x, p.y, p.z, 0.1)
			rows[i * 4 + 1] = Vector4(2, 1, 0, rng.randf_range(0.5, 14))
			if count == 6:
				# At this scale a reconstructed edge can be ~0.004 away
				# from the point assigned to the cell by the trace shader.
				var x := [-44434.62109375, 49295.16015625, 32910.828125, 0.0, 0.0, 0.0]
				rows[i * 4] = Vector4(x[i], 0, 0, 0.1)
				rows[i * 4 + 1].w = 0.251
			if count == 7:
				rows[i * 4] = Vector4(33554432, i, 0, 0.1)
				rows[i * 4 + 1].w = 0.25
			if count == 8:
				rows[i * 4] = Vector4((i % 2) * 1e10, (i / 2 % 2) * 1e10, 0, 0.1)
				rows[i * 4 + 1].w = 0.25
		var bytes := rows.to_byte_array()
		rd.buffer_update(lights, 0, bytes.size(), bytes)
		var push := PackedInt32Array([count, 0, 0, 0]).to_byte_array()
		var times := []
		var repeats := 128 if bench else 1
		for trial in (10 if bench else 1):
			var list := rd.compute_list_begin()
			rd.compute_list_bind_compute_pipeline(list, pipeline)
			rd.compute_list_bind_uniform_set(list, bindings, 0)
			rd.compute_list_set_push_constant(list, push, push.size())
			for j in repeats:
				if j > 0: rd.compute_list_add_barrier(list)
				rd.compute_list_dispatch(list, CELLS / 64, 1, 1)
			rd.compute_list_end()
			var start := Time.get_ticks_usec()
			rd.submit()
			rd.sync()
			times.append(float(Time.get_ticks_usec() - start) / repeats)
		var grid := rd.buffer_get_data(output)
		if not _check(rows, grid, count, rng):
			printerr("CHECK FAIL lamp grid with ", count, " lamps")
			ok = false
			continue
		var used := grid.decode_u32(32) * grid.decode_u32(36) * grid.decode_u32(40)
		var active := grid.slice(0, 48 + used * ((count + 31) / 32) * 4)
		if reference.has(count) and reference[count] != active:
			printerr("CHECK FAIL shared and direct grid differ with ", count, " lamps")
			ok = false
		reference[count] = active
		if bench:
			times.sort()
			print("MEASURE grid %d lamps, %d cells, %.3f us, hash %d" % [count, used,
				(times[4] + times[5]) * 0.5, hash(active)])
	for rid: RID in [bindings, pipeline, shader, output, lights]: rd.free_rid(rid)
	return ok

func _check(rows: PackedVector4Array, grid: PackedByteArray, count: int, rng: RandomNumberGenerator) -> bool:
	var low := Vector3(grid.decode_float(0), grid.decode_float(4), grid.decode_float(8))
	var scale := Vector3(grid.decode_float(16), grid.decode_float(20), grid.decode_float(24))
	var size := Vector3i(grid.decode_u32(32), grid.decode_u32(36), grid.decode_u32(40))
	if size[size.min_axis_index()] <= 0 or size.x * size.y * size.z > CELLS: return false
	if not scale.is_finite() or scale[scale.min_axis_index()] <= 0: return false
	var words := (count + 31) / 32
	if count % 32 != 0:
		for i in size.x * size.y * size.z:
			var last := grid.decode_u32(48 + ((i + 1) * words - 1) * 4)
			if (last >> (count % 32)) != 0: return false
	for sample in 3 * count:
		var i := sample / 3
		var lamp := rows[i * 4]
		var p := Vector3(lamp.x, lamp.y, lamp.z)
		if sample % 3 != 0:
			var direction := Vector3(rng.randfn(), rng.randfn(), rng.randfn()).normalized()
			p += direction * rows[i * 4 + 1].w * 0.9999
		if count == 6 and sample == 7: p = Vector3(32911.078125, 0, 0)
		var cell := Vector3i((p - low) * scale).clamp(Vector3i.ZERO, size - Vector3i.ONE)
		var index := (cell.z * size.y + cell.y) * size.x + cell.x
		var bits := grid.decode_u32(48 + (index * words + i / 32) * 4)
		if (bits & (1 << (i % 32))) == 0: return false
		# In the long strip each lamp is separated by over 60 cells.
		if count == 17 and bits != 1 << i: return false
	return true
