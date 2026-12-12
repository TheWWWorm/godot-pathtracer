extends SceneTree
## CPU regression checks and timings. Run with
## godot --headless --path . --script res://lab/probe_scene.gd

const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")
const Scene := preload("res://addons/godot_pathtracer/pt_scene.gd")
const Tracer := preload("res://addons/godot_pathtracer/pt_tracer.gd")

func _initialize() -> void:
	_run.call_deferred()

func _expansion_jobs() -> bool:
	var effect := Effect.new()
	for id in 3:
		effect._slots[id] = {"jobs": PackedInt32Array([id, 0, 0, 3])}
	effect._dirty = {0: true, 1: true}
	if effect._expansion_jobs().size() != 32 or effect._expand_count != 2: return false
	effect._dirty.clear()
	effect._dirty[1] = true
	effect._dirty[0] = true
	if not effect._expansion_jobs().is_empty() or effect._expand_count != 2: return false
	effect._dirty.clear()
	effect._dirty[2] = true
	effect._dirty[0] = true
	if effect._expansion_jobs().decode_s32(0) != 2: return false
	effect._dirty.clear()
	effect._dirty[2] = true
	effect._dirty[0] = true
	effect._slots[2].jobs = PackedInt32Array([30, 0, 0, 3])
	effect._new_geometry[2] = true
	var changed := effect._expansion_jobs()
	if changed.size() != 32 or changed.decode_s32(0) != 0 or changed.decode_s32(16) != 30: return false
	if effect._pose_jobs != 1 or effect._upload_base != 0: return false
	effect._new_geometry.clear()
	effect._dirty = {1: true, 0: true}
	effect._slots[1].jobs = PackedInt32Array([10, 0, 0, 64, 10, 64, 64, 2])
	effect._new_geometry[1] = true
	var appended := effect._expansion_jobs()
	if appended.size() != 32 or appended.decode_s32(0) != 10 or effect._upload_base != 1 or effect._expand_count != 3: return false
	effect._new_geometry.clear()
	effect._dirty = {0: true}
	if not effect._expansion_jobs().is_empty() or effect._expand_count != 1: return false
	effect._dirty = {1: true}
	effect._new_geometry[1] = true
	if effect._expansion_jobs().size() != 32 or effect._pose_jobs != 0 or effect._upload_base != 0: return false
	effect._slots.clear()
	return true

func _streaming_jobs() -> bool:
	var effect := Effect.new()
	var jobs := PackedInt32Array()
	jobs.resize(8 * 4)
	var moving := {}
	for id in 2001:
		effect._slots[id] = {"jobs": jobs}
		if id < 2000: moving[id] = true
	var times := []
	for trial in 45:
		effect._dirty = moving.duplicate()
		effect._dirty[2000] = true
		effect._new_geometry[2000] = true
		var start := Time.get_ticks_usec()
		var bytes := effect._expansion_jobs()
		times.append(Time.get_ticks_usec() - start)
		if bytes.size() != (256128 if trial == 0 else 128): return false
		effect._new_geometry.clear()
		effect._dirty = moving.duplicate()
		if not effect._expansion_jobs().is_empty() or effect._expand_count != 16000: return false
	times.sort()
	print("MEASURE streaming into 2000 poses, median %d us, 128 job bytes, next frame 0" % times[22])
	return true

func _lamp_colours() -> bool:
	var effect := Effect.new()
	effect.light_limit = 65
	effect._light_count = 65
	var rows := PackedVector4Array()
	rows.resize(4 * effect.light_limit)
	for i in effect.light_limit:
		rows[i * 4 + 1] = Vector4(1, 0.5, 0.25, 100)
	effect._lights_sent = rows.to_byte_array()
	# Energy and reach both change, but the colour stays the same.
	rows[1] = Vector4(4, 2, 1, 1)
	if not effect._lamp_changes(rows.to_byte_array(), 65, true).is_empty(): return false
	for i: int in [0, 31, 32, 63, 64]:
		rows[i * 4 + 1] = Vector4(0, 1, 0, 100)
	var mask := effect._lamp_changes(rows.to_byte_array(), 65, true)
	if mask.size() != 12 or mask.decode_u32(0) != 0x80000001 \
		or mask.decode_u32(4) != 0x80000001 or mask.decode_u32(8) != 1: return false
	# Reverse two lamps, then change one colour while keeping the new order.
	effect._light_count = 2
	rows[4] = Vector4(1, 0, 0, 0.1)
	effect._lights_sent = rows.to_byte_array()
	var swapped := rows.slice(4, 8)
	swapped.append_array(rows.slice(0, 4))
	if not effect._lamp_changes(swapped.to_byte_array(), 2, true).is_empty(): return false
	swapped[5] = rows[5]
	mask = effect._lamp_changes(swapped.to_byte_array(), 2, true)
	if mask.size() != 12 or mask.decode_u32(0) != 2: return false
	# A game that ignores both lamps still needs grid updates on movement
	# and range changes. Colour alone needs neither a mask nor a new grid.
	effect._grid_changed = false
	if not effect._lamp_changes(swapped.to_byte_array(), 2, false).is_empty() or not effect._grid_changed: return false
	effect._grid_changed = false
	rows[1] = rows[5]
	if not effect._lamp_changes(rows.to_byte_array(), 2, false).is_empty() or effect._grid_changed: return false
	rows[5].w += 3
	return effect._lamp_changes(rows.to_byte_array(), 2, false).is_empty() and effect._grid_changed

# Compare the selected path with the full one after ranks change, lamps
# disappear and colours change. Include repeated centres and radius changes.
func _selected_lamps() -> bool:
	var effect := Effect.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 413
	var rows := PackedVector4Array()
	for trial in 160:
		effect._lights_sent = rows.to_byte_array()
		effect._light_count = rows.size() / 4
		var count := rng.randi_range(16, 96)
		rows.resize(count * 4)
		var subset := PackedInt32Array()
		for i in count:
			rows[i * 4] = Vector4(rng.randi_range(0, 40), 2, 0, rng.randi_range(1, 2))
			rows[i * 4 + 1] = Vector4(1, rng.randi_range(0, 1), 0, 4)
			if i % 4 == 0: subset.append(i)
		if trial == 0: continue
		var packet := rows.to_byte_array()
		effect._grid_changed = count != effect._light_count
		var full := effect._lamp_changes(packet, count, true)
		var grid := effect._grid_changed
		effect._grid_changed = count != effect._light_count
		var selected := effect._lamp_changes(packet, count, true, subset)
		if grid != effect._grid_changed: return false
		for i in count:
			var bit := 1 << (i & 7)
			var expected := i in subset and not full.is_empty() and (full[i >> 3] & bit) != 0
			var actual := not selected.is_empty() and (selected[i >> 3] & bit) != 0
			if actual != expected: return false
	return true

func _measure_lamp_changes() -> void:
	var effect := Effect.new()
	effect._light_count = 64
	var rows := PackedVector4Array()
	rows.resize(4 * effect._light_count)
	for i in effect._light_count:
		rows[4 * i] = Vector4(i, 2, 1, 0.1)
		rows[4 * i + 1] = Vector4(1, i % 2, 0, 3)
	effect._lights_sent = rows.to_byte_array()
	for i in effect._light_count: rows[4 * i].y += 0.25
	var next := rows.to_byte_array()
	for tracked: int in [64, 4, 0]:
		var subset := PackedInt32Array([0, 3, 32, 63]) if tracked == 4 else PackedInt32Array()
		var times := []
		for sample in 15:
			var start := Time.get_ticks_usec()
			for i in 100:
				effect._grid_changed = false
				effect._lamp_changes(next, 64, tracked > 0, subset)
			times.append((Time.get_ticks_usec() - start) / 100.0)
		times.sort()
		print("MEASURE 64 moving lamps, %d tracked: %.2f us" % [tracked, times[7]])

func _run() -> void:
	if not _budget_publication():
		printerr("CHECK FAIL geometry limits during animation and deferred rebuild")
		quit(1)
		return
	if not _lamp_colours() or not _selected_lamps():
		printerr("CHECK FAIL lamp colour mask across grid words")
		quit(1)
		return
	_measure_lamp_changes()
	if not _membership():
		printerr("CHECK FAIL mesh order after scene changes")
		quit(1)
		return
	if not _branch_membership():
		printerr("CHECK FAIL held branch membership, ordering or snapshot isolation")
		quit(1)
		return
	if not _shadow_changes():
		printerr("CHECK FAIL live shadow changes on held and moving meshes")
		quit(1)
		return
	if not _hidden_mesh():
		printerr("CHECK FAIL deferred transform and shadow updates on hidden meshes")
		quit(1)
		return
	var recycle_ok := _recycle_maps()
	var finish_ok := _shared_finish()
	var prepared_ok := _prepared_emission()
	if not recycle_ok or not finish_ok or not prepared_ok:
		printerr("CHECK FAIL texture recycling %s, finish sharing %s, prepared emission %s" % [recycle_ok, finish_ok, prepared_ok])
		quit(1)
		return
	if not _texture_mean() or not _emission_reads():
		printerr("CHECK FAIL linear texture mean and emitter radiance")
		quit(1)
		return
	if not _texture_uploads():
		printerr("CHECK FAIL pending texture uploads across submit, reset and release")
		quit(1)
		return
	if not _colour_mips():
		printerr("CHECK FAIL colour mips, shared data maps or recycled layer role")
		quit(1)
		return
	if not _layer_reduction():
		printerr("CHECK FAIL layer reduction changed a mask, nearest map or mip footprint")
		quit(1)
		return
	if not _texture_refresh() or not _texture_storage() or not _texture_replacement() or not _texture_overflow():
		printerr("CHECK FAIL in-place texture refresh")
		quit(1)
		return
	if not _mesh_refresh():
		printerr("CHECK FAIL in-place mesh refresh or shared geometry")
		quit(1)
		return
	if not _material_switch():
		printerr("CHECK FAIL camera resumed with stale materials")
		quit(1)
		return
	if not _sky_override():
		printerr("CHECK FAIL colour sky override")
		quit(1)
		return
	if not _light_history():
		printerr("CHECK FAIL history after equal-luminance sky or sun colour changes")
		quit(1)
		return
	if not _negative_lights():
		printerr("CHECK FAIL negative lights contributed positive radiance or consumed the lamp budget")
		quit(1)
		return
	if not _glow_budget(true) or not _glow_budget(false):
		printerr("CHECK FAIL emissive surfaces outside the light budget")
		quit(1)
		return
	if not _expansion_jobs() or not _streaming_jobs():
		printerr("CHECK FAIL animated geometry job reuse")
		quit(1)
		return
	if not _mixed_skin(0) or not _mixed_skin(1):
		printerr("CHECK FAIL rigid and skinned surfaces sharing a mesh")
		quit(1)
		return
	if not _shared_rig():
		printerr("CHECK FAIL shared skeleton pose and per-mesh updates")
		quit(1)
		return
	if not _camera_changes():
		printerr("CHECK FAIL camera compositor replacement")
		quit(1)
		return
	if not _finish_maps():
		printerr("CHECK FAIL roughness and metallic texture packing")
		quit(1)
		return
	if not _orm_finish():
		printerr("CHECK FAIL packed ORM channels or raster restoration")
		quit(1)
		return
	if not _material_finish():
		printerr("CHECK FAIL authored reflectance and normal map strength")
		quit(1)
		return
	if not _reset_packets():
		printerr("CHECK FAIL geometry reset retained the wrong frame")
		quit(1)
		return
	var glass := _glass()
	var reparented := await _reparented()
	if not glass or not reparented:
		printerr("CHECK FAIL glass at startup: %s, deferred reparenting: %s" % [glass, reparented])
		quit(1)
		return
	if not _moving() or not _shadow_deadlines():
		printerr("CHECK FAIL moving instances")
		quit(1)
		return
	if not _lights() or not _glows():
		printerr("CHECK FAIL light packing or budget")
		quit(1)
		return
	if not _groups() or not _skin() or not _snapshot():
		printerr("CHECK FAIL scene cache or skin packing")
		quit(1)
		return
	print("CHECKS passed")
	quit()

