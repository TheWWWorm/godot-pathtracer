extends SceneTree
## Animated sprite masks, a kept raster light layer and per-lamp energy.
## godot --headless --path . --script res://lab/probe_cards.gd

const Tracer := preload("res://addons/godot_pathtracer/pt_tracer.gd")
const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
var failed := false

func _initialize() -> void:
	_run.call_deferred()

func _check(condition: bool, label: String) -> void:
	if not condition:
		printerr("CHECK FAIL ", label)
		failed = true

func _atlas() -> Texture2D:
	var pixels := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	pixels.fill(Color.WHITE)
	pixels.fill_rect(Rect2i(16, 0, 16, 64), Color.TRANSPARENT)
	return ImageTexture.create_from_image(pixels)

func _card(parent: Node3D, atlas: Texture2D) -> MeshInstance3D:
	var card := MeshInstance3D.new()
	card.mesh = QuadMesh.new()
	card.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
	var mask := StandardMaterial3D.new()
	mask.albedo_texture = atlas
	mask.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	mask.alpha_scissor_threshold = 0.35
	mask.uv1_scale = Vector3(0.25, 1, 1)
	card.material_override = mask
	parent.add_child(card)
	return card

func _run() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._configure({"layers": 3, "layer_size": 64})
	var atlas := _atlas()
	var cards: Array[MeshInstance3D] = []
	for i in 64:
		var card := _card(world, atlas)
		tracer._take(card)
		cards.append(card)
	tracer._scene.take_ops()
	_check(tracer._effect._take_uploads().size() == 1, "private sprite masks share one atlas")
	var times := PackedInt64Array()
	var bytes := 0
	for frame in 110:
		var start := Time.get_ticks_usec()
		for card in cards:
			card.material_override.uv1_offset.x = float((frame + 1) % 4) * 0.25
			tracer.update_cutout(card)
		var ops := tracer._scene.take_ops()
		if frame >= 10: times.append(Time.get_ticks_usec() - start)
		if frame == 109:
			for op: Array in ops: bytes += op[2].size()
	times.sort()
	print("MEASURE 64 animated masks, median %d us, p95 %d us, %d bytes" % [times[50], times[94], bytes])
	_check(bytes == 64 * 16, "only the scale and offset travel at each frame change")
	_check(tracer._effect._take_uploads().is_empty(), "frame changes do not upload any texture")
	var card := cards[0]
	var material := card.material_override as StandardMaterial3D
	var object: Tracer.TrackedMesh = tracer._objects[card.get_instance_id()]
	_check(not tracer._materials_changed(object), "refresh sees the current sprite frame")
	tracer.update_cutout(card)
	_check(tracer._scene.take_ops().is_empty(), "repeating a frame queues no changes")
	material.uv1_scale = Vector3(0.125, 0.75, 1)
	tracer.update_cutout(card)
	var sent := tracer._scene.take_ops()
	material.uv1_offset.y = 0.25
	tracer.update_cutout(card)
	var second := tracer._scene.take_ops()
	_check(sent == [["uv", object.surfaces[0][0], PackedFloat32Array([0.125, 0.75, 0.5, 0.0]).to_byte_array()]]
		and second[0][2].decode_float(12) == 0.25, "successive changes preserve the queued UV record")
	material.alpha_scissor_threshold = 0.8
	tracer.update_cutout(card)
	var full := tracer._scene.take_ops()
	_check(full.size() == 1 and full[0][0] == "material" and is_equal_approx(full[0][2].decode_float(28), 0.8),
		"coverage edits update the complete record")
	material.albedo_texture = _atlas()
	tracer.update_cutout(card)
	full = tracer._scene.take_ops()
	_check(full.size() == 1 and full[0][0] == "material" and tracer._effect._take_uploads().size() == 1,
		"atlas replacement uploads the new image once")
	material.albedo_texture.emit_changed()
	tracer.update_cutout(card)
	full = tracer._scene.take_ops()
	_check(full.size() == 1 and full[0][0] == "material" and tracer._effect._take_uploads().size() == 1,
		"same-resource revisions refresh the mask")
	material.normal_enabled = true
	material.normal_texture = _atlas()
	tracer.update_cutout(card)
	tracer._scene.take_ops()
	tracer._effect._take_uploads()
	material.uv1_offset.y = 0.5
	material.normal_texture.emit_changed()
	tracer.update_cutout(card)
	full = tracer._scene.take_ops()
	_check(full.size() == 1 and full[0][0] == "material" and full[0][2].decode_float(60) == 0.5 \
		and tracer._effect._take_uploads().size() == 1, "a coincident UV edit cannot hide a normal-map revision")
	material.normal_enabled = false
	# A late instance can request the original key after the first one
	# animated. It must not acquire the now private slot.
	var twin := _card(world, atlas)
	twin.mesh = card.mesh
	twin.material_override = material
	material.albedo_texture = atlas
	material.uv1_scale = Vector3(0.25, 1, 1)
	material.uv1_offset = Vector3.ZERO
	material.alpha_scissor_threshold = 0.35
	tracer._take(twin)
	_check(tracer._scene.surface_count() == 65, "a late user of the initial frame has its own record")
	var joined := _card(world, atlas)
	joined.mesh = twin.mesh
	joined.material_override = material
	tracer._take(joined)
	tracer._scanned = true
	tracer._scene.take_ops()
	material.uv1_offset.x = 0.75
	tracer.update_cutout(twin)
	_check(tracer._check_materials and tracer._scene.take_ops().is_empty(), "a shared mask requests a safe material refresh")
	await _arriving_cards()
	_blocker_changes()
	_lighting(world)
	tracer._effect = null
	tracer.free()
	world.free()
	if not failed: print("CHECKS passed")
	quit(1 if failed else 0)

