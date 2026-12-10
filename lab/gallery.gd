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
	await _check_sky()
	await _check_glow()
	await _check_glass()
	await _check_maps()
	await _check_native()
	await _check_orthographic()
	await _check_hooks()
	await _check_meshes()
	await _check_manners()
	_finish()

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

func _mean(image: Image) -> float:
	var sum := 0
	for value in image.get_data(): sum += value
	return float(sum) / image.get_data_size()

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
	for lean: float in [-0.5, 0.0, 0.5]:
		await _clear(1.0, Color.BLACK)
		_tracer.glowing_lights = true
		_sun.rotation_degrees = Vector3(0, 0, 0)
		_sun.look_at(_sun.position + Vector3(-1, -1, 0), Vector3.UP)
		var bumps := Image.create(8, 8, false, Image.FORMAT_RGB8)
		bumps.fill(Color(0.5 + 0.5 * lean, 0.5, 0.5 + 0.5 * sqrt(1.0 - lean * lean)))
		var mapped := _material(Color(0.5, 0.5, 0.5))
		mapped.normal_enabled = true
		mapped.normal_texture = ImageTexture.create_from_image(bumps)
		_put(plane, mapped, Vector3.ZERO)
		_look(Vector3(0, 3, 2), Vector3.ZERO)
		if not await _trace(30): return
		lit.append(_centre(await _shot("normal_map")).srgb_to_linear().g)
	_sun.rotation_degrees = Vector3(-55, 30, 0)
	_result("a normal map turns a surface to the light", lit[2] > lit[1] * 1.1 and lit[0] < lit[1] * 0.9, "%.3f left, %.3f flat, %.3f right" % lit)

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
	_camera.current = true
	_result("and tracing goes on with its own", await _traced(5) and _environment.ambient_light_color == Color.WHITE)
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