func _texture_uploads() -> bool:
	var effect := Effect.new({"layers": 4, "layer_size": 1, "sheets": 2, "sheet_size": 1})
	var red := PackedByteArray([255, 0, 0, 255])
	var blue := PackedByteArray([0, 0, 255, 255])
	effect.queue_layer(3, red)
	effect.queue_sheet(0, blue)
	if not effect._pending_slots.is_empty(): return false
	effect.queue_layer(0, blue)
	effect.queue_layer(3, blue)
	effect.queue_sheet(0, red)
	effect.queue_layer(0, red)
	effect.queue_sheet(1, red)
	effect.queue_sheet(1, blue)
	var sent := effect._pending_ops
	var expected := [["layer", 3, blue], ["sheet", 0, red], ["layer", 0, red], ["sheet", 1, blue]]
	if sent != expected: return false
	effect.submit([], [], {})
	effect.queue_sheet(0, blue)
	effect.queue_layer(3, red)
	var reset := effect._pending_ops
	effect.queue_reset(false)
	effect.queue_layer(3, blue)
	effect.queue_layer(3, red)
	if sent != expected or reset != [["sheet", 0, blue], ["layer", 3, red], ["reset", false]]: return false
	if effect._pending_ops != [["layer", 3, red]]: return false
	effect.release()
	effect.queue_sheet(0, red)
	if not effect._pending_ops.is_empty() or not effect._pending_slots.is_empty(): return false
	var failed := Effect.new()
	failed.queue_layer(0, red)
	failed.queue_layer(0, blue)
	failed._ready_state = Effect.FAILED
	failed.submit([], [], {})
	failed.queue_layer(0, blue)
	return failed._pending_ops.is_empty() and failed._pending_slots.is_empty()

func _colour_mips() -> bool:
	var effect := Effect.new({"layers": 2, "layer_size": 8})
	var red := PackedByteArray([255, 0, 0, 255])
	var blue := PackedByteArray([0, 0, 255, 255])
	effect.queue_layer(0, blue, true)
	effect.queue_layer(1, blue)
	effect.queue_sheet(1, red)
	effect.queue_layer(1, red, true)
	effect.queue_layer(0, red)
	effect.queue_sheet(1, blue)
	if effect._take_uploads() != [["layer", 0, red], ["layer", 1, red, true], ["sheet", 1, blue]]: return false
	effect.queue_colour_mips(1)
	effect.queue_colour_mips(1)
	effect.queue_sheet(1, red)
	effect.queue_layer(0, blue)
	effect.queue_colour_mips(0)
	effect.queue_colour_mips(0)
	if effect._take_uploads() != [["colour_mips", 1], ["sheet", 1, red], ["layer", 0, blue, true]]: return false
	effect.queue_colour_mips(0)
	effect.queue_layer(0, red)
	effect.queue_colour_mips(1)
	effect.queue_layer(1, blue, true)
	effect.queue_colour_mips(-1)
	effect.queue_colour_mips(2)
	if effect._take_uploads() != [["layer", 0, red], ["layer", 1, blue, true]]: return false
	var scene := Scene.new(effect)
	var image := Image.create_empty(8, 8, false, Image.FORMAT_RGBA8)
	image.fill(Color.WHITE)
	var source := ImageTexture.create_from_image(image)
	var look := {"texture": source, "normal_texture": source, "finish_texture": source,
		"emission_texture": source, "emission_energy": 1.0}
	var id := scene.surface("paint", BoxMesh.new(), 0, look)
	var record: PackedByteArray = scene.take_ops()[1][2]
	var sent := effect._take_uploads()
	if sent.size() != 2 or sent[0].size() != 4 or sent[1].size() != 3: return false
	if record.decode_s32(4) != 0 or record.decode_s32(12) != 0 or record.decode_s32(64) != 1 or record.decode_s32(68) != 1: return false
	scene.set_look(id, look)
	if not effect._take_uploads().is_empty(): return false
	scene.release(id)
	if scene.layer_count() != 0: return false
	for options: Dictionary in [{"linear_mips": false}, {"nearest": true}, {"layer_size": 10}]:
		var raw := Effect.new({"layer_size": 8}.merged(options, true))
		var maps := Scene.new(raw)
		maps.surface("plain", BoxMesh.new(), 0, look)
		raw.queue_colour_mips(0)
		var uploads := raw._take_uploads()
		if raw._sources.has("mips") or uploads.size() != 1 or uploads[0].size() != 3: return false
	# If there's no room for both versions, retain the original data mips.
	# Cover both acquisition orders and releasing the first owner.
	for colour_first: bool in [true, false]:
		var small := Effect.new({"layers": 1, "layer_size": 8})
		var cache := Scene.new(small)
		var paint := {"texture": source}
		var data := {"normal_texture": source}
		var a := cache.surface("first", BoxMesh.new(), 0, paint if colour_first else data)
		var b := cache.surface("other", BoxMesh.new(), 0, data if colour_first else paint)
		var ops := cache.take_ops()
		if ops[1][2].decode_s32(4 if colour_first else 68) != 0 or ops[3][2].decode_s32(68 if colour_first else 4) != 0: return false
		var uploads := small._take_uploads()
		if uploads.size() != 1 or uploads[0].size() != 3: return false
		cache.release(a)
		if cache.layer_count() != 1: return false
		cache.release(b)
		if cache.layer_count() != 0 or not cache._layers.is_empty(): return false
		cache.surface("mask", BoxMesh.new(), 0, {"texture": source, "cutoff": 0.5})
		if small._take_uploads()[0].size() != 3: return false
	return true

func _layer_reduction() -> bool:
	# Width, height, alpha, nearest, colour.
	for test: Array in [[16, 16, false, false, true], [32, 32, false, false, true], [24, 24, false, false, true], [19, 19, false, false, true],
			[16, 32, false, false, true], [16, 16, true, false, true], [16, 16, false, true, true], [16, 16, false, false, false]]:
		var source := CountedMap.new()
		source.pixels = Image.create_empty(test[0], test[1], true, Image.FORMAT_RGBA8)
		# Deliberately leave stale lower mips under an asymmetric pattern.
		for y in test[1]:
			for x in test[0]:
				source.pixels.set_pixel(x, y, Color8(x * 35 % 256, y * 71 % 256, 200, 0 if test[2] and x == 3 else 255))
		var expected: Image = source.pixels.duplicate()
		expected.clear_mipmaps()
		if test[3]:
			expected.resize(8, 8, Image.INTERPOLATE_NEAREST)
		elif test[2] or test[0] != test[1] or test[0] not in [16, 32]:
			expected.resize(8, 8, Image.INTERPOLATE_LANCZOS)
		else:
			expected.generate_mipmaps()
			var level := 1 if test[0] == 16 else 2
			expected = Image.create_from_data(8, 8, false, Image.FORMAT_RGBA8,
					expected.get_data().slice(expected.get_mipmap_offset(level), expected.get_mipmap_offset(level + 1)))
		expected.generate_mipmaps()
		var effect := Effect.new({"layer_size": 8, "nearest": test[3]})
		var scene := Scene.new(effect)
		if scene._layer(source, false, [], null, test[4] and effect.linear_mips) != [0, test[2]]: return false
		if effect._take_uploads()[0][2] != expected.get_data() or not source.pixels.has_mipmaps(): return false
	return true

func _texture_storage() -> bool:
	# Sheets carry their dimensions in a special code. Normal maps must
	# always use a regular layer, even when they share the same source.
	var source := ImageTexture.create_from_image(Image.create(4, 4, false, Image.FORMAT_RGBA8))
	for native_first: bool in [true, false]:
		var effect := Effect.new({"layers": 1, "layer_size": 4, "sheets": 1, "sheet_size": 4})
		var scene := Scene.new(effect)
		var mesh := BoxMesh.new()
		var plain := {"normal_texture": source}
		var sheet := {"texture": source, "native": true}
		var first := scene.surface("first", mesh, 0, sheet if native_first else plain)
		var last := scene.surface("last", mesh, 0, plain if native_first else sheet)
		var ops := scene.take_ops()
		var normal: PackedByteArray = ops[3 if native_first else 1][2]
		var native: PackedByteArray = ops[1 if native_first else 3][2]
		if normal.decode_s32(68) != 0 or native.decode_s32(4) >= -1: return false
		scene.release(first)
		scene.release(last)
		if scene.layer_count() != 0: return false
	return true