func _lighting(world: Node3D) -> void:
	var tracer := Tracer.new()
	tracer._root = world
	var lamp := OmniLight3D.new()
	lamp.light_cull_mask = 3
	lamp.light_energy = 2
	lamp.set_meta("gain", 1.5)
	world.add_child(lamp)
	tracer._configure({"keep_layers": 2, "light_gain_meta": "gain", "sun_radius": deg_to_rad(4.0)})
	tracer._contract.apply(null)
	tracer._add(lamp)
	var frame := tracer._frame()
	_check(lamp.light_cull_mask == 2 and is_equal_approx(frame.sun_direction.w, tan(deg_to_rad(4.0))),
		"kept sprite layer and angular radius reach their respective renderers")
	_check(frame.lights[4] == 3.0 and lamp.light_energy == 2.0, "gain affects only the traced lamp")
	lamp.set_meta("gain", 0.0)
	_check(tracer._light_records().is_empty(), "zero gain leaves the traced light budget available")
	tracer._contract.undo()
	tracer._configure({})
	tracer._contract.apply(null)
	tracer._contract.add_light(lamp)
	frame = tracer._frame()
	_check(lamp.light_cull_mask == 0 and frame.lights[4] == 2.0 and is_equal_approx(frame.sun_direction.w, tan(Tracer.SUN_RADIUS)),
		"starting with default options restores the ordinary collector")
	tracer._contract.undo()
	_check(lamp.light_cull_mask == 3, "the lamp recovers its raster layer mask")
	tracer._effect = null
	tracer.free()

