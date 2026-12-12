extends RefCounted
## The main-thread side of the traced scene: turns meshes, materials, textures
## and lights into what pt_effect.gd submits. Surfaces and texture layers are
## shared and counted, so a game asks for what it shows and releases what went.
##
##   var id := scene.surface(key, mesh, 0, look)    # same key: the same id, one more user
##   ...
##   effect.submit(scene.take_ops(), [[id, node.global_transform, Effect.RAY_GEOMETRY]], frame)
##   scene.release(id)
##
## A look is a Dictionary, every key optional:
##   native (bool)                      keeps the texture at its own size, on a sheet (the
##                                      effect's setup needs "sheets"): pixel art on cards
##   texture (Texture2D), tint (linear Color), cutoff (0 = opaque)
##   roughness, f0, metallic            finish of reflections and highlights
##   emission (linear Color), emission_energy, emission_texture
##   uv_scale, uv_offset (Vector2)      or world_uv (bool) with world_size, metres a repeat
##   normal_texture, finish_texture     normal map; green roughness, blue metallic
##   normal_scale (default 1)           strength of the normal map
##   emission_multiply                  emission texture times colour, not plus
##   glass                              refractive index (1.5 glass, 1.33 water, 0 a
##                                      flat pane); tint is then the share of light
##                                      left after a metre (a pane: after passing).
##                                      Its instances take the mask Effect.RAY_GLASS
##   gives_light                        its emission lights the scene as a lamp does (far
##                                      less noise): name it in the frame's "glows" too
##   cull_back (default true)           as the raster draws it
##   vertex_colours                     1: the mesh's vertex colours tint it, 2: and are
##                                      sRGB. Their mean does: only bounces and mirrors
##                                      look, the raster draws the surface itself
##   words                              two ints for the game's hooks (Slot.more.zw)
##   flags                              further Effect.SURFACE_* bits
##
## Origin: Demiurges' ELPathTracing, rewritten. Apache-2.0.

const Effect := preload("pt_effect.gd")
const Contract := preload("pt_contract.gd")

var _effect: Effect
var _ops := []
var _next_id := 1
var _ids := {}      # key -> id
var _keys := {}     # id -> key
var _users := {}    # id -> users
var _held := {}     # id -> [texture layers]
var _shades := {}   # id -> the mean of its vertex colours (as stored), if it has any
var _glowing := {}  # ids that give light
var _layers := {}          # [texture, revision, on sheet, linear mips] -> [layer, has alpha]
var _layer_textures := {}  # layer -> key in _layers
var _layer_users := {}     # layer -> users
var _next_layer := 0
var _free_layers: Array[int] = []
var _next_sheet := 0
var _free_sheets: Array[int] = []
var _sheet_codes := {}     # layer (from effect.layers on) -> what the shader takes for it
var _layers_warned := false
# Mesh instance id -> {version, surface: arrays}. Reading a mesh back stalls the frame,
# so this outlives the scene: tracing switched off and on again reads nothing.
static var _arrays_cache := {}
static var _mesh_version := 0
static var _arrays_sweep := 256   # how many meshes it may hold before the freed ones go
static var _average_cache := {}
static var _finish_cache := {}
static var _texture_revisions := {}
static var _texture_sweep := 256

func _init(effect: Effect) -> void:
	_effect = effect

## This frame's changes, for Effect.submit.
func take_ops() -> Array:
	var ops := _ops
	_ops = []
	return ops

## Forgets everything; call Effect.queue_reset as well.
func clear() -> void:
	_ops = []
	_ids.clear()
	_keys.clear()
	_users.clear()
	_held.clear()
	_shades.clear()
	_glowing.clear()
	_layers.clear()
	_layer_textures.clear()
	_layer_users.clear()
	_next_layer = 0
	_free_layers.clear()
	_next_sheet = 0
	_free_sheets.clear()
	_sheet_codes.clear()

func surface_count() -> int:
	return _users.size()

func layer_count() -> int:
	return _layer_users.size()

# -- surfaces -------------------------------------------------------------------

## A mesh surface with a look: its id, or -1 when it holds no triangles.
## `dynamic`: it will be posed or skinned, so its key must be its own.
func surface(key: String, mesh: Mesh, index: int, look: Dictionary, dynamic := false) -> int:
	if _ids.has(key): return _share(key)
	var arrays := _arrays(mesh, index)
	if arrays.is_empty(): return -1
	return _define(key, arrays, look, dynamic)

## The same for arrays made by read_arrays.
func geometry(key: String, arrays: Dictionary, look: Dictionary, dynamic := false) -> int:
	if _ids.has(key): return _share(key)
	if arrays.is_empty(): return -1
	return _define(key, arrays, look, dynamic)

## Copies of a mesh surface at `places` as one surface, traced at the identity.
## Each traced object costs the processor time every frame: many small ones that
## stay put (the grass of a MultiMesh, the walls of a room) are far cheaper so.
## It holds the triangles once for each copy, so it is not for large meshes.
func merged(key: String, mesh: Mesh, index: int, look: Dictionary, places: Array[Transform3D]) -> int:
	if _ids.has(key): return _share(key)
	var arrays := _arrays(mesh, index)
	if arrays.is_empty() or places.is_empty(): return -1
	return _define(key, merge(arrays, places), look, false)