class CountedMap extends Texture2D:
	var reads := 0
	var pixels := Image.create(8, 8, false, Image.FORMAT_RGBA8)

	func _get_image() -> Image:
		reads += 1
		return pixels

	func _get_width() -> int: return pixels.get_width()
	func _get_height() -> int: return pixels.get_height()

func _recycle_maps() -> bool:
	var ok := true
	for native: bool in [false, true]:
		var effect := Effect.new({"layers": 2, "layer_size": 4, "sheets": 2, "sheet_size": 8})
		var scene := Scene.new(effect)
		var shared := CountedMap.new()
		var look := {"texture": CountedMap.new(), "native": native}
		if native:
			look.emission_texture = shared
			look.emission_energy = 1.0
		else: look.normal_texture = shared
		var id := scene.surface("pair", BoxMesh.new(), 0, look)
		var before: PackedByteArray = scene.take_ops()[1][2]
		effect._take_uploads()
		look.texture = CountedMap.new()
		scene.set_look(id, look)
		var after: PackedByteArray = scene.take_ops()[0][2]
		var uploads := effect._take_uploads()
		print("MEASURE replacing albedo, native %s, retained map reads %d, uploads %d" % [native, shared.reads, uploads.size()])
		ok = ok and shared.reads == 1 and uploads.size() == 1 and before == after
		scene.release(id)
		ok = ok and scene.layer_count() == 0
	return ok

func _shared_finish() -> bool:
	var ok := true
	for metallic: bool in [true, false]:
		var source := CountedMap.new()
		var first := StandardMaterial3D.new()
		var second := StandardMaterial3D.new()
		if metallic:
			first.metallic_texture = source
			second.metallic_texture = source
			second.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_ALPHA
		else:
			first.roughness_texture = source
			second.roughness_texture = source
			second.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_ALPHA
		var effect := Effect.new({"layers": 2, "layer_size": 4})
		var scene := Scene.new(effect)
		var old: Texture2D
		for colour: Color in [Color.BLACK, Color.WHITE]:
			source.pixels.fill(colour)
			source.emit_changed()
			var a := Scene.finish_texture(first)
			var b := Scene.finish_texture(second)
			var x := scene.surface("a", BoxMesh.new(), 0, {"finish_texture": a})
			var y := scene.surface("b", BoxMesh.new(), 0, {"finish_texture": b})
			var uploads := effect._take_uploads()
			print("MEASURE shared finish, metallic %s, cumulative reads %d, uploads %d" % [metallic, source.reads, uploads.size()])
			ok = ok and a == b and a != old and uploads.size() == 1 and scene.layer_count() == 1
			old = a
			scene.release(x)
			scene.release(y)
		ok = ok and source.reads == 2 and scene.layer_count() == 0
	return ok

func _prepared_emission() -> bool:
	var ok := true
	for replace: bool in [false, true]:
		var source := CountedMap.new()
		source.pixels.fill(Color.RED)
		var look := {"emission_texture": source, "emission_energy": 1.0}
		Tracer._radiance(look)
		var current := CountedMap.new() if replace else source
		current.pixels.fill(Color.BLUE)
		if not replace: current.emit_changed()
		look.emission_texture = current
		look.texture = current
		var effect := Effect.new({"layers": 1, "layer_size": 4})
		var scene := Scene.new(effect)
		scene.surface("lamp", BoxMesh.new(), 0, look)
		var uploads := effect._take_uploads()
		var reads := source.reads + (current.reads if replace else 0)
		print("MEASURE prepared emission, replaced %s, reads %d, uploads %d" % [replace, reads, uploads.size()])
		ok = ok and uploads.size() == 1 and uploads[0][2][2] == 255 and reads == 2 and not look.has("_emission_image")
	return ok

func _emission_reads() -> bool:
	for shared in [false, true]:
		var map := CountedMap.new()
		var effect := Effect.new({"layers": 2, "layer_size": 4})
		var scene := Scene.new(effect)
		var mesh := QuadMesh.new()
		for colour: Color in [Color.RED, Color.BLUE]:
			map.pixels.fill(colour)
			map.emit_changed()
			var look := {"emission_texture": map, "emission_energy": 1.0}
			if shared: look.texture = map
			var light := Tracer._radiance(look)
			var id := scene.surface("lamp", mesh, 0, look)
			if light.r != colour.r or light.b != colour.b or scene.layer_count() != 1: return false
			var expected := map.pixels.duplicate() as Image
			expected.resize(4, 4, Image.INTERPOLATE_LANCZOS)
			expected.generate_mipmaps()
			if effect._pending_ops.size() != 1 or effect._pending_ops[0][2] != expected.get_data(): return false
			effect._take_uploads()
			scene.release(id)
		if map.reads != 2 or map.pixels.get_size() != Vector2i(8, 8) or map.pixels.has_mipmaps(): return false
	return true

func _texture_mean() -> bool:
	for size: Vector2i in [Vector2i(1, 256), Vector2i(256, 1), Vector2i(3, 85)]:
		var line := Image.create(size.x, size.y, false, Image.FORMAT_RGBA8)
		line.fill(Color.BLACK)
		line.set_pixel(0, 0, Color.WHITE)
		if not is_equal_approx(Scene.linear_mean(line).r, 1.0 / (size.x * size.y)): return false
	var lamp := StandardMaterial3D.new()
	lamp.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	lamp.emission_enabled = true
	lamp.emission = Color.WHITE
	lamp.alpha_scissor_threshold = 0.5
	lamp.albedo_color = Color(1, 1, 1, 0.5)
	if Scene.look_of(lamp).cutoff != 1.0: return false
	lamp.albedo_color = Color.TRANSPARENT
	if Tracer._radiance(Scene.look_of(lamp)) != Color.BLACK: return false
	lamp.alpha_scissor_threshold = 0.0
	if Tracer._radiance(Scene.look_of(lamp)) != Color.WHITE: return false
	# A black centre must not hide a bright border from lamp selection.
	var image := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	image.fill(Color.WHITE)
	image.fill_rect(Rect2i(16, 16, 32, 32), Color.BLACK)
	var texture := ImageTexture.create_from_image(image)
	var light := Tracer._radiance({"emission_texture": texture, "emission_energy": 4.0})
	if not is_equal_approx(light.get_luminance(), 3.0): return false
	var stripe := Image.create(13, 7, false, Image.FORMAT_RGBA8)
	stripe.fill(Color.BLACK)
	stripe.fill_rect(Rect2i(0, 0, 3, 7), Color.RED)
	var mean := Scene.average(ImageTexture.create_from_image(stripe))
	return is_equal_approx(mean.r, 3.0 / 13.0) and mean.g == 0.0 and mean.b == 0.0 and mean.a == 1.0

func _texture_overflow() -> bool:
	var effect := Effect.new({"layers": 1, "layer_size": 4})
	var scene := Scene.new(effect)
	scene._layers_warned = true   # deliberately exceed capacity
	var mesh := BoxMesh.new()
	var image := Image.create(4, 4, false, Image.FORMAT_RGBA8)
	image.fill(Color.RED)
	var owner := scene.surface("owner", mesh, 0, {"texture": ImageTexture.create_from_image(image)})
	scene.take_ops()
	effect._take_uploads()
	image.fill(Color(0, 1, 0, 0.25))
	var map := ImageTexture.create_from_image(image)
	var look := {"texture": map, "normal_texture": map, "cutoff": 0.5}
	var id := scene.surface("fallback", mesh, 0, look)
	var flat: PackedByteArray = scene.take_ops()[1][2]
	if flat.decode_s32(4) != -1 or flat.decode_s32(68) != -1 or flat.decode_float(20) != 1.0: return false
	if flat.decode_u32(8) & Effect.SURFACE_ALPHA or not effect._pending_ops.is_empty(): return false
	scene.release(owner)
	scene.set_look(id, look)
	var restored: PackedByteArray = scene.take_ops()[1][2]
	if restored.decode_s32(4) != 0 or restored.decode_s32(68) != 0 or not (restored.decode_u32(8) & Effect.SURFACE_ALPHA): return false
	scene.release(id)
	return effect._pending_ops.size() == 1 and scene.layer_count() == 0

func _texture_replacement() -> bool:
	var effect := Effect.new({"layers": 2, "layer_size": 4, "sheets": 2, "sheet_size": 4})
	var scene := Scene.new(effect)
	var mesh := BoxMesh.new()
	var looks := []
	for colour: Color in [Color.RED, Color.GREEN, Color.BLUE]:
		var image := Image.create(4, 4, false, Image.FORMAT_RGBA8)
		image.fill(colour)
		var texture := ImageTexture.create_from_image(image)
		looks.append({"texture": texture, "native": true, "emission_texture": texture,
			"emission_energy": 1.0, "normal_texture": texture, "finish_texture": texture})
	var first := scene.surface("first", mesh, 0, looks[0])
	var second := scene.surface("second", mesh, 0, looks[1])
	var original: PackedByteArray = scene.take_ops()[1][2]
	effect._take_uploads()
	scene.set_look(first, looks[0])
	if not effect._pending_ops.is_empty(): return false
	scene.take_ops()
	# Both pools are full and each slot has two references from the same material.
	scene.set_look(first, looks[2])
	var replacement: PackedByteArray = scene.take_ops()[0][2]
	if replacement != original or effect._pending_ops.size() != 2 or scene.layer_count() != 4: return false
	for op: Array in effect._pending_ops:
		if op[1] != 0 or op[2][2] != 255: return false
	effect._take_uploads()
	# Keep green alive on the second surface while changing the other maps.
	var mixed: Dictionary = looks[2].merged({"emission_texture": looks[1].texture, "normal_texture": looks[1].texture}, true)
	scene.set_look(first, mixed)
	if not effect._pending_ops.is_empty(): return false
	scene.set_look(first, looks[0])
	if effect._pending_ops.size() != 2 or scene.layer_count() != 4: return false
	for op: Array in effect._pending_ops:
		if op[1] != 0 or op[2][0] != 255: return false
	effect._take_uploads()
	scene.set_look(first, looks[1])
	scene.release(second)
	if scene.layer_count() != 2 or not effect._pending_ops.is_empty(): return false
	scene.release(first)
	return scene.layer_count() == 0

