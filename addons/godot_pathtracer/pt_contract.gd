extends RefCounted
## The raster contract: while tracing, the raster must leave a surface's albedo
## plus emission in the colour buffer, because the tracer's composite relights
## exactly that. So the environment's ambient becomes white x1 and its fog is
## off (the composite adds it back), lights neither light nor cast shadows, and
## lit opaque StandardMaterial3Ds get roughness, metallic and specular 0, which
## also marks their pixels as traceable (pt_shaders.gd, "tagged").
##
## A game's own lit shaders must do the same: ALBEDO + EMISSION, ROUGHNESS 0,
## SPECULAR 0 while the contract holds.
##
## Effects that darken or light the raster (SSAO, SSIL, SDFGI, SSR, volumetric
## fog) would land in the albedo, so they are off too. LightmapGI and VoxelGI
## would as well: a game that has them must switch them off itself.
##
## Glass and water (a material with the meta "pt_glass", its refractive index,
## or refraction enabled) are drawn opaque and black, for the tracer to fill in.
## Anything else blended draws after the tracer and would glow in the white
## ambient: blended_light tints lit StandardMaterial3Ds for it. Otherwise give it
## lights of its own through keep_layers, or a shader of its own.
##
## One contract at a time for an environment and its materials. Materials and
## lights made by duplicate() meanwhile are put right along with their originals.
##
## undo() puts everything back. saved_* give the authored values meanwhile.
##
## Origin: written for a port of Demiurges' tracer. Apache-2.0.

var applied := false
## Visual layers the lights still light (blended things with light of their own).
var keep_layers := 0
## About the light (linear) blended things stand in; null leaves them be. Set it before apply().
var blended_light: Variant = null
const SCREEN_EFFECTS: Array[StringName] = [&"ssao_enabled", &"ssil_enabled", &"sdfgi_enabled", &"ssr_enabled", &"volumetric_fog_enabled"]
var _environment: Environment
var _neutral_orm: ImageTexture
var _saved := {}
var _lights := {}      # instance id -> Light3D
var _materials := {}   # instance id -> WeakRef: those freed meanwhile need not stay for this
var _geometry := {}    # geometry id -> material ids as registered, even if overrides change
var _material_users := {}
var _materials_sweep := 256

func apply(environment: Environment) -> void:
	if applied: return
	applied = true
	_environment = environment
	if environment == null: return
	_saved = {"source": environment.ambient_light_source, "color": environment.ambient_light_color,
		"energy": environment.ambient_light_energy, "fog": environment.fog_enabled,
		"reflected": environment.reflected_light_source}
	for effect: StringName in SCREEN_EFFECTS:
		_saved[effect] = environment.get(effect)
		environment.set(effect, false)
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color.WHITE
	environment.ambient_light_energy = 1.0
	environment.fog_enabled = false

func undo() -> void:
	if not applied: return
	applied = false
	if is_instance_valid(_environment) and not _saved.is_empty():
		_environment.ambient_light_source = _saved.source
		_environment.ambient_light_color = _saved.color
		_environment.ambient_light_energy = _saved.energy
		_environment.fog_enabled = _saved.fog
		_environment.reflected_light_source = _saved.reflected
		for effect: StringName in SCREEN_EFFECTS: _environment.set(effect, _saved[effect])
	_environment = null
	_saved = {}
	for light: Variant in _lights.values():
		if is_instance_valid(light): _restore(light)
	_lights.clear()
	for held: WeakRef in _materials.values():
		_restore_material(held)
	_materials.clear()
	_material_users.clear()
	_geometry.clear()

