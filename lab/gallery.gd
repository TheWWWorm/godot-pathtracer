extends "res://lab/lab.gd"
## Small scenes that each show one feature does what it should:
##   godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features

const PtScene := preload("res://addons/godot_pathtracer/pt_scene.gd")

var _stage: Node3D
var _sky_colours: Image

func _build() -> void:
	_environment = Environment.new()
	_environment.background_mode = Environment.BG_COLOR
	_environment.background_color = Color.BLACK
	_environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_environment.ambient_light_color = Color.BLACK
	_environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = _environment
	add_child(world)
	_sun = DirectionalLight3D.new()
	_sun.rotation_degrees = Vector3(-55, 30, 0)
	add_child(_sun)
	_camera = Camera3D.new()
	_camera.fov = 60
	add_child(_camera)

func _process(_delta: float) -> void:
	pass

func _run_features() -> void:
	await _frames(10)
	if "--colour-mips" in OS.get_cmdline_user_args():
		await _check_colour_mips()
		_finish()
		return
	if "--material-finish" in OS.get_cmdline_user_args():
		await _check_reflected_finish()
		await _check_orm_finish()
		_finish()
		return
	if "--deform-shadow" in OS.get_cmdline_user_args():
		await _check_deform_shadow()
		await _check_cutout_shadow()
		await _check_shared_shadow()
		_finish()
		return
	if "--bounce-sampling" in OS.get_cmdline_user_args():
		await _check_bounce_sampling()
		_finish()
		return
	if "--fullbright" in OS.get_cmdline_user_args():
		await _check_stop_black()
		await _check_glass_bounce()
		_finish()
		return
	if "--precision" in OS.get_cmdline_user_args():
		await _check_translation()
		await _check_pan_precision()
		await _check_spot()
		_finish()
		return
	if "--radiance" in OS.get_cmdline_user_args():
		await _check_hdr_history()
		await _check_glow_mask()
		await _check_posed_glow()
		_finish()
		return
	if "--cells" in OS.get_cmdline_user_args():
		await _check_cells()
		_finish()
		return
	if "--reflection-motion" in OS.get_cmdline_user_args():
		await _check_reflection_motion()
		await _check_specular_noise()
		await _check_reflected_diffuse()
		_finish()
		return
	if "--flash-trail" in OS.get_cmdline_user_args():
		await _check_flash_trail()
		_finish()
		return
	if "--lamp-grid" in OS.get_cmdline_user_args():
		await _check_lamp_grid()
		await _check_lamp_history()
		await _check_lamp_colour()
		await _check_rect_lamp()
		_finish()
		return
	if "--texture-growth" in OS.get_cmdline_user_args():
		await _check_soft_cards()
		await _check_cutout_colour()
		await _check_texture_growth()
		_finish()
		return
	if "--seams" in OS.get_cmdline_user_args():
		await _check_seams()
		_finish()
		return
	await _check_sky()
	await _check_mirror_lamp()
	await _check_glass_bounce()
	await _check_stop_black()
	await _check_hdr_history()
	await _check_path_weight()
	await _check_bounce_sampling()
	await _check_glow()
	await _check_glow_mask()
	await _check_posed_glow()
	await _check_deform_shadow()
	await _check_cutout_shadow()
	await _check_shared_shadow()
	await _check_flash_trail()
	await _check_lamp_history()
	await _check_lamp_colour()
	await _check_lamp_grid()
	await _check_rect_lamp()
	await _check_glass_switch()
	await _check_glass()
	await _check_maps()
	await _check_reflected_finish()
	await _check_orm_finish()
	await _check_native()
	await _check_colour_mips()
	await _check_soft_cards()
	await _check_cutout_colour()
	await _check_texture_growth()
	await _check_seams()
	await _check_orthographic()
	await _check_hooks()
	await _check_meshes()
	await _check_manners()
	_finish()

## Read the sampled pixel from each of four cells around the bottom-right
## corner. Only one of the four cells has both its dimensions complete.
class CellProbe extends RefCounted:
	var frames := []

	func denoise(effect: Effect, _buffers, _scene, size: Vector2i) -> bool:
		var rd := RenderingServer.get_rendering_device()
		var rid := effect.image("light")
		var format := rd.texture_get_format(rid)
		var data := rd.texture_get_data(rid, 0)
		var pixels := []
		for dy: int in [2, 1]:
			for dx: int in [2, 1]:
				var offset := ((format.height - dy) * format.width + format.width - dx) * 8
				pixels.append(Vector2i(data.decode_half(offset), data.decode_half(offset + 2)))
		_record.call_deferred([size, effect._scale, effect._frame_data.decode_u32(272), effect._frame_data.decode_u32(296), pixels])
		return false

	func _record(frame: Array) -> void:
		frames.append(frame)

func _check_cells() -> void:
	get_window().content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
	get_window().size = Vector2i(479, 299)
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(20, 20, 1)), _material(Color.WHITE), Vector3.ZERO)
	_look(Vector3(0, 0, 3), Vector3.ZERO)
	var probe := CellProbe.new()
	_tracer.resolution_scale = 4
	_tracer.history = 1
	var setup := {"specular": false, "denoiser": probe, "hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(vec2(PT_PIXEL), 0.0);
	return true;
}
"""}
	if not await _trace(24, setup): return
	for scale: int in [3, 2]:
		_tracer.resolution_scale = scale
		await _traced(18)
	_tracer.samples = 4
	await _traced(6)
	_tracer.samples = 1
	await _traced(6)
	_tracer.stop()
	await _frames(2)
	var continuous := true
	var last := -1
	var multi := false
	for frame: Array in probe.frames:
		if frame[2] != last + frame[3]: continuous = false
		last = frame[2]
		if frame[3] == 4: multi = true
	_result("sample numbers stay consecutive when the sample budget changes", continuous and multi)
	for scale: int in [4, 3, 2]:
		var seen := [{}, {}, {}, {}]
		var count := 0
		for frame: Array in probe.frames:
			if frame[1] != scale or frame[3] != 1: continue
			count += 1
			var size: Vector2i = frame[0]
			var last_cell := (size - Vector2i.ONE) / scale
			for i in 4:
				var start := (last_cell - Vector2i(1 - i % 2, 1 - i / 2)) * scale
				var extent := (size - start).min(Vector2i.ONE * scale)
				var pixel: Vector2i = frame[4][i]
				if count <= extent.x * extent.y and Rect2i(start, extent).has_point(pixel): seen[i][pixel] = true
		var visits := seen.map(func(cell: Dictionary): return cell.size())
		# Both dimensions are one short of a multiple of 2, 3 and 4.
		var edge := scale - 1
		var expected := [scale * scale, scale * edge, edge * scale, edge * edge]
		_result("1/%d visits every edge pixel once per cycle" % scale, visits == expected, str(visits))

	# Stable lighting samples the centre of the actual footprint even at a
	# partial edge. Exercise the shared reflection tile with object marks.
	probe.frames.clear()
	setup.defines = "#define PT_STABLE_CELLS 1\n#define PT_SEPARATE_SURFACES 1"
	setup.specular = true
	_tracer.resolution_scale = 4
	if not await _trace(8, setup): return
	for scale: int in [3, 2]:
		_tracer.resolution_scale = scale
		await _traced(8)
	_tracer.stop()
	await _frames(2)
	for scale: int in [4, 3, 2]:
		var count := 0
		var centred := true
		for frame: Array in probe.frames:
			if frame[1] != scale: continue
			count += 1
			var size: Vector2i = frame[0]
			var last_cell := (size - Vector2i.ONE) / scale
			for i in 4:
				var start := (last_cell - Vector2i(1 - i % 2, 1 - i / 2)) * scale
				var extent := (size - start).min(Vector2i.ONE * scale)
				if frame[4][i] != start + extent / 2: centred = false
		_result("1/%d keeps complete and partial cells centred" % scale, count >= 2 and centred)

## An empty stage to build on.
func _clear(sun: float, ambient: Color) -> void:
	_tracer.stop()
	if _stage != null: _stage.free()
	_stage = Node3D.new()
	add_child(_stage)
	_sun.light_energy = sun
	_environment.ambient_light_color = ambient
	_tracer.view_flags = 0
	_tracer.glowing_lights = true
	await _frames(2)

func _put(mesh: Mesh, material: Material, at: Vector3, turn := Vector3.ZERO) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = material
	node.position = at
	node.rotation_degrees = turn
	_stage.add_child(node)
	return node

func _look(from: Vector3, at: Vector3) -> void:
	_camera.position = from
	_camera.look_at(at)

func _trace(frames: int, setup := {}) -> bool:
	_tracer.start(_stage, _camera, _environment, _sun, setup)
	return await _traced(frames)

func _ball(radius: float) -> SphereMesh:
	var mesh := SphereMesh.new()
	mesh.radius = radius
	mesh.height = radius * 2.0
	return mesh

func _centre(image: Image) -> Color:
	return image.get_pixel(image.get_width() / 2, image.get_height() / 2)

func _apart(a: Color, b: Color) -> float:
	return maxf(absf(a.r - b.r), maxf(absf(a.g - b.g), absf(a.b - b.b)))

## A mirror shows the sky that is there: its own colour in each direction.
func _check_sky() -> void:
	await _clear(0.0, Color.BLACK)
	var picture := Image.create(256, 128, false, Image.FORMAT_RGBF)
	for y in 128:
		for x in 256:
			picture.set_pixel(x, y, Color(0.5 + 0.4 * sin(x * TAU / 256.0), 0.5 + 0.4 * sin(x * TAU / 128.0 + 1.0), 0.15 + 0.7 * y / 128.0))
	var material := PanoramaSkyMaterial.new()
	material.panorama = ImageTexture.create_from_image(picture)
	_environment.sky = Sky.new()
	_environment.sky.sky_material = material
	_environment.background_mode = Environment.BG_SKY
	var wall := _put(_box_mesh(Vector3(8, 8, 0.1)), _material(Color.WHITE, 0.02, 1.0), Vector3(0, 0, -4))
	var worst := 0.0
	for turn: Vector3 in [Vector3(0, 0, 0), Vector3(0, 20, 0), Vector3(15, -25, 0), Vector3(-20, 10, 0)]:
		# What is behind, as the mirror will show it.
		_tracer.stop()
		wall.visible = false
		_camera.position = Vector3.ZERO
		_camera.rotation_degrees = Vector3(turn.x, 180.0 - turn.y, 0)
		await _frames(8)
		var there := _centre(await _shot("sky_there"))
		wall.visible = true
		_camera.rotation_degrees = turn
		if not await _trace(40): return
		worst = maxf(worst, _apart(there, _centre(await _shot("sky_mirrored"))))
	_result("a mirror shows the sky as it is", worst < 0.06, "off by %.3f" % worst)
	# And it lights: a white floor under a white sky of 0.5 is 0.5.
	_tracer.stop()
	picture.fill(Color(0.5, 0.5, 0.5))
	material.panorama = ImageTexture.create_from_image(picture)
	wall.free()
	_put(_box_mesh(Vector3(40, 0.2, 40)), _material(Color.WHITE), Vector3(0, -0.1, 0))
	_look(Vector3(0, 3, 4), Vector3.ZERO)
	await _frames(8)
	if not await _trace(60): return
	var lit := _centre(await _shot("sky_lit")).srgb_to_linear()
	_result("the sky lights what is under it", absf(lit.g - 0.5) < 0.04, "%.3f of 0.500" % lit.g)
	_environment.background_mode = Environment.BG_COLOR

func _history_red(channel := "specular", component := 0, column := 0.5) -> float:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		var texture := effect.image(channel)
		var format := rd.texture_get_format(texture)
		var offset := ((format.height / 2) * format.width + int(format.width * column)) * 8
		sample.level = rd.texture_get_data(texture, 0).decode_half(offset + component * 2)
	)
	await _frames(2)
	return sample.level

func _check_translation() -> void:
	await _clear(0.0, Color.BLACK)
	var panel := _put(_box_mesh(Vector3(6, 4, 0.1)), _material(Color.WHITE), Vector3(0, 0, -1.05))
	_look(Vector3.ZERO, Vector3.FORWARD)
	# Display the actual ray directions as fine stripes, independent of lighting.
	if not await _trace(12, {"specular": false, "hooks": """
#define PT_HOOK_SURFACE
void pt_hook_surface(inout PtSurface s) {
	s.emission = vec3(0.5 + 0.45 * sin(600.0 * s.view.x));
}
"""}): return
	var here := await _shot("rays_here")
	var stripe := here.get_region(Rect2i(0, here.get_height() / 2, here.get_width(), 1))
	var contrast := 0.0
	for x in stripe.get_width() - 1:
		contrast += absf(stripe.get_pixel(x, 0).r - stripe.get_pixel(x + 1, 0).r)
	panel.position.x = 32768
	_camera.position.x = panel.position.x
	await _traced(12)
	var difference := _difference(here, await _shot("rays_away"))
	_result("primary directions survive a 32 km translation", contrast > 20 and difference < 0.5,
		"contrast %.2f, mean difference %.3f of 255" % [contrast, difference])
	_tracer.stop()

func _check_pan_precision() -> void:
	await _clear(0.0, Color.BLACK)
	var panel := _put(_box_mesh(Vector3(6, 4, 0.1)), _material(Color.WHITE), Vector3(0, 0, -1.05))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var passes := _tracer.filter_passes
	_tracer.filter_passes = 0
	# Leave alternating stripes in history. After a small pan, the new
	# samples are black so the visible stripes come only from reprojection.
	if not await _trace(12, {"motion": false, "specular": false, "hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(fract(frame.camera_position.x) == 0.0 ? float((PT_PIXEL.x / 2) & 1) : 0.0);
	return true;
}
"""}): return
	for ortho: bool in [false, true]:
		_camera.projection = Camera3D.PROJECTION_ORTHOGONAL if ortho else Camera3D.PROJECTION_PERSPECTIVE
		_camera.size = 1.25
		var shots: Array[Image] = []
		for offset: float in [0.0, 32768.0]:
			panel.position.x = offset
			_camera.position.x = offset
			_tracer.reset_history()
			await _traced(28)
			_camera.position.x += 0.03125
			await _traced(3)
			shots.append(await _shot("pan_%d_%d" % [int(ortho), int(offset)]))
		var difference := _difference(shots[0], shots[1])
		var mean := _mean(shots[0])
		_result("reprojected stripes survive a 32 km translation (ortho %s)" % ortho,
			mean > 50 and difference < 0.5, "mean %.3f, difference %.3f of 255" % [mean, difference])
	_tracer.stop()
	_tracer.filter_passes = passes
	_camera.projection = Camera3D.PROJECTION_PERSPECTIVE