func _texture_refresh() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	world.add_child(camera)
	camera.make_current()
	var tracer := Tracer.new()
	world.add_child(tracer)
	tracer._root = world
	tracer._camera = camera
	tracer.read_time = 0
	tracer._configure({"layers": 2, "layer_size": 4})
	tracer._effect._ready_state = Effect.READY
	node_added.connect(tracer._on_node_added)
	node_removed.connect(tracer._on_node_removed)
	var image := Image.create(4, 4, false, Image.FORMAT_RGBA8)
	image.fill(Color.RED)
	var atlas := AtlasTexture.new()
	atlas.atlas = ImageTexture.create_from_image(image)
	atlas.region = Rect2(0, 0, 4, 4)
	var material := StandardMaterial3D.new()
	material.albedo_texture = atlas
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	var finish := StandardMaterial3D.new()
	finish.roughness_texture = atlas
	var old_finish := Scene.finish_texture(finish)
	var old_colour := Scene.average(atlas)
	var mesh := BoxMesh.new()
	mesh.material = material
	for i in 2:
		var item := MeshInstance3D.new()
		item.mesh = mesh
		world.add_child(item)
	tracer._process(0.0)
	tracer._effect._ops = []
	tracer.refresh_materials()
	tracer._process(0.0)
	var ok := tracer._effect._ops.is_empty()
	# Same AtlasTexture, new pixels, including a change to cutout coverage.
	image.fill(Color(0, 1, 0, 0.25))
	atlas.atlas = ImageTexture.create_from_image(image)
	tracer.refresh_materials()
	tracer._process(0.0)
	var uploads := 0
	var cutout := false
	for op: Array in tracer._effect._ops:
		if op[0] == "layer" and op[2][1] == 255 and op[2][3] < 128: uploads += 1
		if op[0] == "material": cutout = (op[2].decode_u32(8) & Effect.SURFACE_ALPHA) != 0
	ok = ok and uploads == 1 and cutout and tracer._scene.layer_count() == 1
	ok = ok and old_colour == Color.RED and Scene.average(atlas) == Color.GREEN
	ok = ok and old_finish.get_image().get_data()[1] == 255 and Scene.finish_texture(finish).get_image().get_data()[1] == 0
	tracer.stop()
	world.free()
	return ok

func _mesh_refresh() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	world.add_child(camera)
	camera.make_current()
	var tracer := Tracer.new()
	world.add_child(tracer)
	tracer._root = world
	tracer._camera = camera
	tracer.read_time = 0
	tracer._configure({})
	tracer._effect._ready_state = Effect.READY
	node_added.connect(tracer._on_node_added)
	node_removed.connect(tracer._on_node_removed)
	var box := BoxMesh.new()
	var paint := StandardMaterial3D.new()
	var users: Array[MeshInstance3D] = []
	for i in 3:
		var item := MeshInstance3D.new()
		item.mesh = box
		item.material_override = paint
		users.append(item)
		if i != 2: world.add_child(item)
	tracer._process(0.0)
	var old: int = tracer._objects[users[0].get_instance_id()].surfaces[0][0]
	tracer._effect._ops = []
	# A new instance can see the resized box before the older users are
	# refreshed. It cannot safely acquire the old shared vertex data.
	box.size = Vector3(3, 2, 1)
	world.add_child(users[2])
	tracer._take(users[2])
	var fresh: int = tracer._objects[users[2].get_instance_id()].surfaces[0][0]
	var ok := fresh != old and tracer._materials_changed(tracer._objects[users[0].get_instance_id()])
	tracer.refresh_materials()
	tracer._process(0.0)
	var uploads := 0
	for op: Array in tracer._effect._ops:
		if op[0] == "define":
			uploads += 1
			ok = ok and op[1] == fresh and op[7].size == box.size
	for item in users: ok = ok and tracer._objects[item.get_instance_id()].surfaces[0][0] == fresh
	ok = ok and uploads == 1 and tracer._scene.surface_count() == 1
	tracer._effect._ops = []
	tracer.refresh_materials()
	tracer._process(0.0)
	ok = ok and tracer._effect._ops.is_empty()
	tracer.stop()
	world.free()
	return ok

func _material_switch() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	var other := Camera3D.new()
	world.add_child(camera)
	world.add_child(other)
	camera.make_current()
	var tracer := Tracer.new()
	world.add_child(tracer)
	tracer._root = world
	tracer._camera = camera
	tracer.read_time = 0
	tracer._configure({})
	tracer._effect._ready_state = Effect.READY
	node_added.connect(tracer._on_node_added)
	node_removed.connect(tracer._on_node_removed)
	var mesh := BoxMesh.new()
	var shared := StandardMaterial3D.new()
	mesh.material = shared
	var items: Array[MeshInstance3D] = []
	for i in 4:
		var item := MeshInstance3D.new()
		item.mesh = mesh
		items.append(item)
		world.add_child(item)
	items[2].material_override = StandardMaterial3D.new()
	items[3].material_override = StandardMaterial3D.new()
	tracer._process(0.0)
	var old := tracer._effect._instances
	other.make_current()
	tracer._process(0.0)
	shared.set_meta("pt_glass", 1.33)
	var pane := StandardMaterial3D.new()
	pane.set_meta("pt_glass", 0.0)
	items[2].material_override = pane
	camera.make_current()
	tracer._process(0.0)
	var now := tracer._effect._instances
	var ok := now.size() == 4 and old.size() == 4
	for item in items:
		var surface: Array = tracer._objects[item.get_instance_id()].surfaces[0]
		if item == items[3]: ok = ok and surface[0] == old[3][0]
		else: ok = ok and surface[2] == Effect.RAY_GLASS and surface[0] != old[0][0]
	ok = ok and tracer._scene.surface_count() == 3 and shared.albedo_color == Color.BLACK
	# In-place edits and a surface override while the traced camera stays active.
	shared.remove_meta("pt_glass")
	shared.albedo_color = Color.RED
	shared.roughness = 0.6
	items[2].material_override = null
	items[2].set_surface_override_material(0, shared)
	tracer.refresh_materials()
	tracer._process(0.0)
	ok = ok and tracer._scene.surface_count() == 2 and shared.albedo_color == Color.RED
	for item in items:
		ok = ok and tracer._objects[item.get_instance_id()].surfaces[0][2] == Effect.RAY_GEOMETRY
	# A clipped surface must not enter the acceleration structure, even
	# when solid shadows or the primary depth retry ignore texture alpha.
	shared.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	shared.alpha_scissor_threshold = 0.5
	shared.albedo_color = Color(1, 0, 0, 0.25)
	tracer.refresh_materials()
	tracer._process(0.0)
	ok = ok and tracer._objects.size() == 1 and tracer._effect._instances.size() == 1
	shared.albedo_color = Color(1, 0, 0, 0.5)
	tracer.refresh_materials()
	tracer._process(0.0)
	ok = ok and tracer._objects.size() == 4 and tracer._effect._instances.size() == 4
	shared.albedo_color = Color.RED
	tracer.stop()
	ok = ok and is_equal_approx(shared.roughness, 0.6) and shared.albedo_color == Color.RED
	world.free()
	return ok

func _camera_changes() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	world.add_child(camera)
	var alternate := Camera3D.new()
	world.add_child(alternate)
	camera.make_current()
	var tracer := Tracer.new()
	world.add_child(tracer)
	# Supply a ready effect without setting up a rendering device.
	var effect := Effect.new()
	effect._ready_state = Effect.READY
	tracer._root = world
	tracer._camera = camera
	tracer._effect = effect
	tracer._scene = Scene.new(effect)
	node_added.connect(tracer._on_node_added)
	node_removed.connect(tracer._on_node_removed)
	var original := Compositor.new()
	camera.compositor = original
	alternate.compositor = original
	tracer._process(0.0)
	var ok := camera.compositor.compositor_effects == [effect] and tracer.is_tracing()
	ok = ok and alternate.compositor == original and original.compositor_effects.is_empty()
	alternate.make_current()
	tracer._process(0.0)
	ok = ok and not tracer.is_tracing() and not effect.enabled and camera.compositor == original
	var replacement := Compositor.new()
	var other := CompositorEffect.new()
	replacement.compositor_effects = [other]
	camera.compositor = replacement
	camera.make_current()
	tracer._process(0.0)
	ok = ok and tracer.is_tracing() and camera.compositor.compositor_effects == [other, effect]
	camera.compositor = null
	tracer._process(0.0)
	ok = ok and replacement.compositor_effects == [other] and camera.compositor != null and camera.compositor.compositor_effects == [effect]
	var added := CompositorEffect.new()
	camera.compositor.compositor_effects = [effect, added]
	tracer.stop()
	ok = ok and camera.compositor.compositor_effects == [added]
	camera.compositor = null
	var attachment := preload("res://addons/godot_pathtracer/pt_compositor.gd").new()
	attachment.attach(camera, other)
	attachment.detach()
	ok = ok and camera.compositor == null
	world.free()
	return ok