static func _restore_material(held: WeakRef) -> void:
	var base := held.get_ref() as BaseMaterial3D
	if base == null: return
	if base.has_meta("pt_blended"): _unblend(base)
	if not base.has_meta("pt_tagged"): return
	var finish: Array = base.get_meta("pt_tagged")
	# Restore only values still set by the contract. A game can edit
	# a shared material before requesting a refresh.
	if base is ORMMaterial3D and finish.size() == 5:
		if base.orm_texture == finish[4]: base.orm_texture = finish[3]
	else:
		if base.roughness == 0.0: base.roughness = finish[0]
		if base.metallic == 0.0: base.metallic = finish[1]
		if base.metallic_specular == 0.0: base.metallic_specular = finish[2]
	base.remove_meta("pt_tagged")
	if not base.has_meta("pt_glass_look"): return
	var glass: Array = base.get_meta("pt_glass_look")
	if base.albedo_color == Color.BLACK: base.albedo_color = glass[0]
	if base.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED: base.transparency = glass[1]
	if not base.refraction_enabled: base.refraction_enabled = glass[2]
	if glass.size() > 3 and glass[3] and base.get_meta("pt_glass", -1.0) == 1.5: base.remove_meta("pt_glass")
	base.remove_meta("pt_glass_look")

static func saved_orm(base: ORMMaterial3D) -> Texture2D:
	if base.has_meta("pt_tagged"):
		var finish: Array = base.get_meta("pt_tagged")
		if finish.size() == 5 and base.orm_texture == finish[4]: return finish[3]
	return base.orm_texture

## The ambient light as authored (linear), as Godot would work it out. sky_mean:
## the mean radiance of the environment's sky, where that gives the ambient
## (a Color; without it the ambient colour stands in).
func saved_ambient(environment: Environment, sky_mean: Variant = null) -> Color:
	var colour: Color = _saved.get("color", environment.ambient_light_color)
	colour = colour.srgb_to_linear() * float(_saved.get("energy", environment.ambient_light_energy))
	var source: int = _saved.get("source", environment.ambient_light_source)
	if source == Environment.AMBIENT_SOURCE_DISABLED: return Color.BLACK
	if source == Environment.AMBIENT_SOURCE_COLOR: return colour
	if environment.background_mode == Environment.BG_SKY and environment.sky != null or source == Environment.AMBIENT_SOURCE_SKY:
		return colour.lerp(sky_mean, environment.ambient_light_sky_contribution) if sky_mean is Color else colour
	var behind := environment.background_color if environment.background_mode == Environment.BG_COLOR else RenderingServer.get_default_clear_color()
	return behind.srgb_to_linear() * environment.background_energy_multiplier

func saved_fog(environment: Environment) -> bool:
	return bool(_saved.get("fog", environment.fog_enabled))

## Whether the raster would give this light shadows.
static func saved_shadow(light: Light3D) -> bool:
	return light.get_meta("pt_saved")[1] if light.has_meta("pt_saved") else light.shadow_enabled

func add_light(light: Light3D) -> void:
	if not applied or _lights.has(light.get_instance_id()): return
	if _lights.size() > 256:
		for id: int in _lights.keys():
			if not is_instance_valid(_lights[id]): _lights.erase(id)
	# (a duplicate of a silenced light brings what that one saved)
	if not light.has_meta("pt_saved"): light.set_meta("pt_saved", [light.light_cull_mask, light.shadow_enabled])
	light.light_cull_mask = int(light.get_meta("pt_saved")[0]) & keep_layers
	light.shadow_enabled = false
	_lights[light.get_instance_id()] = light

## A lamp can leave the traced subtree while the contract remains active.
func remove_light(light: Light3D) -> void:
	if _lights.erase(light.get_instance_id()): _restore(light)

static func _restore(light: Light3D) -> void:
	if not light.has_meta("pt_saved"): return
	var saved: Array = light.get_meta("pt_saved")
	light.light_cull_mask = saved[0]
	light.shadow_enabled = saved[1]
	light.remove_meta("pt_saved")

func add_tree(node: Node) -> void:
	if node == null: return
	if node is GeometryInstance3D: add_geometry(node)
	for child in node.get_children(): add_tree(child)

func add_geometry(node: GeometryInstance3D) -> void:
	if not applied: return
	var id := node.get_instance_id()
	_register(node.material_override, id)
	var mesh: Mesh = null
	if node is MeshInstance3D: mesh = (node as MeshInstance3D).mesh
	elif node is CPUParticles3D: mesh = (node as CPUParticles3D).mesh
	elif node is MultiMeshInstance3D and (node as MultiMeshInstance3D).multimesh != null: mesh = (node as MultiMeshInstance3D).multimesh.mesh
	if mesh == null: return
	for i in mesh.get_surface_count():
		_register(mesh.surface_get_material(i), id)
		if node is MeshInstance3D: _register((node as MeshInstance3D).get_surface_override_material(i), id)