## read_arrays' result many times over, in one.
static func merge(arrays: Dictionary, places: Array[Transform3D]) -> Dictionary:
	var vertices: PackedVector3Array = (arrays.positions as PackedByteArray).to_vector3_array()
	var vertex_uv: PackedVector2Array = (arrays.uv as PackedByteArray).to_vector2_array()
	var corners := PackedVector3Array()
	var corner_uv := PackedVector2Array()
	for i in (arrays.index as PackedByteArray).to_int32_array():
		corners.append(vertices[i])
		corner_uv.append(vertex_uv[i])
	# (a mirrored copy's triangles the other way round, as its faces are)
	var turned := PackedVector3Array()
	var turned_uv := PackedVector2Array()
	var positions := PackedVector3Array()
	var uv := PackedVector2Array()
	var source: AABB = arrays.box
	var box := places[0] * source
	for place in places:
		box = box.merge(place * source)
		if place.basis.determinant() >= 0.0:
			positions.append_array(place * corners)
			uv.append_array(corner_uv)
			continue
		if turned.is_empty():
			turned = corners.duplicate()
			turned_uv = corner_uv.duplicate()
			turned.reverse()
			turned_uv.reverse()
		positions.append_array(place * turned)
		uv.append_array(turned_uv)
	var result := {"positions": positions.to_byte_array(), "vertices": positions.size(), "index": PackedInt32Array(range(positions.size())).to_byte_array(),
		"uv": uv.to_byte_array(), "box": box}
	if arrays.has("colour"): result["colour"] = arrays.colour
	return result

func release(id: int, removed_blocker := false) -> void:
	if not _users.has(id): return
	_users[id] -= 1
	if _users[id] > 0:
		# The slot remains live, so no free operation will mark the
		# removed instance's old shadow for a shorter history.
		if removed_blocker: stir(id)
		return
	_users.erase(id)
	if _keys.has(id):
		_ids.erase(_keys[id])
		_keys.erase(id)
	for layer: int in _held.get(id, []): _release_layer(layer)
	_held.erase(id)
	_shades.erase(id)
	_glowing.erase(id)
	_ops.append(["free", id])

## Stop offering an animated surface under its original material key.
## Existing shared instances must first be collected with their new looks.
func make_private(id: int) -> bool:
	if _users.get(id, 0) != 1: return false
	if _keys.has(id):
		_ids.erase(_keys[id])
		_keys.erase(id)
	return true

## Sprite atlas scale and offset in the same order as record().
func set_uv(id: int, uv: Vector4) -> void:
	_ops.append(["uv", id, PackedVector4Array([uv]).to_byte_array()])

## (It cannot begin or stop to give light: its surface() decides that.)
func set_look(id: int, look: Dictionary) -> void:
	if not _users.has(id): return
	if look.get("gives_light", false) != _glowing.has(id): look = look.merged({"gives_light": _glowing.has(id)}, true)
	var before: Array = _held.get(id, [])
	if before.size() > 1 and ((_next_layer >= _effect.layers and _free_layers.is_empty()) \
			or (_effect.sheets > 0 and _next_sheet >= _effect.sheets and _free_sheets.is_empty())):
		before = _recycle_order(before, look)
	var made := _material(look, _shades.get(id, Color.WHITE), before)
	_held[id] = made[1]
	for layer: int in before: _release_layer(layer)
	_ops.append(["material", id, made[0]])

## New vertex positions (morphs, cloth, anything posed on the CPU).
func pose(id: int, positions: PackedVector3Array) -> void:
	_ops.append(["pose", id, positions.to_byte_array()])

## Reconsider a moving shadow without changing the surface geometry.
func stir(id: int) -> void:
	_ops.append(["stir", id])

## Skins a dynamic surface on the GPU from then on. `binds`: how many matrices
## each bones() call brings. False when the mesh surface holds no weights.
func skin(id: int, mesh: Mesh, index: int, binds: int) -> bool:
	var arrays := _arrays(mesh, index)
	if arrays.has("bones"):
		# Pack once per mesh surface. Instances share weights, even when their
		# skeletons move independently. Keep only the upload bytes in the cache.
		arrays["skin"] = _pack_skin(arrays)
		arrays.erase("bones")
		arrays.erase("weights")
	if not arrays.has("skin") or arrays.skin.is_empty(): return false
	_ops.append(["skin", id, arrays.skin[0], arrays.skin[1], binds, arrays.skin[2]])
	return true

static func _pack_skin(arrays: Dictionary) -> Array:
	var vertices: int = arrays.vertices
	var bones: PackedInt32Array = arrays.bones
	var weights: PackedFloat32Array = arrays.weights
	if vertices == 0 or weights.size() != bones.size(): return []
	if bones.size() != vertices * 4 and bones.size() != vertices * 8: return []
	# The token identifies this immutable version of one mesh surface.
	# After mesh.changed, the next upload gets a different token.
	return [bones.to_byte_array(), weights.to_byte_array(), RefCounted.new()]

func bones(id: int, matrices: PackedByteArray) -> void:
	_ops.append(["bones", id, matrices])

## Blend shape positions in mesh space, before the bone matrices are applied.
func skin_pose(id: int, positions: PackedVector3Array) -> void:
	_ops.append(["skin_pose", id, positions.to_byte_array()])

