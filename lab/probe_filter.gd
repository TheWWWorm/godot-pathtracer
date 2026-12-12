extends SceneTree
## Compare the production GPU filter with a scalar reference across tile
## boundaries, image edges, empty pixels and the six-sample history cutoff.
const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const Shaders := preload("res://addons/godot_pathtracer/pt_shaders.gd")
const CROSS := [Vector2i.UP, Vector2i.LEFT, Vector2i.ZERO, Vector2i.RIGHT, Vector2i.DOWN]
const KERNEL := [0.375, 0.25, 0.0625]

var _rd: RenderingDevice
var _source: Image
var _guide: Image
var _moments: Image
var _marks := PackedInt32Array()
var _size := Vector2i.ZERO
var _separate := false
var _checked := 0

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	_rd = RenderingServer.create_local_rendering_device()
	if _rd == null:
		printerr("CHECK FAIL no rendering device for smoothing")
		quit(1)
		return
	var ok := true
	for separate in [false, true]:
		_separate = separate
		var shader_source := RDShaderSource.new()
		shader_source.source_compute = Shaders.sources({"defines": "#define PT_SEPARATE_SURFACES 1" if separate else ""}).filter
		var code := _rd.shader_compile_spirv_from_source(shader_source)
		if not code.compile_error_compute.is_empty():
			printerr("CHECK FAIL smoothing shader ", code.compile_error_compute)
			ok = false
			break
		var shader := _rd.shader_create_from_spirv(code)
		var pipeline := _rd.compute_pipeline_create(shader)
		for size: Vector2i in [Vector2i.ONE, Vector2i(1, 13), Vector2i(15, 1), Vector2i(19, 17), Vector2i(32, 24)]:
			if not _test(shader, pipeline, size):
				ok = false
				break
		_rd.free_rid(pipeline)
		_rd.free_rid(shader)
	_rd.free()
	if ok: print("CHECKS passed: ", _checked, " smoothed pixels")
	quit(0 if ok else 1)

func _test(shader: RID, pipeline: RID, size: Vector2i) -> bool:
	_size = size
	_source = Image.create(size.x, size.y, false, Image.FORMAT_RGBAH)
	_guide = Image.create(size.x, size.y, false, Image.FORMAT_RGBAH)
	_moments = Image.create(size.x, size.y, false, Image.FORMAT_RGBAH)
	_marks.resize(size.x * size.y)
	for y in size.y:
		for x in size.x:
			var key := x * 7 + y * 11
			var depth := 0.0 if key % 13 == 12 else 4.0 + (key % 3) * 0.0625
			var history: float = [6.0, 1.0, 5.5, 24.0, 3.0, 12.0][key % 6] if depth > 0 else 0.0
			var light := Color((1 + key % 9) * 0.125, (1 + key % 7) * 0.25, (1 + key % 11) * 0.0625, history)
			var value := _luminance(light)
			_source.set_pixel(x, y, light)
			_guide.set_pixel(x, y, Color(1, 0, 0, depth) if key % 5 == 3 else Color(0, 0, 1, depth))
			_moments.set_pixel(x, y, Color(0, 0, 0, value * value + (1 + key % 4) * 0.0625))
			_marks[x + y * size.x] = x / 7 + y / 9 * 8

	var data := PackedByteArray()
	data.resize(Shaders.FRAME_BYTES + 32)
	data.encode_u32(276, size.x)
	data.encode_u32(280, size.y)
	var frame := _rd.storage_buffer_create(data.size(), data)
	var effect := Effect.new()
	effect._rd = _rd
	var params := _rd.uniform_set_create([Effect._storage(0, frame)], shader, 0)
	var inputs := [_texture(_source.get_data()), _texture(_guide.get_data()), _texture(), _texture(_moments.get_data())]
	if _separate: inputs.append(_texture(_marks.to_byte_array(), true))
	var bindings: Array[RDUniform] = []
	for i in inputs.size():
		var u := RDUniform.new()
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		u.binding = i
		u.add_id(inputs[i])
		bindings.append(u)
	var images := _rd.uniform_set_create(bindings, shader, 1)
	var ok := true
	for step in [1, 2, 4, 8]:
		effect._compute(pipeline, params, images, size, [step, int(step == 1), 0, 0])
		_rd.submit()
		_rd.sync()
		var result := Image.create_from_data(size.x, size.y, false, Image.FORMAT_RGBAH, _rd.texture_get_data(inputs[2], 0))
		if not _compare(result, step):
			ok = false
			break
		# Compare each subsequent pass with exactly the half-float input it sees.
		_source = result
		if step < 8: _rd.texture_update(inputs[0], 0, result.get_data())
	_rd.free_rid(images)
	_rd.free_rid(params)
	_rd.free_rid(frame)
	for texture: RID in inputs: _rd.free_rid(texture)
	effect._rd = null
	return ok