func _check_spot() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(6, 4, 1)), _material(Color.WHITE), Vector3(0, 0, -1.5))
	# The camera sits between the receiver and a screen just outside
	# the lamp's 0.5 m radius. Every sampled point is behind the screen.
	_look(Vector3(0, 0, -0.75), Vector3.FORWARD)
	var screen := _put(_box_mesh(Vector3(4, 4, 0.02)), _material(Color.BLACK), Vector3(0, 0, -0.6))
	var fixture := _put(_ball(0.47), _material(Color.BLACK), Vector3.ZERO)
	var bounces := _tracer.bounces
	_tracer.bounces = 0
	var spot := SpotLight3D.new()
	spot.spot_angle = 5
	spot.light_size = 0.5
	_stage.add_child(spot)
	var omni := OmniLight3D.new()
	omni.light_size = 0.5
	omni.omni_range = 1.0
	_stage.add_child(omni)
	var levels := []
	var blocked := []
	var housed := []
	var edge := []
	for defines: String in ["#define LAMP_JITTER(size) 0.0", ""]:
		screen.hide()
		fixture.hide()
		spot.show()
		omni.hide()
		if not await _trace(48, {"lights": 1, "specular": false, "defines": defines}): return
		levels.append(await _history_red("light"))
		screen.show()
		_tracer.reset_history()
		if not await _traced(32): return
		var halves := await _centre_light_halves()
		blocked.append(0.5 * (halves[0].x + halves[1].x))
		# Geometry wholly inside the clearance sphere is the fixture itself.
		screen.hide()
		fixture.show()
		_tracer.reset_history()
		if not await _traced(32): return
		housed.append(await _history_red("light"))
		# The receiver's ray origin is just inside the omni's range.
		# With no occluders, shadow jitter must not brighten this rim.
		fixture.hide()
		spot.hide()
		omni.show()
		_tracer.reset_history()
		if not await _traced(32): return
		halves = await _centre_light_halves()
		edge.append(0.5 * (halves[0].x + halves[1].x))
		_tracer.stop()
	_tracer.bounces = bounces
	_result("soft shadows preserve the centre of a narrow spotlight",
		levels[0] > 0.1 and absf(levels[1] / levels[0] - 1.0) < 0.03, str(levels))
	_result("a screen outside the lamp radius blocks direct light with and without jitter",
		blocked[0] < 0.001 and blocked[1] < 0.001, str(blocked))
	_result("the fixture inside the clearance sphere casts no shadow",
		absf(housed[0] - levels[0]) < 0.01 and absf(housed[1] - levels[1]) < 0.01, str(housed))
	_result("shadow jitter preserves omni brightness just inside its range",
		edge[0] > 0.001 and absf(edge[1] / edge[0] - 1.0) < 0.1, str(edge))

func _check_reflection_motion() -> void:
	await _clear(0.0, Color.BLACK)
	var mirror := _put(_box_mesh(Vector3(40, 20, 0.1)), _material(Color.WHITE, 0.02, 1.0), Vector3(0, 0, -4))
	_look(Vector3.ZERO, Vector3.FORWARD)
	# A sharp boundary in the reflected sky. The same point on the
	# mirror sees white before the camera slides, then black afterwards.
	if not await _trace(12, {"motion": false, "hooks": """
#define PT_HOOK_SKY
vec3 pt_hook_sky(vec3 d, bool mirrored) {
	return mirrored && d.x > 0.10 ? vec3(1.0) : vec3(0.0);
}
"""}): return
	for scale: int in [1, 3]:
		_tracer.resolution_scale = scale
		_camera.position = Vector3.ZERO
		await _traced(28)
		_camera.position.x = 1.0
		await _traced(2)
		var trail := await _history_red()
		var diffuse := await _lamp_sample()
		_result("perspective slide drops stale mirror light at 1/%d" % scale, trail < 0.02, str(trail))
		_result("perspective slide preserves diffuse history at 1/%d" % scale, diffuse.y > 18, str(diffuse.y))
		_camera.position = Vector3.ZERO
		mirror.rotation_degrees.y = 6.0
		await _traced(28)
		var white := await _history_red()
		mirror.rotation_degrees.y = 0.0
		await _traced(2)
		trail = await _history_red()
		diffuse = await _lamp_sample()
		_result("mirror turn drops stale reflection at 1/%d" % scale, white > 0.8 and trail < 0.02, str([white, trail]))
		_result("mirror turn preserves diffuse history at 1/%d" % scale, diffuse.y > 18, str(diffuse.y))
	_tracer.resolution_scale = 1
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 6.0
	_camera.rotation_degrees.y = -12.0
	await _traced(28)
	var bright := await _history_red()
	_camera.position.x += 0.75
	await _traced(2)
	var retained := await _history_red("specular", 3)
	_result("orthographic pan retains mirror history", retained > 3.5, str(retained))
	_camera.rotation_degrees.y = 0.0
	await _traced(2)
	var dark := await _history_red()
	_result("orthographic turn drops stale mirror light", bright > 0.8 and dark < 0.02, str([bright, dark]))
	_tracer.stop()

## Compare equally bright impulses and single-cell lines. The isolated
## normal simulates a silhouette with no neighbours on the same surface.
func _check_specular_noise() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(40, 20, 0.1)), _material(Color.WHITE), Vector3(0, 0, -4))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var hooks := """
ivec2 test_cell() { return PT_PIXEL / pt_scale() - pt_trace_size() / 2; }
#define PT_HOOK_SURFACE
void pt_hook_surface(inout PtSurface s) {
	if (test_cell() == ivec2(6, 0)) s.normal = vec3(1.0, 0.0, 0.0);
}
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(0.0);
	return true;
}
#define PT_HOOK_SHINE
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) {
	ivec2 d = test_cell();
	bool line = d.x == 12 || d.y == -12 || d.x + d.y == -12 || d.x - d.y == -24;
	return vec3(d == ivec2(0) || d == ivec2(6, 0) || line ? 8.0 : 0.0);
}
"""
	var stable := "#define PT_STABLE_CELLS 1"
	var unfiltered := {}
	_tracer.resolution_scale = 2
	if not await _trace(12, {"hooks": hooks, "defines": stable + "\n#define PT_SPEC_OUTLIERS 0"}): return
	for scale: int in [2, 3, 4]:
		_tracer.resolution_scale = scale
		if not await _traced(8): return
		unfiltered[scale] = await _shot("specular_unlimited_%d" % scale)
	_tracer.stop()
	_tracer.resolution_scale = 1
	if not await _trace(12, {"hooks": hooks, "defines": stable}): return
	for scale: int in [1, 2, 3, 4]:
		_tracer.resolution_scale = scale
		if not await _traced(8): return
		var image := await _shot("specular_support_%d" % scale)
		var cells := (image.get_size() + Vector2i.ONE * (scale - 1)) / scale
		var at := cells / 2 * scale + Vector2i.ONE * (scale / 2)
		var impulse := image.get_pixelv(at).r
		var silhouette := image.get_pixelv(at + Vector2i(6, 0) * scale).r
		var lines := []
		var error := 0.0
		for offset: Vector2i in [Vector2i(12, 0), Vector2i(6, -12), Vector2i(-12, 0), Vector2i(-24, 0)]:
			var centre := at + offset * scale
			lines.append(image.get_pixelv(centre).r)
			if scale > 1:
				# Check the shoulders too. A diagonal can have only one
				# contributing tap at the fringe of the reconstruction.
				var area := Rect2i(centre, Vector2i.ONE).grow(2 * scale)
				error = maxf(error, _difference_in(image, unfiltered[scale], area))
		var raw := await _history_red()
		if scale > 1:
			var glint: float = unfiltered[scale].get_pixelv(at).r
			_result("the outlier filter can be disabled at 1/%d" % scale, glint > 0.8, str(glint))
			_result("highlight profiles are intact at 1/%d" % scale, error < 0.5, "%.3f of 255" % error)
		_result("isolated shine is limited at 1/%d" % scale, impulse < 0.12, str(impulse))
		_result("narrow highlights survive at 1/%d" % scale, lines.min() > 0.8, str(lines))
		_result("a silhouette keeps its shine at 1/%d" % scale, silhouette > 0.8, str(silhouette))
		_result("specular history stays unclipped at 1/%d" % scale, absf(raw - 8.0) < 0.01, str(raw))
	_tracer.stop()
	_tracer.resolution_scale = 1

# The mirror sees a lit panel behind the camera. Red/green come from the
# one-light estimator, blue from emission. Only the former should be bounded.
func _check_reflected_diffuse() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE, 0.02, 1.0), Vector3(0, 0, -4))
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE), Vector3(0, 0, 2))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var lamp := OmniLight3D.new()
	lamp.light_specular = 0.0
	lamp.omni_range = 10.0
	_stage.add_child(lamp)
	if not await _trace(24, {"defines": "#define PT_REFLECTED_DIFFUSE_LIMIT 0.16", "hooks": """
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	h.albedo = vec3(1.0, 0.5, 0.0);
	h.emission = vec3(0.0, 0.0, 1.0);
}
#define PT_HOOK_LAMPS
vec3 pt_hook_lamps(vec3 received, float level) { return vec3(8.0); }
"""}): return
	var r := await _history_red()
	var g := await _history_red("specular", 1)
	var b := await _history_red("specular", 2)
	_result("reflected diffuse cap retains colour and emission",
		b > 0.8 and absf(r - 0.16 * b) < 0.01 and absf(g - 0.08 * b) < 0.01, str([r, g, b]))
	_tracer.stop()

func _check_mirror_lamp() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(8, 8, 0.1)), _material(Color.WHITE, 0.02, 1.0), Vector3(0, 0, -4))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var lamp := OmniLight3D.new()
	lamp.light_size = 0.32
	lamp.light_specular = 1.0
	lamp.light_energy = 0.001
	lamp.omni_range = 8.0
	_stage.add_child(lamp)
	var sky = _tracer.sky
	_tracer.sky = Color.BLACK
	if await _trace(24):
		var full := await _history_red()
		lamp.light_specular = 0.25
		_tracer.reset_history()
		await _traced(24)
		var dim := await _history_red()
		lamp.light_specular = 0.0
		_tracer.reset_history()
		await _traced(24)
		var off := await _history_red()
		_result("mirror lamp follows specular strength", full > 0.02 and absf(dim / full - 0.25) < 0.03 and off < 0.001,
			"full %.5f, quarter %.5f, off %.5f" % [full, dim, off])
	_tracer.sky = sky

func _check_glass_bounce() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE), Vector3(0, 0, -4))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var pane := _material(Color(1, 1, 1, 0.1), 0.02)
	pane.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	pane.metallic_specular = 0.0
	pane.set_meta("pt_glass", 0.0)
	_put(_box_mesh(Vector3(4, 4, 0.02)), pane, Vector3(0, 0, -2))
	# Only the diffuse bounce from the wall sees white. Its albedo is
	# supplied by the game, overriding the wall's white texture.
	if not await _trace(20, {"defines": "#define PT_STOP_BLACK 1", "hooks": """
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) { h.albedo = vec3(0.25); }
#define PT_HOOK_SKY
vec3 pt_hook_sky(vec3 direction, bool mirrored) { return mirrored ? vec3(0.0) : vec3(1.0); }
"""}): return
	var level := await _history_red()
	_result("glass bounce uses the game's albedo", absf(level - 0.25) < 0.01, "%.4f" % level)
	_tracer.stop()
	if not await _trace(12, {"defines": "#define PT_STOP_BLACK 1", "hooks": """
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) { h.albedo = vec3(0.0); h.emission = vec3(0.375); }
"""}): return
	level = await _history_red()
	_result("pure emission survives behind glass", absf(level - 0.375) < 0.01, str(level))

func _check_stop_black() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3.ZERO, Vector3.FORWARD)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE), Vector3(0, 0, -4))
	_put(_box_mesh(Vector3(100, 100, 0.1)), _material(Color.WHITE), Vector3(0, 0, 1))
	var lamp := OmniLight3D.new()
	lamp.omni_range = 100.0
	_stage.add_child(lamp)
	# The rear wall emits red. Only the right half passes on blue, so
	# lighting the wall should visit the falloff hook only on the right.
	if not await _trace(24, {"specular": false, "defines": "#define PT_STOP_BLACK 1", "hooks": """
bool bounced = false;
float searched = 0.0;
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	bounced = true;
	h.emission = vec3(0.5, 0.0, 0.0);
	h.albedo = vec3(0.0, 0.0, PT_PIXEL.x >= int(frame.info.y / 2u) ? 0.25 : 0.0);
}
#define PT_HOOK_FALLOFF
float pt_hook_falloff(uint i, float d) {
	if (bounced) searched = 1.0;
	return 1.0;
}
#define PT_HOOK_LIGHTING
vec3 pt_hook_lighting(PtSurface s, PtLight light) {
	return vec3(light.indirect.r, searched, light.indirect.b);
}
"""}): return
	var sample := await _centre_light_halves()
	_result("zero weight keeps emission and skips lamp lookup", sample[0].distance_to(Vector3(0.5, 0, 0)) < 0.02, str(sample[0]))
	_result("one nonzero colour channel keeps its lighting", sample[1].y > 0.95 and sample[1].z > 0.05, str(sample[1]))

## Mean RGB on each side of a 64 by 64 square in the unfiltered light.
func _centre_light_halves() -> Array[Vector3]:
	var effect: Effect = _tracer._effect
	var sample: Array[Vector3] = []
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		var texture := effect.image("light")
		var format := rd.texture_get_format(texture)
		var data := rd.texture_get_data(texture, 0)
		for side in 2:
			var sum := Vector3.ZERO
			for y in range(-32, 32):
				for x in range(-32, 0):
					var offset := ((format.height / 2 + y) * format.width + format.width / 2 + x + side * 32) * 8
					sum += Vector3(data.decode_half(offset), data.decode_half(offset + 2), data.decode_half(offset + 4))
			sample.append(sum / 2048.0)
	)
	await _frames(2)
	return sample