func _finish_maps() -> bool:
	var material := StandardMaterial3D.new()
	var pixels := PackedByteArray([3, 12, 30, 70, 5, 11, 40, 120])
	var packed := ImageTexture.create_from_image(Image.create_from_data(2, 1, false, Image.FORMAT_RGBA8, pixels))
	material.roughness_texture = packed
	material.metallic_texture = packed
	material.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
	material.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_BLUE
	if Scene.finish_texture(material).get_image().get_data() != PackedByteArray([0, 12, 30, 0, 11, 40]): return false
	material.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GRAYSCALE
	material.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_ALPHA
	material.metallic_texture = ImageTexture.create_from_image(Image.create_from_data(1, 1, false, Image.FORMAT_RGBA8, pixels.slice(0, 4)))
	if Scene.finish_texture(material).get_image().get_data() != PackedByteArray([0, 15, 70, 0, 18, 70]): return false
	material.roughness_texture = null
	if Scene.finish_texture(material).get_image().get_data() != PackedByteArray([0, 255, 70]): return false
	# A red-channel metal mask leaves roughness alone across the whole map.
	material.metallic_texture = packed
	material.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_RED
	if Scene.finish_texture(material).get_image().get_data() != PackedByteArray([0, 255, 3, 0, 255, 5]): return false
	material.metallic_texture = null
	material.roughness_texture = packed
	material.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
	return Scene.finish_texture(material).get_image().get_data() == PackedByteArray([0, 12, 255, 0, 11, 255])

func _orm_finish() -> bool:
	var material := ORMMaterial3D.new()
	var pixels := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	pixels.fill(Color(0.1, 0.4, 0.8))
	var authored := ImageTexture.create_from_image(pixels)
	material.orm_texture = authored
	# These hidden StandardMaterial controls have no effect on Godot's ORM shader.
	material.roughness = 0.25
	material.metallic_specular = 0.8
	var look := Scene.look_of(material)
	if look.finish_texture != authored or look.roughness != 1.0 or look.metallic != 1.0 or not is_equal_approx(look.f0, 0.04): return false
	var contract := Tracer.Contract.new()
	contract.apply(null)
	contract.add_material(material)
	var neutral := material.orm_texture
	var ok := neutral != null and neutral != authored and neutral.get_image().get_pixel(0, 0) == Color.RED
	ok = ok and Scene.look_of(material) == look and Scene.finish_texture(material) == authored
	var copy := material.duplicate() as ORMMaterial3D
	contract.add_material(copy)
	ok = ok and Scene.look_of(copy) == look
	var empty := ORMMaterial3D.new()
	contract.add_material(empty)
	ok = ok and empty.orm_texture == neutral and Scene.finish_texture(empty) == null
	# A live edit takes precedence over the stored map, even if it removes it.
	material.orm_texture = null
	ok = ok and Scene.finish_texture(material) == null
	var replacement := ImageTexture.create_from_image(pixels)
	material.orm_texture = replacement
	ok = ok and Scene.finish_texture(material) == replacement
	contract.undo()
	ok = ok and material.orm_texture == replacement and copy.orm_texture == authored and empty.orm_texture == null
	ok = ok and not copy.has_meta("pt_tagged") and material.roughness == 0.25
	# Editing with tracing off establishes the next baseline.
	material.orm_texture = authored
	contract.apply(null)
	contract.add_material(material)
	ok = ok and Scene.finish_texture(material) == authored
	material.orm_texture = null
	contract.undo()
	return ok and material.orm_texture == null

func _material_finish() -> bool:
	var tracer := Tracer.new()
	tracer._configure({"layers": 1, "layer_size": 8})
	var scene := tracer._scene
	var effect := tracer._effect
	tracer._effect = null
	tracer.free()
	var raw := Scene.new(Effect.new())
	var contract := Tracer.Contract.new()
	contract.apply(null)
	var bumps := Image.create_empty(8, 8, false, Image.FORMAT_RGBA8)
	bumps.fill(Color(0.75, 0.5, 1.0))
	var map := ImageTexture.create_from_image(bumps)
	var ok := true
	for pair: Vector2 in [Vector2(0, -16), Vector2(0.035, -0.5), Vector2(0.25, 1), Vector2(0.5, 1.25), Vector2(0.8, 0.48), Vector2(1, 16)]:
		var material := StandardMaterial3D.new()
		material.metallic_specular = pair.x
		material.normal_enabled = true
		material.normal_texture = map
		material.normal_scale = pair.y
		var look := Scene.look_of(material)
		var expected := 0.16 * pair.x * pair.x
		contract.add_material(material)
		ok = ok and look == Scene.look_of(material) and is_equal_approx(look.f0, expected)
		var bytes: PackedByteArray = scene._material(look)[0]
		var normal := bytes.decode_s32(68)
		ok = ok and (normal & 65535) == 0 and absf(1.0 + (normal >> 16) / 1024.0 - pair.y) <= 0.0005
		var stored := float((bytes.decode_u32(8) >> 12) & 255) / 255.0
		ok = ok and absf(stored - sqrt(expected)) <= 0.5 / 255.0
		# Raw game collectors still send linear reflectance in bits 12-19.
		var direct: PackedByteArray = raw._material({"f0": expected})[0]
		ok = ok and ((direct.decode_u32(8) >> 12) & 255) == roundi(expected * 255.0)
	contract.undo()
	ok = ok and scene.layer_count() == 1 and effect._take_uploads().size() == 1
	var flat: PackedByteArray = scene._material({"normal_texture": map, "normal_scale": 0.0})[0]
	return ok and flat.decode_s32(68) == -1

func _budget_publication() -> bool:
	var effect := Effect.new()
	# One packed overflow, one fragmented range and one failed BLAS.
	effect._capacity_skips = {1: Vector2i(12, 24), 2: Vector2i(3, 3)}
	effect._skipped = {1: true, 2: false, 3: true}
	var pose := [["pose", 1, PackedByteArray()]]
	effect._apply_ops(pose)
	var published := effect._stats
	if published.skipped_over_budget != 1 or published.skipped != 3: return false
	effect._apply_ops(pose)
	if not is_same(effect._stats, published): return false
	effect._apply_ops([["free", 1]])
	if effect.limits().skipped_over_budget != 0 or effect.limits().skipped != 2: return false
	# The cooldown can expire even on a frame without a scene packet.
	effect._rebuild_wanted = true
	effect._last_rebuild = effect._callbacks - Effect.REBUILD_INTERVAL + 2
	effect._apply_ops(pose)
	if effect.limits().rebuilds != 0: return false
	effect._apply_ops([])
	if effect.limits().rebuilds != 1: return false
	effect._apply_ops([["reset", false]])
	return effect.limits().skipped == 0

func _reset_packets() -> bool:
	var effect := Effect.new()
	effect._ready_state = Effect.READY
	var old := [[1, Transform3D.IDENTITY, 1]]
	var frame := {"static_version": 1, "statics": old, "bounces": 2}
	for immediate: bool in [true, false]:
		effect._accept_packet([], old, frame, false)
		effect._last_instances = old
		effect._accept_ops([["reset", true]], immediate)
		# A callback between a reset and the next submission must stop
		# before reading the old scene's static version or render data.
		if not immediate: effect._render_callback(0, null)
		if not effect._frame.is_empty() or not effect._instances.is_empty() or not effect._last_instances.is_empty(): return false
		if effect._static_version != -1 or old.size() != 1 or frame.is_empty(): return false
	# When the new submission gets there first, the reset precedes it.
	effect._accept_ops([["reset", false]], false)
	effect._accept_packet([], old, frame, false)
	effect._accept_ops([], true)
	if effect._frame != frame or effect._instances != old: return false
	effect.history_reset = false
	effect._accept_ops([["reset", false]], true)
	effect._accept_packet([], old, frame, false)
	if effect.history_reset: return false
	effect._accept_ops([["reset", false]], true)
	effect._accept_packet([], old, {"bounces": 3}, false)
	return effect.history_reset

func _glass() -> bool:
	var glass := StandardMaterial3D.new()
	glass.albedo_color = Color(0.2, 0.6, 0.9, 0.35)
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.refraction_enabled = true
	# Initial meshes are gathered before the raster contract tags the glass.
	# Later arrivals and overflow rebuilds read the tagged material.
	var initial := Scene.look_of(glass)
	var contract := Tracer.Contract.new()
	contract.apply(null)
	contract.add_material(glass)
	var later := Scene.look_of(glass)
	contract.undo()
	if initial != later or initial.get("glass") != 1.5 or glass.has_meta("pt_glass"): return false
	glass.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
	if Scene.look_of(glass).has("glass"): return false
	glass.set_meta("pt_glass", 0.0)
	return Scene.look_of(glass).get("glass") == 0.0