## A shared material stays tagged until its last traced owner leaves.
func remove_geometry(node: GeometryInstance3D) -> void:
	var id := node.get_instance_id()
	if not _geometry.has(id): return
	for material: int in _geometry[id]:
		if not _material_users.has(material): continue
		_material_users[material] -= 1
		if _material_users[material] > 0: continue
		_restore_material(_materials[material])
		_materials.erase(material)
		_material_users.erase(material)
	_geometry.erase(id)

## Whether a material is drawn as glass.
static func is_glass(base: BaseMaterial3D) -> bool:
	return base.has_meta("pt_glass") or (base.refraction_enabled and base.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED)

## Lit opaque, cutout or glass StandardMaterial3Ds and ORMMaterial3Ds.
func add_material(material: Material) -> void:
	_register(material, 0)   # explicitly registered materials stay until undo()

func _register(material: Material, owner: int) -> void:
	var base := material as BaseMaterial3D
	if not applied or base == null: return
	var id := base.get_instance_id()
	if not _materials.has(id):
		_tag(base)
		if not _materials.has(id): return
	if owner != 0:
		if not _geometry.has(owner): _geometry[owner] = []
		var ids: Array = _geometry[owner]
		if ids.has(id): return
		ids.append(id)
	_material_users[id] = int(_material_users.get(id, 0)) + 1

func _tag(base: BaseMaterial3D) -> void:
	if base.has_meta("pt_tagged") or base.has_meta("pt_blended"):
		_hold(base)   # a duplicate of one of ours, or left so by one that is gone
		return
	if base.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED: return
	if is_glass(base):
		var own := not base.has_meta("pt_glass")
		if own: base.set_meta("pt_glass", 1.5)
		base.set_meta("pt_glass_look", [base.albedo_color, base.transparency, base.refraction_enabled, own])
		base.refraction_enabled = false
		base.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
		base.albedo_color = Color.BLACK
	elif base.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED and base.transparency != BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
		_blend(base)
		return
	if base is ORMMaterial3D:
		# Godot reads G and B directly. Keep AO at one, roughness and metallic
		# at zero. Store both textures so duplicates can restore themselves.
		if _neutral_orm == null:
			var pixel := Image.create_empty(1, 1, false, Image.FORMAT_RGBA8)
			pixel.fill(Color.RED)
			_neutral_orm = ImageTexture.create_from_image(pixel)
		base.set_meta("pt_tagged", [1.0, 1.0, 0.5, base.orm_texture, _neutral_orm])
		base.orm_texture = _neutral_orm
		_hold(base)
		return
	base.set_meta("pt_tagged", [base.roughness, base.metallic, base.metallic_specular])
	_hold(base)
	base.roughness = 0.0
	base.metallic = 0.0
	base.metallic_specular = 0.0

# [authored colour, the one shown]: a game that fades it meanwhile keeps its fade.
func _blend(base: BaseMaterial3D) -> void:
	if not blended_light is Color: return
	var light: Color = blended_light
	var own := base.albedo_color
	var c := own.srgb_to_linear()
	var shown := Color(minf(c.r * light.r, 1.0), minf(c.g * light.g, 1.0), minf(c.b * light.b, 1.0), own.a).linear_to_srgb()
	base.set_meta("pt_blended", [own, shown])
	base.albedo_color = shown
	_hold(base)

static func _unblend(base: BaseMaterial3D) -> void:
	var held: Array = base.get_meta("pt_blended")
	base.remove_meta("pt_blended")
	if Color(base.albedo_color, 1.0).is_equal_approx(Color(held[1], 1.0)): base.albedo_color = Color(held[0], base.albedo_color.a)

func _hold(base: BaseMaterial3D) -> void:
	if _materials.size() >= _materials_sweep:
		for id: int in _materials.keys():
			if (_materials[id] as WeakRef).get_ref() == null:
				_materials.erase(id)
				_material_users.erase(id)
		_materials_sweep = maxi(256, _materials.size() * 2)
	_materials[base.get_instance_id()] = weakref(base)
