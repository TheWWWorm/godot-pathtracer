extends SceneTree
## Which resources can each ray tracing stage read on this engine and driver?
##
## Godot 4.7 to 4.7.2 declares ray-stage descriptors with the wrong Vulkan stage
## mask (rendering_shader_container.cpp ORs stage numbers instead of stage bits;
## fixed in 4.8, and on the 4.7 branch after 4.7.2). What a shader then reads is undefined,
## so it can differ between drivers. This prints what really happens here.
##
##   godot --path . --script lab/probe_hit_stage.gd
##
## Exit code 0 when the probe ran, whatever it found; 1 when it could not run.

const RAYGEN_HEAD := """
#version 460
#extension GL_EXT_ray_tracing : require
"""
const DATA := """
layout(set = 0, binding = 0) uniform accelerationStructureEXT scene;
layout(set = 0, binding = 1, std430) buffer Out { uint result[]; };
layout(set = 0, binding = 2, std430) readonly buffer In { uint ssbo[]; };
layout(set = 0, binding = 3, std140) uniform Block { uvec4 ubo; };
layout(set = 0, binding = 4) uniform sampler2D tex;
struct Payload { uint hit_ssbo; uint hit_ubo; uint hit_tex; uint any_ssbo; uint miss_ssbo; uint kind; };
"""
const RAYGEN := RAYGEN_HEAD + DATA + """
layout(location = 0) rayPayloadEXT Payload p;
void main() {
	p = Payload(0u, 0u, 0u, 0u, 0u, 0u);
	traceRayEXT(scene, gl_RayFlagsNoneEXT, 0xff, 0, 0, 0, vec3(0.0, 0.0, 1.0), 0.001, vec3(0.0, 0.0, -1.0), 10.0, 0);
	result[0] = 0xC0DEu;
	result[1] = ssbo[1];
	result[2] = ubo.y;
	result[3] = uint(textureLod(tex, vec2(0.5), 0.0).r * 255.0 + 0.5);
	result[4] = p.kind;
	result[5] = p.hit_ssbo;
	result[6] = p.hit_ubo;
	result[7] = p.hit_tex;
	result[8] = p.any_ssbo;
	traceRayEXT(scene, gl_RayFlagsNoneEXT, 0xff, 0, 0, 0, vec3(0.0, 0.0, 1.0), 0.001, vec3(0.0, 0.0, 1.0), 10.0, 0);
	result[9] = p.kind;
	result[10] = p.miss_ssbo;
}
"""
const CLOSEST := RAYGEN_HEAD + DATA + """
layout(location = 0) rayPayloadInEXT Payload p;
void main() {
	p.kind = 1u;
	p.hit_ssbo = ssbo[1];
	p.hit_ubo = ubo.y;
	p.hit_tex = uint(textureLod(tex, vec2(0.5), 0.0).r * 255.0 + 0.5);
}
"""
const ANY := RAYGEN_HEAD + DATA + """
layout(location = 0) rayPayloadInEXT Payload p;
void main() { p.any_ssbo = ssbo[1]; }
"""
const MISS := RAYGEN_HEAD + DATA + """
layout(location = 0) rayPayloadInEXT Payload p;
void main() { p.kind = 2u; p.miss_ssbo = ssbo[1]; }
"""

var _done := false
var _code := 1

func _initialize() -> void:
	RenderingServer.call_on_render_thread(_probe)

func _process(_delta: float) -> bool:
	if _done: quit(_code)
	return _done

func _uniform(type: RenderingDevice.UniformType, binding: int, ids: Array) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = type
	u.binding = binding
	for id: RID in ids: u.add_id(id)
	return u

func _probe() -> void:
	_run()
	_done = true

