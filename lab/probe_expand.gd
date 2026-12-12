extends SceneTree
## Stream a triangle across a dispatch boundary while a pose keeps changing.
const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const PREFIX := Effect.MAX_GROUPS + 1

class Fixture extends Effect:
	var built := []

	# UniformSetCacheRD only serves the main device.
	func _expansion_set(index: int, uniforms: Array[RDUniform]) -> RID:
		if index == 1 and _expand_frame_set.is_valid(): return _expand_frame_set
		return _rd.uniform_set_create(uniforms, _expand_shader, index)

	func _build_geometry(ids: Dictionary) -> void:
		built.append_array(ids.keys())

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		printerr("CHECK FAIL no rendering device for expansion")
		quit(1)
		return
	var source := RDShaderSource.new()
	source.source_compute = Effect.SHADERS.sources({"deform": """
#define PT_HOOK_DEFORM
vec3 pt_hook_deform(vec3 p, vec2 uv, uint slot) { return p + vec3(uv, float(slot)); }
"""}).expand
	var code := rd.shader_compile_spirv_from_source(source)
	if not code.compile_error_compute.is_empty():
		printerr("CHECK FAIL expansion shader ", code.compile_error_compute)
		rd.free()
		quit(1)
		return
	var effect := Fixture.new({"corners": 5 << 20})
	effect._rd = rd
	effect._expand_shader = rd.shader_create_from_spirv(code)
	effect._expand_pipeline = rd.compute_pipeline_create(effect._expand_shader)
	effect._frame_buffer = rd.storage_buffer_create(effect._frame_bytes)
	effect._deforms = rd.storage_buffer_create(16)
	effect._job_storage = 256
	effect._jobs = rd.storage_buffer_create(256 * 16)
	effect._source = rd.storage_buffer_create(72)
	effect._corners = rd.storage_buffer_create(72)
	effect._indices = rd.storage_buffer_create(24, PackedInt32Array([0,1,2,0,1,2]).to_byte_array())
	var uv := PackedVector2Array([Vector2.RIGHT, Vector2.UP, Vector2.ONE])
	effect._source_uv = rd.storage_buffer_create(48, (uv + uv).to_byte_array())
	effect._corner_uv = rd.storage_buffer_create(48)
	var jobs := PackedInt32Array()
	jobs.resize((PREFIX - 1) * 4) # zero-count groups
	jobs.append_array(PackedInt32Array([0, 0, 0, 3 | (1 << 7)]))
	effect._slots[1] = {"jobs": jobs}
	effect._slots[2] = {"jobs": PackedInt32Array([3, 3, 3, 3 | (2 << 7)])}
	var ok := true
	for frame in 3:
		var positions := PackedVector3Array()
		positions.resize(6)
		positions.fill(Vector3(frame, 0, 0))
		rd.buffer_update(effect._source, 0, 72, positions.to_byte_array())
		rd.buffer_clear(effect._corner_uv, 0, 48)
		effect._dirty[1] = true
		if frame == 1:
			effect._dirty[2] = true
			effect._new_geometry[2] = true
		effect.built.clear()
		effect._expand()
		rd.submit()
		rd.sync()
		var corners := rd.buffer_get_data(effect._corners).to_vector3_array()
		var maps := rd.buffer_get_data(effect._corner_uv).to_vector2_array()
		var streamed := frame == 1
		var valid := effect._upload_base == (0 if frame == 0 else PREFIX) \
			and effect._expand_count == PREFIX + int(streamed) and effect.built == ([1, 2] if streamed else [1])
		for i in 3:
			valid = valid and corners[i] == Vector3(frame + uv[i].x, uv[i].y, 1) and maps[i] == Vector2.ZERO
			valid = valid and maps[i + 3] == (uv[i] if streamed else Vector2.ZERO)
			if frame >= 1: valid = valid and corners[i + 3] == Vector3(1 + uv[i].x, uv[i].y, 2)
		if not valid:
			printerr("CHECK FAIL expansion frame ", frame, " ", corners, " ", maps, " ", effect.built)
			ok = false
	for rid: RID in [effect._expand_set, effect._expand_frame_set, effect._expand_pipeline,
			effect._expand_shader, effect._frame_buffer, effect._deforms, effect._jobs, effect._source,
			effect._corners, effect._indices, effect._source_uv, effect._corner_uv]:
		rd.free_rid(rid)
	effect._rd = null
	rd.free()
	if ok: print("CHECKS passed")
	quit(0 if ok else 1)