func _arriving_cards() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._configure({"layers": 1, "layer_size": 64})
	tracer._scanned = true
	tracer._contract.apply(null)
	node_added.connect(tracer._on_node_added)
	node_removed.connect(tracer._on_node_removed)
	var atlas := _atlas()
	var card := _card(world, atlas)
	var material := card.material_override as StandardMaterial3D
	material.uv1_offset.x = 0.5
	tracer.update_cutout(card)
	_check(not tracer._check_materials, "the first mask frame does not refresh the world before deferred registration")
	var gone := _card(world, atlas)
	gone.free()
	_check(tracer._arriving.keys() == [card.get_instance_id()], "departing before the deferred read releases the pending mask")
	await process_frame
	material.uv1_offset.x = 0.75
	tracer.update_cutout(card)
	_check(not tracer._check_materials and tracer._arriving.is_empty() and tracer._waiting == [card], "the waiting mask still needs only one read")
	tracer._read(0.0)
	var object: Tracer.TrackedMesh = tracer._objects[card.get_instance_id()]
	_check(not tracer._materials_changed(object) and material.has_meta("pt_tagged"), "the first read picks up the latest frame and raster tag")
	# A mask omitted by the first read can later become traceable.
	var faint := _card(world, atlas)
	faint.material_override.albedo_color.a = 0.0
	await process_frame
	tracer._read(0.0)
	faint.material_override.albedo_color.a = 1.0
	tracer.update_cutout(faint)
	_check(tracer._check_materials, "an omitted mask still requests a refresh when it reappears")
	node_added.disconnect(tracer._on_node_added)
	node_removed.disconnect(tracer._on_node_removed)
	tracer._contract.undo()
	tracer._effect = null
	tracer.free()
	world.free()

func _blocker_changes() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._configure({"layers": 4, "layer_size": 64, "objects": 65537})
	_check(tracer._effect.object_capacity == 65536, "a 17th slot bit cannot overwrite instance data or alias slot zero")
	tracer._scanned = true
	var atlas := _atlas()
	var a := _card(world, atlas)
	var b := _card(world, atlas)
	b.mesh = a.mesh
	b.material_override = a.material_override
	b.position.x = 2.0
	tracer._take(a)
	for i in Tracer.SETTLE + 1: tracer._snapshot()
	var id: int = tracer._objects[a.get_instance_id()].surfaces[0][0]
	tracer._contract.apply(null)
	tracer._take(b)
	_check(tracer._snapshot()[0] == [["stir", id]], "a new shared blocker invalidates its shadow on arrival")
	_check(tracer._snapshot()[0].is_empty(), "a stationary arrival does not keep invalidating history")
	for i in Tracer.SETTLE: tracer._snapshot()
	tracer._on_node_removed(a)
	a.free()
	var packet := tracer._snapshot()
	_check(packet[0] == [["stir", id]] and packet[2].groups.size() == 1, "removing one shared blocker stirs its surviving slot")
	tracer._on_node_removed(b)
	b.free()
	_check(tracer._snapshot()[0] == [["free", id]], "the last blocker uses the existing free notification")
	tracer._contract.undo()
	# The render thread only sees motion directly when a moving instance
	# keeps its place in the submitted list.
	a = _card(world, atlas)
	b = _card(world, atlas)
	tracer._take(a)
	tracer._take(b)
	tracer._snapshot()
	id = tracer._objects[b.get_instance_id()].surfaces[0][0]
	a.hide()
	b.position.y = 1.0
	_check(tracer._snapshot()[0].has(["stir", id]), "a moving blocker survives a change in submission order")
	b.position.y = 2.0
	_check(tracer._snapshot()[0].is_empty(), "ordinary motion does not duplicate render-thread notifications")
	# The UV shortcut cannot reclassify a ray mask or retire a lamp.
	var card := _card(world, atlas)
	var material := card.material_override as StandardMaterial3D
	tracer._take(card)
	material.set_meta("pt_glass", 1.5)
	tracer.update_cutout(card)
	_check(tracer._check_materials and tracer._materials_changed(tracer._objects[card.get_instance_id()]), "glass transition requests a new ray mask")
	tracer._drop(card.get_instance_id())
	tracer._check_materials = false
	material.remove_meta("pt_glass")
	material.emission_enabled = true
	material.emission = Color.WHITE
	tracer._take(card)
	_check(tracer._glow_count == 1, "emissive mask is registered as a light")
	material.emission_enabled = false
	tracer.update_cutout(card)
	_check(tracer._check_materials and tracer._materials_changed(tracer._objects[card.get_instance_id()]), "turning off a cutout lamp schedules its removal")
	tracer._effect = null
	tracer.free()
	world.free()
