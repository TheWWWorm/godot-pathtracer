extends "res://lab/lab.gd"
## How fast the tracer is where it has as much to do as in a game: a street at
## dusk with hundreds of things, leaves with holes in them, things that move,
## and 48 lamps.
##   godot --path . --disable-vsync res://lab/bench.tscn -- --bench
##       the milliseconds of each step (MEASURE lines), seen from above and from the street
##   godot --path . --disable-vsync res://lab/bench.tscn -- --ab=PT_MATTE:1,BOUNCE_REACH:40
##       the same, against itself with such GLSL macros (several sets: A:1;B:2,C:3), turn by
##       turn. Two versions of the tracer compare best this way: put what is new between
##       #if and #endif
##   --size=2560x1440 other than 1920x1080; --turns=3 repeats it all; --picture saves pictures
##       and says how far the one with the macros is from the one without
##   --scale=2 traces one lighting sample per 2x2 cell (1 to 4)
##   --pan moves the camera sideways while tracking the centre of each view
##   --short-history forces the first-pass spatial noise estimate on every surface
##   --moving-lamps uses a 16-light budget and moves the lamps along the street
##   --fullbright makes objects above the pavement emit their own colour on secondary hits
##   --textured adds opaque brick textures to the ground, walls and moving objects
##   --ab=linear_mips:0 compares generated colour mip levels before and after filtering
## Nothing else should be using the graphics card.

const THINGS := 260
const PLANTS := 90
const LAMPS := 48
const MOVERS := 36
const WARM := 90       # frames not counted
const COUNTED := 500
const VIEWS := {"above": [Vector3(0, 19, 15), Vector3(0, 0, 1)], "street": [Vector3(-3, 1.8, 24), Vector3(2, 1.2, -10)]}

var _movers: Array[MeshInstance3D] = []
var _homes: Array[Vector3] = []
var _lamps: Array[OmniLight3D] = []
var _clock := 0.0
var _still := false
var _benchmarking := false
var _pan := false
var _moving_lamps := false
var _view := ""
var _failure := ""

func _ready() -> void:
	super()
	if "--bench" in OS.get_cmdline_user_args() and _ab == "": _run([""])

func _run_ab() -> void:
	_run([""] + Array(_ab.split(";")))

func _process(delta: float) -> void:
	if _still: return
	_clock += 1.0 / 60.0 if _benchmarking else delta
	_place()

func _place() -> void:
	if _pan and not _view.is_empty():
		_camera.position = VIEWS[_view][0] + Vector3.RIGHT * (3.0 * sin(_clock * PI / 4.0))
		_camera.look_at(VIEWS[_view][1])
	# Every fourth lamp flickers, as a fire does.
	for i in range(0, _lamps.size(), 4): _lamps[i].light_energy = 1.5 + 0.1 * sin(_clock * 9.0 + i)
	if _moving_lamps:
		for i in _lamps.size():
			_lamps[i].position.z = -25.2 + (i / 2) * 7.2 + 2.0 * sin(_clock * 1.5 + i)
	for i in _movers.size():
		_movers[i].position = _homes[i] + Vector3(sin(_clock * 0.9 + i), 0, cos(_clock * 0.7 + i * 2.0)) * 1.5
		_movers[i].rotation.y = _clock + i

