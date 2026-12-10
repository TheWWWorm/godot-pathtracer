extends Node
## A ready-made tracer for a scene of ordinary MeshInstance3Ds with
## StandardMaterial3Ds: no game code needed.
##
##   var tracer := preload("res://addons/godot_pathtracer/pt_tracer.gd").new()
##   add_child(tracer)
##   tracer.start(world, camera, environment, sun)
##
## Skinned meshes are skinned on the GPU; blend shapes are baked on the CPU when
## they change (slow for large meshes). A material's look is read when its mesh
## enters the tree. A node with meta "pt_skip" (or under one) keeps its raster light.
## A game with its own materials or rules writes its own gatherer on
## pt_effect.gd and pt_scene.gd instead; this one is the example.

const Effect := preload("pt_effect.gd")
const PtScene := preload("pt_scene.gd")
# A bigger mesh that glows is rather a level with glowing parts: most of its triangles give nothing.
const GLOW_TRIANGLES := 1024
const Contract := preload("pt_contract.gd")
const Quality := preload("pt_quality.gd")
## Frames an object must hold still before it joins its branch's held list.
const SETTLE := 30
const SUN_RADIUS := 0.02

## Path tracing cannot run (or failed): the raster light stays.
signal failed(reason: String)

var samples := 1
var bounces := 2
var history := 24
## Pixels a lighting sample covers each way: 2 traces a quarter of the rays.
var resolution_scale := 1
## Smoothing steps (0: the raw light).
var filter_passes := 4
## For hooks given in the setup: frame.user[] and user_textures[].
var user: Array[Vector4] = []
var user_textures: Array[Texture2D] = []
var view_flags := 0
var light_size := 0.1
## Sky radiance for rays that escape (linear); null = the environment's sky, or its ambient.
var sky: Variant = null
var reflections := 1.0
## Glowing surfaces light the scene as lamps do. Set it before start().
var glowing_lights := true
## How many do; any more light it by chance only, as bounces find them. Each
## takes two places of the light budget.
var glow_limit := 12
## Milliseconds a frame may go into reading new meshes; the rest wait, and
## tracing begins once all are in. 0 reads everything at once, in one long frame.
var read_time := 6.0
## pt_quality.gd level; "" = the values above.
var quality := ""

var _root: Node3D
var _camera: Camera3D
var _environment: Environment
var _sun: DirectionalLight3D
var _effect: Effect
var _scene: PtScene
var _contract := Contract.new()
var _objects := {}   # instance id -> {node, surfaces, transform, still, static, skeleton, binds, morphs}
var _lights := {}    # instance id -> Light3D
var _scanned := false
var _waiting := []   # MeshInstance3Ds not looked at yet
# Objects holding still, by the child of the root they are under: the GPU side
# describes a branch again only when something in it starts or stops moving.
var _branches := {}   # branch id -> [branch id, version, instances]
var _changed_branches := {}
var _held_list := 0
var _light_seen := []
var _sky_image: Image
var _sky_mean: Variant = null
var _glows := {}   # object id -> [[surface id, radiance, reach]]

func _init() -> void:
	process_priority = 1000
	process_mode = Node.PROCESS_MODE_ALWAYS

## Returns "" or why it cannot run.
func start(root: Node3D, camera: Camera3D, environment: Environment, sun: DirectionalLight3D = null, setup := {}) -> String:
	stop()
	var missing := Effect.unavailable()
	if missing == "" and camera.is_inside_tree() and camera.get_viewport().msaa_3d != Viewport.MSAA_DISABLED:
		missing = "MSAA 3D is on, which draws over the traced picture: switch it off"
	if missing != "":
		failed.emit(missing)
		return missing
	_root = root
	_camera = camera
	_environment = environment
	_sun = sun
	_effect = Effect.new({"glows": glowing_lights}.merged(setup, true))
	_scene = PtScene.new(_effect)
	_effect.prepare_soon()
	var compositor := camera.compositor
	if compositor == null:
		compositor = Compositor.new()
		camera.compositor = compositor
	var effects := compositor.compositor_effects
	effects.append(_effect)
	compositor.compositor_effects = effects
	get_tree().node_added.connect(_on_node_added)
	get_tree().node_removed.connect(_on_node_removed)
	return ""

func stop() -> void:
	if _effect == null: return
	get_tree().node_added.disconnect(_on_node_added)
	get_tree().node_removed.disconnect(_on_node_removed)
	_contract.undo()
	if is_instance_valid(_camera) and _camera.compositor != null:
		var effects := _camera.compositor.compositor_effects
		effects.erase(_effect)
		_camera.compositor.compositor_effects = effects
	_effect.release()
	_effect = null
	_scene = null
	_objects.clear()
	_glows.clear()
	_lights.clear()
	_scanned = false
	_waiting.clear()
	_branches.clear()
	_changed_branches.clear()
	_light_seen = []