func _texture(bytes := PackedByteArray(), marks := false) -> RID:
	var f := RDTextureFormat.new()
	f.width = _size.x
	f.height = _size.y
	f.format = RenderingDevice.DATA_FORMAT_R32_UINT if marks else RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	f.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	var image := _rd.texture_create(f, RDTextureView.new())
	if not bytes.is_empty(): _rd.texture_update(image, 0, bytes)
	return image

static func _luminance(c: Color) -> float:
	return c.r * 0.299 + c.g * 0.587 + c.b * 0.114

# Axis-aligned normals give exactly zero or one facing weight.
func _matches(p: Vector2i, q: Vector2i) -> bool:
	if not Rect2i(Vector2i.ZERO, _size).has_point(q): return false
	if _separate and _marks[p.x + p.y * _size.x] != _marks[q.x + q.y * _size.x]: return false
	return _guide.get_pixelv(q).a > 0.0 and _guide.get_pixelv(q).r == _guide.get_pixelv(p).r

func _noise(p: Vector2i) -> float:
	var c := _source.get_pixelv(p)
	var light := _luminance(c)
	return maxf(_moments.get_pixelv(p).a - light * light, 0.0) / maxf(c.a, 1.0)

func _spatial(p: Vector2i) -> float:
	var sum := 0.0
	var moment := 0.0
	var total := 0.0
	var depth := _guide.get_pixelv(p).a
	for y in range(-2, 3):
		for x in range(-2, 3):
			var q := p + Vector2i(x, y)
			if not _matches(p, q): continue
			var w := exp(-absf(_guide.get_pixelv(q).a - depth) / (0.02 * depth + 0.02))
			sum += w * _luminance(_source.get_pixelv(q))
			moment += w * _moments.get_pixelv(q).a
			total += w
	return maxf(moment / total - (sum / total) ** 2, 0.0) / maxf(_source.get_pixelv(p).a, 1.0)

func _reference(p: Vector2i, step: int) -> Color:
	var mid := _source.get_pixelv(p)
	var depth := _guide.get_pixelv(p).a
	if depth == 0.0: return Color(mid.r, mid.g, mid.b, -1.0)
	var own := mid.a
	var variance := 0.0
	var total := 0.0
	if step == 1 and mid.a < 6.0:
		own = _spatial(p)
		variance = own
	else:
		if step == 1: own = _noise(p)
		for d: Vector2i in CROSS:
			var q := (p + d).clamp(Vector2i.ZERO, _size - Vector2i.ONE)
			var a := _source.get_pixelv(q).a
			if a < (1.0 if step == 1 else 0.0): continue
			var w := 2.0 if d == Vector2i.ZERO else 1.0
			variance += w * (_noise(q) if step == 1 else a)
			total += w
		variance /= total
	var light := _luminance(mid)
	var sigma := 3.0 * sqrt(variance) + 0.01 * (light + 0.02)
	var sum := Vector3.ZERO
	var spread := 0.0
	total = 0.0
	for y in range(-2, 3):
		for x in range(-2, 3):
			if absi(x) + absi(y) > 2 or (step > 1 and maxi(absi(x), absi(y)) > 1): continue
			var q := p + Vector2i(x, y) * step
			if not _matches(p, q): continue
			var sample := _source.get_pixelv(q)
			var delta := absf(_guide.get_pixelv(q).a - depth) / (0.01 * depth * step + 0.02)
			var weight: float = KERNEL[absi(x)] * KERNEL[absi(y)] * exp(-delta - absf(_luminance(sample) - light) / sigma)
			sum += weight * Vector3(sample.r, sample.g, sample.b)
			spread += weight * weight * (own if step == 1 else sample.a)
			total += weight
	return Color(sum.x / total, sum.y / total, sum.z / total, spread / (total * total))

func _compare(result: Image, step: int) -> bool:
	for y in _size.y:
		for x in _size.x:
			var p := Vector2i(x, y)
			var want := _reference(p, step)
			var got := result.get_pixelv(p)
			for k in 4:
				if not is_finite(got[k]) or absf(want[k] - got[k]) > 0.00001 + absf(want[k]) * 0.0015:
					printerr("CHECK FAIL smoothing ", _size, " mark ", _separate, " step ", step, " at ", p, " wanted ", want, " got ", got)
					return false
			_checked += 1
	return true