## The matrices bones() takes, for a skinned MeshInstance3D drawn at its own
## global_transform (as Godot skins). `binds` from skin_binds.
static func skin_matrices(skeleton: Skeleton3D, binds: Array) -> PackedByteArray:
	var rows := PackedVector4Array()
	rows.resize(binds.size() * 3)
	var at := 0
	for bind: Array in binds:
		var t: Transform3D = skeleton.get_bone_global_pose(bind[0]) * (bind[1] as Transform3D) if bind[0] >= 0 else Transform3D.IDENTITY
		var b := t.basis
		var o := t.origin
		var x := b.x
		var y := b.y
		var z := b.z
		rows[at] = Vector4(x.x, y.x, z.x, o.x)
		rows[at + 1] = Vector4(x.y, y.y, z.y, o.y)
		rows[at + 2] = Vector4(x.z, y.z, z.z, o.z)
		at += 3
	return rows.to_byte_array()

## [bone, bind pose] of every bind of a skinned mesh.
static func skin_binds(mi: MeshInstance3D, skeleton: Skeleton3D) -> Array:
	var skin_ := mi.skin
	if skin_ == null and mi.get_skin_reference() != null: skin_ = mi.get_skin_reference().get_skin()
	var binds := []
	if skin_ == null: return binds
	for b in skin_.get_bind_count():
		var bone := skin_.get_bind_bone(b)
		if bone < 0: bone = skeleton.find_bone(skin_.get_bind_name(b))
		binds.append([bone, skin_.get_bind_pose(b)])
	return binds

func _share(key: String) -> int:
	var id: int = _ids[key]
	_users[id] += 1
	return id

func _define(key: String, arrays: Dictionary, look: Dictionary, dynamic: bool) -> int:
	var id := _next_id
	_next_id += 1
	_ops.append(["define", id, arrays.positions, arrays.vertices, arrays.index, arrays.uv, dynamic, AABB() if dynamic else arrays.get("box", AABB())])
	_ids[key] = id
	_keys[id] = key
	_users[id] = 1
	if arrays.has("colour"): _shades[id] = arrays.colour
	var made := _material(look, _shades.get(id, Color.WHITE))
	_ops.append(["material", id, made[0]])
	_held[id] = made[1]
	if look.get("gives_light", false):
		_glowing[id] = true
		if dynamic:
			# The current corners determine the light on the GPU. A table
			# built from the rest pose would have the wrong probabilities.
			_ops.append(["glow", id, PackedByteArray(), 0.0, AABB()])
		else:
			if not arrays.has("glow"): arrays["glow"] = glow_table(arrays)
			var glow: Array = arrays.glow
			_ops.append(["glow", id, glow[0], glow[1], glow[2]])
	return id

static func _cached_mesh(mesh: Mesh) -> Dictionary:
	var id := mesh.get_instance_id()
	if not _arrays_cache.has(id):
		if _arrays_cache.size() >= _arrays_sweep:
			for known: int in _arrays_cache.keys():
				if not is_instance_id_valid(known): _arrays_cache.erase(known)
			_arrays_sweep = maxi(256, _arrays_cache.size() * 2)
		_mesh_version += 1
		_arrays_cache[id] = {"version": _mesh_version}
		mesh.changed.connect(_forget.bind(id), CONNECT_ONE_SHOT)
	return _arrays_cache[id]

## All surfaces of a mesh share a version. An in-place change retires
## that version even if another instance immediately reads the new mesh.
static func mesh_version(mesh: Mesh) -> int:
	return _cached_mesh(mesh).version

static func _arrays(mesh: Mesh, index: int) -> Dictionary:
	var surfaces := _cached_mesh(mesh)
	if not surfaces.has(index): surfaces[index] = read_arrays(mesh, index)
	return surfaces[index]

## Whether surface() takes this mesh without reading it back from the graphics
## card, which stalls the frame: a game can put the others off, a few a frame.
static func is_read(mesh: Mesh, index: int) -> bool:
	return (_arrays_cache.get(mesh.get_instance_id(), {}) as Dictionary).has(index)

static func _forget(mesh_id: int) -> void:
	_arrays_cache.erase(mesh_id)

static func primitive(mesh: Mesh, index: int) -> int:
	return (mesh as ArrayMesh).surface_get_primitive_type(index) if mesh is ArrayMesh else Mesh.PRIMITIVE_TRIANGLES