func _check_hdr_history() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE), Vector3(0, 0, -4))
	_look(Vector3.ZERO, Vector3.FORWARD)
	if not await _trace(8, {"hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	// A quarter of a half step away from a negative power of two.
	int e = (PT_PIXEL.x % 30) - 14;
	light = vec3(1e6, 1.0 / 67108864.0, -1.000244140625 * exp2(float(e)));
	return true;
}
#define PT_HOOK_SHINE
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) {
	// Model a normalized vector one float step past unit length. The
	// aligned GGX peak is f0 / (4 * alpha^2) at normal incidence.
	vec3 axis = vec3(0.0, 0.0, 1.0);
	vec3 rounded = vec3(0.0, 0.0, uintBitsToFloat(0x3f800001u));
	return vec3(1e6, specular_ggx(rounded, axis, axis, 0.02, 0.04),
		specular_ggx(axis, axis, rounded, 0.02, 0.04));
}
"""}): return
	var diffuse := await _history_red("light")
	var spec := await _history_red()
	var empty := await _glow_tables()
	_result("a scene without emitters binds a single placeholder", empty.used == 0 and empty.bytes.size() == 8)
	_result("HDR history saturates without overflowing", diffuse == 65504.0 and spec == 65504.0, str([diffuse, spec]))
	var normal_peak := await _history_red("specular", 1)
	var light_peak := await _history_red("specular", 2)
	_result("rounded incidence keeps the polished GGX peak",
		absf(normal_peak - 2500.0) <= 4.0 and absf(light_peak - 2500.0) <= 4.0, str([normal_peak, light_peak]))
	# One quarter of the smallest half-float step should round up for
	# about one pixel in four, preserving the average in dark regions.
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		var texture := effect.image("light")
		var format := rd.texture_get_format(texture)
		var data := rd.texture_get_data(texture, 0)
		var count := 0
		var negative := 0
		var invalid := 0
		for y in range(-64, 64):
			for x in range(-64, 64):
				var pixel := (format.height / 2 + y) * format.width + format.width / 2 + x
				count += data.decode_u16(pixel * 8 + 2)
				var half := data.decode_u16(pixel * 8 + 4)
				var expected := 0x8000 | ((((format.width / 2 + x) % 30) + 1) << 10)
				if half != expected and half != expected + 1: invalid += 1
				negative += half & 1
		sample.share = count / 16384.0
		sample.negative = negative / 16384.0
		sample.invalid = invalid
	)
	await _frames(2)
	_result("subnormal lighting keeps its mean", absf(sample.share - 0.25) < 0.03, "%.4f" % sample.share)
	_result("signed half steps round across the normal exponent range",
		sample.invalid == 0 and absf(sample.negative - 0.25) < 0.03, str(sample))

func _check_path_weight() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3.ZERO, Vector3.FORWARD)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE), Vector3(0, 0, -4))
	_put(_box_mesh(Vector3(100, 100, 0.1)), _material(Color.WHITE), Vector3(0, 0, 1))
	# The first bounce hits the wall behind the camera. One path in four
	# continues, with its weight divided by the probability of survival.
	if not await _trace(16, {"specular": false, "hooks": """
int hits = 0;
vec3 weight_seen = vec3(0.0);
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	if (++hits == 2) weight_seen = pt_path_weight;
	h.albedo = vec3(0.25, 0.125, 0.0625);
}
#define PT_HOOK_SKY
vec3 pt_hook_sky(vec3 direction, bool mirrored) {
	if (hits == 1) weight_seen = pt_path_weight;
	return vec3(0.0);
}
#define PT_HOOK_LIGHTING
vec3 pt_hook_lighting(PtSurface s, PtLight light) { return weight_seen; }
"""}): return
	var sample := await _centre_light_halves()
	var mean := (sample[0] + sample[1]) * 0.5
	_result("diffuse hooks see survival-adjusted RGB weights", mean.distance_to(Vector3(0.25, 0.125, 0.0625)) < 0.02, str(mean))

## Two opposing white walls. A cosine ray has probability 1/2 of falling
## within 45 degrees of the normal, and 1/2 of going right. Independent
## bounces should meet either test twice with probability 1/4 per pixel.
func _check_bounce_sampling() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3.ZERO, Vector3.FORWARD)
	for z: float in [-0.5, 0.5]:
		_put(_box_mesh(Vector3(200, 200, 0.1)), _material(Color.WHITE), Vector3(0, 0, z))
	var history: int = _tracer.history
	var samples: int = _tracer.samples
	var bounces: int = _tracer.bounces
	_tracer.history = 512
	_tracer.samples = 4
	_tracer.bounces = 2
	if await _trace(6, {"specular": false, "hooks": """
