extends Node3D
## The path tracer's test scene and its checks: a room with a sun, lamps,
## bounce colours, a cutout, a glowing sign, a glossy floor, and things that
## move (a sliding box, a skinned pole, a morphing blob).
##
##   godot --path .                                    look at it (F7 switches tracing)
##   godot --path . --fixed-fps 60 -- --check          run the checks, then quit
##   godot --path . --fixed-fps 60 -- --check --update save new reference images
##   godot --path . --fixed-fps 60 -- --fail=prepare   the fallback check (also resize, compile)
##   godot --path . --fixed-fps 60 -- --features       how well each feature does its job
##   godot --path . --fixed-fps 60 -- --budget         a scene too big for its budget
##   godot --path . --fixed-fps 60 -- --guides         the guides a denoiser may ask for
##   godot --path . --fixed-fps 60 -- --history        history resets and specular limits
##
## Prints CHECK lines; exit code 0 when all passed. Images go to lab/out.

const Tracer := preload("res://addons/godot_pathtracer/pt_tracer.gd")
const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const OUT := "res://lab/out"
const REFERENCE := "res://lab/reference"
## Traced frames before a picture is taken.
const SETTLE := 90
## Mean difference from the reference (of 255) that still passes.
const MEAN_LIMIT := 0.3

var _tracer: Tracer
var _camera: Camera3D
var _environment: Environment
var _sun: DirectionalLight3D
var _skeleton: Skeleton3D
var _blob: MeshInstance3D
var _box: MeshInstance3D
var _time := 0.0
var _check := false
var _update := false
var _fail := ""
var _budget := false
var _features := false
var _guides := false
var _ab := ""
## Set while a check drives the moving things itself.
var _driven := false
var _failures := 0
var _ended := false

func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg == "--check": _check = true
		elif arg == "--update": _update = true
		elif arg == "--budget": _budget = true
		elif arg == "--features": _features = true
		elif arg == "--guides": _guides = true
		elif arg.begins_with("--ab="): _ab = arg.get_slice("=", 1)
		elif arg.begins_with("--fail="): _fail = arg.get_slice("=", 1)
	_build()
	_tracer = Tracer.new()
	add_child(_tracer)
	if "--history" in OS.get_cmdline_user_args(): _run_history()
	elif "--matte" in OS.get_cmdline_user_args(): _run_matte()
	elif "--solid-shadow" in OS.get_cmdline_user_args(): _run_solid_shadow()
	elif _fail != "": _run_fallback()
	elif _budget: _run_budget()
	elif _features: _run_features()
	elif _guides: _run_guides()
	elif _ab != "": _run_ab()
	elif _check: _run_checks()
	else: _tracer.start(self, _camera, _environment, _sun)

func _process(delta: float) -> void:
	if _driven: return
	# The checks need one picture: their scene moves for a second, then holds.
	_time = minf(_time + delta, 1.0) if _check or _budget or _features or _guides or _ab != "" or _fail != "" else _time + delta
	_box.position.x = -0.6 + 0.8 * sin(_time * 1.5)
	_skeleton.set_bone_pose_rotation(1, Quaternion(Vector3.FORWARD, 0.8 * sin(_time * 1.2)))
	_blob.set_blend_shape_value(0, 0.5 + 0.5 * sin(_time * 2.0))