## A triangle surface's arrays as bytes (a skinned one's bones and weights too), or {}.
static func read_arrays(mesh: Mesh, index: int) -> Dictionary:
	if index >= mesh.get_surface_count() or primitive(mesh, index) != Mesh.PRIMITIVE_TRIANGLES: return {}
	var arrays := mesh.surface_get_arrays(index)
	if arrays.is_empty() or arrays[Mesh.ARRAY_VERTEX] == null: return {}
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
	if indices.is_empty():
		indices.resize(vertices.size() - vertices.size() % 3)
		for i in indices.size(): indices[i] = i
	var uv: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV] if arrays[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
	if uv.size() != vertices.size(): uv.resize(vertices.size())
	if vertices.is_empty() or indices.is_empty(): return {}
	var result := {"positions": vertices.to_byte_array(), "vertices": vertices.size(), "index": indices.to_byte_array(), "uv": uv.to_byte_array(), "box": mesh.get_aabb()}
	if arrays[Mesh.ARRAY_COLOR] != null and not (arrays[Mesh.ARRAY_COLOR] as PackedColorArray).is_empty():
		var colours: PackedColorArray = arrays[Mesh.ARRAY_COLOR]
		var step := maxi(colours.size() / 256, 1)
		var sum := Color(0, 0, 0, 0)
		var seen := 0
		for i in range(0, colours.size(), step):
			sum += colours[i]
			seen += 1
		result["colour"] = Color(sum / seen, 1.0)
	if arrays[Mesh.ARRAY_BONES] != null and arrays[Mesh.ARRAY_WEIGHTS] != null:
		result["bones"] = arrays[Mesh.ARRAY_BONES]
		result["weights"] = arrays[Mesh.ARRAY_WEIGHTS]
	return result

## For geometry that gives light: [alias table, area, bounds]. The table picks
## a triangle by its area (Vose's method: a share to keep the one picked, and
## the one to take instead).
static func glow_table(arrays: Dictionary) -> Array:
	var vertices: PackedVector3Array = (arrays.positions as PackedByteArray).to_vector3_array()
	var index: PackedInt32Array = (arrays.index as PackedByteArray).to_int32_array()
	var count := index.size() / 3
	var areas := PackedFloat32Array()
	var total := 0.0
	var bounds := AABB(vertices[index[0]], Vector3.ZERO)
	for t in count:
		var a := vertices[index[t * 3]]
		var b := vertices[index[t * 3 + 1]]
		var c := vertices[index[t * 3 + 2]]
		bounds = bounds.expand(a).expand(b).expand(c)
		areas.append((b - a).cross(c - a).length() * 0.5)
		total += areas[t]
	var table := PackedFloat32Array()
	table.resize(count * 2)
	var under := []
	var over := []
	for t in count:
		areas[t] = areas[t] * count / maxf(total, 1e-12)
		table[t * 2] = 1.0
		table[t * 2 + 1] = t
		if areas[t] < 1.0: under.append(t)
		else: over.append(t)
	while not under.is_empty() and not over.is_empty():
		var small: int = under.pop_back()
		var large: int = over.back()
		table[small * 2] = areas[small]
		table[small * 2 + 1] = large
		areas[large] -= 1.0 - areas[small]
		if areas[large] < 1.0: under.append(over.pop_back())
	return [table.to_byte_array(), total, bounds]

## How far a glowing surface is worth lighting from: where it gives `least`.
static func glow_reach(radiance: Color, area: float, least := 0.01) -> float:
	return clampf(sqrt(radiance.get_luminance() * area / (PI * least)), 1.0, 60.0)

# -- looks ----------------------------------------------------------------------

## The look of a StandardMaterial3D / ORMMaterial3D, as authored (also while
## pt_contract.gd has its finish set aside).
static func look_of(material: BaseMaterial3D) -> Dictionary:
	if material == null: return {}
	# ORM supplies roughness and metallic directly and leaves specular at 0.5.
	var finish: Array = material.get_meta("pt_tagged", [1.0, 1.0, 0.5] if material is ORMMaterial3D
		else [material.roughness, material.metallic, material.metallic_specular])
	# Forward+ squares the specular control when converting it to dielectric F0.
	var specular := float(finish[2])
	var look := {"texture": material.albedo_texture, "tint": material.albedo_color.srgb_to_linear(),
		"roughness": finish[0], "metallic": finish[1], "f0": 0.16 * specular * specular,
		"uv_scale": Vector2(material.uv1_scale.x, material.uv1_scale.y), "uv_offset": Vector2(material.uv1_offset.x, material.uv1_offset.y),
		"cull_back": material.cull_mode == BaseMaterial3D.CULL_BACK}
	if material.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
		# Raster tests texture alpha * material alpha. Store the equivalent
		# texture-only threshold, reserving 2 for a fully clipped surface.
		var threshold := material.alpha_scissor_threshold
		var opacity := material.albedo_color.a
		if threshold > 0.0:
			look["cutoff"] = 2.0 if opacity < threshold else threshold / opacity
	if material.vertex_color_use_as_albedo: look["vertex_colours"] = 2 if material.vertex_color_is_srgb else 1
	if not material.texture_repeat: look["flags"] = Effect.SURFACE_CLAMP_UV
	if material.normal_enabled and material.normal_texture != null:
		look["normal_texture"] = material.normal_texture
		look["normal_scale"] = material.normal_scale
	var finished := finish_texture(material)
	if finished != null: look["finish_texture"] = finished
	if Contract.is_glass(material):
		# The first scan precedes the contract. Transparent refraction gets
		# the same index here as when the contract tags it and draws it black.
		var colour: Color = (material.get_meta("pt_glass_look", [material.albedo_color])[0] as Color).srgb_to_linear()
		look["glass"] = float(material.get_meta("pt_glass", 1.5))
		look["tint"] = Color.WHITE.lerp(colour, clampf(colour.a * 2.0, 0.0, 1.0))
		look["texture"] = null
		look.erase("cutoff")
	if material.has_meta("pt_native"): look["native"] = true
	# (Godot's missing emission texture is black: multiplied with it, nothing glows.)
	var times := material.emission_operator == BaseMaterial3D.EMISSION_OP_MULTIPLY
	if material.emission_enabled and not (times and material.emission_texture == null):
		look["emission_multiply"] = times
		look["emission"] = material.emission.srgb_to_linear()
		look["emission_energy"] = material.emission_energy_multiplier
		look["emission_texture"] = material.emission_texture
	return look

## [80-byte record, texture layers it holds].
func _material(look: Dictionary, shade := Color.WHITE, before := []) -> Array:
	var flags := int(look.get("flags", 0))
	if look.get("emission_multiply", false): flags |= Effect.SURFACE_EMISSION_MULTIPLY
	if look.get("cull_back", true): flags |= Effect.SURFACE_PRIMARY_CULL_BACK
	var world_uv: bool = look.get("world_uv", false)
	if world_uv: flags |= Effect.SURFACE_WORLD_UV
	flags |= clampi(int(round(clampf(float(look.get("roughness", 0.85)), 0.02, 1.0) * 255.0)), 1, 255) << 24
	var f0 := clampf(float(look.get("f0", 0.04)), 0.0, 1.0)
	# Keep faint glints below 1/255 without changing raw game records.
	if _effect.perceptual_f0: f0 = sqrt(f0)
	flags |= roundi(f0 * 255.0) << 12
	flags |= clampi(int(round(float(look.get("metallic", 0.0)) * 7.0)), 0, 7) << 21
	var held := []
	var texture: Texture2D = look.get("texture")
	var native: bool = look.get("native", false)
	var emission_texture: Texture2D = look.get("emission_texture")
	var prepared: Image
	if look.has("_emission_image"):
		var saved: Array = look["_emission_image"]
		look.erase("_emission_image")
		if emission_texture != null and saved[0] == emission_texture.get_instance_id() and saved[1] == _texture_revision(emission_texture):
			prepared = saved[2]
	var filtered := _colour_mips(look)
	var albedo := _layer(texture, native, before, prepared if texture == emission_texture else null, filtered)
	if albedo[0] >= 0: held.append(albedo[0])
	var tint: Color = look.get("tint", Color.WHITE)
	var coloured := int(look.get("vertex_colours", 0))
	if coloured > 0: tint *= shade.srgb_to_linear() if coloured == 2 else shade
	if albedo[0] < 0 and texture != null:
		var flat := average(texture)
		tint = Color(tint.r * flat.r, tint.g * flat.g, tint.b * flat.b)
	var cutoff := float(look.get("cutoff", 0.0))
	if cutoff > 1.0 or (cutoff > 0.0 and albedo[1]): flags |= Effect.SURFACE_ALPHA
	var emission: Color = look.get("emission", Color.BLACK)
	var energy := float(look.get("emission_energy", 0.0))
	var emission_layer := -1
	if energy > 0.0 and (emission.r + emission.g + emission.b > 0.0 or emission_texture != null):
		flags |= Effect.SURFACE_EMISSION
		var glow := _layer(emission_texture, native, before, prepared, filtered)
		if glow[0] >= 0:
			held.append(glow[0])
			emission_layer = glow[0]
		elif emission_texture != null:
			var mean := average(emission_texture)
			if flags & Effect.SURFACE_EMISSION_MULTIPLY:
				emission = Color(emission.r * mean.r, emission.g * mean.g, emission.b * mean.b)
				flags &= ~Effect.SURFACE_EMISSION_MULTIPLY
			else:
				emission += mean
	var scale: Vector2 = look.get("uv_scale", Vector2.ONE)
	var offset: Vector2 = look.get("uv_offset", Vector2.ZERO)
	var uv := Vector4(scale.x, scale.y, float(look.get("world_size", 1.0)), 0.0) if world_uv else Vector4(scale.x, scale.y, offset.x, offset.y)
	if look.get("gives_light", false): flags |= Effect.SURFACE_LIGHT_EMITTER
	if look.has("glass"):
		flags |= Effect.SURFACE_GLASS
		cutoff = float(look.glass)
		if cutoff <= 1.0: flags |= Effect.SURFACE_THIN
	var more := PackedInt32Array([-1, -1, 0, 0])
	var strength := float(look.get("normal_scale", 1.0))
	for i in 2:
		if i == 1 and (strength == 0.0 or not is_finite(strength)): continue
		var map := _layer(look.get(["finish_texture", "normal_texture"][i]), false, before)
		if map[0] < 0: continue
		held.append(map[0])
		more[i] = map[0]
		if i == 1 and strength != 1.0:
			# A plain layer number retains its original strength of one.
			more[i] |= roundi((clampf(strength, -16.0, 16.0) - 1.0) * 1024.0) << 16
	var words: Array = look.get("words", [])
	for i in mini(words.size(), 2): more[2 + i] = words[i]
	return [record(_sheet_codes.get(albedo[0], albedo[0]), _sheet_codes.get(emission_layer, emission_layer), flags, tint, cutoff, emission, energy, uv, more), held]

## A slot record as pt_shaders.gd reads it (struct Slot).
static func record(layer: int, emission_layer: int, flags: int, tint: Color, cutoff: float, emission: Color, energy: float, uv: Vector4, more := PackedInt32Array([-1, -1, 0, 0])) -> PackedByteArray:
	var bytes := PackedInt32Array([0, layer, flags, emission_layer]).to_byte_array()
	bytes.append_array(PackedFloat32Array([tint.r, tint.g, tint.b, cutoff,
		emission.r, emission.g, emission.b, energy, uv.x, uv.y, uv.z, uv.w]).to_byte_array())
	bytes.append_array(more.to_byte_array())
	return bytes

## A material's roughness and metallic maps as one texture (green, blue); null
## when it has neither.
static func finish_texture(material: BaseMaterial3D) -> Texture2D:
	if material is ORMMaterial3D: return Contract.saved_orm(material)
	var rough := material.roughness_texture
	var metal := material.metallic_texture
	if rough == null and metal == null: return null
	var key := [rough.get_instance_id() if rough != null else 0, metal.get_instance_id() if metal != null else 0,
		material.roughness_texture_channel if rough != null else -1, material.metallic_texture_channel if metal != null else -1]
	var revision := _texture_revision(rough) + _texture_revision(metal)
	if _finish_cache.has(key) and _finish_cache[key][0] == revision: return _finish_cache[key][1]
	# Packed maps often supply both channels. Read and resize them once.
	var one := _finish_image(rough, Vector2i.ZERO)
	var size := one.get_size() if one != null else Vector2i.ZERO
	var two := one if rough == metal else _finish_image(metal, size)
	if one == null and two == null: return null
	if size == Vector2i.ZERO: size = two.get_size()
	var bytes := PackedByteArray()
	if one == null or two == null:
		# A missing map multiplies its material value by one. Fill the
		# constant channel natively instead of visiting every texel twice.
		var blank := Image.create(size.x, size.y, false, Image.FORMAT_RGB8)
		blank.fill(Color.GREEN if one == null else Color.BLUE)
		bytes = blank.get_data()
	else:
		bytes.resize(size.x * size.y * 3)
	if one != null: _write_channel(bytes, 1, one, material.roughness_texture_channel)
	if two != null: _write_channel(bytes, 2, two, material.metallic_texture_channel)
	var result := ImageTexture.create_from_image(Image.create_from_data(size.x, size.y, false, Image.FORMAT_RGB8, bytes))
	_finish_cache[key] = [revision, result]
	return result

static func _finish_image(texture: Texture2D, size: Vector2i) -> Image:
	if texture == null: return null
	var image := _plain(texture)
	if image == null: return null
	if size == Vector2i.ZERO: size = Vector2i(mini(image.get_width(), 256), mini(image.get_height(), 256))
	image.resize(size.x, size.y, Image.INTERPOLATE_BILINEAR)
	return image

## Copy from RGBA8 straight into the chosen RGB8 channel.
static func _write_channel(bytes: PackedByteArray, offset: int, image: Image, channel: int) -> void:
	var data := image.get_data()
	if channel == BaseMaterial3D.TEXTURE_CHANNEL_GRAYSCALE:
		for i in bytes.size() / 3:
			bytes[i * 3 + offset] = (data[i * 4] + data[i * 4 + 1] + data[i * 4 + 2]) / 3
	else:
		for i in bytes.size() / 3: bytes[i * 3 + offset] = data[i * 4 + channel]

## An environment's sky all round, for the frame's "sky_image"; null when it
## shows none. Slow (the GPU must finish it): call it when the sky changes.
static func sky_image(environment: Environment, width := 256) -> Image:
	if environment == null or environment.background_mode != Environment.BG_SKY or environment.sky == null: return null
	return RenderingServer.sky_bake_panorama(environment.sky.get_rid(), environment.background_energy_multiplier, false, Vector2i(width, width / 2))

## The mean radiance of such an image.
static func sky_mean(image: Image) -> Color:
	var sum := Color(0, 0, 0)
	var total := 0.0
	for y in 16:
		var share := sin((y + 0.5) / 16.0 * PI)
		for x in 32:
			sum += image.get_pixel((x * 2 + 1) * image.get_width() / 64, (y * 2 + 1) * image.get_height() / 32) * share
			total += share
	sum /= total
	sum.a = 1.0
	return sum

# -- textures -------------------------------------------------------------------

## Resources can change pixels without changing identity. Track edits without
## holding their sources alive or reading unchanged textures back from the GPU.
static func _texture_revision(texture: Texture2D) -> int:
	if texture == null: return 0
	var id := texture.get_instance_id()
	if not _texture_revisions.has(id):
		if _texture_revisions.size() >= _texture_sweep:
			for known: int in _texture_revisions.keys():
				if not is_instance_id_valid(known):
					_texture_revisions.erase(known)
					_average_cache.erase(known)
			for key: Array in _finish_cache.keys():
				if (key[0] and not _texture_revisions.has(key[0])) or (key[1] and not _texture_revisions.has(key[1])):
					_finish_cache.erase(key)
			_texture_sweep = maxi(256, _texture_revisions.size() * 2)
		_texture_revisions[id] = 0
		texture.changed.connect(_texture_changed.bind(id))
	return _texture_revisions[id]

static func _texture_changed(id: int) -> void:
	_texture_revisions[id] += 1
	_average_cache.erase(id)

## For the standard collector's material refresh. Each revision only goes up.
static func look_hash(look: Dictionary) -> int:
	return look.hash() + look_revision(look)

static func look_revision(look: Dictionary) -> int:
	var revision := _texture_revision(look.get("texture"))
	if look.has("emission_texture"): revision += _texture_revision(look.emission_texture)
	if look.has("finish_texture"): revision += _texture_revision(look.finish_texture)
	if look.has("normal_texture"): revision += _texture_revision(look.normal_texture)
	return revision

func _colour_mips(look: Dictionary) -> bool:
	# Masked cards sample their base level to avoid colour from rejected texels.
	return _effect.linear_mips and float(look.get("cutoff", 0.0)) <= 0.0 \
		and ((int(look.get("flags", 0)) & Effect.SURFACE_THIN) == 0 or look.has("glass"))

# _recycle takes from the back. Keep unchanged maps at the front so an
# albedo miss won't evict a normal or emission map we have yet to visit.
func _recycle_order(before: Array, look: Dictionary) -> Array:
	var keep := []
	var spare := []
	var native: bool = look.get("native", false)
	var filtered := _colour_mips(look)
	var emission: Texture2D = look.get("emission_texture") if float(look.get("emission_energy", 0.0)) > 0.0 else null
	for layer: int in before:
		var key: Array = _layer_textures[layer]
		var source: Texture2D = key[0]
		var colour: bool = source == look.get("texture") or source == emission
		var map: bool = source == look.get("normal_texture") or source == look.get("finish_texture")
		# Native colour maps may have fallen back to regular layers.
		var needed: bool = (native and colour) if key[2] else ((map and not key[3]) or (colour and key[3] == filtered))
		if needed and key[1] == _texture_revision(source): keep.append(layer)
		else: spare.append(layer)
	keep.append_array(spare)
	return keep

# At capacity a replacement can reuse its own old slots. Only surrender the
# old references on a miss so unchanged maps need no new upload.
func _recycle(before: Array, sheet: bool) -> void:
	for i in range(before.size() - 1, -1, -1):
		var layer: int = before[i]
		if _sheet_codes.has(layer) != sheet: continue
		before.remove_at(i)
		_release_layer(layer)
		if not _layer_users.has(layer): return

## The texture-array layer of a texture (uploaded on first use) and whether its
## alpha cuts: [layer (-1 none), alpha]. The caller holds one use of the layer.
func _layer(texture: Texture2D, native := false, before := [], prepared: Image = null, filtered := false) -> Array:
	if texture == null: return [-1, false]
	# Only albedo and emission accept sheet codes. The same image used as
	# a normal or finish map must still address an ordinary array layer.
	var sheet := native and _effect.sheets > 0
	var key := [texture, _texture_revision(texture), sheet, filtered and not sheet]
	if key[2] and not _layers.has(key):
		var fits := maxi(texture.get_width(), texture.get_height()) <= _effect.sheet_size
		if fits and _free_sheets.is_empty() and _next_sheet >= _effect.sheets: _recycle(before, true)
		key[2] = fits and (not _free_sheets.is_empty() or _next_sheet < _effect.sheets)
		if not key[2]: key[3] = filtered
	if _layers.has(key):
		var known: Array = _layers[key]
		if known[0] >= 0: _layer_users[known[0]] = int(_layer_users.get(known[0], 0)) + 1
		return known
	# Don't read back and scan a map that cannot be uploaded. Flat fallback
	# colours use average()'s cache and have no alpha texture to test.
	if not key[2] and _free_layers.is_empty() and _next_layer >= _effect.layers:
		_recycle(before, false)
		if _free_layers.is_empty():
			# One image can serve as both colour and data. If a separate
			# layer won't fit, share the unmodified chain for both roles.
			if _effect.linear_mips:
				var other := [texture, key[1], false, not filtered]
				if _layers.has(other):
					var existing: Array = _layers[other]
					var index: int = existing[0]
					if not filtered:
						var raw := _plain(texture)
						if raw == null: return [-1, false]
						_upload_layer(index, raw, false, existing[1])
						_layers.erase(other)
						_layers[key] = existing
						_layer_textures[index] = key
					_layer_users[index] += 1
					return existing
			if not _layers_warned:
				_layers_warned = true
				push_warning("Path tracing: more than %d textures; the rest are traced in their average colour" % _effect.layers)
			return [-1, false]
	var image := prepared if prepared != null else _plain(texture)
	if image == null: return [-1, false]
	var alpha := image.detect_alpha() != Image.ALPHA_NONE
	var layer: int
	if key[2]:
		layer = _sheet(image)
		# A texture may report a different size from its backing image.
		if layer < 0: return _layer(texture, false, before, image, filtered)
	else:
		if not _free_layers.is_empty(): layer = _free_layers.pop_back()
		else:
			layer = _next_layer
			_next_layer += 1
		_upload_layer(layer, image, filtered, alpha)
	_layers[key] = [layer, alpha]
	_layer_textures[layer] = key
	_layer_users[layer] = 1
	return [layer, alpha]

func _upload_layer(layer: int, image: Image, filtered: bool, alpha: bool) -> void:
	var side := _effect.layer_size
	var width := image.get_width()
	var ratio := width / side if side > 0 else 0
	# Exact halvings match Godot's box-filtered mip footprints. Start
	# from level zero, never from potentially custom or stale lower mips.
	if not alpha and not _effect.nearest_texels and width == image.get_height() \
			and ratio > 1 and width == side * ratio and nearest_po2(ratio) == ratio:
		while ratio > 1:
			image.shrink_x2()
			ratio >>= 1
	else:
		image.resize(side, side, Image.INTERPOLATE_NEAREST if _effect.nearest_texels else Image.INTERPOLATE_LANCZOS)
	image.generate_mipmaps()
	_effect.queue_layer(layer, image.get_data(), filtered)

## Puts an image on a sheet of its own; -1 where it does not fit or none is left.
func _sheet(image: Image) -> int:
	var size := image.get_size()
	if maxi(size.x, size.y) > _effect.sheet_size: return -1
	var sheet := -1
	if not _free_sheets.is_empty(): sheet = _free_sheets.pop_back()
	elif _next_sheet < _effect.sheets:
		sheet = _next_sheet
		_next_sheet += 1
	if sheet < 0: return -1
	var whole := Image.create(_effect.sheet_size, _effect.sheet_size, false, Image.FORMAT_RGBA8)
	whole.blit_rect(image, Rect2i(Vector2i.ZERO, size), Vector2i.ZERO)
	_effect.queue_sheet(sheet, whole.get_data())
	var code := sheet | (size.x - 1) << 8 | (size.y - 1) << 20
	_sheet_codes[_effect.layers + sheet] = code - 0x80000000   # bit 31 set, as a signed number
	return _effect.layers + sheet

func _release_layer(layer: int) -> void:
	if not _layer_users.has(layer): return
	_layer_users[layer] -= 1
	if _layer_users[layer] > 0: return
	_layer_users.erase(layer)
	_layers.erase(_layer_textures.get(layer))
	_layer_textures.erase(layer)
	if _sheet_codes.erase(layer): _free_sheets.append(layer - _effect.layers)
	else: _free_layers.append(layer)

static func _plain(texture: Texture2D) -> Image:
	var image := texture.get_image()
	if image == null: return null
	image = image.duplicate()
	if image.is_compressed(): image.decompress()
	image.clear_mipmaps()
	image.convert(Image.FORMAT_RGBA8)
	return image

## Sample the base level in linear light. A bilinear resize to 1x1 only
## sees the middle texels, which can miss a whole luminous border.
## Reassign unused samples on narrow maps to the long axis. This visits
## every texel up to 256 pixels and bounds the cost on larger textures.
static func linear_mean(image: Image) -> Color:
	if image.is_empty(): return Color.WHITE
	var size := image.get_size()
	var cols := mini(maxi(16, 256 / size.y), size.x)
	var rows := mini(maxi(16, 256 / size.x), size.y)
	var sum := Color(0, 0, 0, 0)
	var rng := RandomNumberGenerator.new()
	rng.seed = 1234
	for y in rows:
		for x in cols:
			# Jitter the grid so repeating tiles don't all get sampled at
			# the same point. Use integer arithmetic to stay in bounds.
			var bits := rng.randi()
			var u := ((x * 256 + (bits & 255)) * size.x) / (cols * 256)
			var v := ((y * 256 + ((bits >> 8) & 255)) * size.y) / (rows * 256)
			sum += image.get_pixel(u, v).srgb_to_linear()
	sum /= float(cols * rows)
	sum.a = 1.0
	return sum

## A texture's average colour in linear light. During lamp selection keep
## the first readback on the tracer's short-lived look until surface()
## uploads it. The shared cache holds colours only.
static func average(texture: Texture2D, lamp: Variant = null) -> Color:
	var id := texture.get_instance_id()
	if _average_cache.has(id): return _average_cache[id]
	var revision := _texture_revision(texture)
	var image := _plain(texture)
	var result := linear_mean(image) if image != null else Color.WHITE
	if lamp != null and image != null: lamp["_emission_image"] = [id, revision, image]
	_average_cache[id] = result
	return result

# -- lights ---------------------------------------------------------------------

## An OmniLight3D or SpotLight3D as 16 floats (pt_shaders.gd, Lights).
##   colour     linear, times energy
##   extent     soft-shadow radius
##   clearance  shadow rays stop at a sphere around the centre with radius
##              max(extent, abs(clearance)); negative: the viewer's own
##              light, which the viewer's own body does not block
##   specular   highlight strength; negative: its fixture is traced geometry
##              (no sphere in mirrors, no highlight)
static func light_record(light: Light3D, colour: Color, extent: float, clearance: float, specular: float) -> Array:
	var at := light.global_position
	var spot := light as SpotLight3D
	if spot != null:
		var direction := -spot.global_transform.basis.z.normalized()
		return [at.x, at.y, at.z, extent, colour.r, colour.g, colour.b, spot.spot_range,
			direction.x, direction.y, direction.z, cos(deg_to_rad(spot.spot_angle)),
			spot.spot_angle_attenuation, spot.spot_attenuation, clearance, specular]
	var omni := light as OmniLight3D
	return [at.x, at.y, at.z, extent, colour.r, colour.g, colour.b, omni.omni_range,
		0.0, 0.0, 0.0, -2.0,
		1.0, omni.omni_attenuation, clearance, specular]

## A one-sided glowing rectangle facing its +Z, `size` metres: `radiance` linear.
static func rect_record(place: Transform3D, size: Vector2, radiance: Color, reach: float, specular: float) -> Array:
	var u := place.basis.x.normalized() * size.x * 0.5
	var v := place.basis.y.normalized() * size.y * 0.5
	var at := place.origin
	# The sampler rejects lights behind the receiver plane using this
	# radius. Enclose all four corners, including on a skewed basis.
	var radius := sqrt(maxf((u + v).length_squared(), (u - v).length_squared()))
	# The grid and candidate test measure from the centre. The tagged
	# rectangle subtracts the radius for falloff at the sampled point.
	return [at.x, at.y, at.z, radius, radiance.r, radiance.g, radiance.b, maxf(0.0, reach) + radius,
		u.x, u.y, u.z, -3.25, v.x, v.y, v.z, specular]