int hits = 0;
vec2 first_direction;
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	vec2 direction = step(vec2(0.70710678, 0.0), vec2(abs(h.direction.z), h.direction.x));
	if (++hits == 1) {
		first_direction = direction;
		h.albedo = vec3(1.0);
	} else {
		h.emission = vec3(first_direction * direction, first_direction.x * direction.y);
		h.albedo = vec3(0.0);
	}
}
#define PT_HOOK_SKY
vec3 pt_hook_sky(vec3 direction, bool mirrored) { return vec3(0.0); }
"""}):
		await _bounce_error(0.10)
		await _traced(56)
		await _bounce_error(0.035)
	_tracer.stop()
	_tracer.history = history
	_tracer.samples = samples
	_tracer.bounces = bounces

func _bounce_error(limit: float) -> void:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		var texture := effect.image("light")
		var format := rd.texture_get_format(texture)
		var data := rd.texture_get_data(texture, 0)
		var squared := Vector3.ZERO
		var frames := 0.0
		for y in range(-32, 32):
			for x in range(-32, 32):
				var offset := ((format.height / 2 + y) * format.width + format.width / 2 + x) * 8
				var value := Vector3(data.decode_half(offset), data.decode_half(offset + 2), data.decode_half(offset + 4))
				var error := value - Vector3.ONE * 0.25
				squared += error * error
				frames += data.decode_half(offset + 6)
		sample.rms = Vector3(sqrt(squared.x), sqrt(squared.y), sqrt(squared.z)) / 64.0
		sample.frames = frames / 4096.0
	)
	await _frames(2)
	var rms: Vector3 = sample.rms
	_result("two diffuse directions converge independently after %.0f samples" % sample.frames,
		rms[rms.max_axis_index()] < limit, "per-pixel RMS " + str(rms))

## Glowing things light the scene as much as before, with less noise.
func _check_glow() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(8, 0.2, 8)), _material(Color(0.8, 0.8, 0.8)), Vector3(0, -0.1, 0))
	_put(_box_mesh(Vector3(8, 4, 0.2)), _material(Color(0.8, 0.8, 0.8)), Vector3(0, 2, -2.5))
	var bright := _material(Color.BLACK)
	bright.emission_enabled = true
	bright.emission = Color(1.0, 0.6, 0.2)
	bright.emission_energy_multiplier = 6.0
	_put(_ball(0.25), bright, Vector3(-1.2, 0.8, -1.0))
	var sign_look := bright.duplicate() as StandardMaterial3D
	sign_look.emission = Color(0.2, 0.6, 1.0)
	_put(_box_mesh(Vector3(0.8, 0.3, 0.06)), sign_look, Vector3(1.2, 1.2, -1.2), Vector3(0, 30, 20))
	_put(_box_mesh(Vector3(0.5, 1, 0.5)), _material(Color(0.8, 0.8, 0.8)), Vector3(0, 0.5, -0.6))
	_look(Vector3(0, 2.5, 4.5), Vector3(0, 0.6, -0.8))
	var goals := []
	var noise := []
	for lamps: bool in [false, true]:
		_tracer.stop()
		_tracer.glowing_lights = lamps
		_tracer.view_flags = Effect.VIEW_LIGHT
		if not await _trace(5, {"defines": "#define INDIRECT_CLAMP 1000.0
"}): return
		goals.append(await _converged("glow_goal_%s" % lamps))
		_tracer.filter_passes = 0
		_tracer.reset_history()
		await _traced(24)
		var raw := await _shot("glow_raw_%s" % lamps)
		_tracer.filter_passes = 4
		noise.append(_error(goals[-1], raw))
	var means := [_mean(goals[0]), _mean(goals[1])]
	print("MEASURE light of glowing things: by chance %.1f (noise %.2f), as lamps %.1f (noise %.2f)" % [means[0], noise[0], means[1], noise[1]])
	_result("glowing things give as much light as lamps", absf(means[1] / means[0] - 1.0) < 0.08, "%.1f, %.1f" % means)
	_result("and less noise", noise[1] < noise[0] * 0.6, "%.2f, %.2f" % noise)

	# More of them than there is room for: the rest must still give their light.
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(8, 0.2, 8)), _material(Color(0.8, 0.8, 0.8)), Vector3(0, -0.1, 0))
	for i in 30: _put(_ball(0.15), bright, Vector3(-2.5 + (i % 6), 0.5, -2.0 + i / 6))
	_look(Vector3(0, 3.5, 4.5), Vector3(0, 0, -0.5))
	var light := []
	for lamps: bool in [false, true]:
		_tracer.stop()
		_tracer.glowing_lights = lamps
		_tracer.view_flags = Effect.VIEW_LIGHT
		if not await _trace(5, {"defines": "#define INDIRECT_CLAMP 1000.0
"}): return
		light.append(_mean(await _converged("glow_many_%s" % lamps)))
	_result("more than there is room for lose no light", absf(light[1] / light[0] - 1.0) < 0.08, "%.1f, %.1f" % light)

## Read linear irradiance on the floor beneath a luminous cutout. The
## camera is below the light so coverage cannot affect the raster sample.
func _check_glow_mask() -> void:
	var levels := []
	for width: int in [0, 32, 64]:
		await _clear(0.0, Color.BLACK)
		_put(_box_mesh(Vector3(8, 0.2, 8)), _material(Color.WHITE), Vector3(0, -0.1, 0))
		var mask := Image.create(64, 64, false, Image.FORMAT_RGBA8)
		mask.fill(Color.TRANSPARENT)
		if width > 0: mask.fill_rect(Rect2i(0, 0, width, 64), Color.WHITE)
		var bright := _material(Color.BLACK)
		bright.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
		bright.alpha_scissor_threshold = 0.5
		bright.albedo_texture = ImageTexture.create_from_image(mask)
		bright.emission_enabled = true
		bright.emission = Color.WHITE
		bright.emission_energy_multiplier = 4.0
		var emitter := _put(QuadMesh.new(), bright, Vector3(0, 1.5, 0), Vector3(90, 0, 0))
		_look(Vector3(0, 0.8, 1), Vector3.ZERO)
		if not await _trace(48): return
		await _sample_floor(levels)
		if width == 64:
			# The radius enlarges the grid bounds only. Every point on this
			# emitter lies outside the specified lighting range of 1.15 m.
			_tracer._glows[emitter.get_instance_id()][0][2] = 1.15
			_tracer.reset_history()
			if not await _traced(32): return
			await _sample_floor(levels)
			_tracer.stop()
			# The centre is black, but the outer three quarters emit.
			mask.fill_rect(Rect2i(16, 16, 32, 32), Color.BLACK)
			bright.emission_texture = ImageTexture.create_from_image(mask)
			bright.emission_operator = BaseMaterial3D.EMISSION_OP_MULTIPLY
			if not await _trace(48): return
			var border := []
			await _sample_floor(border)
			_result("a bright border qualifies as a lamp and lights the floor",
				_tracer._glows.has(emitter.get_instance_id()) and border[0] > levels[2] * 0.5
				and border[0] < levels[2] * 0.9, str([border[0], levels[2]]))
			await _check_emission_detail(bright, levels[2])
	_result("cutout emitters light the floor in proportion to coverage",
		levels.size() == 4 and levels[2] > 0.1 and levels[0] < 0.001 and absf(levels[1] / levels[2] - 0.5) < 0.05, str(levels))
	_result("glowing surfaces respect their lighting range", levels.size() == 4 and levels[3] < 0.001, str(levels))

func _check_emission_detail(bright: StandardMaterial3D, full: float) -> void:
	var levels := []
	var mask := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	var stripes := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	for mode in ["tinted", "solid", "hidden", "visible", "opaque"]:
		_tracer.stop()
		mask.fill(Color(1, 1, 1, 0.75) if mode == "tinted" else Color.WHITE)
		stripes.fill(Color.WHITE)
		if mode in ["hidden", "visible", "opaque"]:
			for x in range(0, 64, 2):
				mask.fill_rect(Rect2i(x, 0, 1, 64), Color.TRANSPARENT)
				stripes.fill_rect(Rect2i(x + int(mode == "hidden"), 0, 1, 64), Color.BLACK)
		bright.albedo_color = Color(0, 0, 0, 0.6 if mode == "tinted" else (0.25 if mode == "solid" else 1.0))
		bright.albedo_texture = null if mode in ["solid", "opaque"] else ImageTexture.create_from_image(mask)
		bright.emission_texture = ImageTexture.create_from_image(stripes)
		if not await _trace(48, {"layer_size": 64, "nearest": true}): return
		await _sample_floor(levels)
	_result("cutout emission respects material opacity with and without a texture",
		levels[0] < 0.001 and levels[1] < 0.001, str(levels))
	_result("only visible emissive texels light the floor",
		full > 0.1 and levels[2] < 0.001 and absf(levels[3] / full - 0.5) < 0.05
		and absf(levels[4] / full - 0.5) < 0.05, str(levels))

func _glow_tables() -> Dictionary:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		sample.bytes = rd.buffer_get_data(effect._glows)
		sample.used = effect._glow_ranges.used
	)
	await _frames(2)
	return sample

func _check_posed_glow() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(100, 0.2, 8)), _material(Color.WHITE), Vector3(20, -0.1, 0))
	var rig := Skeleton3D.new()
	_stage.add_child(rig)
	rig.add_bone("root")
	rig.add_bone("tip")
	rig.set_bone_parent(1, 0)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	# One half of the panel is a single triangle, the other a fan of 64.
	# A uniform triangle draw would put half the energy in one draw in 65.
	var vertices := PackedVector3Array([Vector3(-0.25, 0, -0.25), Vector3(0.25, 0, -0.25)])
	var indices := PackedInt32Array([0, 1, 2])
	for i in 65:
		vertices.append(Vector3(0.25 - i / 128.0, 0, 0.25))
		if i < 64: indices.append_array(PackedInt32Array([0, i + 2, i + 3]))
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	bones.resize(vertices.size() * 4)
	bones[4] = 1
	weights.resize(bones.size())
	for i in vertices.size(): weights[4 * i] = 1.0
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_INDEX] = indices
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	var wider := vertices.duplicate()
	for i in wider.size(): wider[i].x *= 2.0
	mesh.add_blend_shape("wide")
	mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [[wider, null, null]])
	var bright := _material(Color.BLACK)
	bright.emission_enabled = true
	bright.emission = Color.WHITE
	bright.emission_energy_multiplier = 4.0
	var emitter := MeshInstance3D.new()
	emitter.mesh = mesh
	emitter.material_override = bright
	emitter.skin = Skin.new()
	emitter.skin.add_bind(0, Transform3D.IDENTITY)
	emitter.skin.add_bind(1, Transform3D.IDENTITY)
	emitter.skeleton = NodePath("..")
	rig.add_child(emitter)
	# Rigid and posed lights share the same record array. This distant
	# light must keep its own transform and area when the bone moves.
	var far := _put(QuadMesh.new(), bright, Vector3(20, 50, 0))
	# Force the lamp grid to participate. None of these lamps can reach the floor.
	for i in 4:
		var lamp := OmniLight3D.new()
		lamp.position = Vector3(i, 20, 0)
		_stage.add_child(lamp)
	_look(Vector3(0, 0.8, 1), Vector3.ZERO)
	rig.set_bone_pose_position(0, Vector3(0, 1.5, 0))
	if not await _trace(48): return
	var levels := []
	await _sample_floor(levels)
	var history := _tracer.history
	_tracer.history = 1
	if not await _traced(6): return
	var single := []
	var noise := await _sample_floor(single)
	_tracer.history = history
	_result("one-sample light follows posed triangle area despite uneven tessellation",
		noise < 0.15 and absf(single[0] / levels[0] - 1.0) < 0.05, "relative deviation %.4f, mean %.5f" % [noise, single[0]])
	var initial := await _glow_tables()
	var filler := PlaneMesh.new()
	filler.subdivide_width = 32
	filler.subdivide_depth = 32
	_put(filler, _material(Color.WHITE), Vector3(0, -50, 0))
	if not await _traced(6): return
	var unchanged := await _glow_tables()
	var panel := PlaneMesh.new()
	panel.subdivide_width = 7
	panel.subdivide_depth = 7
	var more := _put(panel, bright, Vector3(0, -60, 0))
	if not await _traced(6): return
	var grown := await _glow_tables()
	_result("only emissive triangles grow the buffer and existing tables survive",
		initial.used == 67 and initial.bytes.size() == 128 * 8 and unchanged == initial and grown.used == 195
		and grown.bytes.size() == 256 * 8 and grown.bytes.slice(0, 67 * 8) == initial.bytes.slice(0, 67 * 8),
		str([initial.used, initial.bytes.size(), unchanged.bytes.size(), grown.used, grown.bytes.size()]))
	more.free()
	if not await _traced(6): return
	_result("removing a light releases its table range", _tracer.stats().glow_triangles == 67)
	# Collapse the big triangle onto the first vertex, then open it again.
	# Reusing the first table leaves half the samples on a zero-area face.
	rig.set_bone_pose_position(1, Vector3(-0.5, 0, 0))
	_tracer.reset_history()
	if not await _traced(32): return
	var half_panel := []
	await _sample_floor(half_panel)
	_result("collapsing a triangle rebuilds the posed area table",
		absf(half_panel[0] / levels[0] - 0.5) < 0.035, str(half_panel))
	rig.set_bone_pose_position(1, Vector3.ZERO)
	rig.set_bone_pose_scale(0, Vector3(2, 1, 2))
	_tracer.reset_history()
	if not await _traced(48): return
	await _sample_floor(levels)
	rig.set_bone_pose_position(0, Vector3(40, 1.5, 0))
	_tracer.reset_history()
	if not await _traced(32): return
	await _sample_floor(levels)
	var moved := await _lamp_grid_sample()
	_look(Vector3(40, 0.8, 1), Vector3(40, 0, 0))
	_tracer.reset_history()
	if not await _traced(48): return
	await _sample_floor(levels)
	_result("a skinned emitter lights its current area and follows the bone across grid cells",
		levels.size() == 4 and levels[0] > 0.1 and levels[1] > 3.2 * levels[0] and levels[2] < 0.001
		and absf(levels[3] / levels[1] - 1.0) < 0.04, str(levels))
	var still := await _lamp_grid_sample()
	var records: PackedVector4Array = still.records.to_vector4_array()
	var posed := 16 if records[18].w == -4.5 else 20
	var rigid := 36 - posed
	_result("rigid lights keep their records and a held pose reuses its grid",
		still.count == 6 and still.sorts > 0 and still.sorts == moved.sorts and records[rigid].y == 50.0
		and records[posed].x == 40.0 and absf(records[posed + 2].z - 1.0) < 0.001, str([records[rigid], records[posed], still.sorts]))
	# A light upload replaces the measurements even if the pose hasn't
	# changed. Remove the other lamps without changing the posed mesh.
	far.hide()
	for node in _stage.get_children():
		if node is OmniLight3D: node.hide()
	_tracer.reset_history()
	if not await _traced(32): return
	await _sample_floor(levels)
	var direct := await _lamp_grid_sample()
	_result("a light upload keeps the measured pose without a lamp grid", direct.count == 1
		and absf(levels[4] / levels[3] - 1.0) < 0.04, str(levels))
	var texture := Image.create(16, 16, false, Image.FORMAT_RGBA8)
	texture.fill(Color(0.5, 0.5, 0.5).linear_to_srgb())
	bright.emission_operator = BaseMaterial3D.EMISSION_OP_MULTIPLY
	bright.emission_texture = ImageTexture.create_from_image(texture)
	_tracer.refresh_materials()
	_tracer.reset_history()
	if not await _traced(48): return
	await _sample_floor(levels)
	_result("a refreshed emission texture uses the current pose", absf(levels[5] / levels[3] - 0.5) < 0.04, str(levels))
	# Blend shapes act in mesh space before the skeleton. Changing only
	# the shape must rerun the GPU skin pass even when the bones are still.
	var areas := []
	for weight: float in [1.0, 0.5, 0.0]:
		emitter.set_blend_shape_value(0, weight)
		if not await _traced(6): return
		var pose := await _lamp_grid_sample()
		areas.append(pose.records.decode_float(40))
	_result("blend shapes update before skinning and restore the rest mesh", areas == [2.0, 1.5, 1.0], str(areas))

func _sample_floor(levels: Array) -> float:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		var light := effect.image("light")
		var size := rd.texture_get_format(light)
		var bytes := rd.texture_get_data(light, 0)
		var sum := 0.0
		var squares := 0.0
		for y in range(-16, 16):
			for x in range(-16, 16):
				var value := bytes.decode_half(((size.height / 2 + y) * size.width + size.width / 2 + x) * 8)
				sum += value
				squares += value * value
		levels.append(sum / 1024.0)
		sample.noise = sqrt(maxf(squares * 1024.0 - sum * sum, 0.0)) / maxf(sum, 1e-8)
	)
	await _frames(2)
	return sample.noise

func _mean(image: Image) -> float:
	var sum := 0
	for value in image.get_data(): sum += value
	return float(sum) / image.get_data_size()

func _lamp_sample() -> Vector2:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		var lighting := effect.image("light")
		var format := rd.texture_get_format(lighting)
		var offset := ((format.height / 2) * format.width + format.width / 2) * 8
		sample.level = rd.texture_get_data(effect.image("sun"), 0).decode_half(offset + 4)
		sample.history = rd.texture_get_data(lighting, 0).decode_half(offset + 6)
	)
	await _frames(2)
	return Vector2(sample.level, sample.history)

func _lamp_grid_sample() -> Dictionary:
	var effect: Effect = _tracer._effect
	var sample := {}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		sample.count = effect._light_count
		sample.records = rd.buffer_get_data(effect._light_buffer, 0, mini(effect.light_limit, 33) * 64)
		sample.pipeline = effect._lamp_pipeline.is_valid()
		sample.sorts = effect._lamp_sorts
		sample.grid = rd.buffer_get_data(effect._lamp_cells, 0, 48)
	)
	await _frames(2)
	return sample

func _check_lamp_grid() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 1)), _material(Color.WHITE), Vector3.ZERO)
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	var lamps: Array[OmniLight3D] = []
	for i in 33:
		var lamp := OmniLight3D.new()
		lamp.position = Vector3(i * 0.1, 0, 2)
		lamp.omni_range = 4.0
		_stage.add_child(lamp)
		lamps.append(lamp)
	if not await _trace(8): return
	var initial := await _lamp_grid_sample()
	for lamp in lamps: lamp.light_energy = 0.25
	await _traced(4)
	var flicker := await _lamp_grid_sample()
	_result("flicker updates GPU lights and reuses the lamp grid", initial.count == 33 and initial.sorts == 1
		and flicker.records != initial.records and flicker.sorts == initial.sorts and flicker.grid == initial.grid)
	lamps.back().position.x = -12.0
	await _traced(4)
	var moved := await _lamp_grid_sample()
	_result("a moved lamp changes the grid bounds", moved.grid != initial.grid and moved.sorts == flicker.sorts + 1)
	lamps.back().omni_range = 1.0
	await _traced(4)
	var shrunk := await _lamp_grid_sample()
	_result("a shorter reach changes the grid bounds", shrunk.grid != moved.grid and shrunk.sorts == moved.sorts + 1)
	lamps.back().hide()
	await _traced(4)
	var fewer := await _lamp_grid_sample()
	_result("removing lamp 33 rebuilds with one word per cell", fewer.count == 32 and fewer.grid != shrunk.grid
		and fewer.sorts == shrunk.sorts + 1)
	for i in range(16, 33): lamps[i].hide()
	if not await _trace(16, {"lights": 16}): return
	var direct := await _lamp_grid_sample()
	var level := await _history_red("light")
	_result("16 direct lamps skip grid setup and dispatch", direct.count == 16 and not direct.pipeline
		and direct.sorts == 0 and level > 0.01, str([direct.count, direct.pipeline, level]))
	if not await _trace(16, {"lights": 16, "defines": "#define PT_LAMP_CELLS 1"}): return
	var forced := await _lamp_grid_sample()
	var gridded := await _history_red("light")
	_result("explicit lamp grid override keeps the same lighting", forced.pipeline and forced.sorts == 1
		and absf(gridded - level) < 0.05 * level, str([level, gridded]))
	# Only the first lamp contributes. The chosen value must survive
	# every later candidate, including the last one with zero falloff.
	var bounces := _tracer.bounces
	_tracer.bounces = 0
	var values := []
	for reuse in [0, 1]:
		var defines := "#define PT_SPOTS 0\n#define PT_REUSE_FALLOFF %d" % reuse
		if not await _trace(16, {"lights": 16, "specular": false, "defines": defines, "hooks": """
float calls = 0.0;
#define PT_HOOK_FALLOFF
float pt_hook_falloff(uint i, float d) {
	calls += 1.0;
	return i == 0u ? 1.0 : 0.0;
}
#define PT_HOOK_LIGHTING
vec3 pt_hook_lighting(PtSurface s, PtLight light) {
	return vec3(light.lamps.r, calls, 0.0);
}
"""}): break
		values.append(Vector2(await _history_red("light"), await _history_red("light", 1)))
	_tracer.bounces = bounces
	_result("reusing the selected lamp falloff saves one call and preserves its light",
		values.size() == 2 and values[0].x > 0.01 and absf(values[1].x / values[0].x - 1.0) < 0.01
		and values[0].y == 17.0 and values[1].y == 16.0, str(values))

class RectTracer extends Tracer:
	var records := PackedFloat32Array()

	func _light_records() -> PackedFloat32Array:
		return records

func _check_rect_lamp() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(3, 5, 0.1)), _material(Color.WHITE), Vector3(0, 0, -0.05))
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	var saved := _tracer
	var test := RectTracer.new()
	test.sky = Color.BLACK
	test.bounces = 0
	add_child(test)
	_tracer = test
	# The centre is behind the wall plane, but two metres extend in front.
	var pose := Transform3D(Basis(Vector3.UP, -PI / 2), Vector3(2, 0, -1))
	for capacity: int in [1, 32]:
		test.records = PackedFloat32Array(PtScene.rect_record(pose, Vector2(6, 0.2), Color.WHITE * 10, 10, 0))
		if capacity > 1:
			var distant := pose
			distant.origin.x = 20
			for i in 5:
				test.records.append_array(PackedFloat32Array(PtScene.rect_record(distant, Vector2.ONE, Color.WHITE, 2, 0)))
		if not await _trace(48, {"lights": capacity, "specular": false, "defines": "#define PT_RECTS 1"}): break
		var lit := await _history_red("light")
		_result("visible end of a long rectangle lights the wall (budget %d)" % capacity, lit > 0.005 and lit < 0.2, str(lit))
		# The centre is farther than three metres, the near end only two.
		var edge := pose
		edge.origin.z = 3
		var levels := []
		for reach: float in [3.0, 1.8]:
			var record := PtScene.rect_record(edge, Vector2(6, 0.2), Color.WHITE * 10, reach, 0)
			for j in 16: test.records[j] = record[j]
			test.reset_history()
			await _traced(64)
			levels.append(await _history_red("light"))
		_result("rectangle reach starts at the sampled point (budget %d)" % capacity,
			levels[0] > 0.003 and levels[1] == 0.0, str(levels))
		test.stop()
	# Aim exactly along the receiver normal so a small pixel offset cannot
	# mask a centre directly behind the plane. Flip the emitting side too.
	var tilted := Transform3D(Basis(Vector3.UP, PI / 3), Vector3(0, 0, -1))
	test.records = PackedFloat32Array(PtScene.rect_record(tilted, Vector2(6, 0.2), Color.WHITE, 10, 0))
	if await _trace(48, {"lights": 1, "specular": false, "defines": "#define PT_RECTS 1", "hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	vec3 unused;
	light = point_light(vec3(0), vec3(0,0,1), 0u, state, pt_seen_lamps, s.view, 0.0, 0.0, unused);
	return true;
}
"""}):
		var front := await _history_red("light")
		tilted.basis.y *= -1
		test.records = PackedFloat32Array(PtScene.rect_record(tilted, Vector2(6, 0.2), Color.WHITE, 10, 0))
		test.reset_history()
		await _traced(32)
		var back := await _history_red("light")
		_result("a tilted rectangle crossing the plane lights only from its front",
			front > 0.001 and back == 0.0, str([front, back]))
	test.stop()
	test.free()
	_tracer = saved