func _unhandled_key_input(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.is_pressed() or event.is_echo(): return
	if (event as InputEventKey).keycode == KEY_F7:
		if _tracer.is_tracing(): _tracer.stop()
		else: _tracer.start(self, _camera, _environment, _sun)

# -- checks ---------------------------------------------------------------------

func _run_checks() -> void:
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	await _frames(90)
	# A fast display can finish 90 frames before the one-second pose settles.
	if _time < 1.0:
		_time = 1.0
		await _frames(4)
	var raster := await _shot("raster")
	var missing := _tracer.start(self, _camera, _environment, _sun)
	if missing != "":
		_result("available", false, missing)
		_finish()
		return
	if not await _traced(SETTLE):
		_finish()
		return
	_result("tracing starts", _tracer.is_tracing(), str(_tracer.stats()))
	var traced := await _shot("traced")
	_result("tracing changes the light", _difference(raster, traced) > 2.0, "mean %.2f of 255" % _difference(raster, traced))
	await _frames(5)
	_times()

	# Every lit pixel must be found in the traced scene: a wrong pose, skin,
	# cutout or transform leaves orange (or red) pixels.
	_tracer.view_flags = Effect.VIEW_MATCH
	await _frames(4)
	var match_view := await _shot("match")
	var counts := _match_counts(match_view)
	_result("raster surfaces found in the traced scene", counts.y + counts.z < 0.0005, "found %.2f%%, missed %.2f%%, not traceable %.2f%%" % [counts.x * 100.0, counts.y * 100.0, counts.z * 100.0])
	# Held objects that start moving, hide, and are added must be seen at once.
	_box.position.z -= 1.0
	await _frames(4)
	_result("a held object that moves is found", _missed(await _shot("moved")) < 0.0005)
	_box.visible = false
	await _frames(4)
	_result("a hidden object is gone", _missed(await _shot("hidden")) < 0.0005)
	_box.visible = true
	_box.position.z += 1.0
	var added := _add_mesh(_box_mesh(Vector3.ONE * 0.5), _material(Color.WHITE), Vector3(-2.2, 0.25, 1.0))
	await _frames(4)
	_result("an added object is found", _missed(await _shot("added")) < 0.0005)
	added.queue_free()
	await _frames(60)
	_result("objects at rest are held", int(_tracer.stats().held) == 10, str(_tracer.stats()))
	_tracer.view_flags = Effect.VIEW_LIGHT
	if not await _traced(SETTLE):
		_finish()
		return
	var light := await _shot("light")
	_tracer.view_flags = 0

	for picture: Array in [["traced", traced], ["light", light]]: _compare(picture[0], picture[1])

	# All pixels must still find their surface when only a subset traces light.
	# The bottom edge cuts through an 8x8 group of cells at these scales.
	_tracer.view_flags = Effect.VIEW_MATCH
	for scale in [2, 3, 4]:
		_tracer.resolution_scale = scale
		await _frames(5)
		var scaled := await _shot("match%d" % scale)
		_result("1/%d resolution preserves surface matches" % scale, scaled.get_data() == match_view.get_data())
	await _check_animated_corners()
	_tracer.stop()
	await _frames(20)
	var after := await _shot("raster_after")
	_result("stopping restores the raster", _difference(raster, after) < 0.05, "mean %.3f of 255" % _difference(raster, after))
	_finish()

func _pole_corners() -> Dictionary:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		for slot: Dictionary in effect._slots.values():
			if slot.skin.is_empty(): continue
			sample.vertices = rd.buffer_get_data(effect._source, slot.vertex * 12, slot.vertices * 12)
			sample.source_uv = rd.buffer_get_data(effect._source_uv, slot.vertex * 8, slot.vertices * 8)
			sample.indices = rd.buffer_get_data(effect._indices, slot.corner * 4, slot.corners * 4)
			sample.uv = rd.buffer_get_data(effect._corner_uv, slot.corner * 8, slot.corners * 8)
			sample.xyz = rd.buffer_get_data(effect._corners, slot.corner * 12, slot.corners * 12)
			break
	)
	await _frames(2)
	return sample

func _check_animated_corners() -> void:
	_driven = true
	var initial := _skeleton.get_bone_pose_rotation(1)
	var rest := await _pole_corners()
	# Force both input buffers and both UV buffers to move while a
	# skinned slot, its bindings and its acceleration structure are live.
	var before := _tracer.stats()
	var plane := PlaneMesh.new()
	plane.subdivide_width = 260
	plane.subdivide_depth = 260
	var extra := _add_mesh(plane, _material(Color.WHITE), Vector3(0, -40, 0))
	await _traced(6)
	var grown := _tracer.stats()
	var held := await _pole_corners()
	_result("the sign alone needs sampling weights", before.glow_triangles == 12 and before.glow_storage == 64
		and grown.glow_storage == before.glow_storage, str([before.glow_triangles, grown.glow_storage]))
	_result("growing geometry keeps the skinned mesh and its UVs", grown.vertex_storage > before.vertex_storage
		and grown.corner_storage > before.corner_storage and grown.skipped == 0 and not rest.is_empty() and held == rest,
		str([before.vertex_storage, before.corner_storage, grown.vertex_storage, grown.corner_storage]))
	print("MEASURE geometry inputs and UVs, bytes before growth %d, after %d, budget %d" % [
		before.vertex_storage * 20 + before.corner_storage * 12, grown.vertex_storage * 20 + grown.corner_storage * 12,
		grown.vertex_capacity * 20 + grown.corner_capacity * 12])
	extra.queue_free()
	var previous := rest
	# The second pose can reuse the first pose's expansion jobs.
	for angle in [-0.5, 0.25]:
		_skeleton.set_bone_pose_rotation(1, Quaternion(Vector3.FORWARD, angle))
		await _frames(4)
		var current := await _pole_corners()
		_result("pole at %.2f moves with stable texture coordinates" % angle,
			not rest.is_empty() and not current.is_empty() and not previous.is_empty()
			and not current.uv.is_empty() and current.uv.to_float32_array().has(1.0)
			and current.uv == rest.uv and not current.xyz.is_empty() and current.xyz != previous.xyz)
		previous = current
	_skeleton.set_bone_pose_rotation(1, initial)
	_driven = false

## Times the tracer as it is against itself with a GLSL macro defined, turn by
## turn, so that whatever else the graphics card is doing burdens both alike:
##   godot --path . -- --ab=SOME_MACRO
func _run_ab() -> void:
	var best := [1e9, 1e9]
	var noise := [0.0, 0.0]
	await _frames(90)
	_tracer.start(self, _camera, _environment, _sun)
	await _traced(10)
	_tracer.filter_passes = 0
	_tracer.view_flags = Effect.VIEW_LIGHT
	var goal := await _converged("goal_ab")
	_tracer.stop()
	_tracer.filter_passes = 4
	_tracer.view_flags = 0
	for turn in 8:
		_tracer.start(self, _camera, _environment, _sun, {"defines": "" if turn % 2 == 0 else "#define " + _ab.replace(":", " ")})
		if not await _traced(40): break
		best[turn % 2] = minf(best[turn % 2], await _gpu_time())
		_tracer.filter_passes = 0
		_tracer.view_flags = Effect.VIEW_LIGHT
		_tracer.reset_history()
		await _traced(24)
		noise[turn % 2] += _error(goal, await _shot("ab%d" % (turn % 2))) / 4.0
		_tracer.filter_passes = 4
		_tracer.view_flags = 0
		_tracer.stop()
		await _frames(10)
	print("MEASURE %.3f ms, noise %.3f; with %s %.3f ms, noise %.3f" % [best[0], noise[0], _ab, best[1], noise[1]])
	_finish()

