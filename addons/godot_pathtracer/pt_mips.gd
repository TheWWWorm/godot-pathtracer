extends RefCounted
## Correct opaque bounce colours once at upload. The sRGB atlas is read
## only during compute. Scratch uses plain UNORM storage, then byte copies
## put the encoded colours back without requiring writable sRGB views.

const BATCH := 16
const SCRATCH_BYTES := 1280 * 1024
const FORMAT := RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
const USAGE := RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
const SOURCE := """#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 0) uniform sampler2DArray atlas;
layout(set = 0, binding = 1, rgba8) uniform writeonly image2DArray level_one;
layout(set = 0, binding = 2, rgba8) uniform writeonly image2DArray level_two;
layout(push_constant, std430) uniform Batch { int layers[16]; };

vec3 encode_srgb(vec3 rgb) {
	return mix(1.055 * pow(rgb, vec3(1.0 / 2.4)) - 0.055, 12.92 * rgb, lessThanEqual(rgb, vec3(0.0031308)));
}

void main() {
	ivec3 p = ivec3(gl_GlobalInvocationID);
	int side = textureSize(atlas, 0).x;
	if (p.x >= side / 4 || p.y >= side / 4) return;
	int layer = layers[p.z];
	vec3 sum = vec3(0.0);
	for (int i = 0; i < 4; i++) {
		ivec2 q = p.xy * 2 + ivec2(i & 1, i >> 1);
		// Centre a hardware bilinear read on each 2x2 block. The sampler
		// decodes before averaging. Keep the original mip alpha exactly.
		vec2 uv = (vec2(q) * 2.0 + 1.0) / float(side);
		vec3 rgb = textureLod(atlas, vec3(uv, float(layer)), 0.0).rgb;
		sum += rgb;
		float a = texelFetch(atlas, ivec3(q, layer), 1).a;
		imageStore(level_one, ivec3(q, p.z), vec4(encode_srgb(rgb), a));
	}
	float a = texelFetch(atlas, ivec3(p.xy, layer), 2).a;
	imageStore(level_two, p, vec4(encode_srgb(0.25 * sum), a));
}
"""

var _rd: RenderingDevice
var _shader := RID()
var _pipeline := RID()
var _side := 0
var _capacity := 0
var _depth := 0
var _one := RID()
var _two := RID()
var _texture := RID()
var _sampler := RID()
var _set := RID()

## The caller owns the shader, sampler and atlas. Delay scratch allocation
## until the first eligible upload. A fractional 4x4 block is unsupported.
func prepare(rd: RenderingDevice, shader: RID, side: int) -> bool:
	clear()
	if rd == null or not shader.is_valid() or side < 4 or side % 4 != 0: return false
	if not rd.texture_is_format_supported_for_usage(FORMAT, USAGE): return false
	_rd = rd
	_shader = shader
	_side = side
	_capacity = clampi(SCRATCH_BYTES / (5 * (side / 2) * (side / 2)), 1, BATCH)
	_pipeline = rd.compute_pipeline_create(shader)
	return _pipeline.is_valid()

func _scratch(size: int) -> RID:
	var format := RDTextureFormat.new()
	format.texture_type = RenderingDevice.TEXTURE_TYPE_2D_ARRAY
	format.format = FORMAT
	format.width = size
	format.height = size
	format.array_layers = _capacity
	format.usage_bits = USAGE
	return _rd.texture_create(format, RDTextureView.new())

func _bind(texture: RID, sampler: RID) -> bool:
	if _rd.uniform_set_is_valid(_set):
		if texture == _texture and sampler == _sampler: return true
		_rd.free_rid(_set)
	if not _rd.texture_is_valid(texture): return false
	var format := _rd.texture_get_format(texture)
	var needs := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
	if format.format != RenderingDevice.DATA_FORMAT_R8G8B8A8_SRGB or format.texture_type != RenderingDevice.TEXTURE_TYPE_2D_ARRAY: return false
	if format.width != _side or format.height != _side or format.mipmaps < 3 or (format.usage_bits & needs) != needs: return false
	_depth = format.array_layers
	if not _one.is_valid(): _one = _scratch(_side / 2)
	if not _two.is_valid(): _two = _scratch(_side / 4)
	if not _one.is_valid() or not _two.is_valid(): return false
	var source := RDUniform.new()
	source.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	source.binding = 0
	source.add_id(sampler)
	source.add_id(texture)
	var bindings: Array[RDUniform] = [source]
	for target: RID in [_one, _two]:
		var output := RDUniform.new()
		output.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		output.binding = bindings.size()
		output.add_id(target)
		bindings.append(output)
	_set = _rd.uniform_set_create(bindings, _shader, 0)
	_texture = texture
	_sampler = sampler
	return _set.is_valid()

## Distinct, valid colour layers of a square sRGB array and a linear sampler.
## The dispatch reads the atlas before the two copies per layer write to it.
func correct(texture: RID, sampler: RID, layers: PackedInt32Array) -> bool:
	if layers.is_empty(): return true
	if not _pipeline.is_valid() or not texture.is_valid() or not sampler.is_valid(): return false
	if not _bind(texture, sampler): return false
	for index in layers:
		if index < 0 or index >= _depth: return false
	var groups := (_side + 31) / 32
	var first := Vector3(_side / 2, _side / 2, 1)
	var second := Vector3(_side / 4, _side / 4, 1)
	for start in range(0, layers.size(), _capacity):
		var count := mini(_capacity, layers.size() - start)
		var push := layers.slice(start, start + count).to_byte_array()
		push.resize(BATCH * 4)
		var list := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(list, _pipeline)
		_rd.compute_list_bind_uniform_set(list, _set, 0)
		_rd.compute_list_set_push_constant(list, push, push.size())
		_rd.compute_list_dispatch(list, groups, groups, count)
		_rd.compute_list_end()
		for i in count:
			var layer := layers[start + i]
			if _rd.texture_copy(_one, texture, Vector3.ZERO, Vector3.ZERO, first, 0, 1, i, layer) != OK: return false
			if _rd.texture_copy(_two, texture, Vector3.ZERO, Vector3.ZERO, second, 0, 2, i, layer) != OK: return false
	return true

func clear() -> void:
	if _rd == null: return
	if _rd.uniform_set_is_valid(_set): _rd.free_rid(_set)
	for rid: RID in [_one, _two, _pipeline]:
		if rid.is_valid(): _rd.free_rid(rid)
	_set = RID()
	_one = RID()
	_two = RID()
	_pipeline = RID()
	_shader = RID()
	_texture = RID()
	_sampler = RID()
	_rd = null