## Change only the deformation constants, as a tree swaying in the wind
## does. A fixed lamp illuminates the wall behind the moving shadow.
func _check_deform_shadow() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	_put(_box_mesh(Vector3(10, 10, 0.2)), _material(Color.WHITE), Vector3(0, 0, -0.1))
	var blocker := _put(_box_mesh(Vector3(0.6, 0.6, 0.1)), _material(Color.WHITE), Vector3(1, 1, 1))
	var lamp := OmniLight3D.new()
	lamp.position = Vector3(2, 0, 2)
	lamp.light_energy = 10
	lamp.omni_range = 8
	_stage.add_child(lamp)
	var bounces := _tracer.bounces
	_tracer.bounces = 0
	if await _trace(32, {"specular": false, "defines": "#define LAMP_JITTER(size) 0.0", "deform": """
#define PT_HOOK_DEFORM
vec3 pt_hook_deform(vec3 p, vec2 uv, uint slot) { return p + deforms[slot].xyz; }
"""}):
		var id: int = _tracer._objects[blocker.get_instance_id()].surfaces[0][0]
		var lit := await _history_red("light")
		_tracer._scene._ops.append(["deform", id, PackedFloat32Array([0, -1, 0, 0]).to_byte_array()])
		await _traced(6)
		var shaded := await _history_red("light")
		_result("a shadow from a bent mesh reaches the wall in six frames",
			lit > 0.1 and shaded < lit * 0.16, str([lit, shaded]))
		await _traced(60)
		var settled := await _history_red("light", 3)
		_result("a resting mesh lets the wall accumulate a full history", settled >= 20, str(settled))
		_tracer._scene._ops.append(["deform", id, PackedFloat32Array([0, 0, 0, 0]).to_byte_array()])
		await _traced(6)
		var restored := await _history_red("light")
		_result("a shadow clears when a resting mesh bends away",
			absf(restored - lit) < lit * 0.16, str([lit, restored]))
	_tracer.stop()
	_tracer.bounces = bounces

## A sprite changes frames without moving its shadow proxy. The old
## silhouette must also clear when the proxy hides or leaves the scene.
func _check_cutout_shadow() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	_put(_box_mesh(Vector3(10, 10, 0.2)), _material(Color.WHITE), Vector3(0, 0, -0.1))
	var atlas := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	atlas.fill(Color.TRANSPARENT)
	atlas.fill_rect(Rect2i(0, 0, 32, 64), Color.WHITE)
	var mask := _material(Color.WHITE)
	mask.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	mask.albedo_texture = ImageTexture.create_from_image(atlas)
	mask.uv1_scale = Vector3(0.5, 1, 1)
	mask.uv1_offset = Vector3(0.5, 0, 0)
	var proxy := _put(QuadMesh.new(), mask, Vector3(1, 0, 1))
	proxy.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
	var lamp := OmniLight3D.new()
	lamp.position = Vector3(2, 0, 2)
	lamp.light_energy = 10
	lamp.omni_range = 8
	_stage.add_child(lamp)
	var bounces := _tracer.bounces
	_tracer.bounces = 0
	if await _trace(48, {"specular": false, "layer_size": 64, "defines": "#define LAMP_JITTER(size) 0.0"}):
		var lit := await _history_red("light")
		for change: String in ["next frame", "previous frame", "frame again", "hide", "show", "move", "return", "free"]:
			var blocks := change in ["next frame", "frame again", "show", "return"]
			match change:
				"hide": proxy.hide()
				"show": proxy.show()
				"move": proxy.position.y = 1.5
				"return": proxy.position.y = 0.0
				"free": proxy.free()
				_:
					mask.uv1_offset.x = 0.0 if blocks else 0.5
					_tracer.update_cutout(proxy)
			await _traced(6)
			var value := await _history_red("light")
			_result("a sprite shadow follows " + change, lit > 0.1 and absf(value - (0.0 if blocks else lit)) < lit * 0.16, str([lit, value]))
			await _traced(50)
	_tracer.stop()
	_tracer.bounces = bounces

## A second instance can cast or stop casting without changing a single
## vertex. A green sun and a red lamp let us check both histories at once.
func _check_shared_shadow() -> void:
	await _clear(1.0, Color.BLACK)
	var sun_colour := _sun.light_color
	var sun_turn := _sun.rotation
	_sun.light_color = Color.GREEN
	_sun.rotation = Vector3.ZERO
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	_put(_box_mesh(Vector3(10, 10, 0.2)), _material(Color.WHITE), Vector3(0, 0, -0.1))
	var lamp := OmniLight3D.new()
	lamp.position = Vector3(2, 0, 2)
	lamp.light_color = Color.RED
	lamp.light_energy = 10
	lamp.omni_range = 8
	_stage.add_child(lamp)
	var bounces := _tracer.bounces
	_tracer.bounces = 0
	if await _trace(48, {"objects": 65536, "specular": false, "sun_radius": 0.0, "defines": "#define LAMP_JITTER(size) 0.0"}):
		var lit := await _history_red("light")
		var sun := await _history_red("light", 1)
		# Exercise all 16 bits without allocating 65,534 unused meshes.
		var effect: Effect = _tracer._effect
		RenderingServer.call_on_render_thread(func() -> void: effect._next_slot = 65535)
		var mesh := _box_mesh(Vector3(0.6, 0.6, 0.1))
		var material := _material(Color.WHITE)
		var twin := _put(mesh, material, Vector3(1, 2, 1))
		await _traced(48)
		var blocker := _put(mesh, material, Vector3(1, 0, 1))
		var recycled := _box_mesh(Vector3.ONE)
		for change: String in ["arrival", "disable", "enable", "remove", "return", "recycle"]:
			var blocks := change in ["arrival", "enable", "return"]
			match change:
				"disable": blocker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				"enable": blocker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
				"remove": blocker.free()
				"return": blocker = _put(mesh, material, Vector3(1, 0, 1))
				"recycle":
					blocker.free()
					twin.free()
					_put(recycled, material, Vector3(1, 2, 1))
			await _traced(6)
			var red := await _history_red("light")
			var green := await _history_red("light", 1)
			var other := await _history_red("light", 3, 0.25)
			_result("shared shadow after " + change, lit > 0.1 and absf(red - (0.0 if blocks else lit)) < lit * 0.2,
				str([lit, red]))
			_result("sun and unrelated history survive " + change,
				sun > 0.1 and absf(green - sun) < 0.01 and other >= 20, str([sun, green, other]))
			await _traced(52)
			if change == "arrival":
				var low := await _history_red("sun")
				var high := await _history_red("sun", 1)
				_result("the last slot preserves full sun visibility and eight frames", low == 2047 and high == -800, str([low, high]))
		recycled.size.y = 5.0
		_tracer.refresh_materials()
		await _traced(12)
		var resized := await _history_red("light")
		_result("a resized mesh casts its new shadow after refresh", resized < lit * 0.05, str([lit, resized]))
	_tracer.stop()
	_tracer.bounces = bounces
	_sun.light_color = sun_colour
	_sun.rotation = sun_turn

# A flash on a glossy surface must clear both diffuse and specular history.
func _check_flash_trail() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE, 0.25), Vector3(0, 0, -0.05))
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	var lamp := OmniLight3D.new()
	lamp.light_color = Color.RED
	lamp.light_size = 0.085
	lamp.omni_range = 1.65
	lamp.omni_attenuation = 2.0
	_stage.add_child(lamp)
	var sky = _tracer.sky
	var bounces := _tracer.bounces
	var history := _tracer.history
	var scale := _tracer.resolution_scale
	_tracer.bounces = 0
	_tracer.sky = Color.BLACK
	_tracer.history = 24
	for mode in ["move", "extinguish", "secondary", "two lamps", "dim"]:
		_tracer.resolution_scale = 2 if mode == "extinguish" else 1
		lamp.position = Vector3(0, 0, 0.6)
		var setup := {"defines": "#define LAMP_JITTER(size) 0.0"}
		var backup: OmniLight3D
		if mode in ["secondary", "two lamps"]:
			backup = OmniLight3D.new()
			backup.light_color = Color.GREEN
			# Distinct positions let the colour tracker rematch the surviving
			# lamp after compaction, with no incidental colour cut.
			backup.position = Vector3(0.1, 0, 0.6)
			backup.omni_range = 1.65
			backup.light_energy = 0.18
			backup.omni_attenuation = 1.0
			_stage.add_child(backup)
		if mode == "secondary":
			setup.defines += "\n#define PT_SECONDARY_LAMP_HISTORY"
			setup.hooks = """
#define PT_HOOK_LAMP_HISTORY
float pt_hook_lamp_history(vec4 extra, float level) { return extra.y > 1.5 ? level : -level; }
"""
		# 0.001 * red luminance / distance squared is below EFFECT_FLOOR * EFFECT_CHANGE.
		var energy := 0.001 if mode == "dim" else 0.36
		lamp.light_energy = energy
		if not await _trace(30, setup):
			if backup != null: backup.free()
			break
		var before := await _history_red("light")
		var glint := await _history_red()
		if mode == "move": lamp.position.x = 2.2
		else: lamp.light_energy = 0.0
		await _traced(4)
		var residual := await _history_red("light")
		var shine := await _history_red()
		var control := await _history_red("light", 3, 0.12)
		var later := await _history_red("light")
		if mode == "dim":
			var kept := await _history_red("light", 3)
			_result("a very dim lamp going out preserves history", before > 0 and kept >= 20, str([before, kept]))
		else:
			_result("flash clears direct and specular light on " + mode, before > 0.1 and glint > 0.05
				and residual < 0.001 and shine < 0.001 and later < 0.001, str([before, glint, residual, shine, later]))
		_result("distant history survives " + mode, control >= 20, str(control))
		await _traced(20)
		lamp.position = Vector3(0, 0, 0.6)
		lamp.light_energy = energy
		await _traced(4)
		var onset := await _history_red("light")
		var highlight := await _history_red()
		var kept := await _history_red("light", 3)
		if mode == "dim":
			_result("a very dim lamp appearing preserves history", kept >= 20, str(kept))
		elif backup == null:
			_result("a returning flash reaches its steady level on " + mode,
				absf(onset - before) < before * 0.025 and absf(highlight - glint) < glint * 0.04, str([before, onset, glint, highlight]))
		else:
			# Two competing lamps vary per sample. Their temporal weight
			# still counts only the samples after the new flash arrived.
			_result("new primary flash starts a local history on " + mode, kept < 15, str(kept))
		_tracer.stop()
		if backup != null: backup.free()
	_tracer.sky = sky
	_tracer.bounces = bounces
	_tracer.history = history
	_tracer.resolution_scale = scale

func _check_lamp_history() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 1)), _material(Color.WHITE), Vector3.ZERO)
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	var torch := OmniLight3D.new()
	torch.position = Vector3(0, 0, 2)
	torch.light_energy = 30.0
	torch.omni_attenuation = 1.0
	_stage.add_child(torch)
	var flash := OmniLight3D.new()
	flash.position = Vector3(0, 0, 2)
	flash.light_energy = 1.0
	flash.omni_attenuation = 2.0
	_stage.add_child(flash)
	if not await _trace(30, {"hooks": """
#define PT_HOOK_LAMP_HISTORY
float pt_hook_lamp_history(vec4 extra, float level) { return extra.y > 1.5 ? level : 0.0; }
"""}): return
	var before := await _lamp_sample()
	torch.light_energy = 5.0
	torch.light_color = Color.RED
	await _traced(5)
	var flicker := await _lamp_sample()
	_result("untracked torch flicker leaves history intact", before.x > 0.1 and before.x == flicker.x and flicker.y > 15.0, str(flicker))
	flash.hide()
	await _traced(5)
	var gone := await _lamp_sample()
	_result("a vanished flash cuts history even beside a brighter torch", gone.x == 0.0 and gone.y < 10.0, str(gone))
	_tracer.stop()
	torch.light_color = Color.WHITE
	if not await _trace(30, {"defines": "#define PT_SECONDARY_LAMP_HISTORY", "hooks": """
#define PT_HOOK_LAMP_HISTORY
float pt_hook_lamp_history(vec4 extra, float level) { return extra.y > 1.5 ? level : -level; }
"""}): return
	var secondary := await _lamp_sample()
	torch.light_energy *= 0.98
	await _traced(4)
	var dimmed := await _lamp_sample()
	_result("secondary lamp history follows small brightness changes without a reset",
		secondary.x < -0.5 and dimmed.x > secondary.x and dimmed.y > 15.0, str([secondary, dimmed]))
	flash.show()
	await _traced(4)
	var mixed := await _lamp_sample()
	_result("a primary flash retains its own level beside a stronger secondary lamp",
		mixed.x == before.x and mixed.y < 10.0, str(mixed))
	flash.hide()
	await _traced(28)
	torch.hide()
	await _traced(4)
	var ended := await _lamp_sample()
	var remaining := await _history_red("light")
	_result("removing the final secondary lamp leaves no residual light",
		ended.x == 0.0 and ended.y < 10.0 and remaining < 0.001, str([ended, remaining]))

	# Accumulate a steady lamp, then dim it 10% per sample for 20 samples.
	# No individual step crosses EFFECT_CHANGE, but the accumulated light
	# should follow the fade. A reset at the final level gives the reference.
	_tracer.stop()
	flash.show()
	flash.light_energy = 4.0
	var bounces := _tracer.bounces
	_tracer.bounces = 0
	if await _trace(52, {"specular": false, "defines": "#define LAMP_JITTER(size) 0.0", "hooks": """
#define PT_HOOK_FALLOFF
float pt_hook_falloff(uint i, float d) {
	return pow(0.9, clamp(float(frame.info.x) - 23.0, 0.0, 20.0));
}
"""}):
		var faded := await _history_red("light")
		_tracer.reset_history()
		await _traced(6)
		var steady := await _history_red("light")
		_result("a gradual lamp fade converges to the steady dim level",
			absf(steady - 4.0 * pow(0.9, 20.0)) < 0.01 and absf(faded / steady - 1.0) < 0.25,
			str([faded, steady]))
	_tracer.bounces = bounces