func _exit_tree() -> void:
	stop()

## The sky changed: look at it again.
func refresh_sky() -> void:
	if is_tracing(): _see_sky()

func _see_sky() -> void:
	_sky_image = PtScene.sky_image(_environment)
	_sky_mean = PtScene.sky_mean(_sky_image) if _sky_image != null else null

## Drops the lighting gathered so far (after a cut, say).
func reset_history() -> void:
	if _effect != null: _effect.reset_history()

## Whether the tracer has taken over the lighting.
func is_tracing() -> bool:
	return _contract.applied

func stats() -> Dictionary:
	if _effect == null: return {}
	var result := _effect.limits()
	var held := 0
	for branch: Array in _branches.values(): held += (branch[2] as Array).size()
	result.merge({"traced_frames": _effect.traced_frames(), "objects": _objects.size(), "held": held, "branches": _branches.size(),
		"waiting": _waiting.size(), "lights": _lights.size(), "layers": _scene.layer_count()})
	return result

func _process(_delta: float) -> void:
	if _effect == null: return
	if not is_instance_valid(_root) or not is_instance_valid(_camera):
		stop()
		return
	_effect.pump()
	match _effect.state():
		Effect.UNTRIED: return
		Effect.FAILED:
			var reason := _effect.failure()
			stop()
			failed.emit(reason)
			return
	if not _camera.is_current():
		# Another camera shows the scene: it wants its ordinary light.
		if _contract.applied:
			_contract.undo()
			_effect.enabled = false
		return
	if not _scanned:
		_scanned = true
		_scan(_root)
	_read(read_time)
	if not _contract.applied:
		if not _waiting.is_empty(): return
		if not sky is Color: _see_sky()
		# What blends is lit by the raster still: by about as much as falls on it.
		var light := _contract.saved_ambient(_environment, _sky_mean) if _environment != null else Color.BLACK
		if is_instance_valid(_sun) and _sun.is_visible_in_tree(): light += _sun.light_color.srgb_to_linear() * _sun.light_energy * 0.5
		_contract.blended_light = light
		_contract.apply(_environment)
		_contract.add_tree(_root)
		for light_: Variant in _lights.values():
			if is_instance_valid(light_): _contract.add_light(light_)
		# The sun may live outside the traced tree: the raster must not light with it too.
		if is_instance_valid(_sun): _contract.add_light(_sun)
		_effect.reset_history()
		_effect.enabled = true
	if _effect.take_overflow():
		_effect.queue_reset(false)
		_scene.clear()
		_objects.clear()
		_glows.clear()
		_branches.clear()
		_changed_branches.clear()
		_held_list += 1
		_scan(_root)
		_read(0.0)
	_effect.submit.callv(_snapshot())

# -- tracking -------------------------------------------------------------------

func _on_node_added(node: Node) -> void:
	if _scanned and is_instance_valid(_root) and _root.is_ancestor_of(node): _add.call_deferred(node)

func _on_node_removed(node: Node) -> void:
	var id := node.get_instance_id()
	_lights.erase(id)
	if _objects.has(id): _drop(id)

func _scan(node: Node) -> void:
	_add(node)
	for child in node.get_children(): _scan(child)

func _add(node: Variant) -> void:
	if not is_instance_valid(node) or not (node as Node).is_inside_tree() or _effect == null: return
	var id: int = (node as Node).get_instance_id()
	if node is Light3D:
		_lights[id] = node
		_contract.add_light(node)
		return
	if node is GeometryInstance3D: _contract.add_geometry(node)
	if node is MeshInstance3D and not _objects.has(id): _waiting.append(node)

# Takes the waiting meshes in, for so many milliseconds (0: all of them).
func _read(time: float) -> void:
	var until := Time.get_ticks_usec() + time * 1000.0
	var done := 0
	while done < _waiting.size() and (time <= 0.0 or done == 0 or Time.get_ticks_usec() < until):
		var node: Variant = _waiting[done]
		done += 1
		if is_instance_valid(node) and (node as Node).is_inside_tree(): _take(node)
	_waiting = _waiting.slice(done)