func _run(variants: Array) -> void:
	_benchmarking = true
	var size := Vector2i(1920, 1080)
	var turns := 2
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--scale="): _tracer.resolution_scale = clampi(int(arg.get_slice("=", 1)), 1, 4)
		if arg.begins_with("--size="): size = Vector2i(int(arg.get_slice("=", 1).get_slice("x", 0)), int(arg.get_slice("=", 1).get_slice("x", 1)))
		elif arg.begins_with("--turns="): turns = int(arg.get_slice("=", 1))
	var pictures := "--picture" in OS.get_cmdline_user_args()
	_pan = "--pan" in OS.get_cmdline_user_args()
	_tracer.failed.connect(func(reason: String) -> void: _failure = reason)
	if "--short-history" in OS.get_cmdline_user_args(): _tracer.history = 1
	Engine.max_fps = 0
	get_window().content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
	get_window().size = size
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	await _frames(30)
	print("BENCH %s, %s, 1/%d resolution" % [RenderingServer.get_video_adapter_name(), get_viewport().get_visible_rect().size, _tracer.resolution_scale])
	for view: String in VIEWS:
		_view = view
		_camera.position = VIEWS[view][0]
		_camera.look_at(VIEWS[view][1])
		var all := []      # by variant: label -> the milliseconds of every frame
		var shots := []
		for variant in variants: all.append({})
		for turn in turns * variants.size():
			var which := turn % variants.size()
			var encoded: bool = variants[which] == "linear_mips:0"
			var setup := {"defines": "" if encoded else _macros(variants[which]),
				"linear_mips": not encoded, "lights": 16 if _moving_lamps else 96}
			if "--fullbright" in OS.get_cmdline_user_args():
				setup.hooks = """
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	if (h.position.y > 0.1) {
		h.emission = h.albedo;
		h.albedo = vec3(0.0);
	}
}
"""
			_tracer.start(self, _camera, _environment, _sun, setup)
			if not await _begun():
				_finish()
				return
			# Replay identical lamp flicker and geometry on each turn, even
			# when compilation or rendering takes longer for one variant.
			_clock = 0.0
			_place()
			_tracer.reset_history()
			await _frames(WARM)
			await _gather(all[which])
			if _moving_lamps and turn < variants.size():
				await _check_moving_lamps("PT_LAMP_CELLS" in variants[which])
			if pictures and turn < variants.size():
				# Everything where it always is.
				_still = true
				_clock = 4.0
				_place()
				await _frames(60)
				shots.append(await _converged("bench_%s_%d" % [view, which], _tracer.resolution_scale))
				shots[-1].save_png(OUT.path_join("bench_%s_%d.png" % [view, which]))
				# The noise: how far a few frames come from that, as they are and smoothed.
				var passes := _tracer.filter_passes
				for kind: int in [0, passes]:
					var sum := 0.0
					for take in 4:
						_tracer.filter_passes = kind
						_tracer.reset_history()
						await _traced(12)
						# Variants may intentionally differ in brightness. Measure
						# noise against each one's own converged image.
						sum += _error(shots[which], await _shot("bench_noise")) / 4.0
					all[which]["noise smoothed" if kind > 0 else "noise"] = [sum]
				_tracer.filter_passes = passes
				_still = false
			_tracer.stop()
			await _frames(10)
		for which in variants.size():
			var text := ""
			for label: String in all[which]:
				var times: Array = all[which][label]
				times.sort()
				text += "  %s %.4f (%.4f)" % [label, times[times.size() / 4], times[0]]
			print("MEASURE %s%s%s, ms at the first quarter (and least):%s" % [view, " panning" if _pan else "", "" if which == 0 else " with " + String(variants[which]), text])
		for which in range(1, shots.size()):
			print("MEASURE %s with %s: the pictures differ by %.2f of 255, brightness %.2f and %.2f" % [view, variants[which], _difference(shots[0], shots[which]), _brightness(shots[0]), _brightness(shots[which])])
	_finish()

# Check outside the timed interval. Some drivers group the lamp sort
# with scene construction and report zero for the first timestamp.
func _check_moving_lamps(grid: bool) -> void:
	var effect := _tracer._effect
	var samples := []
	for i in 2:
		RenderingServer.call_on_render_thread(func() -> void:
			samples.append([effect._light_count, effect._lamp_sorts, effect._lights_sent.decode_float(8)])
		)
		await _frames(3)
	var changed: bool = samples[0][2] != samples[1][2]
	var sorted: bool = samples[0][1] < samples[1][1] if grid else samples[1][1] == 0
	_result("16 moving lamps with grid updates" if grid else "16 moving lamps without grid updates",
		samples[0][0] == 16 and samples[1][0] == 16 and changed and sorted)

static func _macros(of: String) -> String:
	return "" if of == "" else "#define " + of.replace(":", " ").replace(",", "\n#define ")

func _brightness(image: Image) -> float:
	var sum := 0
	var data := image.get_data()
	for value in data: sum += value
	return float(sum) / data.size()

## Waits for the tracer to take over (it may have to compile).
func _begun() -> bool:
	var until := Time.get_ticks_msec() + 120000
	while Time.get_ticks_msec() < until:
		await get_tree().process_frame
		if not _failure.is_empty():
			_result("benchmark starts tracing", false, _failure)
			return false
		if int(_tracer.stats().get("traced_frames", 0)) > 5: return true
	_result("frames are traced", false)
	return false

# The milliseconds of each of the tracer's steps, their sum, and of the whole frame.
func _gather(times: Dictionary) -> void:
	var rd := RenderingServer.get_rendering_device()
	var last := Time.get_ticks_usec()
	for frame in COUNTED:
		await get_tree().process_frame
		var seen := {}
		var before := -1
		for i in rd.get_captured_timestamps_count():
			var label := rd.get_captured_timestamp_name(i)
			if not label.begins_with("PT "): continue
			var at := rd.get_captured_timestamp_gpu_time(i)
			if before >= 0:
				seen[label.substr(3)] = (at - before) / 1000000.0
				seen["all"] = seen.get("all", 0.0) + (at - before) / 1000000.0
			before = at
		var now := Time.get_ticks_usec()
		seen["frame"] = (now - last) / 1000.0
		last = now
		for label: String in seen:
			if not times.has(label): times[label] = []
			times[label].append(seen[label])

# Keep the scene layout and light colours identical with and without textures.
func _brick_paint(material: StandardMaterial3D, repeat: float) -> StandardMaterial3D:
	if not "--textured" in OS.get_cmdline_user_args(): return material
	var bricks := Image.create_empty(256, 256, false, Image.FORMAT_RGBA8)
	bricks.fill(Color(0.12, 0.1, 0.09))
	for row in 16:
		for column in range(-1, 8):
			var shade := 1.0 - 0.04 * ((row * 17 + column * 23) & 7)
			var x := column * 32 + (row & 1) * 16
			bricks.fill_rect(Rect2i(x, row * 16, 30, 14), Color(shade, shade, shade))
	bricks.generate_mipmaps()
	material.albedo_texture = ImageTexture.create_from_image(bricks)
	material.uv1_scale = Vector3(repeat, repeat, 1)
	return material

