extends SceneTree
## Verify the upload-time colour filter with a local Godot 4.8 Vulkan device.
const Mips := preload("res://addons/godot_pathtracer/pt_mips.gd")
const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		printerr("CHECK FAIL no rendering device for colour mips")
		quit(1)
		return
	var source := RDShaderSource.new()
	source.source_compute = Mips.SOURCE
	var code := rd.shader_compile_spirv_from_source(source)
	if not code.compile_error_compute.is_empty():
		printerr("CHECK FAIL colour mips ", code.compile_error_compute)
		rd.free()
		quit(1)
		return
	var shader := rd.shader_create_from_spirv(code)
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT
	state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT
	var sampler := rd.sampler_create(state)
	var helper := Mips.new()
	var ok := true
	for size: int in [-2, 0, 1, 2, 3, 5, 6, 7, 10, 254, 257, 1023]:
		ok = ok and not helper.prepare(rd, shader, size)
	ok = ok and not helper.prepare(rd, RID(), 256)
	ok = ok and not helper.prepare(null, shader, 256)
	ok = ok and helper.correct(RID(), RID(), PackedInt32Array())
	ok = ok and not helper.correct(RID(), RID(), PackedInt32Array([0]))
	if not ok: printerr("CHECK FAIL missing dependency or unsupported side")
	# Non-workgroup-aligned edges, three batches, and a single scratch layer.
	for side: int in [4, 12, 36, 124, 252, 256, 300, 508, 512, 640, 1024]:
		var count := 35 if side <= 256 else (11 if side <= 512 else 5)
		if not helper.prepare(rd, shader, side) or not helper.correct(RID(), RID(), PackedInt32Array()) or helper._one.is_valid():
			ok = false
			break
		if not _test(rd, helper, sampler, side, count):
			printerr("CHECK FAIL colour mips at ", side)
			ok = false
			break
	helper.clear()
	helper.clear()
	rd.free_rid(shader)
	rd.free_rid(sampler)
	rd.free()
	if ok: print("CHECKS passed")
	quit(0 if ok else 1)

func _test(rd: RenderingDevice, helper: Mips, sampler: RID, side: int, count: int) -> bool:
	var format := RDTextureFormat.new()
	format.texture_type = RenderingDevice.TEXTURE_TYPE_2D_ARRAY
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_SRGB
	format.width = side
	format.height = side
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT \
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	var image := Image.create(side, side, false, Image.FORMAT_RGBA8)
	# Red checker, constant dark green, alternating blue edges and authored alpha.
	for y in side:
		for x in side:
			image.set_pixel(x, y, Color((x + y) % 2, 18.0 / 255.0, float((13 * x + 7 * y) % 256) / 255.0, 1))
	image.generate_mipmaps()
	format.mipmaps = image.get_mipmap_count() + 1
	var bytes := image.get_data()
	var first := image.get_mipmap_offset(1)
	var end := image.get_mipmap_offset(3) if format.mipmaps > 3 else bytes.size()
	for i in range(first + 3, end, 4): bytes[i] = (i / 4) % 256
	var dark := bytes.duplicate()
	for i in range(0, first, 4): dark[i] = 0
	if side == 36 and not _packet(rd, helper, sampler, image, bytes, dark): return false
	format.array_layers = 2
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	var wrong := rd.texture_create(format, RDTextureView.new())
	if helper.correct(wrong, sampler, PackedInt32Array([0])): return false
	rd.free_rid(wrong)
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_SRGB
	format.mipmaps = 1
	wrong = rd.texture_create(format, RDTextureView.new())
	if helper.correct(wrong, sampler, PackedInt32Array([0])): return false
	rd.free_rid(wrong)
	format.mipmaps = image.get_mipmap_count() + 1
	# Replacing the whole atlas invalidates the previously cached uniform set.
	for n: int in [2, count]:
		format.array_layers = n
		var texture := rd.texture_create(format, RDTextureView.new())
		if not texture.is_valid(): return false
		var ids := PackedInt32Array()
		for i in n:
			var data := dark if i % 2 == 1 else bytes
			if rd.texture_update(texture, i, data) != OK: return false
			if i != 1: ids.append(i)   # omitted data map
		var rng := RandomNumberGenerator.new()
		rng.seed = 2468
		for i in range(ids.size() - 1, 0, -1):
			var k := rng.randi_range(0, i)
			var tmp := ids[k]
			ids[k] = ids[i]
			ids[i] = tmp
		if helper.correct(texture, sampler, PackedInt32Array([-1])) or helper.correct(texture, sampler, PackedInt32Array([n])): return false
		var ok := helper.correct(texture, sampler, ids)
		rd.submit()
		rd.sync()
		for i in n:
			var actual := rd.texture_get_data(texture, i)
			if i == 1:
				ok = ok and actual == dark
				continue
			var data := dark if i % 2 == 1 else bytes
			ok = ok and actual.slice(0, first) == data.slice(0, first) and actual.slice(end) == data.slice(end)
			for j in range(first, end, 4):
				if actual[j] != (0 if i % 2 else 188) or actual[j + 1] != 18 or actual[j + 3] != data[j + 3]:
					printerr("Unexpected mip bytes layer ", i, " offset ", j, " ", actual.slice(j, j + 4))
					ok = false
					break
			if i == 0: ok = ok and _blue_edges(image, actual, side)
		# A later upload reuses the set but must not reuse the previous IDs
		# or scratch contents. Layer 1 remains an unfiltered data map.
		ok = ok and rd.texture_update(texture, 0, dark) == OK
		ok = ok and helper.correct(texture, sampler, PackedInt32Array([0]))
		rd.submit()
		rd.sync()
		var updated := rd.texture_get_data(texture, 0)
		ok = ok and updated[first] == 0 and updated[image.get_mipmap_offset(2)] == 0 and rd.texture_get_data(texture, 1) == dark
		rd.free_rid(texture)
		if not ok: return false
	print("CHECK colour mips ", side, " square, ", count - 1, " layers, batch ", helper._capacity)
	return true