func _take(mi: MeshInstance3D) -> void:
	var id := mi.get_instance_id()
	if _objects.has(id) or mi.mesh == null or _skipped(mi): return
	var mask := Effect.RAY_GEOMETRY
	if mi.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF: mask = Effect.RAY_SHADELESS
	elif mi.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY: mask = Effect.RAY_PROXY
	var skeleton: Skeleton3D = null
	if not mi.skeleton.is_empty(): skeleton = mi.get_node_or_null(mi.skeleton) as Skeleton3D
	var binds := PtScene.skin_binds(mi, skeleton) if skeleton != null else []
	var morphs := mi.get_blend_shape_count() > 0
	var dynamic := morphs or not binds.is_empty()
	var surfaces := []   # [surface id, mesh surface]
	for i in mi.mesh.get_surface_count():
		var material := mi.get_active_material(i) as BaseMaterial3D
		if not _traceable(material): continue
		var key := "%d:%d:%d" % [mi.mesh.get_instance_id(), i, material.get_instance_id()]
		if dynamic: key += ":%d" % id
		var look := PtScene.look_of(material)
		var radiance := _radiance(look)
		# The surface is then dark to rays that find it by chance, so this must
		# hold for every object that shares it: those lit the other way get their own.
		look["gives_light"] = glowing_lights and radiance.get_luminance() > 0.05 and _glow_count() < glow_limit and _triangles(mi.mesh, i) <= GLOW_TRIANGLES
		if look.gives_light: key += ":glows"
		var made := _scene.surface(key, mi.mesh, i, look, dynamic)
		if made < 0: continue
		if look.gives_light:
			var size := mi.get_aabb().size * mi.global_transform.basis.get_scale().abs()
			var area := 2.0 * (size.x * size.y + size.y * size.z + size.z * size.x)
			if not _glows.has(id): _glows[id] = []
			_glows[id].append([made, radiance, PtScene.glow_reach(radiance, area)])   # (as big as it is now)
		surfaces.append([made, i, Effect.RAY_GLASS if Contract.is_glass(material) else mask])
		if not binds.is_empty() and not _scene.skin(made, mi.mesh, i, binds.size()): binds = []
	if surfaces.is_empty(): return
	_objects[id] = {"node": mi, "surfaces": surfaces, "branch": _branch(mi), "transform": Transform3D(), "still": 0, "held": false,
		"skeleton": skeleton if not binds.is_empty() else null, "binds": binds, "pose": PackedByteArray(),
		"morphs": PackedFloat32Array() if morphs and binds.is_empty() else null}

func _glow_count() -> int:
	var count := 0
	for glows: Array in _glows.values(): count += glows.size()
	return count

static func _triangles(mesh: Mesh, surface: int) -> int:
	if not mesh is ArrayMesh: return 0   # Godot's own shapes are small
	var corners := (mesh as ArrayMesh).surface_get_array_index_len(surface)
	return (corners if corners > 0 else (mesh as ArrayMesh).surface_get_array_len(surface)) / 3

## The mean light a look gives off.
static func _radiance(look: Dictionary) -> Color:
	var energy := float(look.get("emission_energy", 0.0))
	if energy <= 0.0: return Color.BLACK
	var colour: Color = look.get("emission", Color.BLACK)
	var texture: Texture2D = look.get("emission_texture")
	if texture != null:
		var mean := PtScene.average(texture)
		colour = colour * mean if look.get("emission_multiply", false) else colour + mean
	return colour * energy

func _drop(id: int) -> void:
	_glows.erase(id)
	var object: Dictionary = _objects[id]
	for made: Array in object.surfaces: _scene.release(made[0])
	if object.held: _changed_branches[object.branch] = true
	_objects.erase(id)

func _branch(node: Node) -> int:
	while node.get_parent() != null and node.get_parent() != _root: node = node.get_parent()
	return node.get_instance_id()

func _skipped(node: Node) -> bool:
	var p := node
	while p != null and p != _root:
		if p.has_meta("pt_skip"): return true
		p = p.get_parent()
	return false

static func _traceable(material: BaseMaterial3D) -> bool:
	if material == null or material.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED: return false
	if Contract.is_glass(material): return true
	return material.transparency in [BaseMaterial3D.TRANSPARENCY_DISABLED, BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR]

# -- per frame ------------------------------------------------------------------

## What submit() takes: [ops, moving instances, frame].
func _snapshot() -> Array:
	var moving := []
	for id: int in _objects.keys():
		var object: Dictionary = _objects[id]
		if not is_instance_valid(object.node):
			_drop(id)
			continue
		var mi := object.node as MeshInstance3D
		_animate(object, mi)
		var transform := mi.get_global_transform_interpolated()   # as the raster draws it
		var visible := mi.is_visible_in_tree()
		if visible and transform == object.transform: object.still += 1
		else: object.still = 0
		object.transform = transform
		var settled: bool = object.still >= SETTLE
		if settled != object.held:
			object.held = settled
			_changed_branches[object.branch] = true
		if visible and not settled:
			for made: Array in object.surfaces: moving.append([made[0], transform, made[2]])
	if not _changed_branches.is_empty(): _hold()
	var frame := _frame()
	return [_scene.take_ops(), moving, frame]