func _build() -> void:
	var dice := RandomNumberGenerator.new()
	dice.seed = 7
	_environment = Environment.new()
	_environment.background_mode = Environment.BG_COLOR
	_environment.background_color = Color(0.2, 0.25, 0.4)
	_environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_environment.ambient_light_color = Color(0.45, 0.55, 0.8)
	_environment.ambient_light_energy = 0.4
	_environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = _environment
	add_child(world)
	_sun = DirectionalLight3D.new()
	_sun.rotation_degrees = Vector3(-32, 40, 0)
	_sun.light_color = Color(1.0, 0.8, 0.6)
	_sun.light_energy = 0.8
	_sun.shadow_enabled = true
	add_child(_sun)
	_camera = Camera3D.new()
	_camera.fov = 60
	add_child(_camera)

	# A wet road between two pavements, and walls along them.
	_add_mesh(_box_mesh(Vector3(44, 0.2, 60)), _brick_paint(_material(Color(0.4, 0.38, 0.35)), 10), Vector3(0, -0.12, 0))
	_add_mesh(_box_mesh(Vector3(7, 0.2, 60)), _brick_paint(_material(Color(0.2, 0.2, 0.22), 0.25), 6), Vector3(0, -0.1, 0))
	var paint: Array[StandardMaterial3D] = []
	for i in 12: paint.append(_brick_paint(_material(Color.from_hsv(dice.randf(), 0.5, 0.75), dice.randf_range(0.35, 1.0)), 1.5))
	for i in 18:
		var side := -1.0 if i % 2 == 0 else 1.0
		var tall := dice.randf_range(3.0, 7.0)
		_add_mesh(_box_mesh(Vector3(5, tall, 5.6)), paint[i % 12], Vector3(side * 12.5, tall * 0.5, -26.0 + (i / 2) * 6.5))
	var shapes: Array[Mesh] = [_box_mesh(Vector3.ONE), CylinderMesh.new(), SphereMesh.new(), TorusMesh.new(), PrismMesh.new(), CapsuleMesh.new()]
	for i in THINGS:
		var node := _add_mesh(shapes[i % shapes.size()], paint[dice.randi() % 12],
			Vector3(dice.randf_range(3.6, 9.5) * (-1.0 if dice.randf() < 0.5 else 1.0), 0, dice.randf_range(-28, 28)), Vector3(0, dice.randf() * 360.0, 0))
		node.scale = Vector3.ONE * dice.randf_range(0.3, 1.0)
		node.position.y = node.scale.y * 0.5
	for i in MOVERS:
		var node := _add_mesh(shapes[5 if i % 2 == 0 else 0], paint[i % 12], Vector3(dice.randf_range(-3, 3), 0.7, dice.randf_range(-20, 20)))
		node.scale = Vector3.ONE * 0.7
		_movers.append(node)
		_homes.append(node.position)
	# Bushes of three crossed cards.
	var leaves := Image.create(128, 128, false, Image.FORMAT_RGBA8)
	for i in 160:
		var at := Vector2i(dice.randi() % 112, dice.randi() % 112)
		leaves.fill_rect(Rect2i(at, Vector2i(dice.randi_range(4, 14), dice.randi_range(4, 14))), Color(0.2, dice.randf_range(0.4, 0.6), 0.15, 1.0))
	leaves.generate_mipmaps()
	var leafy := _material(Color.WHITE)
	leafy.albedo_texture = ImageTexture.create_from_image(leaves)
	leafy.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	leafy.cull_mode = BaseMaterial3D.CULL_DISABLED
	var card := QuadMesh.new()
	card.size = Vector2(1.6, 1.6)
	for i in PLANTS:
		var place := Vector3(dice.randf_range(4.0, 10.0) * (-1.0 if i % 2 == 0 else 1.0), 0.8, dice.randf_range(-28, 28))
		for turn in 3: _add_mesh(card, leafy, place, Vector3(0, turn * 60.0 + i, 0))
	_moving_lamps = "--moving-lamps" in OS.get_cmdline_user_args()
	for i in (16 if _moving_lamps else LAMPS):
		var lamp := OmniLight3D.new()
		lamp.position = Vector3(3.4 * (-1.0 if i % 2 == 0 else 1.0), 2.6, -28.0 + (i / 2) * 2.4)
		lamp.light_color = Color.from_hsv(dice.randf_range(0.02, 0.14), 0.6, 1.0) if i % 4 else Color.from_hsv(dice.randf(), 0.7, 1.0)
		lamp.light_energy = 1.5
		lamp.omni_range = 6.0
		add_child(lamp)
		_lamps.append(lamp)