func _check_lamp_colour() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 1)), _material(Color.WHITE), Vector3.ZERO)
	_look(Vector3(0, 0, 4), Vector3.ZERO)
	# Put the lamp in a second 32-light grid word. Only the last one
	# reaches the centre of the wall.
	var lamps: Array[OmniLight3D] = []
	for i in 33:
		var lamp := OmniLight3D.new()
		lamp.position = Vector3(0 if i == 32 else 12, 0, 2)
		lamp.light_color = Color.RED
		lamp.light_energy = 5.0
		_stage.add_child(lamp)
		lamps.append(lamp)
	if not await _trace(30, {"specular": false}): return
	var initial := await _history_red("light")
	# The lamp sampler weights red by 0.3 and green by 0.6.
	var green := Color(0, 0.5, 0).linear_to_srgb()
	lamps[0].light_color = green
	await _traced(3)
	var far := await _lamp_sample()
	_result("unrelated lamp colour changes preserve history", far.y > 20, str(far))
	# Culling a distant lamp shifts all following records down one slot.
	# Put a different colour immediately before the lamp that reaches us.
	lamps[31].light_color = green
	await _traced(2)
	lamps[0].hide()
	await _traced(3)
	var shifted := await _lamp_sample()
	_result("compacting distant lamps preserves local history", shifted.y > 20, str(shifted))
	lamps[0].show()
	await _traced(3)
	var restored := await _lamp_sample()
	_result("reinserting distant lamps preserves local history", restored.y > 20, str(restored))
	lamps[32].light_color = green
	await _traced(3)
	var after := await _history_red("light")
	var near := await _lamp_sample()
	_result("equal-brightness lamp colour cut drops the old red", initial > 0.1 and after < initial * 0.05
		and near.y < 10 and absf(near.x - far.x) < 0.002, str([initial, after, near]))
	_tracer.samples = 4
	await _traced(8)
	var sequence := _tracer.stats()
	lamps[32].light_color = Color.RED
	await _traced(3)
	var later := _tracer.stats()
	_result("sample diagnostics count every pass in a traced frame",
		later.last_sample - sequence.last_sample == 4 * (later.traced_frames - sequence.traced_frames)
		and later.last_sample > sequence.last_sample)
	var kept := await _history_red("light", 3)
	_result("a lamp colour cut keeps later samples in the same frame",
		kept >= 8 and kept <= 16 and int(kept) % 4 == 0, str(kept))
	_tracer.samples = 1
	_tracer.stop()

## Read the actual pipeline's specialization through a wall's lighting,
## including when two panes share the same slot and only one is removed.
func _check_glass_switch() -> void:
	await _clear(0.0, Color.BLACK)
	_put(_box_mesh(Vector3(12, 12, 0.1)), _material(Color.WHITE), Vector3(0, 0, -4))
	_look(Vector3.ZERO, Vector3.FORWARD)
	if not await _trace(8, {"hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(pt_has_glass ? 1.0 : 0.25);
	return true;
}
"""}): return
	var empty := await _history_red("light")
	var pane := _material(Color(1, 1, 1, 0.1), 0.02)
	pane.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	pane.set_meta("pt_glass", 0.0)
	var mesh := _box_mesh(Vector3(0.5, 0.5, 0.02))
	var left := _put(mesh, pane, Vector3(-1, 0, -2))
	var right := _put(mesh, pane, Vector3(1, 0, -2))
	await _traced(5)
	_tracer.reset_history()
	await _traced(4)
	var both := await _history_red("light")
	left.free()
	await _traced(5)
	_tracer.reset_history()
	await _traced(4)
	var one := await _history_red("light")
	right.material_override = _material(Color.WHITE)
	_tracer.refresh_materials()
	await _traced(6)
	var opaque := await _history_red("light")
	right.material_override = pane
	_tracer.refresh_materials()
	await _traced(6)
	var restored := await _history_red("light")
	right.free()
	await _traced(5)
	_tracer.reset_history()
	await _traced(4)
	var gone := await _history_red("light")
	_result("glass pipeline follows live shared panes", empty == 0.25 and both == 1.0 and one == 1.0 and gone == 0.25,
		str([empty, both, one, gone]))
	_result("glass pipeline follows runtime overrides", opaque == 0.25 and restored == 1.0, str([opaque, restored]))

## A clear pane hides nothing; a tinted one colours; a ball of glass turns what
## is behind it upside down.
func _check_glass() -> void:
	await _clear(0.8, Color(0.3, 0.3, 0.3))
	_environment.background_color = Color.BLACK
	_put(_box_mesh(Vector3(12, 0.2, 12)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
	_put(_box_mesh(Vector3(12, 4, 0.2)), _material(Color(0.7, 0.2, 0.2)), Vector3(0, 2, -3))
	_look(Vector3(0, 1.2, 4), Vector3(0, 1.0, 0))
	if not await _trace(60): return
	var open := await _shot("glass_none")
	var clear := StandardMaterial3D.new()
	clear.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	clear.albedo_color = Color(1, 1, 1, 0.1)
	clear.metallic_specular = 0.0
	clear.roughness = 0.02
	clear.set_meta("pt_glass", 0.0)
	var pane := _put(_box_mesh(Vector3(1.5, 1.5, 0.02)), clear, Vector3(0, 1, 0.5))
	await _traced(60)
	var through := await _shot("glass_pane")
	var area := _area_of(pane).grow(-8)
	_result("a clear pane hides nothing", _difference_in(open, through, area) < 6.0, "mean %.2f of 255" % _difference_in(open, through, area))
	_tracer.stop()
	clear.albedo_color = Color(0.2, 0.9, 0.2, 0.5)
	if not await _trace(60): return
	var tinted := _centre(await _shot("glass_tinted"))
	_result("a tinted one colours what is behind", tinted.g > 1.5 * tinted.r * open.get_pixel(480, 270).g / maxf(open.get_pixel(480, 270).r, 0.01), str(tinted))
	_tracer.stop()
	pane.free()
	var solid := clear.duplicate() as StandardMaterial3D
	solid.set_meta("pt_glass", 1.5)
	solid.albedo_color = Color(1, 1, 1, 0.1)
	solid.metallic_specular = 0.5
	_put(_ball(0.7), solid, Vector3(0, 1, 0))
	if not await _trace(60): return
	var image := await _shot("glass_ball")
	# Upside down: the red wall, above, shows below and the grey floor above.
	var above := image.get_pixel(480, 270 - 70)
	var below := image.get_pixel(480, 270 + 60)
	_result("a glass ball turns the room upside down", below.r - below.g > above.r - above.g + 0.1, "above %s, below %s" % [above, below])
	# A refractive material without metadata should be identical on the
	# very first scan, before the tracer changes the raster material.
	_tracer.stop()
	solid.remove_meta("pt_glass")
	solid.refraction_enabled = true
	if not await _trace(60): return
	var inferred := await _shot("glass_inferred")
	var error := _difference_in(image, inferred, Rect2i(420, 210, 120, 120))
	_result("automatic glass matches index 1.5 on first load", error < 1.0, "mean %.3f of 255" % error)
	# As the view moves, at half resolution: what is seen through keeps up.
	_tracer.resolution_scale = 2
	for step in 20:
		_camera.position.x += 0.02
		await _traced(1)
	var moving := await _shot("glass_moving")
	await _traced(40)
	var rested := await _shot("glass_rested")
	var middle := Rect2i(380, 170, 200, 200)
	_result("glass keeps up with a moving view", _difference_in(moving, rested, middle) < 4.0, "mean %.2f of 255" % _difference_in(moving, rested, middle))
	_tracer.resolution_scale = 1
	# Water: deeper is darker.
	_tracer.stop()
	_result("stopping restores automatic glass", solid.refraction_enabled and not solid.has_meta("pt_glass") and solid.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA)
	for node in _stage.get_children(): node.free()
	_put(_box_mesh(Vector3(12, 0.2, 12)), _material(Color(0.7, 0.7, 0.7)), Vector3(0, -0.6, 0), Vector3(0, 0, 8))
	var water := solid.duplicate() as StandardMaterial3D
	water.set_meta("pt_glass", 1.33)
	water.albedo_color = Color(0.3, 0.75, 0.85, 1.0)
	var surface := PlaneMesh.new()
	surface.size = Vector2(12, 12)
	_put(surface, water, Vector3.ZERO)
	_look(Vector3(0, 4, 4), Vector3(0, 0, 0))
	if not await _trace(60): return
	image = await _shot("water")
	_result("deeper water is darker", image.get_pixel(760, 270).get_luminance() > image.get_pixel(200, 270).get_luminance() + 0.05,
		"%.2f, %.2f" % [image.get_pixel(760, 270).get_luminance(), image.get_pixel(200, 270).get_luminance()])

## A roughness map: shiny where it says so.
func _check_maps() -> void:
	await _clear(0.0, Color(0.05, 0.05, 0.05))
	var map := Image.create(64, 64, false, Image.FORMAT_RGB8)
	for y in 64:
		for x in 64: map.set_pixel(x, y, Color(0, 0.05 if x < 32 else 1.0, 0))
	var floor_look := _material(Color(0.3, 0.3, 0.3), 1.0)
	floor_look.roughness_texture = ImageTexture.create_from_image(map)
	floor_look.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
	var plane := PlaneMesh.new()
	plane.size = Vector2(6, 6)
	_put(plane, floor_look, Vector3.ZERO)
	var bright := _material(Color.BLACK)
	bright.emission_enabled = true
	bright.emission = Color.WHITE
	_put(_box_mesh(Vector3(6, 1.5, 0.1)), bright, Vector3(0, 0.75, -2))
	_look(Vector3(0, 1.5, 4), Vector3(0, 0, -0.5))
	_tracer.glowing_lights = false
	if not await _trace(60): return
	var image := await _shot("maps")
	var shiny := image.get_pixel(330, 330).get_luminance()
	var dull := image.get_pixel(630, 330).get_luminance()
	_result("a roughness map makes part of it shine", shiny > dull * 1.15, "%.3f, %.3f" % [shiny, dull])

	# A normal map whose bumps lean right: the sun from the right lights it more than a flat floor.
	var lit := []
	var reference: Image
	var scales := [Vector3.ONE, Vector3.ONE, Vector3.ONE, Vector3(1e-4, 1e4, 1),
		Vector3(1, 1e8, 1), Vector3(1e-8, 1, 1), Vector3(0.001, 1, 1)]
	for i in scales.size():
		var axis: Vector3 = scales[i]
		var lean := minf(0.5, (i - 1) * 0.5)
		await _clear(1.0, Color.BLACK)
		_tracer.glowing_lights = true
		_sun.rotation_degrees = Vector3(0, 0, 0)
		_sun.look_at(_sun.position + Vector3(-1, -1, 0), Vector3.UP)
		var bumps := Image.create(8, 8, false, Image.FORMAT_RGB8)
		bumps.fill(Color(0.5 + 0.5 * lean, 0.5, 0.5 + 0.5 * sqrt(1.0 - lean * lean)))
		var mapped := _material(Color(0.5, 0.5, 0.5))
		mapped.normal_enabled = true
		mapped.normal_texture = ImageTexture.create_from_image(bumps)
		# Compensate in mesh space so the world-space edges stay fixed.
		plane.size.x = 6.0 / axis.x
		var floor_mesh := _put(plane, mapped, Vector3.ZERO)
		floor_mesh.scale = axis
		_look(Vector3(0, 3, 2), Vector3.ZERO)
		if not await _trace(30): return
		var picture := await _shot("normal_map" if axis == Vector3.ONE else "normal_map%d" % i)
		if axis == Vector3.ONE:
			lit.append(_centre(picture).srgb_to_linear().g)
			reference = picture
		else:
			# A bad origin can shadow a single column. Check every pixel
			# in the middle of the plane so the mean cannot hide a seam.
			var worst := 0.0
			for y in range(100, 440):
				for x in range(300, 660):
					worst = maxf(worst, absf(picture.get_pixel(x, y).g - reference.get_pixel(x, y).g))
			_result("uneven scale preserves mapped normals at x=%s y=%s" % [axis.x, axis.y], worst < 0.04, "worst %.2f of 255" % (worst * 255.0))
	_sun.rotation_degrees = Vector3(-55, 30, 0)
	_result("a normal map turns a surface to the light", lit[2] > lit[1] * 1.1 and lit[0] < lit[1] * 0.9, "%.3f left, %.3f flat, %.3f right" % lit)

## The raster sees a neutral finish while the tracer reads the authored G/B channels.
func _check_orm_finish() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3.ZERO, Vector3.FORWARD)
	var material := ORMMaterial3D.new()
	var pixels := Image.create_empty(8, 8, false, Image.FORMAT_RGBA8)
	pixels.fill(Color(0.1, 0.4, 0.8))
	var authored := ImageTexture.create_from_image(pixels)
	material.orm_texture = authored
	_put(_box_mesh(Vector3(8, 8, 0.1)), material, Vector3(0, 0, -2))
	if not await _trace(12, {"layer_size": 8, "defines": "#define PT_REQUIRE_TAG 1", "hooks": """
#define PT_HOOK_SHINE
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) {
	return vec3(s.roughness, s.metal, s.f0);
}
"""}): return
	var rough := await _history_red()
	var metal := await _history_red("specular", 1)
	var f0 := await _history_red("specular", 2)
	_result("ORM finish survives the raster contract", absf(rough - 0.4) < 0.015 and absf(metal - 0.8) < 0.015
		and absf(f0 - 0.04) < 0.001, str([rough, metal, f0]))
	_tracer.stop()
	_result("ORM texture returns to the raster", material.orm_texture == authored)

## A flat mirror facing the camera sees a mapped card behind the eye.
## Red measures normal-incidence reflectance, green and blue the direction
## of the normal on the card. They share the same Fresnel multiplier.
func _check_reflected_finish() -> void:
	await _clear(0.0, Color.BLACK)
	_look(Vector3.ZERO, Vector3.FORWARD)
	var panel := QuadMesh.new()
	panel.size = Vector2(32, 32)
	var bumps := Image.create_empty(8, 8, false, Image.FORMAT_RGBA8)
	bumps.fill(Color(0.75, 0.5, 1.0))
	var card := _material(Color.WHITE)
	card.normal_enabled = true
	card.normal_texture = ImageTexture.create_from_image(bumps)
	_put(panel, card, Vector3(0, 0, 0.2), Vector3(0, 180, 0))
	var mirror := _put(panel, _material(Color.WHITE, 0.02), Vector3(0, 0, -1))
	if not await _trace(12, {"layer_size": 64, "hooks": """
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	h.emission = vec3(1.0, 0.5 - 0.5 * h.normal.x, -h.normal.z);
	h.albedo = vec3(0.0);
}
"""}): return
	for pair: Vector2 in [Vector2(0.5, 1.0), Vector2(0.25, 0.0), Vector2(0.8, 0.5),
			Vector2(1.0, 1.25), Vector2(0.14, -0.5), Vector2(0.035, 1.0), Vector2(0.0, 0.0)]:
		var finish := _material(Color.WHITE, 0.02)
		finish.metallic_specular = pair.x
		mirror.material_override = finish
		card.normal_scale = pair.y
		_tracer.refresh_materials()
		_tracer.reset_history()
		if not await _traced(12): return
		var red := await _history_red()
		var expected := 0.16 * pair.x * pair.x
		_result("dielectric specular %.3f preserves the authored reflectance" % pair.x,
			absf(red - expected) < maxf(0.00006, 0.004 * sqrt(expected) + 0.00001), str([red, expected]))
		if expected < 0.001 or red < 0.00001: continue
		var normal := Vector2(2.0 * await _history_red("specular", 1) / red - 1.0, await _history_red("specular", 2) / red)
		var target := Vector2.DOWN.lerp(Vector2(0.5, sqrt(0.75)), pair.y).normalized()
		_result("reflected normal respects strength %.2f" % pair.y, normal.distance_to(target) < 0.015, str([normal, target]))
	_tracer.stop()

## A texture of fine stripes stays sharp in a mirror when it keeps its own size.
func _check_native() -> void:
	var stripes := Image.create(600, 40, false, Image.FORMAT_RGBA8)
	for x in 600:
		for y in 40: stripes.set_pixel(x, y, Color.WHITE if x / 10 % 2 == 0 else Color.BLACK)
	var sharp := []
	for native: bool in [false, true]:
		await _clear(0.0, Color(0.8, 0.8, 0.8))
		_tracer.resolution_scale = 1
		var striped := _material(Color.WHITE)
		striped.albedo_texture = ImageTexture.create_from_image(stripes)
		striped.emission_enabled = true
		striped.emission = Color.BLACK
		striped.emission_texture = striped.albedo_texture
		if native: striped.set_meta("pt_native", true)
		var quad := QuadMesh.new()
		quad.size = Vector2(6, 2)
		_put(quad, striped, Vector3(0, 1, 2), Vector3(0, 180, 0))
		_put(_box_mesh(Vector3(8, 4, 0.1)), _material(Color.WHITE, 0.02, 1.0), Vector3(0, 1, -2))
		_look(Vector3(0, 1, 1.8), Vector3(0, 1, -2))
		if not await _trace(30, {"layer_size": 32, "nearest": true, "sheets": 2}): return
		var image := await _shot("native_%s" % native)
		var stripes_seen := 0
		for x in range(300, 660):
			if (image.get_pixel(x, 270).get_luminance() > 0.65) != (image.get_pixel(x - 1, 270).get_luminance() > 0.65): stripes_seen += 1
		sharp.append(stripes_seen)
	_result("a texture can keep its own size", sharp[1] > 50 and sharp[0] < 10, "%d stripes of 60, %d resized" % [sharp[1], sharp[0]])

class SoftCardTracer extends Tracer:
	# Give the two quads the same soft opacity flag used by game particles.
	func _snapshot() -> Array:
		var packet := super._snapshot()
		for op: Array in packet[0]:
			if op[0] != "material": continue
			var data: PackedByteArray = op[2]
			if data.decode_float(28) == 0.5:
				data.encode_u32(8, data.decode_u32(8) | Effect.SURFACE_THIN)
				op[2] = data
		return packet

func _check_soft_cards() -> void:
	await _clear(0.0, Color.BLACK)
	var saved := _tracer
	_tracer = SoftCardTracer.new()
	add_child(_tracer)
	_tracer.history = 1
	_tracer.bounces = 0
	_put(_box_mesh(Vector3(6, 4, 0.1)), _material(Color.WHITE), Vector3(0, 0, -1))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var card := _material(Color.WHITE)
	card.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	card.alpha_scissor_threshold = 0.5
	var quad := QuadMesh.new()
	quad.size = Vector2(6, 4)
	var first := _put(quad, card, Vector3(0, 0, 1))
	var second := _put(quad, card, Vector3(0, 0, 2))
	# Parallel rays see the same triangle on each copy. In one frame,
	# independent 50% opacity tests should transmit 25% through both.
	var levels := []
	if await _trace(10, {"specular": false, "hooks": """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(occluded(origin, vec3(0, 0, 1), 5.0, mask) ? 0.0 : 1.0);
	return true;
}
"""}):
		for layers in [2, 1, 0]:
			if layers == 1: second.hide()
			if layers == 0: first.hide()
			if not await _traced(3): break
			await _sample_floor(levels)
	_result("parallel rays sample repeated soft cards independently", levels.size() == 3
		and absf(levels[0] - 0.25) < 0.06 and absf(levels[1] - 0.5) < 0.06 and levels[2] == 1.0, str(levels))
	_tracer.stop()
	_tracer.free()
	_tracer = saved

## Equal black and white areas should return half of the incident light.
## Reuse the same image as data, where its original byte average must stay.
func _check_colour_mips() -> void:
	await _clear(0.0, Color.BLACK)
	var pixels := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	pixels.fill(Color.BLACK)
	for x in range(0, 64, 2): pixels.fill_rect(Rect2i(x, 0, 1, 64), Color.WHITE)
	var paint := _material(Color.WHITE)
	paint.albedo_texture = ImageTexture.create_from_image(pixels)
	paint.normal_enabled = true
	paint.normal_texture = paint.albedo_texture
	_put(_box_mesh(Vector3(8, 4, 0.1)), paint, Vector3(0, 0, -1))
	_look(Vector3.ZERO, Vector3.FORWARD)
	var hooks := """
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(0.0);
	if (s.slot == NO_SLOT) return true;
	Slot look = slots[s.slot];
	light.r = bounce_colour(look, s.uv, 1.0).r;
	light.g = bounce_colour(look, s.uv, 2.0).r;
	if (look.more.y != NO_TEXTURE) light.b = sample_layer(look.more.y & 65535u, s.uv, 1.0, look.geometry.z).r;
	return true;
}
"""
	for enabled: bool in [false, true]:
		if not await _trace(10, {"layer_size": 64, "specular": false, "linear_mips": enabled, "hooks": hooks}): return
		var encoded := Color(128.0 / 255.0, 0, 0).srgb_to_linear().r
		var expected := 0.5 if enabled else encoded
		for grown: bool in [false, true]:
			if grown:
				if not enabled: break
				for i in 8:
					var extra := _material(Color.WHITE)
					extra.albedo_texture = ImageTexture.create_from_image(pixels)
					_put(BoxMesh.new(), extra, Vector3(20 + i, 0, 0))
				if not await _traced(12): return
			var value := Vector3(await _history_red("light"), await _history_red("light", 1), await _history_red("light", 2))
			var size_ok: bool = not grown or _tracer.stats().layer_storage == 16
			_result("colour and data mips with linear filtering %s and growth %s" % [enabled, grown],
				size_ok and value.distance_to(Vector3(expected, expected, encoded)) < 0.009, str(value))
		_tracer.stop()

func _check_cutout_colour() -> void:
	await _clear(0.0, Color.BLACK)
	var mask := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	mask.fill(Color(0, 0, 0, 0))
	for x in range(0, 64, 2): mask.fill_rect(Rect2i(x, 0, 1, 64), Color.WHITE)
	mask.fill_rect(Rect2i(32, 0, 32, 64), Color.WHITE)
	var card := _material(Color.WHITE)
	card.albedo_texture = ImageTexture.create_from_image(mask)
	card.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	card.alpha_scissor_threshold = 0.5
	# All secondary hits land in one column. The next column is a hole.
	card.uv1_scale = Vector3(0, 1, 1)
	card.uv1_offset.x = 0.75
	var quad := QuadMesh.new()
	quad.size = Vector2(32, 32)
	_put(quad, card, Vector3(0, 0, 0.2), Vector3(0, 180, 0))
	_put(_box_mesh(Vector3(8, 4, 0.1)), _material(Color.WHITE, 0.02), Vector3(0, 0, -1))
	_look(Vector3.ZERO, Vector3.FORWARD)
	if not await _trace(24, {"layer_size": 64, "nearest": true, "hooks": """