func _reparented() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var stage := Node3D.new()
	world.add_child(stage)
	var tracer := Tracer.new()
	tracer._root = stage
	tracer._effect = Effect.new()
	tracer._scene = Scene.new(tracer._effect)
	tracer._scanned = true
	# The mesh leaves while waiting to be read. The lamp leaves before
	# node_added's deferred callback even gets to register it.
	var mesh := MeshInstance3D.new()
	mesh.mesh = BoxMesh.new()
	mesh.material_override = StandardMaterial3D.new()
	stage.add_child(mesh)
	tracer._add(mesh)
	mesh.reparent(world)
	var lamp := OmniLight3D.new()
	stage.add_child(lamp)
	tracer._on_node_added(lamp)
	lamp.reparent(world)
	var kept := SpotLight3D.new()
	kept.shadow_enabled = true
	kept.light_cull_mask = 15
	tracer._contract.apply(null)
	stage.add_child(kept)
	tracer._on_node_added(kept)
	await process_frame
	tracer._read(0.0)
	var ok := tracer._objects.is_empty() and tracer._lights.values() == [kept]
	ok = ok and not kept.shadow_enabled and not lamp.has_meta("pt_saved")
	# A lamp already owned by the tracer must regain raster lighting when
	# it goes to an untraced branch, even if tracing stays enabled.
	node_removed.connect(tracer._on_node_removed)
	kept.reparent(world)
	ok = ok and tracer._lights.is_empty() and kept.shadow_enabled and kept.light_cull_mask == 15 and not kept.has_meta("pt_saved")
	kept.reparent(stage)
	tracer._add(kept)
	ok = ok and not kept.shadow_enabled
	# Traced siblings share the same glass. The last departure restores it
	# even if the contract stays active and registration happened twice.
	var glass := StandardMaterial3D.new()
	glass.albedo_color = Color.CYAN
	glass.roughness = 0.75
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.refraction_enabled = true
	var other := MeshInstance3D.new()
	other.mesh = mesh.mesh
	other.material_override = glass
	mesh.material_override = glass
	mesh.reparent(stage)
	stage.add_child(other)
	tracer._add(mesh)
	tracer._add(other)
	tracer._add(other)
	tracer._read(0.0)
	mesh.reparent(world)
	ok = ok and glass.albedo_color == Color.BLACK and glass.has_meta("pt_tagged")
	other.reparent(world)
	ok = ok and glass.albedo_color == Color.CYAN and glass.refraction_enabled and glass.roughness == 0.75
	ok = ok and not glass.has_meta("pt_tagged") and not glass.has_meta("pt_glass")
	# A blended override never gets a traced surface, but still needs undo.
	var blended := StandardMaterial3D.new()
	blended.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	tracer._contract.blended_light = Color.BLACK
	mesh.material_override = blended
	mesh.reparent(stage)
	tracer._add(mesh)
	ok = ok and blended.albedo_color == Color.BLACK
	mesh.material_override = glass   # restore the registered resource even after a swap
	mesh.reparent(world)
	ok = ok and blended.albedo_color == Color.WHITE and not blended.has_meta("pt_blended")
	tracer._contract.add_material(glass)
	mesh.reparent(stage)
	tracer._add(mesh)
	mesh.reparent(world)
	ok = ok and glass.has_meta("pt_tagged")
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	stage.add_child(sun)
	tracer._sun = sun
	tracer._add(sun)
	sun.reparent(world)
	ok = ok and not sun.shadow_enabled
	node_removed.disconnect(tracer._on_node_removed)
	tracer._contract.undo()
	ok = ok and sun.shadow_enabled and kept.shadow_enabled and glass.albedo_color == Color.CYAN
	tracer._effect = null
	tracer.free()
	world.free()
	return ok

class ShadowProbe extends Effect:
	var transitions := []

	func _mark_stirring(id: int, on: bool) -> void:
		transitions.append([id, on])

func _shadow_deadlines() -> bool:
	var effect := ShadowProbe.new()
	for frame in Effect.STIR_FOR * 3:
		effect._stir(0)
		if frame <= Effect.STIR_FOR: effect._stir(-1)
		if frame == 0: effect._stir(1)
		effect._settle()
		if not effect._stirring.has(0): return false
		if effect._stirring.has(1) != (frame + 1 < Effect.STIR_FOR): return false
		if effect._stirring.has(-1) != (frame + 1 < 2 * Effect.STIR_FOR): return false
	for frame in Effect.STIR_FOR - 1: effect._settle()
	return effect._stirring.is_empty() and effect.transitions == [
		[0, true], [-1, true], [1, true], [1, false], [-1, false], [0, false]]

func _moving() -> bool:
	var effect := Effect.new()
	for id in [1, 2]:
		effect._slots[id] = {"index": id, "posed": true, "box": AABB(Vector3.ZERO, Vector3.ONE),
			"facing": 0, "cut": false, "blas": RID()}
	var home := Transform3D.IDENTITY
	var away := Transform3D(Basis.IDENTITY, Vector3(5, 0, 0))
	var reach := AABB(Vector3.ZERO, Vector3(2, 2, 2))
	# Same pool position across moves, mask and hook-byte changes, and a new slot.
	for entry: Array in [[1, home, 1], [1, away, 1], [1, home, 1, 255], [1, away, 1, 255],
			[1, away, 1, 42], [1, away, 2, 42], [1, away, 2], [2, away, 2]]:
		var made := effect._moving_list([entry], AABB(), false)
		var expected := int(entry[0]) | (int(entry[3]) << 16 if entry.size() == 4 else 0)
		if made.size() != 1 or made[0].id != expected or made[0].mask != entry[2] or made[0].transform != entry[1]: return false
		effect._last_instances = [entry]
	if not effect._stirring.has(1): return false
	# A move can cross the reach in either direction. A rebuilt slot can
	# disappear even when the submitted instance is unchanged.
	for place: Transform3D in [away, home, away, home]:
		var entries := [[2, place, 2]]
		var made := effect._moving_list(entries, reach, false)
		if made.size() != (1 if place == home else 0): return false
		effect._last_instances = entries
	effect._slots[2].posed = false
	effect._changed[2] = true
	return effect._moving_list(effect._last_instances, reach, true).is_empty()

func _light_history() -> bool:
	var tracer := Tracer.new()
	tracer._effect = Effect.new()
	var sun := DirectionalLight3D.new()
	root.add_child(sun)
	tracer._sun = sun
	var green := Color(0.0, Color.RED.get_luminance() / Color.GREEN.get_luminance(), 0.0)
	sun.light_color = Color.RED
	tracer.sky = Color.RED
	tracer._frame()
	tracer._effect._pending_history_reset = false
	tracer.sky = green
	tracer._frame()
	var ok := tracer._effect._pending_history_reset
	tracer._effect._pending_history_reset = false
	sun.light_color = green.linear_to_srgb()
	tracer._frame()
	ok = ok and tracer._effect._pending_history_reset
	tracer._effect._pending_history_reset = false
	tracer.sky = Color(0.001, green.g, 0.0)
	sun.light_energy = 1.01
	tracer._frame()
	ok = ok and not tracer._effect._pending_history_reset
	tracer._effect = null
	tracer.free()
	sun.free()
	return ok

func _negative_lights() -> bool:
	var tracer := Tracer.new()
	tracer._effect = Effect.new()
	tracer._effect.light_limit = 1
	var world := Node3D.new()
	root.add_child(world)
	var sun := DirectionalLight3D.new()
	var spot := SpotLight3D.new()
	var omni := OmniLight3D.new()
	for light: Light3D in [sun, spot, omni]:
		world.add_child(light)
		tracer._add(light)
	tracer._sun = sun
	spot.position.x = 1.0
	omni.position.x = 2.0
	var initial := tracer._frame()
	tracer._effect._pending_history_reset = false
	spot.light_negative = true
	sun.light_negative = true
	var changed := tracer._frame()
	var ok: bool = initial.lights.size() == 16 and initial.lights[0] == 1.0 and initial.sun_color.w == 1.0
	ok = ok and changed.lights.size() == 16 and changed.lights[0] == 2.0 and changed.sun_color == Vector4.ZERO
	ok = ok and changed.tuning.w == 0.0 and tracer._effect._pending_history_reset
	omni.light_negative = true
	ok = ok and tracer._light_records().is_empty()
	spot.light_negative = false
	sun.light_negative = false
	var restored := tracer._frame()
	ok = ok and restored.lights == initial.lights and restored.sun_color == initial.sun_color
	tracer._effect = null
	tracer.free()
	world.free()
	return ok

func _sky_override() -> bool:
	var tracer := Tracer.new()
	tracer._effect = Effect.new()
	var panorama := Image.create(32, 16, false, Image.FORMAT_RGBA8)
	tracer._sky_image = panorama
	var before := tracer._frame()
	tracer.sky = Color(0.1, 0.3, 0.7)
	var overridden := tracer._frame()
	tracer.sky = null
	var after := tracer._frame()
	tracer._effect = null
	tracer.free()
	return before.sky_image == panorama and overridden.sky_image == null and after.sky_image == panorama

func _glow_budget(enabled: bool) -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._configure({"glows": enabled, "lights": 3})
	var mesh := BoxMesh.new()
	var material := StandardMaterial3D.new()
	material.emission_enabled = true
	material.emission = Color.WHITE
	mesh.material = material
	var items: Array[MeshInstance3D] = []
	for i in 3:
		var item := MeshInstance3D.new()
		item.mesh = mesh
		world.add_child(item)
		items.append(item)
	# Only a surface with both a light and transform record can skip its
	# own emission on a diffuse bounce. Reuse its budget when it leaves.
	var ok := true
	for i in 3:
		if i == 2: tracer._drop(items[0].get_instance_id())
		tracer._take(items[i])
		var packet := tracer._snapshot()
		ok = ok and packet[2].glows.size() == int(enabled)
		for op: Array in packet[0]:
			if op[0] != "material": continue
			var flags: int = op[2].decode_u32(8)
			ok = ok and (flags & Effect.SURFACE_EMISSION) != 0
			ok = ok and bool(flags & Effect.SURFACE_LIGHT_EMITTER) == (enabled and i != 1)
	tracer._effect = null
	tracer.free()
	world.free()
	return ok

func _glows() -> bool:
	var effect := Effect.new({"glows": true, "lights": 3})
	effect._slots[1] = {"posed": false, "area": 1.0}
	effect._slots[2] = {"posed": true, "index": 7, "corners": 9, "area": 2.0, "bounds": AABB(Vector3.ZERO, Vector3(3, 4, 0))}
	var place := Transform3D(Basis(Vector3(0, 2, 0), Vector3(2, 0, 0), Vector3(0, 0, 2)), Vector3(1, 2, 3))
	var glows := []
	for id in [0, 1, 2, 2]: glows.append([id, place, Color(1, 2, 3), 9.0])
	# Missing and unposed slots consume no space. Three records fit one
	# emitter and its transform, leaving the last record for a lamp.
	var packed := effect._glow_records(glows)
	if packed[0] != PackedFloat32Array([5, 5, 3, 5, 1, 2, 3, 14, 7, 3, 8, -4, 2, 0, 0, -1]): return false
	if packed[1] != PackedFloat32Array([0, 2, 0, 1, 2, 0, 0, 2, 0, 0, 2, 3, 0, 0, 0, 0]): return false
	effect.light_limit = 8
	var both := effect._glow_records(glows)
	effect.light_limit = 1
	return both[0].size() == 32 and both[1].size() == 32 and effect._glow_records(glows)[0].is_empty()