## Root mean square difference, of 255: what stands out counts for more.
func _error(a: Image, b: Image) -> float:
	var x := a.get_data()
	var y := b.get_data()
	var sum := 0
	for i in x.size(): sum += (x[i] - y[i]) * (x[i] - y[i])
	return sqrt(float(sum) / x.size())

# Observe the frame block sent to the rays on frames that actually trace.
class HistoryProbe extends RefCounted:
	var frames := []

	func denoise(effect: Effect, _buffers, _scene, _size) -> bool:
		_record.call_deferred(effect._frame_number, effect._sky_image, effect._frame_data.decode_u32(284) & 1)
		return false

	func _record(number: int, sky: Image, reset: int) -> void:
		frames.append([number, sky, reset])

func _run_history() -> void:
	_driven = true
	var probe := HistoryProbe.new()
	# Only the hook shines, alternating black and white. With a two-frame
	# limit, ask the hook to discard even the one previous sample.
	var missing := _tracer.start(self, _camera, _environment, _sun, {"denoiser": probe, "defines": "#define PT_MATTE 1", "hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = frame.ambient.rgb + frame.sun_color.rgb;
	return true;
}
#define PT_HOOK_SHINE
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) {
	return vec3(float(frame.info.x & 1u));
}
#define PT_HOOK_HISTORY
float pt_hook_history(PtSurface s, float history) {
	return frame.counts.y == 2u ? 0.0 : history;
}
"""})
	if missing != "" or not await _traced(12):
		_result("available", missing == "", missing)
		_finish()
		return
	var sky := Image.create(16, 8, false, Image.FORMAT_RGBAH)
	sky.fill(Color.SKY_BLUE)
	_tracer._sky_image = sky
	await _traced(8)
	var changed := false
	for i in range(1, probe.frames.size() - 1):
		if probe.frames[i][1] == sky and probe.frames[i - 1][1] != sky:
			changed = probe.frames[i][2] == 1 and probe.frames[i + 1][2] == 0
	_result("new sky resets history on its first frame only", changed)
	var meshes := find_children("*", "MeshInstance3D", true, false)
	for mesh in meshes: mesh.hide()
	await _frames(8)
	for mesh in meshes: mesh.show()
	await _traced(8)
	var resumed := false
	for i in range(1, probe.frames.size() - 1):
		if probe.frames[i][0] > probe.frames[i - 1][0] + 1:
			resumed = probe.frames[i][2] == 1 and probe.frames[i + 1][2] == 0
	_result("tracing resumes with fresh history after an empty scene", resumed)
	await _check_colour_history()
	await _check_specular_history()
	_tracer.stop()
	_finish()

func _check_colour_history() -> void:
	var effect: Effect = _tracer._effect
	var green := Color(0.0, Color.RED.get_luminance() / Color.GREEN.get_luminance(), 0.0)
	var floor_uv := _camera.unproject_position(Vector3(0.5, 0.0, 1.5)) / get_viewport().get_visible_rect().size
	for source: String in ["sky", "sun"]:
		_sun.light_energy = 1.0 if source == "sun" else 0.0
		_sun.light_color = Color.RED
		_tracer.sky = Color.RED if source == "sky" else Color.BLACK
		await _traced(26)
		if source == "sky": _tracer.sky = green
		else: _sun.light_color = green.linear_to_srgb()
		await _traced(2)
		var sample := {}
		RenderingServer.call_on_render_thread(func() -> void:
			var rd := RenderingServer.get_rendering_device()
			var rid := effect.image("light")
			var format := rd.texture_get_format(rid)
			var pixel := Vector2i(floor_uv * Vector2(format.width, format.height))
			var offset := 8 * (pixel.y * format.width + pixel.x)
			var bytes := rd.texture_get_data(rid, 0)
			sample.value = Color(bytes.decode_half(offset), bytes.decode_half(offset + 2), bytes.decode_half(offset + 4))
		)
		await _frames(2)
		var light: Color = sample.get("value", Color.BLACK)
		_result("equal-luminance %s colour cut discards the old light" % source,
			light.r < 0.001 and absf(light.g - green.g) < 0.002, str(light))

func _check_specular_history() -> void:
	var effect: Effect = _tracer._effect
	var floor_uv := _camera.unproject_position(Vector3(0.5, 0.0, 1.5)) / get_viewport().get_visible_rect().size
	for limit in [24, 1, 2]:
		_tracer.history = limit
		if not await _traced(8): return
		var sample := {}
		RenderingServer.call_on_render_thread(func() -> void:
			var rd := RenderingServer.get_rendering_device()
			var rid := effect.image("specular")
			var format := rd.texture_get_format(rid)
			var image := Image.create_from_data(format.width, format.height, false, Image.FORMAT_RGBAH, rd.texture_get_data(rid, 0))
			sample.floor = image.get_pixelv(Vector2i(floor_uv * Vector2(image.get_size())))
			sample.expected = float(effect._frame_data.decode_u32(272) & 1)
		)
		await _frames(2)
		var shine: Color = sample.get("floor", Color.TRANSPARENT)
		if limit == 24:
			_result("highlights accumulate with history", shine.a > 1.0 and shine.r > 0.1 and shine.r < 0.9, str(shine))
		else:
			var reason := "one-frame limit" if limit == 1 else "history hook"
			_result("highlights respect the " + reason, shine.a == 1.0 and shine.r == sample.expected, str(shine))

## Compare the same matte scene with and without separate reflection storage.
func _run_matte() -> void:
	_driven = true
	var references := {}
	for specular in [true, false]:
		var setup := {"defines": "#define PT_MATTE 1"} if specular else {"specular": false}
		var missing := _tracer.start(self, _camera, _environment, _sun, setup)
		if missing != "":
			_result("matte tracer available", false, missing)
			break
		var effect: Effect = _tracer._effect
		for scale in [1, 3]:
			_tracer.resolution_scale = scale
			if not await _traced(SETTLE): break
			var picture := await _shot("matte%d_%s" % [scale, specular])
			var storage := {}
			RenderingServer.call_on_render_thread(func() -> void:
				var rd := RenderingServer.get_rendering_device()
				storage.available = effect.image("specular").is_valid()
				storage.bytes = 0
				for name in ["specular0", "specular1"]:
					var format := rd.texture_get_format(effect._images[name])
					storage.bytes += format.width * format.height * 8
			)
			await _frames(2)
			_result("specular image availability follows setup", storage.get("available") == specular)
			if specular:
				references[scale] = [picture, storage.bytes]
			else:
				var difference := _difference(references[scale][0], picture)
				print("MEASURE matte 1/%d: %d bytes saved, mean difference %.3f of 255" % [scale, references[scale][1] - storage.bytes, difference])
				_result("matte bindings use two single pixels", storage.bytes == 16)
				_result("matte lighting is unchanged at 1/%d" % scale, difference < 0.1)
		_tracer.stop()
		if _failures: break
	_finish()

func _run_guides() -> void:
	await _frames(90)
	var missing := _tracer.start(self, _camera, _environment, _sun, {"guides": true, "hooks": """
