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
## enters the tree and when this camera resumes. Call refresh_materials() after
## changing looks in play. A node under "pt_skip" keeps its raster light.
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
var _sun_radius := SUN_RADIUS
var _light_gain_meta: StringName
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
var _attachment := preload("pt_compositor.gd").new()
var _environment: Environment
var _sun: DirectionalLight3D
var _effect: Effect
var _scene: PtScene
var _contract := Contract.new()

# Separate body, clothing and equipment meshes often use the same palette.
class RigPose:
	var skeleton: Skeleton3D
	var binds: Array
	var key: Array
	var users := 0
	var snapshot := -1
	var matrices: PackedByteArray

# The hot path reads these fields for every mesh, even when nothing moves.
class TrackedMesh:
	var id: int
	var node: MeshInstance3D
	var mesh_version: int
	var surfaces: Array
	var shadow_mode: GeometryInstance3D.ShadowCastingSetting
	var branch: int
	var transform := Transform3D.IDENTITY
	var still := 0   # visible frames at the same transform, -1 while hidden
	var moving_at := -1   # first surface in the previous moving list
	var held := false
	var animated := false
	var rig: RigPose
	var skinned: PackedInt64Array
	var pose: PackedByteArray
	var morphs: Variant
	var cutout: Variant   # Last animated mask look, only for update_cutout.

var _objects := {}   # instance id -> TrackedMesh
var _rigs := {}      # [skeleton id, immutable resolved binds] -> RigPose
var _snapshot_number := 0
var _object_list := []   # _objects.values(), in submission order
var _lights := {}    # instance id -> Light3D
var _lamps: Array[Light3D] = []   # local lights in submission order
var _lamps_changed := true
var _scanned := false
var _check_materials := false
var _arriving := {}   # mesh ids awaiting deferred registration
var _waiting := []   # MeshInstance3Ds not looked at yet
# Objects holding still, by the child of the root they are under: the GPU side
# describes a branch again only when something in it starts or stops moving.
var _branches := {}   # branch id -> [branch id, version, instances]
var _branch_members := {}   # branch id -> ordered set of TrackedMesh, including movers
var _groups := []     # _branches.values(), shared until the next change
var _changed_branches := {}
var _held_list := 0
var _light_seen := []
var _sky_image: Image
var _sky_mean: Variant = null
var _glows := {}   # object id -> [[surface id, radiance, reach]]
var _glow_capacity := 0
var _glow_count := 0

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
	_configure(setup)
	_effect.prepare_soon()
	get_tree().node_added.connect(_on_node_added)
	get_tree().node_removed.connect(_on_node_removed)
	return ""

func _configure(setup: Dictionary) -> void:
	_contract.keep_layers = int(setup.get("keep_layers", 0))
	_sun_radius = clampf(float(setup.get("sun_radius", SUN_RADIUS)), 0.0, PI * 0.49)
	_light_gain_meta = StringName(setup.get("light_gain_meta", ""))
	var options := {"glows": glowing_lights, "perceptual_f0": true}.merged(setup, true)
	# look_of uses mesh UVs and _frame submits no rectangle lights. Leave
	# these paths available to custom collectors and explicit overrides.
	options["defines"] = String(options.get("defines", "")) + """
#ifndef PT_WORLD_UV
#define PT_WORLD_UV 0
#endif
#ifndef PT_RECTS
#define PT_RECTS 0
#endif
"""
	_effect = Effect.new(options)
	# Each glow needs a light record and a transform. Without both, the
	# surface must keep emitting on ordinary diffuse bounces instead.
	_glow_capacity = _effect.light_limit / 2 if options.glows else 0
	_scene = PtScene.new(_effect)

func stop() -> void:
	if _effect == null: return
	get_tree().node_added.disconnect(_on_node_added)
	get_tree().node_removed.disconnect(_on_node_removed)
	_contract.undo()
	_attachment.detach()
	_effect.release()
	_effect = null
	_scene = null
	_objects.clear()
	_rigs.clear()
	_object_list = []
	_glows.clear()
	_glow_count = 0
	_lights.clear()
	_lamps.clear()
	_lamps_changed = true
	_scanned = false
	_check_materials = false
	_waiting.clear()
	_arriving.clear()
	_branches.clear()
	_branch_members.clear()
	_groups = []
	_changed_branches.clear()
	_light_seen = []
	_sky_image = null
	_sky_mean = null

func _exit_tree() -> void:
	stop()