func _run() -> void:
	var rd := RenderingServer.get_rendering_device()
	if rd == null or not rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE):
		print("PROBE unavailable: no ray tracing pipeline support")
		return
	print("PROBE engine=%s gpu=%s" % [Engine.get_version_info().string, rd.get_device_name()])
	var source := RDShaderSource.new()
	source.set_stage_source(RenderingDevice.SHADER_STAGE_RAYGEN, RAYGEN)
	source.set_stage_source(RenderingDevice.SHADER_STAGE_CLOSEST_HIT, CLOSEST)
	source.set_stage_source(RenderingDevice.SHADER_STAGE_ANY_HIT, ANY)
	source.set_stage_source(RenderingDevice.SHADER_STAGE_MISS, MISS)
	var spirv := rd.shader_compile_spirv_from_source(source)
	for stage in [RenderingDevice.SHADER_STAGE_RAYGEN, RenderingDevice.SHADER_STAGE_CLOSEST_HIT, RenderingDevice.SHADER_STAGE_ANY_HIT, RenderingDevice.SHADER_STAGE_MISS]:
		if spirv.get_stage_compile_error(stage) != "":
			print("PROBE compile error: ", spirv.get_stage_compile_error(stage))
			return
	var shader := rd.shader_create_from_spirv(spirv)
	var program := RDPipelineShader.new()
	program.shader = shader
	var group := RDHitGroup.new()
	group.closest_hit_shader = program
	group.any_hit_shader = program
	var pipeline := rd.raytracing_pipeline_create([program], [program], [group], 1)
	var sbt := rd.hit_sbt_create(pipeline, 1)
	var hit_range := rd.hit_sbt_range_alloc(sbt, 1)
	rd.hit_sbt_range_update(sbt, hit_range, 0, PackedInt32Array([0]))
	var corners := PackedFloat32Array([-2, -2, 0, 2, -2, 0, 0, 3, 0]).to_byte_array()
	var vertices := rd.vertex_buffer_create(corners.size(), corners,
		RenderingDevice.BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT | RenderingDevice.BUFFER_CREATION_DEVICE_ADDRESS_BIT)
	var geometry := RDAccelerationStructureGeometry.new()
	geometry.vertex_buffer = vertices
	geometry.vertex_stride = 12
	geometry.vertex_count = 3
	geometry.vertex_format = RenderingDevice.DATA_FORMAT_R32G32B32_SFLOAT
	var geometries: Array[RDAccelerationStructureGeometry] = [geometry]
	var blas := rd.blas_create(geometries, RenderingDevice.ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT)
	rd.blas_build(blas)
	var instance := RDAccelerationStructureInstance.new()
	instance.blas = blas
	instance.mask = 0xff
	instance.hit_sbt_range = hit_range
	instance.flags = RenderingDevice.ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT
	var tlas := rd.tlas_create(1, RenderingDevice.ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT)
	var instances: Array[RDAccelerationStructureInstance] = [instance]
	rd.tlas_build(tlas, instances)
	var zeros := PackedByteArray()
	zeros.resize(64)
	var out := rd.storage_buffer_create(64, zeros)
	var input := rd.storage_buffer_create(16, PackedInt32Array([11, 22, 33, 44]).to_byte_array())
	var block := rd.uniform_buffer_create(16, PackedInt32Array([55, 66, 77, 88]).to_byte_array())
	var format := RDTextureFormat.new()
	format.width = 1
	format.height = 1
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	var texture := rd.texture_create(format, RDTextureView.new(), [PackedByteArray([99, 0, 0, 255])])
	var sampler := rd.sampler_create(RDSamplerState.new())
	var uniforms: Array[RDUniform] = [
		_uniform(RenderingDevice.UNIFORM_TYPE_ACCELERATION_STRUCTURE, 0, [tlas]),
		_uniform(RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, 1, [out]),
		_uniform(RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, 2, [input]),
		_uniform(RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER, 3, [block]),
		_uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 4, [sampler, texture])]
	var uniform_set := rd.uniform_set_create(uniforms, shader, 0)
	var list := rd.raytracing_list_begin()
	rd.raytracing_list_bind_raytracing_pipeline(list, pipeline)
	rd.raytracing_list_bind_uniform_set(list, uniform_set, 0)
	rd.raytracing_list_trace_rays(list, 0, sbt, 1, 1, 1)
	rd.raytracing_list_end()
	var r := rd.buffer_get_data(out).to_int32_array()
	if r[0] != 0xC0DE:
		print("PROBE raygen did not write its output")
		return
	for row in [["raygen storage buffer", r[1], 22], ["raygen uniform block", r[2], 66], ["raygen texture", r[3], 99],
			["closest-hit runs", r[4], 1], ["closest-hit storage buffer", r[5], 22], ["closest-hit uniform block", r[6], 66],
			["closest-hit texture", r[7], 99], ["any-hit storage buffer", r[8], 22], ["miss runs", r[9], 2], ["miss storage buffer", r[10], 22]]:
		print("PROBE %-28s %s (read %d, expected %d)" % [row[0], "ok" if row[1] == row[2] else "BROKEN", row[1], row[2]])
	for rid: RID in [uniform_set, sbt, pipeline, shader, tlas, blas, vertices, out, input, block, texture, sampler]:
		if rid.is_valid(): rd.free_rid(rid)
	_code = 0