#define PT_HOOK_GUIDES
vec4 pt_hook_guides(PtSurface s, vec4 material) {
	if (pt_scale() > 1) material.gb = vec2(PT_PIXEL);
	return material;
}
"""})
	if missing != "" or not await _traced(SETTLE):
		_result("available", missing == "", missing)
		_finish()
		return
	var smoothed := await _shot("guides_smoothed")
	# The light as traced, as a denoiser of its own (DLSS Ray Reconstruction) takes it.
	_tracer.view_flags = 1
	_tracer.filter_passes = 0
	await _traced(4)
	var raw := await _shot("guides_raw")
	_result("the light reaches the picture as traced", _difference(smoothed, raw) > 0.5, "mean %.2f of 255" % _difference(smoothed, raw))
	var effect: Effect = _tracer._effect
	var material := {}
	var read_guides := func() -> void:
		var rid := effect.image("material")
		if rid.is_valid():
			var rd := RenderingServer.get_rendering_device()
			var format := rd.texture_get_format(rid)
			material.size = Vector2i(format.width, format.height)
			material.data = rd.texture_get_data(rid, 0)
			material.shared = effect.image("surface") == effect.image("guide")
			var bytes := 0
			for texture: RID in effect._images.values():
				var info := rd.texture_get_format(texture)
				bytes += info.width * info.height * (4 if info.format == RenderingDevice.DATA_FORMAT_R32_UINT else 8)
			material.bytes = bytes
	RenderingServer.call_on_render_thread(read_guides)
	await _frames(2)
	_result("the material image is made", material.has("data"))
	if material.has("data"):
		print("MEASURE full-resolution images with guides: %d bytes" % material.bytes)
		_result("full-resolution surface uses the current guide", material.shared)
		_result("filtering reuses history storage", material.bytes <= material.size.x * material.size.y * 80 + 4)
		var image := Image.create_from_data(material.size.x, material.size.y, false, Image.FORMAT_RGBAH, material.data)
		var floor_at := Vector2i(_camera.unproject_position(Vector3(0.5, 0.0, 1.5)) * Vector2(material.size) / get_viewport().get_visible_rect().size)
		var wall_at := Vector2i(_camera.unproject_position(Vector3(-3.89, 1.0, 0.5)) * Vector2(material.size) / get_viewport().get_visible_rect().size)
		var on_floor := image.get_pixelv(floor_at)
		var on_wall := image.get_pixelv(wall_at)
		_result("the glossy floor is told with its roughness and its reflection", absf(on_floor.r - 0.22) < 0.02 and on_floor.a > 0.0, str(on_floor))
		_result("the matte wall is told rough, without a reflection", on_wall.r > 0.8 and on_wall.a == 0.0, str(on_wall))
		_tracer.resolution_scale = 3
		await _frames(5)
		RenderingServer.call_on_render_thread(read_guides)
		await _frames(2)
		print("MEASURE third-resolution images with guides: %d bytes" % material.bytes)
		_result("scaled lighting keeps a separate full-resolution surface", not material.shared)
		var grouped := Image.create_from_data(material.size.x, material.size.y, false, Image.FORMAT_RGBAH, material.data)
		var correct := true
		for y in 3:
			for x in 3:
				var at := floor_at + Vector2i(x, y)
				var guide := grouped.get_pixelv(at)
				if guide.g != at.x or guide.b != at.y: correct = false
		_result("guide hooks see the picture coordinates of all nine pixels", correct)
	_tracer.view_flags = 0
	_tracer.filter_passes = 4
	_finish()

func _run_features() -> void:
	await _frames(90)
	_tracer.start(self, _camera, _environment, _sun, {"motion": not "--no-motion" in OS.get_cmdline_user_args()})
	if not await _traced(10):
		_finish()
		return
	await _measure_still()
	await _measure_motion()
	await _measure_shadow()
	await _measure_motion(2)
	_finish()

## The picture with the noise gone: the mean of several of many samples. (One
## long average drifts: the history's half floats lose its small steps.)
func _converged(label: String, scale := 1) -> Image:
	const PICTURES := 12
	var kept := [_tracer.samples, _tracer.history, _tracer.resolution_scale]
	_tracer.samples = 8
	_tracer.history = 24
	_tracer.resolution_scale = scale
	_tracer.reset_history()
	var sums := PackedInt32Array()
	var image: Image = null
	for picture in PICTURES:
		await _traced(26)
		image = await _shot(label)
		var data := image.get_data()
		sums.resize(data.size())
		for i in data.size(): sums[i] += data[i]
	var mean := PackedByteArray()
	mean.resize(sums.size())
	for i in sums.size(): mean[i] = roundi(float(sums[i]) / PICTURES)
	_tracer.samples = kept[0]
	_tracer.history = kept[1]
	_tracer.resolution_scale = kept[2]
	_tracer.reset_history()
	return Image.create_from_data(image.get_width(), image.get_height(), false, image.get_format(), mean)

func _measure_still() -> void:
	var goal := await _converged("goal_still")
	for scale: int in [1, 2, 3, 4]:
		_tracer.resolution_scale = scale
		_tracer.reset_history()
		await _traced(6)
		var early := _difference(goal, await _shot("still%d_early" % scale))
		await _traced(60)
		var settled := _difference(goal, await _shot("still%d" % scale))
		var gpu := await _gpu_time()
		var timing := "%.2f ms GPU p25" % gpu if gpu > 0.0 else "GPU timing unavailable"
		print("MEASURE still, 1/%d resolution: %.2f after 6 frames, %.2f settled, %s" % [scale, early, settled, timing])
		_result("1/%d resolution is close to the converged picture" % scale, settled < [1.0, 1.4, 1.8, 2.2][scale - 1], "%.2f" % settled)
		if scale > 1:
			_result("1/%d history sharpens a still picture" % scale, settled < early)
	_tracer.resolution_scale = 1

## A box sliding and turning, and a bending pole: their light must keep up with
## them, without noise.
func _measure_motion(scale := 1) -> void:
	_driven = true
	_tracer.resolution_scale = scale
	var from := _box.position
	for speed: float in [0.05, 0.015]:
		for i in 60:
			_box.position = Vector3(0.35 - (60 - i) * speed, 0.3, 0.9)
			_box.rotation.y = i * speed * 0.6
			_skeleton.set_bone_pose_rotation(1, Quaternion(Vector3.FORWARD, -0.6 + i * speed * 0.4))
			await get_tree().process_frame
		var label := "moving" if scale == 1 else "moving%d" % scale
		var moving := await _shot(label)
		var goal := await _converged("goal_" + label)
		print("MEASURE moving %.1f m/s at 1/%d: %.2f on the box, %.2f on the pole, %.2f everywhere" % [speed * 60.0, scale,
			_difference_in(goal, moving, _area_of(_box)), _difference_in(goal, moving, _area_of(_skeleton.get_child(0))), _difference(goal, moving)])
	_box.position = from
	_box.rotation = Vector3.ZERO
	_tracer.resolution_scale = 1
	_driven = false

## Force solid shadows even in a scene with cutouts.
func _run_solid_shadow() -> void:
	_driven = true
	var missing := _tracer.start(self, _camera, _environment, _sun, {"defines": "#define PT_SOLID_SHADOWS 1"})
	if missing == "" and await _traced(SETTLE):
		await _measure_shadow()
	else:
		_result("solid shadows available", false, missing)
	_finish()

## A box sliding past the lamp, with the sun out: its shadow on the floor must not stay behind.
func _measure_shadow() -> void:
	_driven = true
	_sun.visible = false
	var from := _box.position
	var floor_seen := Rect2i(Vector2i(_camera.unproject_position(Vector3(-0.4, 0.0, 0.1))), Vector2i.ZERO)
	for corner: Vector3 in [Vector3(1.9, 0, 0.1), Vector3(-0.4, 0, 1.5), Vector3(1.9, 0, 1.5)]:
		floor_seen = floor_seen.expand(Vector2i(_camera.unproject_position(corner)))
	for i in 61:
		_box.position = Vector3(-0.6, 0.3, 1.4 - 0.03 * (60 - i) if i < 30 else 0.5 + 0.03 * (i - 30))
		_box.rotation.y = 0.0
		await get_tree().process_frame
	var pictures: Array[Image] = []
	for wait: int in [0, 5, 10]:
		await _frames(wait)
		pictures.append(await _shot("shadow%d" % wait))
	var goal := await _converged("goal_shadow")
	var off := pictures.map(func(picture: Image) -> float: return _difference_in(goal, picture, floor_seen))
	print("MEASURE shadow of a box at 1.8 m/s by a lamp: %.2f as it stops, %.2f after 6 frames, %.2f after 17" % off)
	_result("the lamp shadow catches up within six frames", off[1] < 2.5, "%.2f of 255" % off[1])
	_box.position = from
	_sun.visible = true
	_driven = false

## Where an object is on screen.
func _area_of(node: MeshInstance3D) -> Rect2i:
	var box := node.get_aabb()
	var area := Rect2(_camera.unproject_position(node.global_transform * box.get_endpoint(0)), Vector2.ZERO)
	for i in 8: area = area.expand(_camera.unproject_position(node.global_transform * box.get_endpoint(i)))
	return Rect2i(area).intersection(Rect2i(Vector2i.ZERO, get_viewport().get_visible_rect().size))

func _difference_in(a: Image, b: Image, area: Rect2i) -> float:
	return _difference(a.get_region(area), b.get_region(area))

## Lower quartile of complete GPU timings, as in bench.gd.
func _gpu_time() -> float:
	var rd := RenderingServer.get_rendering_device()
	var times := PackedFloat64Array()
	for frame in 120:
		await get_tree().process_frame
		var from := -1
		for i in rd.get_captured_timestamps_count():
			if rd.get_captured_timestamp_name(i) == "PT begin": from = rd.get_captured_timestamp_gpu_time(i)
			elif rd.get_captured_timestamp_name(i) == "PT end" and from >= 0:
				var elapsed := rd.get_captured_timestamp_gpu_time(i) - from
				if elapsed > 0: times.append(elapsed / 1000000.0)
				from = -1
	if times.is_empty(): return 0.0
	times.sort()
	return times[times.size() / 4]

## What does not fit keeps raster light, and is taken in once there is room.
func _run_budget() -> void:
	await _frames(90)
	var corners := 0
	for node: Node in find_children("*", "MeshInstance3D", true, false):
		var mesh := (node as MeshInstance3D).mesh
		for i in mesh.get_surface_count(): corners += (mesh.surface_get_arrays(i)[Mesh.ARRAY_INDEX] as PackedInt32Array).size()
	var extra := MeshInstance3D.new()
	var ball := SphereMesh.new()
	extra.mesh = ball
	extra.material_override = _material(Color.ORANGE)
	extra.position = Vector3(-2.0, 0.5, 0.4)
	add_child(extra)
	move_child(extra, 0)
	_tracer.start(self, _camera, _environment, _sun, {"corners": corners + 100})
	if not await _traced(20):
		_finish()
		return
	var limited := _tracer.stats()
	_result("what does not fit is left out", limited.skipped > 0 and limited.skipped_over_budget == limited.skipped, str(limited))
	_tracer.view_flags = Effect.VIEW_MATCH
	await _frames(4)
	var counts := _match_counts(await _shot("budget"))
	_result("and keeps its raster light", counts.y > 0.0005, "missed %.2f%%" % (counts.y * 100.0))
	extra.queue_free()
	if not await _traced(150):
		_finish()
		return
	counts = _match_counts(await _shot("budget_after"))
	var restored := _tracer.stats()
	_result("and is traced once there is room", restored.skipped == 0 and restored.skipped_over_budget == 0
		and restored.skipped_total >= limited.skipped and counts.y + counts.z < 0.0005, "missed %.2f%%, %s" % [counts.y * 100.0, restored])
	_finish()

func _run_fallback() -> void:
	await _frames(90)
	var raster := await _shot("fallback_raster")
	Effect.test_failure = _fail
	var reasons := []
	_tracer.failed.connect(func(reason: String) -> void: reasons.append(reason))
	_tracer.start(self, _camera, _environment, _sun)
	if _fail == "textures" and await _traced(12):
		var effect: Effect = _tracer._effect
		effect.queue_layer(8, Image.create(effect.layer_size, effect.layer_size, true, Image.FORMAT_RGBA8).get_data())
	if _fail == "grow" and await _traced(12):
		var plane := PlaneMesh.new()
		plane.subdivide_width = 260
		plane.subdivide_depth = 260
		_add_mesh(plane, _material(Color.WHITE), Vector3(0, -40, 0))
	for i in 600:
		await get_tree().process_frame
		if not reasons.is_empty(): break
	_result("a %s failure is reported" % _fail, not reasons.is_empty(), str(reasons))
	await _frames(20)
	var after := await _shot("fallback_after")
	_result("a %s failure leaves the raster as it was" % _fail, _difference(raster, after) < 0.05, "mean %.3f of 255" % _difference(raster, after))
	_finish()

func _frames(count: int) -> void:
	for i in count: await get_tree().process_frame

## Waits until `count` more frames were traced.
func _traced(count: int) -> bool:
	var target := int(_tracer.stats().get("traced_frames", 0)) + count
	for i in 1200:
		await get_tree().process_frame
		if int(_tracer.stats().get("traced_frames", 0)) >= target: return true
	_result("frames are traced", false, "stopped at %s" % str(_tracer.stats()))
	return false

func _shot(label: String) -> Image:
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	image.convert(Image.FORMAT_RGB8)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(OUT))
	image.save_png(OUT.path_join(label + ".png"))
	return image

func _compare(label: String, image: Image) -> void:
	var path := ProjectSettings.globalize_path(REFERENCE.path_join(label + ".png"))
	if _update:
		DirAccess.make_dir_recursive_absolute(path.get_base_dir())
		image.save_png(path)
		print("saved reference ", path)
		return
	if not FileAccess.file_exists(path):
		_result("%s matches its reference" % label, false, "no reference: run with --update")
		return
	var reference := Image.load_from_file(path)
	reference.convert(Image.FORMAT_RGB8)
	if reference.get_size() != image.get_size():
		_result("%s matches its reference" % label, false, "size %s, reference %s" % [image.get_size(), reference.get_size()])
		return
	var mean := _difference(reference, image)
	_result("%s matches its reference" % label, mean < MEAN_LIMIT, "mean %.3f of 255" % mean)

## Mean absolute difference, of 255.
func _difference(a: Image, b: Image) -> float:
	var x := a.get_data()
	var y := b.get_data()
	var sum := 0
	for i in x.size(): sum += absi(x[i] - y[i])
	return float(sum) / x.size()

## Shares of the picture in the match view: found, missed (orange), not
## traceable (red).
func _match_counts(image: Image) -> Vector3:
	var data := image.get_data()
	var found := 0
	var missed := 0
	var other := 0
	for i in range(0, data.size(), 3):
		var r := data[i]
		var g := data[i + 1]
		if g > 200 and r < 150: found += 1
		elif r > 200 and g > 150: missed += 1
		elif r > 200 and g < 120: other += 1
	return Vector3(found, missed, other) / float(data.size() / 3)

func _missed(image: Image) -> float:
	var counts := _match_counts(image)
	return counts.y + counts.z

## GPU time of the tracer's passes in the last captured frame.
func _times() -> void:
	var rd := RenderingServer.get_rendering_device()
	var before := -1
	var text := ""
	for i in rd.get_captured_timestamps_count():
		var label := rd.get_captured_timestamp_name(i)
		if not label.begins_with("PT "): continue
		var at := rd.get_captured_timestamp_gpu_time(i)
		if before >= 0: text += "  %s %.2f ms" % [label.substr(3), (at - before) / 1000000.0]
		before = at
	print("TIME %s %s%s" % [rd.get_device_name(), get_viewport().get_visible_rect().size, text])

func _result(label: String, passed: bool, detail := "") -> void:
	if not passed: _failures += 1
	print("CHECK %s: %s%s" % ["ok  " if passed else "FAIL", label, " (%s)" % detail if detail != "" else ""])

func _finish() -> void:
	if _ended: return
	_ended = true
	print("CHECKS %s" % ("passed" if _failures == 0 else "failed: %d" % _failures))
	get_tree().quit(0 if _failures == 0 else 1)

# -- the scene ------------------------------------------------------------------

func _material(colour: Color, roughness := 0.9, metallic := 0.0) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = colour
	material.roughness = roughness
	material.metallic = metallic
	return material

func _add_mesh(mesh: Mesh, material: Material, at: Vector3, turn := Vector3.ZERO) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = material
	node.position = at
	node.rotation_degrees = turn
	add_child(node)
	return node

func _box_mesh(size: Vector3) -> BoxMesh:
	var mesh := BoxMesh.new()
	mesh.size = size
	return mesh

func _build() -> void:
	_environment = Environment.new()
	_environment.background_mode = Environment.BG_COLOR
	_environment.background_color = Color(0.25, 0.35, 0.5)
	_environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_environment.ambient_light_color = Color(0.55, 0.65, 0.8)
	_environment.ambient_light_energy = 0.35
	_environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = _environment
	add_child(world)

	_sun = DirectionalLight3D.new()
	_sun.rotation_degrees = Vector3(-50, 35, 0)
	_sun.light_energy = 0.9
	_sun.shadow_enabled = true
	add_child(_sun)
	var omni := OmniLight3D.new()
	omni.position = Vector3(-1.6, 1.1, 1.2)
	omni.light_color = Color(1.0, 0.7, 0.35)
	omni.light_energy = 1.4
	omni.omni_range = 4.0
	omni.shadow_enabled = true
	add_child(omni)
	var spot := SpotLight3D.new()
	spot.position = Vector3(2.2, 2.6, 0.6)
	spot.rotation_degrees = Vector3(-90, 0, 0)
	spot.spot_range = 5.0
	spot.spot_angle = 28.0
	spot.light_color = Color(0.5, 0.7, 1.0)
	spot.light_energy = 3.0
	spot.shadow_enabled = true
	add_child(spot)

	# The room: a glossy floor, a red and a green wall, a grey back.
	_add_mesh(_box_mesh(Vector3(8, 0.2, 6)), _material(Color(0.55, 0.55, 0.55), 0.22), Vector3(0, -0.1, 0))
	_add_mesh(_box_mesh(Vector3(0.2, 3, 6)), _material(Color(0.8, 0.15, 0.12)), Vector3(-4, 1.5, 0))
	_add_mesh(_box_mesh(Vector3(0.2, 3, 6)), _material(Color(0.15, 0.6, 0.2)), Vector3(4, 1.5, 0))
	_add_mesh(_box_mesh(Vector3(8, 3, 0.2)), _material(Color(0.75, 0.75, 0.72)), Vector3(0, 1.5, -3))
	# A glowing sign on the back wall.
	var glow := _material(Color.BLACK)
	glow.emission_enabled = true
	glow.emission = Color(0.2, 0.9, 1.0)
	glow.emission_energy_multiplier = 2.0
	_add_mesh(_box_mesh(Vector3(1.6, 0.4, 0.05)), glow, Vector3(0.2, 2.1, -2.86))
	# A cutout fence in front of it.
	var holes := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64: holes.set_pixel(x, y, Color(0.75, 0.6, 0.35, 1.0 if (x / 8 + y / 8) % 2 == 0 else 0.0))
	holes.generate_mipmaps()
	var fence := _material(Color.WHITE)
	fence.albedo_texture = ImageTexture.create_from_image(holes)
	fence.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
	fence.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	fence.cull_mode = BaseMaterial3D.CULL_DISABLED
	var quad := QuadMesh.new()
	quad.size = Vector2(1.4, 1.4)
	_add_mesh(quad, fence, Vector3(-2.4, 0.7, -1.2), Vector3(0, 20, 0))
	# A shiny ball, a moving box.
	var ball := SphereMesh.new()
	ball.radius = 0.5
	ball.height = 1.0
	_add_mesh(ball, _material(Color(0.9, 0.75, 0.4), 0.15, 1.0), Vector3(1.2, 0.5, -0.8))
	_box = _add_mesh(_box_mesh(Vector3(0.6, 0.6, 0.6)), _material(Color(0.85, 0.85, 0.9)), Vector3(-0.6, 0.3, 0.9))
	_build_pole()
	_build_blob()

	_camera = Camera3D.new()
	_camera.position = Vector3(0, 2.4, 5.6)
	_camera.fov = 55
	add_child(_camera)
	_camera.look_at(Vector3(0, 0.8, -0.5))

## A two-bone pole, skinned.
func _build_pole() -> void:
	_skeleton = Skeleton3D.new()
	_skeleton.add_bone("root")
	_skeleton.add_bone("tip")
	_skeleton.set_bone_parent(1, 0)
	_skeleton.set_bone_rest(1, Transform3D(Basis.IDENTITY, Vector3(0, 0.8, 0)))
	_skeleton.reset_bone_poses()
	_skeleton.position = Vector3(2.4, 0, 0.6)
	add_child(_skeleton)
	var cylinder := CylinderMesh.new()
	cylinder.top_radius = 0.18
	cylinder.bottom_radius = 0.22
	cylinder.height = 1.6
	cylinder.rings = 16
	var arrays := cylinder.get_mesh_arrays()
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	for i in vertices.size():
		vertices[i].y += 0.8
		var w := smoothstep(0.5, 1.1, vertices[i].y)
		bones.append_array([0, 1, 0, 0])
		weights.append_array([1.0 - w, w, 0.0, 0.0])
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var pole := MeshInstance3D.new()
	pole.mesh = mesh
	pole.material_override = _material(Color(0.8, 0.5, 0.85))
	_skeleton.add_child(pole)
	pole.skin = _skeleton.create_skin_from_rest_transforms()
	pole.skeleton = NodePath("..")

## A ball with a blend shape that squashes it.
func _build_blob() -> void:
	var ball := SphereMesh.new()
	ball.radius = 0.4
	ball.height = 0.8
	ball.radial_segments = 32
	ball.rings = 16
	var arrays := ball.get_mesh_arrays()
	var shape := []
	shape.resize(Mesh.ARRAY_MAX)
	var vertices: PackedVector3Array = (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).duplicate()
	for i in vertices.size(): vertices[i] *= Vector3(1.5, 0.5, 1.5)
	shape[Mesh.ARRAY_VERTEX] = vertices
	shape[Mesh.ARRAY_NORMAL] = arrays[Mesh.ARRAY_NORMAL]
	shape[Mesh.ARRAY_TANGENT] = arrays[Mesh.ARRAY_TANGENT]
	shape.resize(3)
	var mesh := ArrayMesh.new()
	mesh.add_blend_shape("squash")
	mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [shape])
	_blob = MeshInstance3D.new()
	_blob.mesh = mesh
	_blob.material_override = _material(Color(0.3, 0.5, 0.9))
	_blob.position = Vector3(-0.6, 0.45, -1.4)
	add_child(_blob)