## The sky changed: look at it again.
func refresh_sky() -> void:
	if is_tracing(): _see_sky()

## Recheck active materials next frame. Godot does not signal changes to
## instance and surface overrides, so this is explicit while tracing.
func refresh_materials() -> void:
	if _scanned: _check_materials = true

## An animated sprite changed the frame of its private alpha mask. Update
## only its UVs while the atlas, coverage and other properties stay the same.
func update_cutout(node: MeshInstance3D) -> void:
	if not is_instance_valid(node) or _scene == null: return
	var tracked: TrackedMesh = _objects.get(node.get_instance_id())
	var mask := node.material_override as BaseMaterial3D
	if tracked == null:
		# A pending node will be read in its current frame. An omitted
		# mask can become visible again after its opacity changes.
		if _scanned and not _arriving.has(node.get_instance_id()) and _traceable(mask) \
				and not _waiting.has(node) and not _skipped(node):
			refresh_materials()
		return
	if tracked.surfaces.size() != 1 or node.mesh == null \
			or PtScene.mesh_version(node.mesh) != tracked.mesh_version or not _traceable(mask) \
			or mask.transparency != BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR or mask.emission_enabled:
		refresh_materials()
		return
	var surface: Array = tracked.surfaces[0]
	# A record-only update cannot change ray masks or remove a glow.
	if surface[3] != mask.get_instance_id() or surface[2] == Effect.RAY_GLASS or _glows.has(tracked.id):
		refresh_materials()
		return
	var look := PtScene.look_of(mask)
	if look.has("glass"):
		refresh_materials()
		return
	var revision := PtScene.look_revision(look)
	var authored := look.hash() + revision
	if surface[4] == authored: return
	var uv_only := false
	if tracked.cutout == null:
		if not _scene.make_private(surface[0]):
			refresh_materials()
			return
	elif tracked.cutout.hash() + revision == surface[4]:
		# A UV-only edit requires the previous texture revisions. The
		# dictionary comparison below also checks the resource identities.
		tracked.cutout.uv_scale = look.uv_scale
		tracked.cutout.uv_offset = look.uv_offset
		uv_only = tracked.cutout == look
	if uv_only:
		_scene.set_uv(surface[0], Vector4(look.uv_scale.x, look.uv_scale.y, look.uv_offset.x, look.uv_offset.y))
	else:
		_scene.set_look(surface[0], look)
	tracked.cutout = look
	surface[4] = authored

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
	result.merge({"objects": _objects.size(), "held": held, "branches": _branches.size(),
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
			_check_materials = true
		_attachment.detach()
		return
	_attachment.attach(_camera, _effect)
	if _check_materials:
		_contract.undo()
		_effect.enabled = false
		_waiting.clear()
		# Release all changed users before reacquiring any shared surface.
		for id: int in _objects.keys():
			if _materials_changed(_objects[id]): _drop(id)
		_scanned = false
		_check_materials = false
	if not _scanned:
		_scanned = true
		_scan(_root)
	_read(read_time)
	if not _contract.applied:
		if not _waiting.is_empty(): return
		if not sky is Color: _see_sky()
		# What blends is lit by the raster still: by about as much as falls on it.
		var light := _contract.saved_ambient(_environment, _sky_mean) if _environment != null else Color.BLACK
		if _sun_on(): light += _sun.light_color.srgb_to_linear() * _sun.light_energy * 0.5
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
		_rigs.clear()
		_object_list = []
		_glows.clear()
		_glow_count = 0
		_branches.clear()
		_branch_members.clear()
		_groups = []
		_changed_branches.clear()
		_held_list += 1
		_scan(_root)
		_read(0.0)
	_effect.submit.callv(_snapshot())

# -- tracking -------------------------------------------------------------------

func _on_node_added(node: Node) -> void:
	if not (node is GeometryInstance3D or node is Light3D): return
	if not _scanned or not is_instance_valid(_root) or not _root.is_ancestor_of(node): return
	# A sprite can set up its first mask synchronously after add_child.
	# Its deferred read will see that frame without refreshing the world.
	if node is MeshInstance3D: _arriving[node.get_instance_id()] = true
	_add.call_deferred(node, true)

func _on_node_removed(node: Node) -> void:
	var id := node.get_instance_id()
	if node is MeshInstance3D: _arriving.erase(id)
	# The supplied sun is tracked even outside the traced tree.
	if _lights.erase(id):
		_lamps_changed = true
		if node != _sun: _contract.remove_light(node)
	if node is GeometryInstance3D: _contract.remove_geometry(node)
	if _objects.has(id): _drop(id)

func _scan(node: Node) -> void:
	_add(node)
	for child in node.get_children(): _scan(child)

func _add(node: Variant, deferred := false) -> void:
	if not is_instance_valid(node) or not (node as Node).is_inside_tree() or _effect == null: return
	# A node can have moved to another scene before the deferred call runs.
	if deferred and (not _scanned or not is_instance_valid(_root) or not _root.is_ancestor_of(node)): return
	var id: int = (node as Node).get_instance_id()
	if node is Light3D:
		_lights[id] = node
		_lamps_changed = true
		_contract.add_light(node)
		return
	if node is GeometryInstance3D: _contract.add_geometry(node)
	if node is MeshInstance3D:
		_arriving.erase(id)
		if not _objects.has(id): _waiting.append(node)

# Takes the waiting meshes in, for so many milliseconds (0: all of them).
func _read(time: float) -> void:
	if _waiting.is_empty(): return
	var until := Time.get_ticks_usec() + time * 1000.0
	var done := 0
	while done < _waiting.size() and (time <= 0.0 or done == 0 or Time.get_ticks_usec() < until):
		var node: Variant = _waiting[done]
		done += 1
		if is_instance_valid(node) and (node as Node).is_inside_tree(): _take(node)
	_waiting = _waiting.slice(done)

func _materials_changed(object: TrackedMesh) -> bool:
	if not is_instance_valid(object.node): return true
	var mi := object.node
	if mi.mesh == null or PtScene.mesh_version(mi.mesh) != object.mesh_version or _skipped(mi): return true
	var surfaces: Array = object.surfaces
	var accepted := 0
	for i in mi.mesh.get_surface_count():
		var material := mi.get_active_material(i) as BaseMaterial3D
		if not _traceable(material): continue
		if accepted >= surfaces.size(): return true
		var made: Array = surfaces[accepted]
		if made[1] != i or made[3] != material.get_instance_id() or made[4] != PtScene.look_hash(PtScene.look_of(material)): return true
		accepted += 1
	return accepted != surfaces.size()

static func _shadow_mask(mode: GeometryInstance3D.ShadowCastingSetting) -> int:
	if mode == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF: return Effect.RAY_SHADELESS
	if mode == GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY: return Effect.RAY_PROXY
	return Effect.RAY_GEOMETRY

func _take(mi: MeshInstance3D) -> void:
	var id := mi.get_instance_id()
	if _objects.has(id) or mi.mesh == null or _skipped(mi): return
	var shadow_mode := mi.cast_shadow
	var mask := _shadow_mask(shadow_mode)
	var skeleton: Skeleton3D = null
	if not mi.skeleton.is_empty(): skeleton = mi.get_node_or_null(mi.skeleton) as Skeleton3D
	var binds := PtScene.skin_binds(mi, skeleton) if skeleton != null else []
	var morphs := mi.get_blend_shape_count() > 0
	var dynamic := morphs or not binds.is_empty()
	var surfaces := []   # [surface id, mesh surface, ray mask, material id, authored look hash]
	var skinned := PackedInt64Array()
	var version := 0
	for i in mi.mesh.get_surface_count():
		var material := mi.get_active_material(i) as BaseMaterial3D
		if not _traceable(material): continue
		if version == 0: version = PtScene.mesh_version(mi.mesh)
		var look := PtScene.look_of(material)
		var authored := PtScene.look_hash(look)
		# A new instance can arrive after an in-place edit but before the
		# other users of that resource have refreshed their old slots.
		var key := "%d:%d:%d:%d" % [version, i, material.get_instance_id(), authored]
		if dynamic: key += ":%d" % id
		var radiance := Color.BLACK
		if look.has("emission_energy") and glowing_lights and _glow_count < mini(glow_limit, _glow_capacity) and _triangles(mi.mesh, i) <= GLOW_TRIANGLES:
			radiance = _radiance(look)
		# The surface is then dark to rays that find it by chance, so this must
		# hold for every object that shares it: those lit the other way get their own.
		look["gives_light"] = radiance.get_luminance() > 0.05
		if look.gives_light: key += ":glows"
		var made := _scene.surface(key, mi.mesh, i, look, dynamic)
		if made < 0: continue
		if look.gives_light:
			var size := mi.get_aabb().size * mi.global_transform.basis.get_scale().abs()
			var area := 2.0 * (size.x * size.y + size.y * size.z + size.z * size.x)
			if not _glows.has(id): _glows[id] = []
			_glows[id].append([made, radiance, PtScene.glow_reach(radiance, area)])   # (as big as it is now)
			_glow_count += 1
		surfaces.append([made, i, Effect.RAY_GLASS if look.has("glass") else mask, material.get_instance_id(), authored])
		# A rigid surface shares the mesh, but not the other surfaces' weights.
		if not binds.is_empty() and _scene.skin(made, mi.mesh, i, binds.size()): skinned.append(made)
	if surfaces.is_empty(): return
	var object := TrackedMesh.new()
	object.id = id
	object.node = mi
	object.mesh_version = version
	object.surfaces = surfaces
	object.shadow_mode = shadow_mode
	# After tracing has begun, a newly acquired caster is like one that
	# was hidden. It can reuse a resting slot without a geometry upload.
	if _contract.applied and mask != Effect.RAY_SHADELESS: object.still = -1
	object.branch = _branch(mi)
	object.animated = not skinned.is_empty() or morphs
	if not skinned.is_empty():
		var key := [skeleton.get_instance_id(), binds]
		var rig: RigPose = _rigs.get(key)
		if rig == null:
			rig = RigPose.new()
			rig.skeleton = skeleton
			rig.binds = binds
			rig.key = key
			_rigs[key] = rig
		rig.users += 1
		object.rig = rig
		object.skinned = skinned
	if morphs: object.morphs = PackedFloat32Array()
	_objects[id] = object
	if not _branch_members.has(object.branch): _branch_members[object.branch] = {}
	_branch_members[object.branch][object] = true
	if not _object_list.is_empty(): _object_list = []

static func _triangles(mesh: Mesh, surface: int) -> int:
	if not mesh is ArrayMesh: return 0   # Godot's own shapes are small
	var corners := (mesh as ArrayMesh).surface_get_array_index_len(surface)
	return (corners if corners > 0 else (mesh as ArrayMesh).surface_get_array_len(surface)) / 3

## The mean light a look gives off.
static func _radiance(look: Dictionary) -> Color:
	var energy := float(look.get("emission_energy", 0.0))
	if energy <= 0.0 or float(look.get("cutoff", 0.0)) > 1.0: return Color.BLACK
	var colour: Color = look.get("emission", Color.BLACK)
	var texture: Texture2D = look.get("emission_texture")
	if texture != null:
		var mean := PtScene.average(texture, look)
		colour = colour * mean if look.get("emission_multiply", false) else colour + mean
	return colour * energy

func _drop(id: int) -> void:
	if _glows.has(id):
		_glow_count -= _glows[id].size()
		_glows.erase(id)
	var object: TrackedMesh = _objects[id]
	if object.rig != null:
		object.rig.users -= 1
		if object.rig.users == 0: _rigs.erase(object.rig.key)
	for made: Array in object.surfaces:
		var blocker: bool = made[2] == Effect.RAY_GEOMETRY or made[2] == Effect.RAY_PROXY
		_scene.release(made[0], blocker and object.still >= 0)
	if object.held: _changed_branches[object.branch] = true
	var members: Dictionary = _branch_members[object.branch]
	members.erase(object)
	if members.is_empty(): _branch_members.erase(object.branch)
	_objects.erase(id)
	_object_list = []   # replace rather than clear during a snapshot

func _branch(node: Node) -> int:
	while node.get_parent() != null and node.get_parent() != _root: node = node.get_parent()
	return node.get_instance_id()

func _skipped(node: Node) -> bool:
	var p := node
	while p != null and p != _root:
		if p.has_meta("pt_skip"): return true
		p = p.get_parent()
	return p != _root   # left the traced subtree while waiting for a mesh read

static func _traceable(material: BaseMaterial3D) -> bool:
	if material == null or material.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED: return false
	if Contract.is_glass(material): return true
	if material.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
		# Even a white texel cannot survive below the threshold. Omit
		# the whole surface from primary retries and solid shadows too.
		return material.albedo_color.a >= material.alpha_scissor_threshold
	return material.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED

# -- per frame ------------------------------------------------------------------

## What submit() takes: [ops, moving instances, frame].
func _snapshot() -> Array:
	_snapshot_number += 1
	var moving := []
	if _object_list.is_empty(): _object_list = _objects.values()
	for object: TrackedMesh in _object_list:
		var mi := object.node
		if not is_instance_valid(mi):
			_drop(object.id)
			continue
		# Remove a hidden instance once. Its transform, shadow mask and
		# animation can all catch up together on the first visible frame.
		if not mi.is_visible_in_tree():
			if object.still >= 0:
				for made: Array in object.surfaces:
					if made[2] == Effect.RAY_GEOMETRY or made[2] == Effect.RAY_PROXY: _scene.stir(made[0])
			if object.held:
				object.held = false
				_changed_branches[object.branch] = true
			object.still = -1
			continue
		# Most visible meshes already have a held instance. Check its
		# live raster state before doing any work on the moving list.
		var transform := mi.get_global_transform_interpolated()   # as the raster draws it
		if object.held and not object.animated and transform == object.transform and mi.cast_shadow == object.shadow_mode: continue
		var moved := transform != object.transform
		var mode := mi.cast_shadow
		# Games switch shadows on existing meshes. Only the instance mask
		# changes, so a held branch can update without reloading geometry.
		var changed_shadow := object.still < 0 or mode != object.shadow_mode
		if mode != object.shadow_mode:
			object.shadow_mode = mode
			var mask := _shadow_mask(object.shadow_mode)
			for made: Array in object.surfaces:
				if made[2] == Effect.RAY_GLASS or made[2] == mask: continue
				made[2] = mask
				if object.held: _changed_branches[object.branch] = true
		if object.animated: _animate(object, mi)
		# The render thread compares transforms by list position. A held
		# mesh or one shifted by a preceding departure needs a notification.
		if changed_shadow or (moved and (object.held or (object.moving_at >= 0 and object.moving_at != moving.size()))):
			for made: Array in object.surfaces:
				if made[2] != Effect.RAY_GLASS: _scene.stir(made[0])
			if object.still < 0: object.still = 0
		if not moved:
			# A held mesh may still animate, but its instance is already in the branch.
			if object.held: continue
			object.still += 1
		else: object.still = 0
		object.transform = transform
		var settled := object.still >= SETTLE
		if settled != object.held:
			object.held = settled
			_changed_branches[object.branch] = true
		if not settled:
			object.moving_at = moving.size()
			for made: Array in object.surfaces: moving.append([made[0], transform, made[2]])
	if not _changed_branches.is_empty(): _hold()
	var frame := _frame()
	return [_scene.take_ops(), moving, frame]

static func _jumped(now: Color, before: Color) -> bool:
	if now == before: return false
	var current := now.get_luminance()
	var previous := before.get_luminance()
	if absf(current - previous) > 0.3 * maxf(current, previous): return true
	# A colour cut can leave luminance unchanged. Compare against the peak
	# channel so small changes to a near-black channel keep their history.
	var threshold := 0.3 * maxf(now.v, before.v)
	return absf(now.r - before.r) > threshold or absf(now.g - before.g) > threshold or absf(now.b - before.b) > threshold

func _hold() -> void:
	_held_list += 1
	for branch: int in _changed_branches:
		var entries := []
		if _branch_members.has(branch):
			for object: TrackedMesh in _branch_members[branch]:
				if not object.held: continue
				for made: Array in object.surfaces: entries.append([made[0], object.transform, made[2]])
		if entries.is_empty(): _branches.erase(branch)
		else: _branches[branch] = [branch, _held_list, entries]
	_groups = _branches.values()   # Earlier frames may still be using the old array.
	_changed_branches.clear()

func _animate(object: TrackedMesh, mi: MeshInstance3D) -> void:
	var rig := object.rig
	if rig != null and is_instance_valid(rig.skeleton):
		if rig.snapshot != _snapshot_number:
			rig.matrices = PtScene.skin_matrices(rig.skeleton, rig.binds)
			rig.snapshot = _snapshot_number
		# Each mesh can have missed different updates while hidden.
		if rig.matrices != object.pose:
			object.pose = rig.matrices
			for id: int in object.skinned: _scene.bones(id, rig.matrices)
	if object.morphs != null:
		var values := PackedFloat32Array()
		for b in mi.get_blend_shape_count(): values.append(mi.get_blend_shape_value(b))
		if values == object.morphs: return
		var active := values.count(0.0) != values.size()
		var baked: ArrayMesh
		if active or object.skinned.size() != object.surfaces.size():
			baked = mi.bake_mesh_from_current_blend_shape_mix()
			if baked == null: return
		object.morphs = values
		for made: Array in object.surfaces:
			if object.skinned.has(made[0]):
				_scene.skin_pose(made[0], baked.surface_get_arrays(made[1])[Mesh.ARRAY_VERTEX] if active else PackedVector3Array())
			else:
				_scene.pose(made[0], baked.surface_get_arrays(made[1])[Mesh.ARRAY_VERTEX])

func _collect_lamps() -> void:
	_lamps.clear()
	for id: int in _lights.keys():
		var light: Variant = _lights[id]
		if not is_instance_valid(light):
			_lights.erase(id)
		elif light is OmniLight3D or light is SpotLight3D:
			_lamps.append(light)
	_lamps_changed = false

## PtScene.light_record's four rows, written together so the per-frame path
## need not allocate an Array and a PackedFloat32Array for each lamp.
func _light_records() -> PackedFloat32Array:
	if _lamps_changed: _collect_lamps()
	if _lamps.is_empty(): return PackedFloat32Array()
	var limit := mini(_lamps.size(), _effect.light_limit) if _effect != null else _lamps.size()
	var rows := PackedVector4Array()
	rows.resize(limit * 4)
	var at := 0
	# Only membership is cached. A moving or newly visible lamp can take
	# a place in this frame, in exactly the original order.
	for l in _lamps:
		if at == rows.size(): break
		if not is_instance_valid(l):
			_lamps_changed = true
			continue
		if not l.is_visible_in_tree() or l.light_energy <= 0.0 or l.light_negative: continue
		var transform := l.global_transform
		var p := transform.origin
		var gain := float(l.get_meta(_light_gain_meta, 1.0)) if _light_gain_meta != &"" else 1.0
		if not is_finite(gain) or gain <= 0.0: continue
		var colour := l.light_color.srgb_to_linear() * (l.light_energy * gain)
		var clearance := 0.05 if Contract.saved_shadow(l) else 0.5
		rows[at] = Vector4(p.x, p.y, p.z, maxf(l.light_size, light_size))
		var spot := l as SpotLight3D
		if spot != null:
			var direction := -transform.basis.z.normalized()
			rows[at + 1] = Vector4(colour.r, colour.g, colour.b, spot.spot_range)
			rows[at + 2] = Vector4(direction.x, direction.y, direction.z, cos(deg_to_rad(spot.spot_angle)))
			rows[at + 3] = Vector4(spot.spot_angle_attenuation, spot.spot_attenuation, clearance, l.light_specular)
		else:
			var omni := l as OmniLight3D
			rows[at + 1] = Vector4(colour.r, colour.g, colour.b, omni.omni_range)
			rows[at + 2] = Vector4(0.0, 0.0, 0.0, -2.0)
			rows[at + 3] = Vector4(1.0, omni.omni_attenuation, clearance, l.light_specular)
		at += 4
	if _lamps_changed: _collect_lamps()   # freed without a removal callback
	rows.resize(at)
	return rows.to_byte_array().to_float32_array()

func _sun_on() -> bool:
	return is_instance_valid(_sun) and _sun.is_visible_in_tree() and _sun.light_energy > 0.0 and not _sun.light_negative

func _frame() -> Dictionary:
	var sun_on := _sun_on()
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
	var glows := []
	for id: int in _glows:
		var object: TrackedMesh = _objects.get(id)
		if object == null or not object.node.is_visible_in_tree(): continue
		for glow: Array in _glows[id]: glows.append([glow[0], object.transform, glow[1], glow[2]])
	var values := {"glows": glows, "statics": [], "static_version": 0, "groups": _groups, "held_list": _held_list, "lights": _light_records(),
		"sun_direction": Vector4(toward.x, toward.y, toward.z, tan(_sun_radius)),
		"sun_color": Vector4(sun.r, sun.g, sun.b, 1.0 if sun_on else 0.0),
		"ambient": Vector4(ambient.r, ambient.g, ambient.b, 0.5), "fog": fog,
		"tuning": Vector4(1.0, 0.0, 0.5, _sun.light_specular if sun_on else 0.0),
		"sky_top": Vector4(ambient.r, ambient.g, ambient.b, reflections),
		"sky_horizon": Vector4(ambient.r, ambient.g, ambient.b, 1.0),
		"history": history, "samples": samples, "bounces": bounces, "view_flags": view_flags, "scale": resolution_scale, "filter_passes": filter_passes,
		"sky_image": null if sky is Color else _sky_image,
		"user": user, "textures": user_textures}
	if quality != "": values.merge(Quality.values(quality), true)
	return values