#define PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {
	h.emission = h.albedo;
	h.emission.g = surface_albedo(slots[h.slot], h.uv, 3.0).a;
	h.albedo = vec3(0.0);
}
#define PT_HOOK_SKY
vec3 pt_hook_sky(vec3 direction, bool mirrored) { return vec3(0.0); }
"""}): return
	var solid := Vector2(await _history_red(), await _history_red("light"))
	card.uv1_offset.x = 0.5 / 64
	_tracer.refresh_materials()
	_tracer.reset_history()
	if not await _traced(24): return
	var white := Vector2(await _history_red(), await _history_red("light"))
	var coverage := await _history_red("light", 1)
	_result("custom shadow hooks can still sample filtered cutout coverage", absf(coverage - 0.5) < 0.04, str(coverage))
	card.uv1_offset.x = 1.5 / 64
	_tracer.refresh_materials()
	_tracer.reset_history()
	if not await _traced(24): return
	var hole := Vector2(await _history_red(), await _history_red("light"))
	_result("mirror and diffuse rays keep the colour of the accepted cutout texel",
		solid.x > 0.03 and solid.y > 0.9 and absf(white.x / solid.x - 1.0) < 0.02
		and absf(white.y / solid.y - 1.0) < 0.05 and hole.x < 0.001 and hole.y < 0.01, str([solid, white, hole]))
	# Replace the holes with opaque black. Nearest sampling should keep
	# the two texels distinct, including when a diffuse ray lands here.
	for x in range(1, 32, 2): mask.fill_rect(Rect2i(x, 0, 1, 64), Color.BLACK)
	card.albedo_texture = ImageTexture.create_from_image(mask)
	card.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
	_tracer.refresh_materials()
	_tracer.reset_history()
	if not await _traced(24): return
	var black := Vector2(await _history_red(), await _history_red("light"))
	card.uv1_offset.x = 0.5 / 64
	_tracer.refresh_materials()
	_tracer.reset_history()
	if not await _traced(24): return
	white = Vector2(await _history_red(), await _history_red("light"))
	_result("nearest opaque texels stay distinct on mirror and diffuse rays",
		black.x < 0.001 and black.y < 0.01 and absf(white.x / solid.x - 1.0) < 0.02
		and absf(white.y / solid.y - 1.0) < 0.05, str([black, white]))

func _texture_snapshot() -> Dictionary:
	var effect: Effect = _tracer._effect
	var result := {"layers": [], "sheets": []}
	RenderingServer.call_on_render_thread(func() -> void:
		var rd := RenderingServer.get_rendering_device()
		for native: bool in [false, true]:
			var rid := effect._sheets if native else effect._albedo
			var format := rd.texture_get_format(rid)
			if format.width == 1: continue
			for index in format.array_layers:
				result["sheets" if native else "layers"].append(rd.texture_get_data(rid, index))
	)
	await _frames(2)
	return result

func _check_texture_growth() -> void:
	await _clear(0.5, Color.BLACK)
	_put(_box_mesh(Vector3.ONE), _material(Color.WHITE), Vector3.ZERO)
	_look(Vector3(0, 0, 3), Vector3.ZERO)
	if not await _trace(8, {"layers": 13, "layer_size": 32, "sheets": 3, "sheet_size": 64}): return
	var effect: Effect = _tracer._effect
	var expected := {"layers": [], "sheets": []}
	_result("untextured scene uses placeholder arrays", await _texture_snapshot() == expected)
	for batch: Vector2i in [Vector2i(8, 1), Vector2i(13, 3)]:
		if not expected.layers.is_empty():
			# Stream a replacement before the first out-of-range upload
			# in the same packet. The copy must see this new version.
			var replacement := Image.create(32, 32, false, Image.FORMAT_RGBA8)
			replacement.fill(Color.DARK_GREEN)
			replacement.generate_mipmaps()
			expected.layers[3] = replacement.get_data()
			effect.queue_layer(3, expected.layers[3])
		for native: bool in [false, true]:
			var side := 64 if native else 32
			var images: Array = expected["sheets" if native else "layers"]
			for i in range(images.size(), batch.y if native else batch.x):
				var tex := Image.create(side, side, false, Image.FORMAT_RGBA8)
				tex.fill(Color.from_hsv(float(i) / 13.0, 0.75, 0.9))
				tex.fill_rect(Rect2i(3, 5, 11, 6), Color.WHITE)
				if not native: tex.generate_mipmaps()
				var bytes := tex.get_data()
				images.append(bytes)
				if native: effect.queue_sheet(i, bytes)
				else: effect.queue_layer(i, bytes)
		# Recycle both slot zeroes across growth in the same submission.
		# Only the final payload for each array should reach the GPU.
		effect.queue_layer(0, expected.layers[1])
		effect.queue_sheet(0, expected.sheets[0])
		expected.layers[0] = expected.layers[0].duplicate()
		expected.layers[0][0] = 81 + batch.x
		expected.sheets[0] = expected.sheets[0].duplicate()
		expected.sheets[0][0] = 17 + batch.y
		effect.queue_layer(0, expected.layers[0])
		effect.queue_sheet(0, expected.sheets[0])
		await _traced(5)
		var actual := await _texture_snapshot()
		_result("all texture mips and sheets survive upload at %s" % batch, actual == expected,
			str([actual.layers.size(), actual.sheets.size()]))
	_tracer.stop()

## Two coplanar cards with identical normals. Only their surface IDs
## distinguish them during filtering, blur and reconstruction.
func _check_seams() -> void:
	await _clear(0.0, Color.BLACK)
	for direction: int in [-1, 1]:
		_put(_box_mesh(Vector3(8, 8, 0.1)), _material(Color.WHITE), Vector3(4 * direction, 0, 0))
	_look(Vector3(0, 0, 3), Vector3.ZERO)
	# Put the seam one pixel into a cell so its pixels need different marks.
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 5.4
	_camera.position.x = -_camera.size / get_viewport().get_visible_rect().size.y
	var setup := {"defines": "#define PT_SEPARATE_SURFACES 1\n#define PT_KEPT_LIGHT 1", "hooks": """