func _lights() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._effect = Effect.new({"lights": 2})
	var hidden := OmniLight3D.new()
	hidden.hide()
	var dark := SpotLight3D.new()
	dark.light_energy = 0.0
	var spot := SpotLight3D.new()
	spot.position = Vector3(1, 2, 3)
	spot.rotation.y = 0.6
	spot.spot_angle = 33.0
	spot.spot_angle_attenuation = 0.75
	spot.spot_attenuation = 1.25
	spot.light_color = Color(0.6, 0.3, 0.1)
	spot.light_energy = 2.0
	spot.light_size = 0.4
	spot.light_specular = 0.7
	spot.set_meta("pt_saved", [spot.light_cull_mask, true])
	var omni := OmniLight3D.new()
	omni.position = Vector3(-2, 4, 5)
	omni.omni_range = 11.0
	omni.omni_attenuation = 0.8
	var extra := OmniLight3D.new()
	var stale := OmniLight3D.new()
	for lamp: Light3D in [DirectionalLight3D.new(), hidden, dark, spot, omni, extra, stale]:
		world.add_child(lamp)
		tracer._lights[lamp.get_instance_id()] = lamp
	var stale_id := stale.get_instance_id()
	stale.free()
	var expected := PackedFloat32Array(Scene.light_record(spot, spot.light_color.srgb_to_linear() * spot.light_energy,
		spot.light_size, 0.05, spot.light_specular))
	expected.append_array(PackedFloat32Array(Scene.light_record(omni, Color.WHITE, tracer.light_size, 0.5, omni.light_specular)))
	var packet := tracer._frame()
	# A hidden lamp gives up its place without altering the packet in flight.
	spot.hide()
	var next: PackedFloat32Array = tracer._frame().lights
	var ok := not tracer._lights.has(stale_id) and (packet.lights as PackedFloat32Array).to_byte_array() == expected.to_byte_array()
	ok = ok and next.size() == 32 and next.slice(0, 16) == expected.slice(16)
	# A moving lamp can enter the budget ahead of earlier visible lights.
	hidden.position = Vector3(3, 5, 7)
	hidden.show()
	var shown := tracer._light_records()
	ok = ok and shown[0] == 3.0 and shown.slice(16) == expected.slice(16)
	hidden.position.x = 9.0
	var moved := tracer._light_records()
	ok = ok and moved[0] == 9.0 and shown[0] == 3.0
	# Remove and replace a lamp without changing the membership count.
	tracer._on_node_removed(hidden)
	var added := OmniLight3D.new()
	added.position.x = 11.0
	world.add_child(added)
	tracer._add(added)
	extra.hide()
	var replaced := tracer._light_records()
	ok = ok and replaced.size() == 32 and replaced.slice(0, 16) == expected.slice(16) and replaced[16] == 11.0
	var added_id := added.get_instance_id()
	added.free()
	ok = ok and tracer._light_records() == expected.slice(16) and not tracer._lights.has(added_id)
	tracer._effect = null
	tracer.free()
	world.free()
	return ok