static func _jumped(now: Color, before: Color) -> bool:
	return absf(now.get_luminance() - before.get_luminance()) > 0.3 * maxf(now.get_luminance(), before.get_luminance())

func _hold() -> void:
	_held_list += 1
	var entries := {}
	for branch: int in _changed_branches: entries[branch] = []
	for object: Dictionary in _objects.values():
		if not object.held or not entries.has(object.branch): continue
		for made: Array in object.surfaces: entries[object.branch].append([made[0], object.transform, made[2]])
	for branch: int in entries:
		if entries[branch].is_empty(): _branches.erase(branch)
		else: _branches[branch] = [branch, _held_list, entries[branch]]
	_changed_branches.clear()

func _animate(object: Dictionary, mi: MeshInstance3D) -> void:
	if object.skeleton != null:
		if not is_instance_valid(object.skeleton): return
		var matrices := PtScene.skin_matrices(object.skeleton, object.binds)
		if matrices == object.pose: return
		object.pose = matrices
		for made: Array in object.surfaces: _scene.bones(made[0], matrices)
	elif object.morphs != null:
		var values := PackedFloat32Array()
		for b in mi.get_blend_shape_count(): values.append(mi.get_blend_shape_value(b))
		if values == object.morphs: return
		object.morphs = values
		var baked := mi.bake_mesh_from_current_blend_shape_mix()
		for made: Array in object.surfaces:
			_scene.pose(made[0], baked.surface_get_arrays(made[1])[Mesh.ARRAY_VERTEX])

func _frame() -> Dictionary:
	var sun_on := is_instance_valid(_sun) and _sun.is_visible_in_tree() and _sun.light_energy > 0.0
	var sun := _sun.light_color.srgb_to_linear() * _sun.light_energy if sun_on else Color.BLACK
	var toward := _sun.global_transform.basis.z.normalized() if sun_on else Vector3.UP
	var ambient: Color = sky if sky is Color else (_contract.saved_ambient(_environment, _sky_mean) if _environment != null else Color.BLACK)
	var fog := Vector4.ZERO
	if _environment != null and _contract.saved_fog(_environment):
		var f := _environment.fog_light_color.srgb_to_linear() * _environment.fog_light_energy
		fog = Vector4(f.r, f.g, f.b, _environment.fog_density)
	var seen := [sun, toward, ambient]
	# A sun that jumps leaves the old light behind; one that creeps is followed as it goes.
	if not _light_seen.is_empty() and (toward.dot(_light_seen[1]) < 0.999 or _jumped(sun, _light_seen[0]) or _jumped(ambient, _light_seen[2])):
		_effect.reset_history()
	_light_seen = seen
	var records := PackedFloat32Array()
	for id: int in _lights.keys():
		var light: Variant = _lights[id]
		if not is_instance_valid(light):
			_lights.erase(id)
			continue
		if not (light is OmniLight3D or light is SpotLight3D): continue
		var l := light as Light3D
		if not l.is_visible_in_tree() or l.light_energy <= 0.0: continue
		var shadowed := Contract.saved_shadow(l)
		records.append_array(PackedFloat32Array(PtScene.light_record(l, l.light_color.srgb_to_linear() * l.light_energy,
			maxf(l.light_size, light_size), 0.05 if shadowed else 0.5, l.light_specular)))
	var glows := []
	for id: int in _glows:
		var object: Dictionary = _objects.get(id, {})
		if object.is_empty() or not (object.node as Node3D).is_visible_in_tree(): continue
		for glow: Array in _glows[id]: glows.append([glow[0], object.transform, glow[1], glow[2]])
	var values := {"glows": glows, "statics": [], "static_version": 0, "groups": _branches.values(), "held_list": _held_list, "lights": records,
		"sun_direction": Vector4(toward.x, toward.y, toward.z, tan(SUN_RADIUS)),
		"sun_color": Vector4(sun.r, sun.g, sun.b, 1.0 if sun_on else 0.0),
		"ambient": Vector4(ambient.r, ambient.g, ambient.b, 0.5), "fog": fog,
		"tuning": Vector4(1.0, 0.0, 0.5, _sun.light_specular if sun_on else 0.0),
		"sky_top": Vector4(ambient.r, ambient.g, ambient.b, reflections),
		"sky_horizon": Vector4(ambient.r, ambient.g, ambient.b, 1.0),
		"history": history, "samples": samples, "bounces": bounces, "view_flags": view_flags, "scale": resolution_scale, "filter_passes": filter_passes, "sky_image": _sky_image,
		"user": user, "textures": user_textures}
	if quality != "": values.merge(Quality.values(quality), true)
	return values