# The render thread can receive multiple submissions before processing any
# of them. A layer's final upload determines whether its mip levels change.
func _packet(rd: RenderingDevice, helper: Mips, sampler: RID, image: Image, bytes: PackedByteArray, dark: PackedByteArray) -> bool:
	var effect := Effect.new({"layer_size": image.get_width(), "layers": 16})
	effect._rd = rd
	effect._sampler = sampler
	effect._mips = helper
	effect._albedo = effect._texture_array(1, 1, 1)
	effect.queue_layer(0, bytes, true)
	effect.queue_layer(1, dark)
	var ops := effect._take_uploads()
	effect.queue_layer(0, dark)
	effect.queue_layer(1, bytes, true)
	ops.append_array(effect._take_uploads())
	effect._apply_ops(ops)
	rd.submit()
	rd.sync()
	var first := image.get_mipmap_offset(1)
	var ok := rd.texture_get_data(effect._albedo, 0) == dark and rd.texture_get_data(effect._albedo, 1)[first] == 188
	effect.queue_layer(8, bytes, true)
	effect._apply_ops(effect._take_uploads())
	rd.submit()
	rd.sync()
	ok = ok and rd.texture_get_data(effect._albedo, 0) == dark and rd.texture_get_data(effect._albedo, 1)[first] == 188
	ok = ok and rd.texture_get_data(effect._albedo, 8)[first] == 188
	# A mask that gains a colour user later can reuse its base texels.
	# A new unfiltered upload must still win over a pending promotion.
	effect.queue_colour_mips(0)
	effect.queue_colour_mips(1)
	ops = effect._take_uploads()
	effect.queue_layer(1, bytes)
	ops.append_array(effect._take_uploads())
	effect._apply_ops(ops)
	rd.submit()
	rd.sync()
	var promoted := rd.texture_get_data(effect._albedo, 0)
	ok = ok and promoted.slice(0, first) == dark.slice(0, first) and promoted[first] == 0
	ok = ok and rd.texture_get_data(effect._albedo, 1) == bytes
	rd.free_rid(effect._albedo)
	return ok

func _blue_edges(image: Image, actual: PackedByteArray, side: int) -> bool:
	for level: int in [1, 2]:
		var span := 1 << level
		var width := side / span
		for y: int in [0, width / 2, width - 1]:
			for x: int in [0, width / 2, width - 1]:
				var sum := 0.0
				for v in span:
					for u in span: sum += image.get_pixel(x * span + u, y * span + v).srgb_to_linear().b
				var expected := roundi(Color(0, 0, sum / (span * span)).linear_to_srgb().b * 255.0)
				var offset := image.get_mipmap_offset(level) + (y * width + x) * 4 + 2
				if absi(expected - actual[offset]) > 1: return false
	return true