// Slots 0 and 1 with these two bytes collided in the old 1021-value hash.
#define PT_HOOK_SURFACE
void pt_hook_surface(inout PtSurface s) { s.instance_byte = s.slot == 0u ? 152u : 0u; }
#define PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) {
	light = vec3(s.position.x < 0.0 ? 1.0 : 0.0, 0.0, 0.0);
	vec3 previous;
	if (kept_light(s.position, s.normal, s.slot, s.instance_byte + 1u, previous)) light.b = 1.0;
	return true;
}
#define PT_HOOK_SHINE
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) {
	return vec3(0.0, s.position.x > 0.0 ? 1.0 : 0.0, 0.0);
}
"""}
	if not await _trace(10, setup): return
	for scale: int in [1, 2, 3, 4]:
		_tracer.resolution_scale = scale
		await _traced(12)
		var shot := await _shot("seam_%d" % scale)
		var x := shot.get_width() / 2 + 1
		var y := shot.get_height() / 2
		var left := shot.get_pixel(x - 1, y)
		var right := shot.get_pixel(x, y)
		_result("1/%d keeps diffuse and reflected light on separate cards" % scale,
			left.r > 0.9 and left.g < 0.02 and right.g > 0.9 and right.r < 0.02
			and left.b < 0.02 and right.b < 0.02, str([left, right]))
	_tracer.stop()
	_tracer.resolution_scale = 1
	_camera.projection = Camera3D.PROJECTION_PERSPECTIVE

func _check_orthographic() -> void:
	await _clear(0.8, Color(0.3, 0.3, 0.3))
	_put(_box_mesh(Vector3(6, 0.2, 6)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
	_put(_ball(0.6), _material(Color(0.8, 0.4, 0.3)), Vector3(0.5, 0.6, 0))
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 4.0
	_look(Vector3(3, 4, 5), Vector3.ZERO)
	_tracer.view_flags = Effect.VIEW_MATCH
	if not await _trace(5): return
	var counts := _match_counts(await _shot("orthographic_match"))
	_result("an orthographic camera finds what it sees", counts.x > 0.5 and counts.y + counts.z < 0.0005, "found %.2f%%, missed %.2f%%" % [counts.x * 100.0, (counts.y + counts.z) * 100.0])
	_tracer.view_flags = 0
	await _traced(60)
	var still := await _shot("orthographic")
	_camera.position += _camera.basis.x * 0.02
	await _traced(1)
	_result("and keeps its light as it moves", _difference(still, await _shot("orthographic_moved")) < 8.0)
	# All parts of a front-facing plane are equally far from an orthographic
	# camera. A lateral pan must keep the history of the overlapping area.
	await _clear(0.0, Color.WHITE)
	_put(_box_mesh(Vector3(40, 20, 1)), _material(Color.WHITE), Vector3.ZERO)
	_look(Vector3(0, 0, 3), Vector3.ZERO)
	if not await _trace(24, {"motion": false}): return
	for scale: int in [1, 3]:
		_tracer.resolution_scale = scale
		await _traced(26)
		_camera.position.x += 1.5
		await _traced(4)
		var overlap := await _lamp_sample()
		_result("orthographic pan retains overlapping history at 1/%d" % scale, overlap.y > 20, str(overlap.y))
		var old_near := _camera.near
		_camera.near = 0.6
		await _traced(4)
		var shifted := await _lamp_sample()
		_result("history uses the previous near plane at 1/%d" % scale, shifted.y > 20, str(shifted.y))
		_camera.near = old_near
		_camera.position.x -= 8.0
		await _traced(4)
		var fresh := await _lamp_sample()
		_result("orthographic pan discards offscreen history at 1/%d" % scale, fresh.y < 10, str(fresh.y))
	_tracer.resolution_scale = 1
	_camera.projection = Camera3D.PROJECTION_PERSPECTIVE

## Switching off leaves nothing behind, and another camera gets its own light.
func _check_manners() -> void:
	await _clear(0.5, Color(0.3, 0.3, 0.3))
	var look := _material(Color(0.6, 0.6, 0.6), 0.7, 0.3)
	_put(_box_mesh(Vector3(6, 0.2, 6)), look, Vector3(0, -0.1, 0))
	var lamp := OmniLight3D.new()
	_stage.add_child(lamp)
	_look(Vector3(0, 3, 3), Vector3.ZERO)
	if not await _trace(5): return
	# Made from what the tracer has changed, as a game's hit flash would be.
	var copy := look.duplicate() as StandardMaterial3D
	_put(_ball(0.3), copy, Vector3(0, 0.3, 0))
	var lamp_copy := lamp.duplicate() as OmniLight3D
	_stage.add_child(lamp_copy)
	await _traced(5)
	var other := Camera3D.new()
	_stage.add_child(other)
	other.current = true
	await _frames(5)
	_result("another camera sees the ordinary light", _environment.ambient_light_color.is_equal_approx(Color(0.3, 0.3, 0.3)) and look.roughness > 0.6)
	var old := _camera.compositor
	var replacement := Compositor.new()
	_camera.compositor = replacement
	_camera.current = true
	_result("and tracing goes on with its own", await _traced(5) and _environment.ambient_light_color == Color.WHITE)
	_result("tracing follows a replaced compositor", old == null and replacement.compositor_effects.is_empty() and _camera.compositor.compositor_effects == [_tracer._effect])
	# Switched off with its scene to forget: the graphics card forgets it then.
	var effect: Effect = _tracer._effect
	var held: int = effect.limits().slots
	_tracer.set_process(false)
	effect.enabled = false
	effect.queue_reset()
	await _frames(4)
	_result("a scene forgotten while switched off is let go", held > 0 and int(effect.limits().slots) == 0, "%s held, %s after" % [held, effect.limits().slots])
	_tracer.set_process(true)
	_tracer.stop()
	_result("stopping preserves the game's replacement compositor", _camera.compositor == replacement and replacement.compositor_effects.is_empty())
	_result("a material duplicated meanwhile is put right", is_equal_approx(copy.roughness, 0.7) and is_equal_approx(copy.metallic, 0.3) and is_equal_approx(look.roughness, 0.7))
	_result("and a lamp", lamp_copy.light_cull_mask == lamp.light_cull_mask and lamp.light_cull_mask != 0 and not lamp_copy.has_meta("pt_saved"))

## Shadows, colours and odd shapes of meshes; many of them at once.
func _check_meshes() -> void:
	var under := []
	for cast: int in [GeometryInstance3D.SHADOW_CASTING_SETTING_ON, GeometryInstance3D.SHADOW_CASTING_SETTING_OFF, GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY]:
		await _clear(1.0, Color.BLACK)
		_sun.rotation_degrees = Vector3(-60, 180, 0)
		_put(_box_mesh(Vector3(8, 0.2, 8)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
		_put(_ball(0.4), _material(Color(0.1, 0.1, 0.1)), Vector3(0, 1.5, -0.87)).cast_shadow = cast
		_look(Vector3(0, 5, 1.2), Vector3.ZERO)
		if not await _trace(40): return
		under.append(_centre(await _shot("shadow_%d" % cast)).get_luminance())
	_sun.rotation_degrees = Vector3(-55, 30, 0)
	_result("a mesh that casts no shadow throws none", under[0] < 0.1 and under[1] > 0.4 and under[2] < 0.1, "%.2f, without %.2f, only %.2f" % under)

	# A red box by its vertex colours alone, seen in a mirror.
	await _clear(0.0, Color(0.8, 0.8, 0.8))
	var tool := SurfaceTool.new()
	tool.create_from(_box_mesh(Vector3(6, 2, 0.1)), 0)
	var arrays := tool.commit_to_arrays()
	var red := PackedColorArray()
	red.resize((arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size())
	red.fill(Color(1, 0.05, 0.05))
	arrays[Mesh.ARRAY_COLOR] = red
	var painted := ArrayMesh.new()
	painted.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var by_vertex := _material(Color.WHITE)
	by_vertex.vertex_color_use_as_albedo = true
	_put(painted, by_vertex, Vector3(0, 1, 2))
	_put(_box_mesh(Vector3(8, 4, 0.1)), _material(Color.WHITE, 0.02, 1.0), Vector3(0, 1, -2))
	_look(Vector3(0, 1, 1.8), Vector3(0, 1, -2))
	if not await _trace(30): return
	var seen := _centre(await _shot("vertex_colours"))
	_result("vertex colours show in a mirror", seen.r > 0.2 and seen.g < seen.r * 0.5, str(seen))

	# Turned inside out by its scale, and drawn all the same.
	await _clear(0.8, Color(0.3, 0.3, 0.3))
	_put(_box_mesh(Vector3(6, 0.2, 6)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
	var cone := CylinderMesh.new()
	cone.top_radius = 0.0
	_put(cone, _material(Color(0.8, 0.4, 0.3)), Vector3(0, 1, 0), Vector3(0, 0, 20)).scale = Vector3(-1, 1, 1)
	_look(Vector3(2, 2.5, 4), Vector3(0, 0.8, 0))
	_tracer.view_flags = Effect.VIEW_MATCH
	if not await _trace(5): return
	var counts := _match_counts(await _shot("mirrored_match"))
	_result("a mirrored mesh is found", counts.y + counts.z < 0.0005, "missed %.2f%%" % ((counts.y + counts.z) * 100.0))

	# Smoke in a dim room is dim.
	await _clear(0.0, Color(0.1, 0.1, 0.1))
	var smoke := _material(Color(1, 1, 1, 0.9))
	smoke.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	var quad := QuadMesh.new()
	quad.size = Vector2(4, 4)
	_put(quad, smoke, Vector3(0, 1, 0))
	_put(_box_mesh(Vector3(6, 0.2, 6)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
	_look(Vector3(0, 1, 2), Vector3(0, 1, 0))
	await _frames(4)
	var raster := _centre(await _shot("smoke_raster"))
	if not await _trace(5): return
	var traced := _centre(await _shot("smoke_traced"))
	_tracer.stop()
	_result("what blends stands in the scene's light", _apart(raster, traced) < 0.1 and smoke.albedo_color.is_equal_approx(Color(1, 1, 1, 0.9)), "%s, %s" % [raster, traced])

	# A level arrives at once: no frame takes it all in.
	await _clear(0.5, Color(0.3, 0.3, 0.3))
	_put(_box_mesh(Vector3(30, 0.2, 30)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
	_look(Vector3(0, 6, 12), Vector3.ZERO)
	if not await _trace(5): return
	for i in 120:
		var dense := _ball(0.4)
		dense.radial_segments = 100 + i
		dense.rings = 60
		_put(dense, _material(Color(0.5, 0.5, 0.5)), Vector3(i % 12 * 2 - 11, 0.5, i / 12 * 2 - 9))
	var waited := 0
	await _frames(2)
	while int(_tracer.stats().get("waiting", 0)) > 0 and waited < 600:
		waited += 1
		await _frames(1)
	_result("a level is taken in over several frames", waited > 0 and int(_tracer.stats().objects) == 121, "%d frames, %s objects" % [waited, _tracer.stats().objects])

## Every hook at once: they compile together and each has its say.
func _check_hooks() -> void:
	await _clear(0.5, Color(0.3, 0.3, 0.3))
	_put(_box_mesh(Vector3(6, 0.2, 6)), _material(Color(0.6, 0.6, 0.6)), Vector3(0, -0.1, 0))
	_look(Vector3(0, 3, 3), Vector3.ZERO)
	if not await _trace(40): return
	var plain := _centre(await _shot("hooks_none"))
	var every := ""
	for hook: String in ["OPEN", "SURFACE", "SHADE", "HIT", "SKY", "COSINE", "SUN", "FALLOFF", "LAMPS", "INDIRECT", "LIGHTING", "SHINE", "HAZE", "HISTORY"]:
		every += "#define PT_HOOK_%s\n" % hook
	every += """
bool pt_hook_open(Slot look, vec3 p) { return look.more.z == 7u; }
void pt_hook_surface(inout PtSurface s) { s.tag = 0.5; }
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) { light = vec3(0.0); return false; }
void pt_hook_hit(inout PtHit h) { if (!h.mirrored) h.albedo *= texture(user_textures[0], h.uv).rgb; }
vec3 pt_hook_sky(vec3 direction, bool mirrored) { return vec3(0.1); }
float pt_hook_cosine(float n_dot_l) { return n_dot_l > 0.0 ? 1.0 : 0.0; }
vec3 pt_hook_sun(float n_dot_l, uint slot) { return frame.user[0].rgb * pt_hook_cosine(n_dot_l); }
float pt_hook_falloff(uint light, float d) { return 1.0; }
vec3 pt_hook_lamps(vec3 received, float level) { return received; }
vec3 pt_hook_indirect(vec3 light) { return pt_first_bounce < 1e5 ? light : light * 0.5; }
vec3 pt_hook_lighting(PtSurface s, PtLight light) { return light.sun * 0.5; }
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) { return vec3(0.0); }
vec3 pt_hook_haze(vec3 eye, vec3 direction, float distance, inout uint state) { return vec3(0.0); }
float pt_hook_history(PtSurface s, float history) { return min(history, 4.0); }
"""
	var setup := {"defines": "#define PT_SEPARATE_SURFACES 1", "hooks": every, "user_vec4": 1, "user_textures": 1, "open_flags": 0, "composite_hooks": """
#define PT_HOOK_FOG
vec3 pt_hook_fog(vec3 c, float distance) { return c; }
#define PT_HOOK_COMPOSITE
vec3 pt_hook_composite(PtPixel p) { return abs(p.tag - 0.5) < 0.01 ? p.light : vec3(1.0, 0.0, 1.0); }
"""}
	_tracer.stop()
	_tracer.user = [Vector4(0.2, 0.6, 0.4, 0.0)]
	if not await _trace(40, setup): return
	var hooked := _centre(await _shot("hooks_all")).srgb_to_linear()
	_result("every hook has its say", _apart(hooked, Color(0.1, 0.3, 0.2)) < 0.01, "%s, %s without" % [hooked, plain])
	# Bent on the way to the traced scene: the raster's floor is no longer there.
	_tracer.stop()
	_tracer.view_flags = Effect.VIEW_MATCH
	if not await _trace(10, {"deform": "#define PT_HOOK_DEFORM\nvec3 pt_hook_deform(vec3 p, vec2 uv, uint slot) { return p - vec3(0.0, 1.0, 0.0); }\n"}): return
	var counts := _match_counts(await _shot("deformed"))
	_result("the deform hook moves the traced scene", counts.y > 0.5, "missed %.0f%%" % (counts.y * 100.0))
	_tracer.view_flags = 0
