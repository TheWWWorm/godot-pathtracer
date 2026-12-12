extends SceneTree
## Run real mesh data through the production GPU skin pass without a TLAS.
## Pass -- --bench-skin to measure uploads for a crowd sharing one mesh.

const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const Scene := preload("res://addons/godot_pathtracer/pt_scene.gd")
const VERTICES := 2049 # one lane active in the last workgroup

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		printerr("CHECK FAIL no rendering device for skinning")
		quit(1)
		return
	var source := RDShaderSource.new()
	source.source_compute = Effect.SHADERS.SKIN
	var code := rd.shader_compile_spirv_from_source(source)
	if not code.compile_error_compute.is_empty():
		printerr("CHECK FAIL skin shader ", code.compile_error_compute)
		rd.free()
		quit(1)
		return
	var effect := Effect.new()
	effect._rd = rd
	effect._skin_shader = rd.shader_create_from_spirv(code)
	effect._skin_pipeline = rd.compute_pipeline_create(effect._skin_shader)
	var bench := "--bench-skin" in OS.get_cmdline_user_args()
	var count := 128 if bench else 3
	effect._source = rd.storage_buffer_create(count * VERTICES * 12)
	var ok := true
	for stride: int in [4, 8]:
		if not _crowd(effect, count, stride, bench): ok = false
	for rid: RID in [effect._source, effect._skin_pipeline, effect._skin_shader]: rd.free_rid(rid)
	effect._rd = null
	rd.free()
	if ok: print("CHECKS passed")
	quit(0 if ok else 1)

func _mesh(stride: int) -> ArrayMesh:
	var vertices := PackedVector3Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	for i in VERTICES:
		vertices.append([Vector3.ZERO, Vector3.RIGHT, Vector3.UP][i % 3])
		for b in stride:
			bones.append(b)
			weights.append(1.0 / stride)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {},
		Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS if stride == 8 else 0)
	return mesh

func _crowd(effect: Effect, count: int, stride: int, bench: bool) -> bool:
	var rd := effect._rd
	var mesh := _mesh(stride)
	var scene := Scene.new(effect)
	var rest: PackedByteArray = Scene._arrays(mesh, 0).positions
	for id in count:
		effect._slots[id] = {"rest": rest, "vertex": id * VERTICES, "vertices": VERTICES, "skin": {}}
		scene.skin(id, mesh, 0, stride)
	var ops := scene.take_ops()
	var times := []
	var trials := 9 if bench else 1
	for trial in trials:
		var start := Time.get_ticks_usec()
		for op: Array in ops: effect._skin(op)
		times.append(Time.get_ticks_usec() - start)
		if trial + 1 < trials:
			for slot: Dictionary in effect._slots.values(): effect._free_skin(slot)
			rd.submit()
			rd.sync()
	var inputs := {}
	var matrices := {}
	for id in count:
		var buffers: Array = effect._slots[id].skin.inputs.buffers
		for i in 3: inputs[buffers[i]] = true
		matrices[effect._slots[id].skin.matrices] = true
		_pose(effect, id, stride, 2.0 * (id + 1))
	times.sort()
	print("MEASURE %d skins x %d vertices x %d weights, %d immutable buffers, %d private matrices, %d us CPU setup" %
		[count, VERTICES, stride, inputs.size(), matrices.size(), times[times.size() / 2]])
	effect._run_skins()
	rd.submit()
	rd.sync()
	var values := rd.buffer_get_data(effect._source).to_vector3_array()
	var ok := inputs.size() == 3 and matrices.size() == count
	for id in count:
		var expected := Vector3(0, 1, id + 1)
		if not values[(id + 1) * VERTICES - 1].is_equal_approx(expected): ok = false
	# A private blend changes only its own rest input. Rerun a neighbour
	# using the shared rest positions, then restore the first instance.
	var changed := rest.duplicate()
	changed.encode_float(0, 3.0)
	effect._skin_pose(0, changed)
	_pose(effect, 1, stride, 6.0)
	effect._run_skins()
	rd.submit()
	rd.sync()
	values = rd.buffer_get_data(effect._source).to_vector3_array()
	if not values[0].is_equal_approx(Vector3(3, 0, 1)) or not values[VERTICES].is_equal_approx(Vector3(0, 0, 3)): ok = false
	effect._skin_pose(0, PackedByteArray())
	effect._run_skins()
	rd.submit()
	rd.sync()
	var restored := rd.buffer_get_data(effect._source, 0, 12).to_vector3_array()[0]
	if effect._slots[0].skin.morph.is_valid() or not restored.is_equal_approx(Vector3.BACK): ok = false
	# Release the first instance, then change the last one's matrices.
	effect._free_skin(effect._slots[0])
	_pose(effect, count - 1, stride, -4.0)
	effect._run_skins()
	rd.submit()
	rd.sync()
	var last := rd.buffer_get_data(effect._source, (count - 1) * VERTICES * 12, 12).to_vector3_array()[0]
	if not last.is_equal_approx(Vector3(0, 0, -2)): ok = false
	# Reusing a mesh's weights with a different rest pose must not alias
	# another live surface. Old five-field operations still work.
	effect._slots[0].rest = changed
	effect._skin(ops[0])
	if inputs.has(effect._slots[0].skin.inputs.buffers[0]): ok = false
	effect._skin(ops[0].slice(0, 5))
	_pose(effect, 0, stride, 4.0)
	effect._run_skins()
	rd.submit()
	rd.sync()
	var custom := rd.buffer_get_data(effect._source, 0, 12).to_vector3_array()[0]
	if not custom.is_equal_approx(Vector3(3, 0, 2)): ok = false
	_pose(effect, 0, stride, 4.0)
	effect._skin(["skin", 0, PackedByteArray(), PackedByteArray(), 1])
	if effect._skin_dirty.has(0) or not effect._slots[0].skin.is_empty(): ok = false
	for slot: Dictionary in effect._slots.values(): effect._free_skin(slot)
	effect._slots.clear()
	if not effect._skin_inputs.is_empty(): ok = false
	if not ok: printerr("CHECK FAIL ", stride, " weights, first vertex ", values[0], ", survivor ", last)
	return ok

func _pose(effect: Effect, id: int, stride: int, distance: float) -> void:
	var rows := PackedVector4Array()
	for b in stride:
		rows.append(Vector4(1, 0, 0, 0))
		rows.append(Vector4(0, 1, 0, 0))
		rows.append(Vector4(0, 0, 1, distance if b >= stride / 2 else 0.0))
	effect._bones(id, rows.to_byte_array())
