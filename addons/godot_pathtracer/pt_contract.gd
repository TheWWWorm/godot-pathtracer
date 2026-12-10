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
## Screen-space effects that darken or light the raster (SSAO, SSIL, SDFGI,
## SSR) would land in the albedo, so they are off too.
##
## Glass and water (a material with the meta "pt_glass", its refractive index,
## or refraction enabled) are drawn opaque and black, for the tracer to fill in.
## Anything else blended draws after the tracer and gets the white ambient; give
## it lights of its own through keep_layers, or a shader of its own.
##
## undo() puts everything back. saved_* give the authored values meanwhile.
##
## Origin: written for a port of Demiurges' tracer. Apache-2.0.

var applied := false
## Visual layers the lights still light (blended things with light of their own).
var keep_layers := 0
const SCREEN_EFFECTS: Array[StringName] = [&"ssao_enabled", &"ssil_enabled", &"sdfgi_enabled", &"ssr_enabled"]
var _environment: Environment
var _saved := {}
var _lights := {}      # instance id -> Light3D
var _materials := []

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
	for material: Variant in _materials:
		if not is_instance_valid(material): continue
		var base := material as BaseMaterial3D
		var finish: Array = base.get_meta("pt_tagged")
		base.roughness = finish[0]
		base.metallic = finish[1]
		base.metallic_specular = finish[2]
		base.remove_meta("pt_tagged")
		if not base.has_meta("pt_glass_look"): continue
		var glass: Array = base.get_meta("pt_glass_look")
		base.albedo_color = glass[0]
		base.transparency = glass[1]
		base.refraction_enabled = glass[2]
		base.remove_meta("pt_glass_look")
	_materials.clear()

## The environment as authored.
func saved_ambient(environment: Environment) -> Color:
	var colour: Color = _saved.get("color", environment.ambient_light_color)
	return colour.srgb_to_linear() * float(_saved.get("energy", environment.ambient_light_energy))

func saved_fog(environment: Environment) -> bool:
	return bool(_saved.get("fog", environment.fog_enabled))

## Whether the raster would give this light shadows.
static func saved_shadow(light: Light3D) -> bool:
	return light.get_meta("pt_saved")[1] if light.has_meta("pt_saved") else light.shadow_enabled

func add_light(light: Light3D) -> void:
	if not applied or light.has_meta("pt_saved"): return
	if _lights.size() > 256:
		for id: int in _lights.keys():
			if not is_instance_valid(_lights[id]): _lights.erase(id)
	light.set_meta("pt_saved", [light.light_cull_mask, light.shadow_enabled])
	light.light_cull_mask = int(light.get_meta("pt_saved")[0]) & keep_layers
	light.shadow_enabled = false
	_lights[light.get_instance_id()] = light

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
	add_material(node.material_override)
	var mesh: Mesh = null
	if node is MeshInstance3D: mesh = (node as MeshInstance3D).mesh
	elif node is CPUParticles3D: mesh = (node as CPUParticles3D).mesh
	elif node is MultiMeshInstance3D and (node as MultiMeshInstance3D).multimesh != null: mesh = (node as MultiMeshInstance3D).multimesh.mesh
	if mesh == null: return
	for i in mesh.get_surface_count():
		add_material(mesh.surface_get_material(i))
		if node is MeshInstance3D: add_material((node as MeshInstance3D).get_surface_override_material(i))

## Whether a material is drawn as glass.
static func is_glass(base: BaseMaterial3D) -> bool:
	return base.has_meta("pt_glass") or (base.refraction_enabled and base.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED)

## Lit opaque, cutout or glass StandardMaterial3Ds only.
func add_material(material: Material) -> void:
	var base := material as BaseMaterial3D
	if not applied or base == null or base.has_meta("pt_tagged"): return
	if base.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED: return
	if is_glass(base):
		if not base.has_meta("pt_glass"): base.set_meta("pt_glass", 1.5)
		base.set_meta("pt_glass_look", [base.albedo_color, base.transparency, base.refraction_enabled])
		base.refraction_enabled = false
		base.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
		base.albedo_color = Color.BLACK
	elif base.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED and base.transparency != BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR: return
	base.set_meta("pt_tagged", [base.roughness, base.metallic, base.metallic_specular])
	_materials.append(base)
	base.roughness = 0.0
	base.metallic = 0.0
	base.metallic_specular = 0.0