func _skin_mesh(weighted: int, surfaces: int) -> ArrayMesh:
	var mesh := ArrayMesh.new()
	for i in surfaces:
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3.UP, Vector3.RIGHT])
		if i == weighted:
			arrays[Mesh.ARRAY_BONES] = PackedInt32Array([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
			arrays[Mesh.ARRAY_WEIGHTS] = PackedFloat32Array([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0])
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh

func _shared_rig() -> bool:
	var rig := Skeleton3D.new()
	root.add_child(rig)
	rig.add_bone("root")
	var tracer := Tracer.new()
	tracer._root = rig
	tracer._scene = Scene.new(Effect.new())
	var mesh := _skin_mesh(0, 1)
	var items: Array[MeshInstance3D] = []
	for i in 3:
		var item := MeshInstance3D.new()
		item.mesh = mesh
		item.material_override = StandardMaterial3D.new()
		item.skin = Skin.new()
		item.skin.add_bind(0, Transform3D(Basis.IDENTITY, Vector3.RIGHT if i == 2 else Vector3.ZERO))
		item.skeleton = NodePath("..")
		rig.add_child(item)
		tracer._take(item)
		items.append(item)
	var packet := tracer._snapshot()
	var ok: bool = tracer._rigs.size() == 2 and packet[1].size() == 3 and tracer._snapshot()[0].is_empty()
	items[0].hide()
	rig.set_bone_pose_position(0, Vector3(3, 0, 0))
	var ops: Array = tracer._snapshot()[0]
	var shadow := ["stir", packet[1][0][0]]
	ok = ok and ops.size() == 3 and ops[0] == shadow and ops[1][2].decode_float(12) == 3.0 and ops[2][2].decode_float(12) == 4.0
	items[0].show()
	ops = tracer._snapshot()[0]
	ok = ok and ops.size() == 2 and ops[1] == shadow and ops[0][1] == packet[1][0][0] and ops[0][2].decode_float(12) == 3.0
	for item in items: tracer._drop(item.get_instance_id())
	ok = ok and tracer._rigs.is_empty()
	tracer.free()
	rig.free()
	return ok

func _mixed_skin(weighted: int) -> bool:
	var rig := Skeleton3D.new()
	root.add_child(rig)
	rig.add_bone("root")
	var skin := Skin.new()
	skin.add_bind(0, Transform3D.IDENTITY)
	var item := MeshInstance3D.new()
	item.mesh = _skin_mesh(weighted, 2)
	item.material_override = StandardMaterial3D.new()
	item.skin = skin
	item.skeleton = NodePath("..")
	rig.add_child(item)
	var tracer := Tracer.new()
	tracer._root = rig
	tracer._scene = Scene.new(Effect.new())
	tracer._take(item)
	var packet := tracer._snapshot()
	var id: int = packet[1][weighted][0] if packet[1].size() == 2 else -1
	var animated := []
	for op: Array in packet[0]:
		if op[0] in ["skin", "bones"]: animated.append([op[0], op[1]])
	var ok := animated == [["skin", id], ["bones", id]]
	# Held instances still need bone matrices, hidden instances can wait.
	for i in Tracer.SETTLE: tracer._snapshot()
	rig.set_bone_pose_position(0, Vector3.RIGHT)
	packet = tracer._snapshot()
	ok = ok and packet[1].is_empty() and packet[0].size() == 1 and packet[0][0][0] == "bones" and packet[0][0][1] == id
	item.hide()
	rig.set_bone_pose_position(0, Vector3(3, 0, 0))
	var changes := [["stir", packet[2].groups[0][2][0][0]], ["stir", packet[2].groups[0][2][1][0]]]
	ok = ok and tracer._snapshot()[0] == changes and tracer._snapshot()[0].is_empty()
	item.show()
	packet = tracer._snapshot()
	ok = ok and packet[0].slice(1) == changes and packet[0][0][0] == "bones" and packet[0][0][2].decode_float(12) == 3.0
	tracer.free()
	rig.free()
	return ok

func _membership() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._scene = Scene.new(Effect.new())
	var mesh := BoxMesh.new()
	mesh.material = StandardMaterial3D.new()
	var items: Array[MeshInstance3D] = []
	for i in 4:
		var item := MeshInstance3D.new()
		item.mesh = mesh
		item.position.x = i
		world.add_child(item)
		items.append(item)
		if i < 3: tracer._take(item)
	var before: Array = tracer._snapshot()[1]
	# Detect the freed node mid-iteration, then replace another between
	# frames without changing the number of tracked meshes.
	items[1].free()
	var after: Array = tracer._snapshot()[1]
	tracer._drop(items[0].get_instance_id())
	tracer._take(items[3])
	var replaced: Array = tracer._snapshot()[1]
	tracer.free()
	world.free()
	return before.size() == 3 and after == [before[0], before[2]] and replaced.size() == 2 \
		and replaced[0] == before[2] and replaced[1][1].origin.x == 3.0

func _branch_membership() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._scene = Scene.new(Effect.new())
	var mesh := BoxMesh.new()
	mesh.material = StandardMaterial3D.new()
	var items: Array[MeshInstance3D] = []
	for b in 500:
		var branch := Node3D.new()
		world.add_child(branch)
		for i in 4:
			var item := MeshInstance3D.new()
			item.mesh = mesh
			item.position.x = i
			branch.add_child(item)
			tracer._take(item)
			if b == 0: items.append(item)
	for i in Tracer.SETTLE + 1: tracer._snapshot()
	var before: Array = tracer._snapshot()[2].groups
	var first := items[0].get_parent().get_instance_id()
	var times := []
	for i in 15:
		tracer._changed_branches[first] = true
		var start := Time.get_ticks_usec()
		tracer._hold()
		times.append(Time.get_ticks_usec() - start)
	times.sort()
	print("MEASURE 1 of 500 held branches changed, 2000 meshes: ", times[7], " us")
	# Rejoining appends a sibling. Other branches and previous packets stay intact.
	tracer._drop(items[1].get_instance_id())
	tracer._take(items[1])
	for i in Tracer.SETTLE + 1: tracer._snapshot()
	var after: Array = tracer._snapshot()[2].groups
	var ok := before.size() == 500 and after.size() == 500 and is_same(before[1], after[1])
	var order := [0, 2, 3, 1]
	for i in 4:
		ok = ok and before[0][2][i][1].origin.x == i and after[0][2][i][1].origin.x == order[i]
	items[0].get_parent().hide()
	ok = ok and tracer._snapshot()[2].groups.size() == 499 and after.size() == 500
	items[0].get_parent().show()
	for i in Tracer.SETTLE: tracer._snapshot()
	ok = ok and tracer._branches.has(first)
	for item in items: tracer._drop(item.get_instance_id())
	ok = ok and tracer._snapshot()[2].groups.size() == 499 and not tracer._branch_members.has(first)
	tracer.free()
	world.free()
	return ok

func _shadow_changes() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._scene = Scene.new(Effect.new())
	var item := MeshInstance3D.new()
	item.mesh = _skin_mesh(-1, 2)
	var glass := StandardMaterial3D.new()
	glass.set_meta("pt_glass", 1.5)
	item.set_surface_override_material(0, StandardMaterial3D.new())
	item.set_surface_override_material(1, glass)
	world.add_child(item)
	tracer._take(item)
	for i in Tracer.SETTLE: tracer._snapshot()
	var before: Array = tracer._snapshot()[2].groups[0][2]
	item.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var changed := tracer._snapshot()
	var held: Array = changed[2].groups[0][2]
	var shadow := [["stir", before[0][0]]]
	var ok: bool = changed[0] == shadow and changed[1].is_empty() and before[0][2] == Effect.RAY_GEOMETRY
	ok = ok and held[0][2] == Effect.RAY_SHADELESS and held[1][2] == Effect.RAY_GLASS
	item.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
	item.position.x = 2.0
	var moving := tracer._snapshot()
	ok = ok and moving[0] == shadow and moving[2].groups.is_empty() and moving[1][0][2] == Effect.RAY_PROXY
	item.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	ok = ok and tracer._snapshot()[1][0][2] == Effect.RAY_GEOMETRY and held[0][2] == Effect.RAY_SHADELESS
	tracer.free()
	world.free()
	return ok

func _hidden_mesh() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	tracer._root = world
	tracer._scene = Scene.new(Effect.new())
	var item := MeshInstance3D.new()
	item.mesh = BoxMesh.new()
	item.material_override = StandardMaterial3D.new()
	world.add_child(item)
	tracer._take(item)
	for i in Tracer.SETTLE: tracer._snapshot()
	var before: Dictionary = tracer._snapshot()[2]
	world.hide()
	var hidden := tracer._snapshot()
	var ok: bool = before.groups.size() == 1 and hidden[1].is_empty() and hidden[2].groups.is_empty()
	item.position = Vector3.RIGHT
	item.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var waiting := tracer._snapshot()
	var tracked: Tracer.TrackedMesh = tracer._objects[item.get_instance_id()]
	ok = ok and waiting[1].is_empty() and waiting[2].held_list == hidden[2].held_list
	ok = ok and tracked.transform == Transform3D.IDENTITY and tracked.shadow_mode == GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	world.show()
	var shown := tracer._snapshot()
	ok = ok and shown[1].size() == 1 and shown[1][0][1].origin == Vector3.RIGHT and shown[1][0][2] == Effect.RAY_SHADELESS
	for i in Tracer.SETTLE: tracer._snapshot()
	ok = ok and tracer._snapshot()[2].groups[0][2] == shown[1]
	tracer.free()
	world.free()
	return ok

func _snapshot() -> bool:
	var world := Node3D.new()
	root.add_child(world)
	var tracer := Tracer.new()
	world.add_child(tracer)
	tracer._root = world
	tracer._scene = Scene.new(Effect.new())
	var mesh := BoxMesh.new()
	mesh.material = StandardMaterial3D.new()
	var item := MeshInstance3D.new()
	item.mesh = mesh
	world.add_child(item)
	tracer._take(item)
	for i in Tracer.SETTLE + 1: tracer._snapshot()
	var held: Array = tracer._snapshot()[2].groups
	if held.size() != 1: return false
	item.hide()
	if not tracer._snapshot()[2].groups.is_empty() or held.size() != 1: return false
	item.show()
	item.position.x += 1
	if tracer._snapshot()[1].size() != 1: return false
	for i in Tracer.SETTLE: tracer._snapshot()
	item.position.x += 1
	var packet := tracer._snapshot()
	world.free()
	return packet[1].size() == 1 and packet[2].groups.is_empty()

func _groups() -> bool:
	var effect := Effect.new()
	var groups := []
	for i in 2000:
		var transform := Transform3D(Basis.IDENTITY, Vector3(i, 0, 0))
		effect._slots[i] = {"index": i, "posed": true, "box": AABB(Vector3.ZERO, Vector3.ONE),
			"facing": 0, "cut": false, "blas": RID()}
		groups.append([i, 1, [[i, transform, 1]]])
	var frame := {"groups": groups, "held_list": 1}
	effect._refresh_instances([], frame)
	if effect._scene_list.size() != 2000: return false
	var original := effect._scene_list
	var unrelated := {}
	for i in range(2000, 2500): unrelated[i] = true
	var times := []
	for i in 15:
		effect._changed = unrelated.duplicate()
		effect._scene_stale = false
		var at := Time.get_ticks_usec()
		effect._refresh_instances([], frame)
		times.append(Time.get_ticks_usec() - at)
		if not is_same(effect._scene_list, original) or effect._scene_stale: return false
	times.sort()
	print("MEASURE 2000 cached groups, 500 unrelated changes: ", times[7], " us")
	# Change a member amid the unrelated slots, then put it back.
	effect._slots[1].posed = false
	effect._changed = unrelated.duplicate()
	effect._changed[1] = true
	effect._refresh_instances([], frame)
	if effect._scene_list.size() != 1999 or not effect._scene_stale: return false
	effect._slots[1].posed = true
	effect._changed[1] = true
	effect._refresh_instances([], frame)
	if effect._scene_list.size() != 2000: return false
	frame.reach = AABB(Vector3.ZERO, Vector3(3, 1, 1))
	effect._refresh_instances([], frame)
	var near := effect._scene_list
	if near.size() != 3 or near[2].id != 2: return false
	frame.erase("reach")
	frame.held_list = 2
	frame.groups = groups.slice(0, 1000)
	var moving := []
	for i in range(1000, 2000): moving.append(groups[i][2][0])
	effect._refresh_instances(moving, frame)
	original = effect._scene_list
	if original.size() != 2000: return false
	# Pose-only updates must keep the descriptions but rebuild the TLAS.
	times.clear()
	for i in 15:
		effect._scene_stale = true
		var submitted := moving.duplicate()
		var at := Time.get_ticks_usec()
		effect._refresh_instances(submitted, frame)
		times.append(Time.get_ticks_usec() - at)
		if not is_same(original, effect._scene_list) or not effect._scene_stale: return false
	times.sort()
	print("MEASURE 1000 cached groups, 1000 pose-only instances: ", times[7], " us")
	effect._scene_stale = false
	effect._slots[1500].cut = true
	effect._changed[1500] = true
	effect._refresh_instances(moving, frame)
	if not effect._scene_stale or effect._scene_list[1500].flags == 0: return false
	# Growing, shrinking and emptying the moving suffix must leave all
	# cached descriptors in place. The frame input is a separate array.
	var last_held := original[999]
	times.clear()
	for i in 61:
		var one := [[1001, Transform3D(Basis.IDENTITY, Vector3(i, 2, 0)), 1]]
		var at := Time.get_ticks_usec()
		effect._refresh_instances(one, frame)
		times.append(Time.get_ticks_usec() - at)
		if not is_same(effect._scene_list, original) or original.size() != 1001: return false
		if original[999] != last_held or original[1000].transform != one[0][1] or original[1000].id != 1001: return false
	times.sort()
	print("MEASURE 1000 cached groups, one moving instance: ", times[30], " us")
	effect._refresh_instances([], frame)
	if original.size() != 1000 or original.back() != last_held or moving.size() != 1000: return false
	effect._refresh_instances(moving, frame)
	if original.size() != 2000 or original[1000].id != 1000 or original.back().id != 1999: return false
	frame.reach = AABB(Vector3(998, 0, 0), Vector3(4, 1, 1))
	effect._refresh_instances(moving, frame)
	if effect._scene_list.size() != 4 or effect._scene_list[0].id != 998 or effect._scene_list[3].id != 1001: return false
	effect._refresh_instances([], frame)
	if effect._scene_list.size() != 2 or effect._scene_list.back().id != 999: return false
	frame.erase("reach")
	# An absent slot in a new layout must still invalidate the cache on arrival.
	frame.held_list = 3
	frame.groups = [[42, 2, [[5000, Transform3D.IDENTITY, 1]]]]
	effect._refresh_instances([], frame)
	if not effect._scene_list.is_empty(): return false
	effect._slots[5000] = effect._slots[1]
	effect._changed[5000] = true
	effect._refresh_instances([], frame)
	return effect._scene_list.size() == 1

func _skin() -> bool:
	var skeleton := Skeleton3D.new()
	skeleton.add_bone("root")
	var bind := Transform3D(Basis(Vector3.UP, 0.5), Vector3(2, 3, 4))
	var data := Scene.skin_matrices(skeleton, [[0, bind], [-1, bind]])
	skeleton.free()
	var expected := PackedFloat32Array()
	for t: Transform3D in [bind, Transform3D.IDENTITY]:
		for i in 3:
			expected.append_array([t.basis.x[i], t.basis.y[i], t.basis.z[i], t.origin[i]])
	if data != expected.to_byte_array(): return false
	var scene := Scene.new(Effect.new())
	for stride in [4, 8]:
		var mesh := ArrayMesh.new()
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3.UP, Vector3.RIGHT])
		var bones := PackedInt32Array()
		var weights := PackedFloat32Array()
		for i in 3 * stride:
			bones.append(i)
			weights.append(1.0 if i % stride == 0 else 0.0)
		arrays[Mesh.ARRAY_BONES] = bones
		arrays[Mesh.ARRAY_WEIGHTS] = weights
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS if stride == 8 else 0)
		if not scene.skin(1, mesh, 0, 24) or not scene.skin(2, mesh, 0, 32): return false
		var ops := scene.take_ops()
		if ops.size() != 2 or ops[0][4] != 24 or ops[1][4] != 32 or ops[0][5] != ops[1][5]: return false
		for op: Array in ops:
			if op[2].size() != stride * 12 or op[3].size() != stride * 12: return false
			for i in 3 * stride:
				if op[2].decode_s32(i * 4) != bones[i] or op[3].decode_float(i * 4) != weights[i]: return false
		mesh.emit_changed()
		if not scene.skin(3, mesh, 0, 24) or scene.take_ops()[0][5] == ops[0][5]: return false
	return true
