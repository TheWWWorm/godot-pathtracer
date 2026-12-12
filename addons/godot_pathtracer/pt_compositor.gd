extends RefCounted
## Attach an effect to one camera without editing a compositor shared by
## other cameras. Keep the existing effects themselves and their order.

var _camera: Camera3D
var _original: Compositor
var _local: Compositor
var _before: Array[CompositorEffect] = []
var _effect: CompositorEffect

func attach(camera: Camera3D, effect: CompositorEffect) -> void:
	if _local != null and camera == _camera and camera.compositor == _local and effect == _effect: return
	detach()
	_camera = camera
	_effect = effect
	_original = camera.compositor
	if _original != null: _before = _original.compositor_effects
	_local = Compositor.new()
	var effects := _before.duplicate()
	if not effects.has(effect): effects.append(effect)
	_local.compositor_effects = effects
	camera.compositor = _local

func detach() -> void:
	if _local == null: return
	var effects := _local.compositor_effects
	effects.erase(_effect)
	_local.compositor_effects = effects
	# Respect a replacement or edits made by the game during tracing.
	if is_instance_valid(_camera) and _camera.compositor == _local and effects == _before:
		_camera.compositor = _original
	_camera = null
	_original = null
	_local = null
	_before = []
	_effect = null
