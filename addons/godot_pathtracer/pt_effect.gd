extends CompositorEffect
## The render-thread half of the path tracer: owns every GPU resource and runs
## the passes (skin, expand, BLAS/TLAS, trace, a-trous filter, composite) at
## EFFECT_CALLBACK_TYPE_POST_OPAQUE on the camera whose Compositor holds it.
##
## Nothing here knows a game. Make one with a setup, put it in a camera's
## compositor, and each frame submit() the changes (ops), the moving objects
## and the frame's values. Submitted containers must not be changed afterwards.
##
## setup (all optional):
##   hooks, composite_hooks, deform, defines, user_vec4, user_textures,
##   deform_vec4                 the game's GLSL and what it reads, see pt_shaders.gd
##   denoiser                    an object whose denoise(effect, buffers, scene,
##                               size) -> bool runs on the render thread after
##                               the rays; true: it wrote the picture itself
##   guides                      true: the rays also leave the image "material" (a texel
##                               a pixel: roughness, metal, f0, how far the reflection
##                               ray went; pt_hook_guides may change it), for a
##                               denoiser that wants guides (DLSS Ray Reconstruction).
##                               With view_flags 1 and filter_passes 0 a frame's
##                               light then reaches the composite as traced
##   open_flags                  SURFACE_* bits of what pt_hook_open may open (default
##                               every surface, when the hooks define it). While the
##                               scene has none and no cutouts, shadows are faster
##   vertices, corners, objects  geometry budget
##   lights                      light budget
##   layer_size, layers          texture array (square RGBA8 layers)
##   sheet_size, sheets          room for that many textures kept at their own size, up
##                               to sheet_size a side (looks with "native"); 16 MB each
##                               at 2048, and at most 255
##   motion                      false to do without the raster's motion vectors
##   glows                       true to light the scene from glowing surfaces (frame.glows)
##   nearest                     true for nearest texels (pixel art), else linear
##
## ops, in order:
##   ["define", id, positions, vertex count, indices, uvs, dynamic, box]
##        float32 xyz, count, uint32, float32 xy bytes; dynamic: it will be posed;
##        box (optional): the AABB it stays in, for frame.reach
##   ["material", id, record]                pt_scene.gd record()
##   ["uv", id, bytes]                       the slot's vec4 atlas scale and offset
##   ["stir", id]                            a shadow caster appeared, moved or disappeared
##   ["pose", id, positions]                 new vertex positions (empty: only
##                                           run the deform hook again)
##   ["glow", id, alias table, area, bounds] it lights its surroundings, see
##                                           frame.glows and pt_scene.gd glow_table
##   ["deform", id, bytes]                   its vec4s for the deform hook
##   ["skin", id, bones, weights, binds]     four or eight uint32 and float32 pairs a vertex
##                                           PtScene may append a shared surface token
##   ["bones", id, matrices]                 three float32 x4 rows a bind
##   ["skin_pose", id, positions]            morphed positions before skinning, empty for rest
##   ["free", id]
## instances: [id, Transform3D, instance mask] and optionally a byte for the game's
##   hooks (instance_byte)
## frame: see _write_frame, plus "statics" (instances) with "static_version",
##   and optionally "groups" ([key, version, instances]) with "held_list":
##   objects that mostly stay put, described again only when their version
##   changes; held_list changes whenever any of them does. Each object costs the
##   processor about half a microsecond a frame in which any moves: "reach" (an
##   AABB, optional) leaves out those wholly outside it. Move it in steps.
##
## Origin: Demiurges' ELPathTracing.Effect. Apache-2.0.

const SHADERS := preload("pt_shaders.gd")
const Ranges := preload("pt_ranges.gd")
const Mips := preload("pt_mips.gd")

const SLOT_BYTES := 80
const MAX_SLOTS := 1 << 16   # instance_slot() reserves the upper eight bits for the game
const STIRS := 1 << 20   # pt_shaders.gd SLOT_STIRS (where the record, until it is sent, has SURFACE_PRIMARY_CULL_BACK)
const STIR_FOR := 20     # frames it stays
const LIGHT_FLOATS := 16
const MAX_GROUPS := 65535
const CELL_IMAGES: Array[String] = ["light0", "light1", "guide0", "guide1", "sun0", "sun1", "specular0", "specular1", "mark0", "mark1"]
const DOUBLE_SIDED := RenderingDevice.ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT
const EVERYWHERE := AABB(Vector3.ONE * -1e8, Vector3.ONE * 2e8)
## Callbacks between geometry rebuilds that pack a fragmented budget.
const REBUILD_INTERVAL := 120
## Slot record flags (pt_shaders.gd SLOT_*).
const SURFACE_ALPHA := 1
const SURFACE_EMISSION_MULTIPLY := 2
const SURFACE_THIN := 4
const SURFACE_EMISSION := 8
const SURFACE_GLASS := 16
const SURFACE_CLAMP_UV := 32
const SURFACE_WORLD_UV := 64
const SURFACE_PROXY := 128
const SURFACE_USER_A := 256
const SURFACE_USER_B := 512
const SURFACE_LIGHT_EMITTER := 1024
const SURFACE_USER_C := 2048
## Render side only (not in the shader): the raster culls back faces.
const SURFACE_PRIMARY_CULL_BACK := 1 << 20
## Instance masks (pt_shaders.gd RAY_*).
const RAY_GEOMETRY := 1
const RAY_PROXY := 2
const RAY_OWN_PROXY := 4
const RAY_OWN_GEOMETRY := 8
const RAY_GLASS := 16
const RAY_NO_SUN := 32
const RAY_GLOW := 64
const RAY_SHADELESS := 128
## frame.view_flags.
const VIEW_LIGHT := 2
const VIEW_MATCH := 4
const VIEW_PROXIES := 8
const COMPUTE_STAGE := [RenderingDevice.SHADER_STAGE_COMPUTE]
const RAY_STAGES := [RenderingDevice.SHADER_STAGE_RAYGEN, RenderingDevice.SHADER_STAGE_CLOSEST_HIT, RenderingDevice.SHADER_STAGE_MISS]
## state(): the GPU side not tried yet, set up, or failed for good.
const UNTRIED := 0
const READY := 1
const FAILED := -1
const RELEASED := -2
## Which programs the driver has already compiled here (see _warm_up).
const WARM_FILE := "user://path_tracing_compiled.txt"
## Compile in the background the first time, rather than between two frames.
var warm_up := true
## Fault injection ("prepare", "resize" or "compile") to check the fallback.
static var test_failure := ""

var history_reset := true

# Budgets, from the setup.
var light_limit := 160
var layer_size := 256
var layers := 128
var sheet_size := 2048
var sheets := 0
var object_capacity := 4096
var _vertex_capacity := 1 << 20
var _corner_capacity := 2 << 20
var _layer_mipmaps := 9
var nearest_texels := false
var perceptual_f0 := false   # PtScene packs sqrt(F0) for ordinary materials
var linear_mips := false     # correct generated colour levels for secondary rays
var _user_vec4 := 1
var _user_textures := 0
var _deform_vec4 := 0
var _denoiser: Object
var _guides := false   # setup "guides"
var _open_flags := SURFACE_ALPHA | SURFACE_THIN
var _open_hook := false
var _all_open := false
var _with_glows := false
var _specular := true
var _marks := false
var _frame_bytes := 0
var _sources := {}

# Main-owned staging.
var _pending_ops := []
var _pending_slots := {}   # (index << 1) | sheet bit -> pending upload position
var _last_layer := -1
var _last_sheet := -1
var _pending_history_reset := true
var _closed := false
# Shared, under _mutex.
var _mutex := Mutex.new()
var _ops := []
var _instances := []
var _frame := {}
var _reset_after_frame := false
var _overflow := false
var _stats := {}
var _timing := {}
var _ready_state := UNTRIED
var _spirv := {}
var _spirv_task := -1
var _setup_queued := false
var _failure := ""
var _traced_frames := 0

# Render-owned.
var _rd: RenderingDevice
var _expand_shader := RID()
var _expand_pipeline := RID()
var _skin_shader := RID()
var _skin_pipeline := RID()
var _lamp_shader := RID()
var _glow_shader := RID()
var _glow_pipeline := RID()
var _glow_set := RID()
var _posed_glows: Array[Vector3i] = []
var _posed_tables := {} # first corner of each surface with current area weights
var _first_glow := 0
var _refresh_glows := false
var _grid_pending := false
var _lamp_pipeline := RID()
var _trace_shader := RID()
var _trace_pipeline := RID()
var _mirror_pipeline := RID()
var _auto_glass := false
var _glass_slots := {}
var _filter_shader := RID()
var _filter_pipeline := RID()
var _composite_shader := RID()
var _composite_pipeline := RID()
var _source := RID()
var _vertex_storage := 0
var _corner_storage := 0
var _source_uv := RID()
var _indices := RID()
var _corners := RID()
var _corner_uv := RID()
var _jobs := RID()
var _job_storage := 0
var _slot_buffer := RID()
var _frame_buffer := RID()
var _light_buffer := RID()
var _lamp_cells := RID()
var _light_count := -1
var _lights_sent := PackedByteArray()
var _lamp_sorts := 0
var _grid_changed := false
var _lamp_set := RID()
var _albedo := RID()
var _mip_shader := RID()
var _mips: Mips
var _sheets := RID()
var _layer_storage := 0
var _sheet_storage := 0
var _sampler := RID()
var _nearest := RID()
var _smooth := RID()
var _deforms := RID()
var _black := RID()
var _glows := RID()
var _glow_ranges: Ranges
var _glow_storage := 1
var _sky := RID()
var _sky_image: Image
var _tlas := RID()
var _sbt := RID()
var _hit_shader := RID()      # Godot requires a hit table even for compute ray queries.
var _hit_pipeline := RID()
var _hit_range := 0
var _tlas_capacity := 0
var _images := {}   # name -> RID: the two frames of each history as name0 and name1
var _size := Vector2i.ZERO
var _scale := 1
var _parity := 0
var _frame_number := 0
var _sample_number := 0   # advances by the passes actually traced, even when the budget changes
var _frame_data := PackedByteArray()
var _previous_view_projection := Projection.IDENTITY
var _previous_projection_origin := Vector4(0, 0, 0, 1)
var _previous_camera := Vector3.ZERO
var _submitted_bounces := -1
var _vertex_ranges: Ranges
var _corner_ranges: Ranges
var _slots := {}   # id -> {index, vertex, vertices, corner, corners, jobs, rest, skin, blas, facing, posed}
var _skipped := {}
# What did not fit, by size: freeing something can make it fit later.
var _capacity_skips := {}   # id -> Vector2i(vertices, corners)
var _capacity_released := false
var _skipped_total := 0
var _warned := false
var _rebuilds := 0
var _rebuild_wanted := false
var _callbacks := 0
var _last_rebuild := -REBUILD_INTERVAL
var _free_indices: Array[int] = []
var _next_slot := 0
# Sets in submission order: what needs its corners and BLAS built, and its skin run.
var _dirty := {}
var _expanded := {}
var _new_geometry := {}
var _pose_jobs := 0
var _upload_base := 0
var _expand_count := 0
var _expand_set := RID()
var _expand_frame_set := RID()
var _skin_dirty := {}
var _skin_inputs := {} # surface token -> immutable GPU inputs and live user count
var _stirring := {}   # ids of what moved or bent lately -> until which count of _stir_clock
var _stir_clock := 0
var _statics := []
var _static_version := -1
# The held instances as described to the TLAS: key -> [key, version, descriptions, ids].
var _group_lists := {}
var _held_ids := {}   # includes missing slots so their first build invalidates the list
var _steady_count := 0   # prefix of the render thread's TLAS descriptions
var _steady_for := []
var _scene_list: Array[RDAccelerationStructureInstance] = []
# Slots built, freed or turned since: what holds them is described again.
var _changed := {}
var _cut := {}   # ids of slots with something cut away
var _scene_stale := true
var _last_instances := []
var _dynamic_pool: Array[RDAccelerationStructureInstance] = []   # of _last_instances, by place
var _moving_kept := PackedByteArray()   # which of them are within reach
var _moving_reach := AABB()
var _sets := {}   # see _bindings

func _init(setup := {}) -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_OPAQUE
	needs_normal_roughness = true
	needs_motion_vectors = bool(setup.get("motion", true))
	enabled = false
	_vertex_capacity = int(setup.get("vertices", _vertex_capacity))
	_corner_capacity = int(setup.get("corners", _corner_capacity))
	object_capacity = mini(MAX_SLOTS, int(setup.get("objects", object_capacity)))
	light_limit = int(setup.get("lights", light_limit))
	layer_size = int(setup.get("layer_size", layer_size))
	layers = int(setup.get("layers", layers))
	sheet_size = mini(int(setup.get("sheet_size", sheet_size)), 2048)
	sheets = mini(int(setup.get("sheets", sheets)), 255)
	_layer_mipmaps = 1 + int(floor(log(float(layer_size)) / log(2.0) + 0.001))
	nearest_texels = bool(setup.get("nearest", false))
	perceptual_f0 = bool(setup.get("perceptual_f0", false))
	linear_mips = bool(setup.get("linear_mips", true)) and not nearest_texels and layer_size >= 4 and layer_size % 4 == 0
	_user_vec4 = maxi(int(setup.get("user_vec4", 0)), 1)
	_user_textures = int(setup.get("user_textures", 0))
	if String(setup.get("deform", "")) != "": _deform_vec4 = maxi(int(setup.get("deform_vec4", 0)), 1)
	_denoiser = setup.get("denoiser")
	_guides = bool(setup.get("guides", false))
	_with_glows = bool(setup.get("glows", false))
	_specular = bool(setup.get("specular", true))
	# Any override may enable the mark images, including a conditional define.
	_marks = SHADERS.mark_images(setup)
	_open_flags |= int(setup.get("open_flags", 0))
	_open_hook = "PT_HOOK_OPEN" in String(setup.get("hooks", ""))
	_all_open = not setup.has("open_flags") and _open_hook
	_frame_bytes = SHADERS.FRAME_BYTES + _user_vec4 * 16 + ((light_limit + 31) / 32) * 4
	_auto_glass = SHADERS.auto_glass(setup)
	_sources = SHADERS.sources(setup)
	if linear_mips: _sources["mips"] = Mips.SOURCE
	if _with_glows: _sources["posed_glow"] = SHADERS.POSED_GLOW
	# Small direct loops never read the grid. Keep it for overrides and
	# custom hooks, which can read the cell buffer independently.
	if light_limit <= SHADERS.DIRECT_LAMP_LIMIT and String(setup.get("hooks", "")).is_empty() \
			and not "PT_LAMP_CELLS" in String(setup.get("defines", "")):
		_sources.erase("lamps")
	# (a checkout with Windows line ends would break the macros that run over several lines)
	for program: String in _sources: _sources[program] = String(_sources[program]).replace("\r", "")
	_vertex_ranges = Ranges.new(_vertex_capacity)
	_corner_ranges = Ranges.new(_corner_capacity)
	_glow_ranges = Ranges.new(_corner_capacity / 3)

## Why path tracing cannot run here, or "" when it can.
static func unavailable() -> String:
	if Engine.get_version_info().hex < 0x040800: return "needs Godot 4.8 or newer"
	if DisplayServer.get_name() == "headless": return "headless display"
	if RenderingServer.get_current_rendering_method() != "forward_plus": return "needs the Forward+ renderer"
	if RenderingServer.get_current_rendering_driver_name() != "vulkan": return "needs the Vulkan driver"
	var rd := RenderingServer.get_rendering_device()
	if rd == null or not rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE): return "needs a GPU with hardware ray tracing"
	if not rd.has_feature(RenderingDevice.SUPPORTS_RAY_QUERY): return "needs hardware ray queries"
	return ""

# -- main thread ----------------------------------------------------------------

## Whether the GPU side is set up: UNTRIED, READY or FAILED.
func state() -> int:
	_mutex.lock()
	var result := _ready_state
	_mutex.unlock()
	return result

func failure() -> String:
	_mutex.lock()
	var result := _failure
	_mutex.unlock()
	return result

## Frames traced and composited so far.
func traced_frames() -> int:
	_mutex.lock()
	var result := _traced_frames
	_mutex.unlock()
	return result

## One immutable packet in the RenderingServer command stream, after this
## frame's scene writes and before its draw.
func submit(ops: Array, instances: Array, frame: Dictionary) -> void:
	var pending := _take_uploads()
	if _closed or state() == FAILED: return
	pending.append_array(ops)
	var reset := _pending_history_reset
	_pending_history_reset = false
	RenderingServer.call_on_render_thread(_accept_packet.bind(pending, instances, frame, reset))

func reset_history() -> void:
	if not _closed: _pending_history_reset = true

func _take_uploads() -> Array:
	var pending := _pending_ops
	_pending_ops = []
	if not pending.is_empty():
		_pending_slots.clear()
		_last_layer = -1
		_last_sheet = -1
	return pending

# Initial loads allocate in ascending order. Build the lookup only when
# recycling starts or a second use changes the role of a layer. Only
# unpublished uploads can be replaced.
func _upload_index(key: int) -> int:
	if _pending_slots.is_empty():
		for i in _pending_ops.size():
			var op: Array = _pending_ops[i]
			_pending_slots[(int(op[1]) << 1) | int(op[0] == "sheet")] = i
	return _pending_slots.get_or_add(key, _pending_ops.size())

func _replace_upload(key: int, data: PackedByteArray, colour := false) -> bool:
	var at := _upload_index(key)
	if at == _pending_ops.size(): return false
	var pending: Array = _pending_ops[at]
	if pending[0] == "colour_mips":
		# The layer has been recycled since a request to filter it in place.
		pending[0] = "layer"
		pending.append(data)
	else:
		pending[2] = data
	# Recycling may change a normal map to an albedo, or the reverse.
	if colour and pending.size() == 3: pending.append(true)
	elif not colour and pending.size() == 4: pending.resize(3)
	return true

## One sheet: sheet_size square RGBA8.
func queue_sheet(sheet: int, data: PackedByteArray) -> void:
	if _closed or state() == FAILED: return
	if _pending_slots.is_empty() and sheet > _last_sheet:
		_last_sheet = sheet
	elif _replace_upload((sheet << 1) | 1, data): return
	_pending_ops.append(["sheet", sheet, data])

## One texture layer: layer_size square RGBA8 with every mipmap. Set colour
## for generated sRGB mips only. Authored chains and data maps stay verbatim.
func queue_layer(layer: int, data: PackedByteArray, colour := false) -> void:
	if _closed or state() == FAILED: return
	colour = colour and linear_mips
	if _pending_slots.is_empty() and layer > _last_layer:
		_last_layer = layer
	elif _replace_upload(layer << 1, data, colour): return
	_pending_ops.append(["layer", layer, data, true] if colour else ["layer", layer, data])

## A generated layer previously used only at level zero is now also used
## as sRGB colour. Leave the base intact and avoid a second texture upload.
func queue_colour_mips(layer: int) -> void:
	if not linear_mips or _closed or state() == FAILED or layer < 0 or layer >= layers: return
	var at := _upload_index(layer << 1)
	if at == _pending_ops.size():
		_pending_ops.append(["colour_mips", layer])
	else:
		var pending: Array = _pending_ops[at]
		if pending.size() == 3: pending.append(true)

## `full`: everything, history included; otherwise the geometry only (every
## object must be sent again right after it).
func queue_reset(full := true) -> void:
	var pending := _take_uploads()
	if _closed or state() == FAILED: return
	pending.append(["reset", full])
	if full: _pending_history_reset = true
	# (a disabled effect is not called for a frame: it lets go of the scene now)
	RenderingServer.call_on_render_thread(_accept_ops.bind(pending, not enabled))

## The geometry budget is fragmented: every object must be sent anew, after a
## queue_reset(false).
func take_overflow() -> bool:
	_mutex.lock()
	var result := _overflow
	_overflow = false
	_mutex.unlock()
	return result

## A copy of the geometry budget and the last frame's timing. last_sample
## is the final zero-based shader sample index, wrapping at 2^32.
func limits() -> Dictionary:
	_mutex.lock()
	var result := _stats.duplicate(true)
	result.merge(_timing)
	result.traced_frames = _traced_frames
	_mutex.unlock()
	return result

## Compiles the programs on a worker thread; pump() then makes the pipelines
## and buffers on the render thread between frames.
func prepare_soon() -> void:
	if _closed: return
	_mutex.lock()
	var start := _spirv_task < 0 and _spirv.is_empty()
	if start: _spirv_task = WorkerThreadPool.add_task(_compile_programs, false, "Path trace programs")
	_mutex.unlock()

## Every frame until state() is READY or FAILED.
func pump() -> void:
	if _closed: return
	if _spirv_task >= 0 and WorkerThreadPool.is_task_completed(_spirv_task):
		WorkerThreadPool.wait_for_task_completion(_spirv_task)
		_mutex.lock()
		_spirv_task = -1
		_mutex.unlock()
	_mutex.lock()
	if _setup_queued or _ready_state != UNTRIED or _spirv.is_empty():
		_mutex.unlock()
		return
	_setup_queued = true
	_mutex.unlock()
	RenderingServer.call_on_render_thread(_setup)

## Frees everything. Take the effect off its compositor first.
func release() -> void:
	if _closed: return
	_closed = true
	enabled = false
	_take_uploads()
	_pending_history_reset = false
	_mutex.lock()
	var task := _spirv_task
	_spirv_task = -1
	_mutex.unlock()
	if task >= 0: WorkerThreadPool.wait_for_task_completion(task)
	RenderingServer.call_on_render_thread(_retire.bind(self))

# -- set-up ---------------------------------------------------------------------

func _accept_packet(ops: Array, instances: Array, frame: Dictionary, reset: bool) -> void:
	_mutex.lock()
	if _ready_state not in [FAILED, RELEASED]:
		_ops.append_array(ops)
		_instances = instances
		# A different path length changes the lighting estimate even when
		# every light stays put. Compare the effective submitted budgets.
		# A geometry-only reset can retire _frame between submissions.
		var bounces := int(frame.get("bounces", _submitted_bounces))
		if _submitted_bounces >= 0 and bounces != _submitted_bounces: history_reset = true
		_submitted_bounces = bounces
		_frame = frame
		_reset_after_frame = false
		if reset: history_reset = true
	_mutex.unlock()

func _accept_ops(ops: Array, at_once: bool) -> void:
	_mutex.lock()
	if _ready_state not in [FAILED, RELEASED]:
		_ops.append_array(ops)
		if not ops.is_empty() and ops.back()[0] == "reset": _reset_after_frame = true
	var now := _take_ops() if at_once and _ready_state == READY else []
	_mutex.unlock()
	if not now.is_empty(): _apply_ops(now)

## Under _mutex. A reset without a subsequent submission retires the old
## packet too, or it would put the old static version back into the new scene.
func _take_ops() -> Array:
	var ops := _ops
	_ops = []
	if _reset_after_frame:
		_frame = {}
		_instances = []
		_reset_after_frame = false
	return ops

## Frees whatever was made, drops the queued updates and marks the effect
## failed for good.
func _fail(reason: String) -> void:
	push_warning("Path tracing: " + reason)
	_free_all()
	_mutex.lock()
	_ready_state = FAILED
	_failure = reason
	_ops = []
	_instances = []
	_frame = {}
	_mutex.unlock()

func _retire(_keep_alive: RefCounted = null) -> void:
	if _ready_state == RELEASED: return
	_free_all()
	_mutex.lock()
	_ready_state = RELEASED
	_setup_queued = false
	_ops = []
	_instances = []
	_frame = {}
	_spirv = {}
	_mutex.unlock()

func _compile_programs() -> void:
	var compiled := {}
	var device := RenderingServer.get_rendering_device()
	if device != null:
		for program: String in ["expand", "skin", "lamps", "posed_glow", "mips", "filter", "composite", "trace"]:
			if not _sources.has(program): continue
			var source := RDShaderSource.new()
			source.language = RenderingDevice.SHADER_LANGUAGE_GLSL
			source.source_compute = _sources[program]
			if program == "trace" and test_failure == "compile":
				source.source_compute = source.source_compute.replace("void main() {", "void main() { this_does_not_compile;")
			compiled[program] = device.shader_compile_spirv_from_source(source)
		# Instances need a valid shader binding table. No ray uses these stages.
		var table := RDShaderSource.new()
		for stage: RenderingDevice.ShaderStage in RAY_STAGES:
			table.set_stage_source(stage, "#version 460\n#extension GL_EXT_ray_tracing : require\nvoid main() {}\n")
		compiled["hits"] = device.shader_compile_spirv_from_source(table)
		if warm_up and test_failure.is_empty(): _warm_up(compiled)
	compiled["done"] = true
	_mutex.lock()
	_spirv = compiled
	_mutex.unlock()

## The driver takes a second or two over the ray tracing program the first time
## it sees it, and the picture stands still if that happens where the game is
## drawn. Here, beside the game, a device of its own takes that time: the driver
## keeps the result, and the game's device finds it. Once for each version of
## the program, driver and engine (WARM_FILE).
func _warm_up(compiled: Dictionary) -> void:
	var device := RenderingServer.get_rendering_device()
	if not device.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE): return
	var key := (str(_sources) + device.get_device_pipeline_cache_uuid() + str(Engine.get_version_info().hash)).sha256_text()
	var known := FileAccess.get_file_as_string(WARM_FILE).split("\n", false) if FileAccess.file_exists(WARM_FILE) else PackedStringArray()
	if key in known: return
	for program: String in compiled:
		for stage: int in (RAY_STAGES if program == "hits" else COMPUTE_STAGE):
			if not (compiled[program] as RDShaderSPIRV).get_stage_compile_error(stage).is_empty(): return
	var own := RenderingServer.create_local_rendering_device()
	if own == null: return
	var made := own.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE) and own.has_feature(RenderingDevice.SUPPORTS_RAY_QUERY)
	if made:
		for program: String in compiled:
			var shader := own.shader_create_from_spirv(compiled[program])
			var pipeline := RID()
			if shader.is_valid(): pipeline = _rays_pipeline(own, shader) if program == "hits" else own.compute_pipeline_create(shader)
			if program == "trace" and _auto_glass and pipeline.is_valid():
				var mirror := _mirror_only(own, shader)
				if mirror.is_valid(): own.free_rid(mirror)
			made = made and pipeline.is_valid()
			if pipeline.is_valid(): own.free_rid(pipeline)
			if shader.is_valid(): own.free_rid(shader)
	own.free()
	if not made: return
	known.append(key)
	var file := FileAccess.open(WARM_FILE, FileAccess.WRITE)
	if file != null: file.store_string("\n".join(known.slice(-8)))

static func _mirror_only(device: RenderingDevice, shader: RID) -> RID:
	var glass := RDPipelineSpecializationConstant.new()
	glass.constant_id = 0
	glass.value = false
	return device.compute_pipeline_create(shader, [glass])

static func _rays_pipeline(device: RenderingDevice, shader: RID) -> RID:
	var program := RDPipelineShader.new()
	program.shader = shader
	var group := RDHitGroup.new()
	group.closest_hit_shader = program
	return device.raytracing_pipeline_create([program], [program], [group], 1)

func _programs() -> Dictionary:
	_mutex.lock()
	var compiled := _spirv
	_mutex.unlock()
	if compiled.is_empty():
		_compile_programs()
		_mutex.lock()
		compiled = _spirv
		_mutex.unlock()
	return compiled

func _setup() -> void:
	_mutex.lock()
	_setup_queued = false
	var ready := _ready_state
	_mutex.unlock()
	if ready != UNTRIED: return
	var started := Time.get_ticks_usec()
	if _prepare() and test_failure != "prepare":
		_mutex.lock()
		_ready_state = READY
		_mutex.unlock()
		print_verbose("Path tracing: GPU side set up in %.1f ms" % ((Time.get_ticks_usec() - started) / 1000.0))
	else:
		_fail("the GPU resources could not be created")

func _prepare() -> bool:
	_rd = RenderingServer.get_rendering_device()
	if _rd == null or not _rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE) or not _rd.has_feature(RenderingDevice.SUPPORTS_RAY_QUERY): return false
	var programs := _programs()
	_expand_shader = _create(programs.get("expand"), COMPUTE_STAGE, "PT expand")
	_skin_shader = _create(programs.get("skin"), COMPUTE_STAGE, "PT skin")
	if _with_glows:
		_glow_shader = _create(programs.get("posed_glow"), COMPUTE_STAGE, "PT posed glow")
		if not _glow_shader.is_valid(): return false
		_glow_pipeline = _rd.compute_pipeline_create(_glow_shader)
		if not _glow_pipeline.is_valid(): return false
	if _sources.has("lamps"):
		_lamp_shader = _create(programs.get("lamps"), COMPUTE_STAGE, "PT lamps")
		if not _lamp_shader.is_valid(): return false
		_lamp_pipeline = _rd.compute_pipeline_create(_lamp_shader)
		if not _lamp_pipeline.is_valid(): return false
	if linear_mips:
		_mip_shader = _create(programs.get("mips"), COMPUTE_STAGE, "PT colour mips")
		_mips = Mips.new()
		if not _mips.prepare(_rd, _mip_shader, layer_size): _disable_mips()
	_filter_shader = _create(programs.get("filter"), COMPUTE_STAGE, "PT filter")
	_composite_shader = _create(programs.get("composite"), COMPUTE_STAGE, "PT composite")
	_trace_shader = _create(programs.get("trace"), COMPUTE_STAGE, "PT trace")
	_hit_shader = _create(programs.get("hits"), RAY_STAGES, "PT hits")
	var shaders := [_expand_shader, _skin_shader, _filter_shader, _composite_shader, _trace_shader, _hit_shader]
	for shader: RID in shaders:
		if not shader.is_valid(): return false
	_expand_pipeline = _rd.compute_pipeline_create(_expand_shader)
	_skin_pipeline = _rd.compute_pipeline_create(_skin_shader)
	_filter_pipeline = _rd.compute_pipeline_create(_filter_shader)
	_composite_pipeline = _rd.compute_pipeline_create(_composite_shader)
	_trace_pipeline = _rd.compute_pipeline_create(_trace_shader)
	if not _trace_pipeline.is_valid(): return false
	if _auto_glass: _mirror_pipeline = _mirror_only(_rd, _trace_shader)
	_hit_pipeline = _rays_pipeline(_rd, _hit_shader)
	if not _hit_pipeline.is_valid(): return false
	_sbt = _rd.hit_sbt_create(_hit_pipeline, 1)
	if not _sbt.is_valid(): return false
	_hit_range = _rd.hit_sbt_range_alloc(_sbt, 1)
	_rd.hit_sbt_range_update(_sbt, _hit_range, 0, [0])
	_vertex_storage = mini(_vertex_capacity, 65536)
	_corner_storage = mini(_corner_capacity, 131072)
	_source = _rd.storage_buffer_create(_vertex_storage * 12)
	_source_uv = _rd.storage_buffer_create(_vertex_storage * 8)
	_indices = _rd.storage_buffer_create(_corner_storage * 4)
	_corner_uv = _rd.storage_buffer_create(_corner_storage * 8)
	_job_storage = mini(256, _corner_capacity / 64 + object_capacity)
	if test_failure == "jobs": _job_storage = 1
	_jobs = _rd.storage_buffer_create(_job_storage * 16)
	_corners = _rd.vertex_buffer_create(_corner_capacity * 12, PackedByteArray(),
		RenderingDevice.BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT |
		RenderingDevice.BUFFER_CREATION_DEVICE_ADDRESS_BIT | RenderingDevice.BUFFER_CREATION_AS_STORAGE_BIT)
	_slot_buffer = _rd.storage_buffer_create(object_capacity * SLOT_BYTES)
	_frame_buffer = _rd.storage_buffer_create(_frame_bytes)
	_light_buffer = _rd.storage_buffer_create(light_limit * LIGHT_FLOATS * 4)
	var words := (light_limit + 31) / 32 if _lamp_pipeline.is_valid() else 0
	_lamp_cells = _rd.storage_buffer_create(48 + SHADERS.MAX_LAMP_CELLS * words * 4)
	# Keep valid array bindings even when the scene uses no maps.
	_layer_storage = 0
	_sheet_storage = 0
	_albedo = _texture_array(1, 1, 1)
	if sheets > 0:
		_sheets = _texture_array(1, 1, 1)
		if not _sheets.is_valid(): return false
	# Linear between mips either way: bounces read a blurred mip, cutouts the base level.
	var texels := RenderingDevice.SAMPLER_FILTER_NEAREST if nearest_texels else RenderingDevice.SAMPLER_FILTER_LINEAR
	var sampler := RDSamplerState.new()
	sampler.min_filter = texels
	sampler.mag_filter = texels
	sampler.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT
	sampler.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT
	_sampler = _rd.sampler_create(sampler)
	_nearest = _rd.sampler_create(RDSamplerState.new())
	sampler.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	_smooth = _rd.sampler_create(sampler)
	var dot := RDTextureFormat.new()
	dot.width = 1
	dot.height = 1
	dot.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	dot.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	_black = _rd.texture_create(dot, RDTextureView.new(), [PackedByteArray([0, 0, 0, 255])])
	# Keep one valid vec2 binding when the game supplies no emissive triangles.
	_glow_storage = 1
	_glows = _rd.storage_buffer_create(8)
	_deforms = _rd.storage_buffer_create(maxi(object_capacity * _deform_vec4, 1) * 16)
	for rid: RID in [_expand_pipeline, _skin_pipeline, _filter_pipeline, _composite_pipeline, _lamp_cells, _source, _source_uv, _indices, _corner_uv, _jobs,
			_corners, _slot_buffer, _frame_buffer, _light_buffer, _albedo, _sampler, _nearest, _smooth, _black, _deforms, _glows]:
		if not rid.is_valid(): return false
	return true

func _create(spirv: RDShaderSPIRV, stages: Array, label: String) -> RID:
	if spirv == null: return RID()
	for stage: int in stages:
		var error := spirv.get_stage_compile_error(stage)
		if not error.is_empty():
			push_error("%s: %s" % [label, error])
			return RID()
	return _rd.shader_create_from_spirv(spirv, label)

## The images: the lighting's at one texel every `scale` pixels, the picture's
## at its own size. False, with none kept, when any could not be made.
func _resize(size: Vector2i, scale: int) -> bool:
	_free_images()
	var format := RDTextureFormat.new()
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	var names: Array[String] = []
	names.append_array(CELL_IMAGES)
	names.append("primary")
	if scale != 1: names.append("surface")
	if scale != 1 and _marks: names.append("mark_surface")
	if _guides: names.append("material")
	for image_name: String in names:
		var cells := (size + Vector2i(scale - 1, scale - 1)) / scale if image_name in CELL_IMAGES else size
		var mark := image_name.begins_with("mark")
		# Keep valid storage bindings even when the shader never reads or writes them.
		if mark and not _marks: continue
		if not _specular and image_name.begins_with("specular"): cells = Vector2i.ONE
		format.format = RenderingDevice.DATA_FORMAT_R32_UINT if mark else RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
		format.width = cells.x
		format.height = cells.y
		var image := _rd.texture_create(format, RDTextureView.new())
		if image.is_valid(): _images[image_name] = image
		if not image.is_valid() or _rd.texture_clear(image, Color(0, 0, 0, 0), 0, 1, 0, 1) != OK:
			_free_images()
			return false
	_size = size
	_scale = scale
	history_reset = true
	return true

func _free_images() -> void:
	for rid: RID in _images.values(): _rd.free_rid(rid)
	_images.clear()
	_sets.clear()
	_size = Vector2i.ZERO

# -- per frame ------------------------------------------------------------------

func _render_callback(_type: int, render_data: RenderData) -> void:
	if _ready_state == UNTRIED: _setup()
	if _ready_state != READY: return
	_mutex.lock()
	var ops := _take_ops()
	var instances := _instances
	var frame := _frame
	_mutex.unlock()
	_apply_ops(ops)
	if _ready_state != READY or frame.is_empty(): return
	if int(frame.static_version) != _static_version:
		_static_version = int(frame.static_version)
		_statics = frame.statics
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data()
	if buffers == null or scene == null: return
	var size := buffers.get_internal_size()
	if size.x <= 0 or size.y <= 0: return
	var scale := clampi(int(frame.get("scale", 1)), 1, 4)
	if (size != _size or scale != _scale) and (test_failure == "resize" or not _resize(size, scale)):
		_fail("the %d×%d images could not be created" % [size.x, size.y])
		return
	var started := Time.get_ticks_usec()
	_rd.capture_timestamp("PT begin")
	# Only once the renderer has made them (the first frame may come without).
	var moves := needs_motion_vectors and buffers.has_texture("render_buffers", "velocity")
	_write_frame(scene, frame, size, moves)
	_run_skins()
	_expand()
	if _ready_state == FAILED: return
	if _refresh_glows: _measure_glows()
	if _grid_pending: _sort_lamps(_light_count)
	_rd.capture_timestamp("PT expanded")
	if not _build_scene(instances, frame):
		# The camera advanced but the history images did not.
		history_reset = true
		return
	if not _stirring.is_empty(): _settle()
	_rd.capture_timestamp("PT scene built")
	_trace(buffers, scene, frame, size, moves)
	_rd.capture_timestamp("PT end")
	_mutex.lock()
	_traced_frames += 1
	_timing = {"render_cpu_us": Time.get_ticks_usec() - started, "last_sample": (_sample_number - 1) & 0xffffffff}
	_mutex.unlock()

# -- scene snapshot -------------------------------------------------------------

func _texture_array(side: int, count: int, mips: int) -> RID:
	var format := RDTextureFormat.new()
	format.texture_type = RenderingDevice.TEXTURE_TYPE_2D_ARRAY
	format.width = side
	format.height = side
	format.array_layers = count
	format.mipmaps = mips
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_SRGB
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT \
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
	return _rd.texture_create(format, RDTextureView.new())

# Only scan the packet when an upload exceeds the current allocation.
# Preserve layer numbers, including layers referenced by held geometry.
func _grow_textures(ops: Array, native: bool) -> bool:
	var kind := "sheet" if native else "layer"
	var capacity := sheets if native else layers
	var count := 1 if native else 8
	for op: Array in ops:
		if op[0] == kind: count = maxi(count, op[1] + 1)
	count = mini(capacity, nearest_po2(count))
	var side := sheet_size if native else layer_size
	var mips := 1 if native else _layer_mipmaps
	var old := _sheets if native else _albedo
	var previous := _sheet_storage if native else _layer_storage
	var made := RID() if test_failure == "textures" and previous > 0 else _texture_array(side, count, mips)
	if not made.is_valid(): return false
	for layer in previous:
		for mip in mips:
			var size := maxi(1, side >> mip)
			if _rd.texture_copy(old, made, Vector3.ZERO, Vector3.ZERO, Vector3(size, size, 1), mip, mip, layer, layer) != OK:
				_rd.free_rid(made)
				return false
	if native:
		_sheets = made
		_sheet_storage = count
	else:
		_albedo = made
		_layer_storage = count
	_sets.clear()
	_rd.free_rid(old)
	return true

func _disable_mips() -> void:
	_mips.clear()
	_mips = null
	push_warning("Path tracing: colour mip filtering unavailable, using the uploaded mipmaps")

func _apply_ops(ops: Array) -> void:
	# Pose, skin and material updates leave allocation counts unchanged.
	# Avoid scanning every skipped object on each animation frame.
	var limits_changed := _stats.is_empty() and not ops.is_empty()
	var colours: Variant   # allocated only when a colour layer arrives
	# A level can arrive in a single packet. Allocate for its initial batch
	# once, before there is data to copy or any skin bindings to rebuild.
	if _rd != null and _slots.is_empty() and ops.size() > 1:
		var vertices := 0
		var corners := 0
		for op: Array in ops:
			if op[0] == "define":
				var added: int = op[4].size() / 4
				if vertices + int(op[3]) <= _vertex_capacity and corners + added <= _corner_capacity:
					vertices += int(op[3])
					corners += added
		if vertices > _vertex_storage or corners > _corner_storage:
			if not _grow_geometry(vertices, corners):
				_fail("could not grow the geometry buffers")
				return
	for op: Array in ops:
		match op[0]:
			"reset":
				_clear_scene(op[1])
				limits_changed = true
			"colour_mips":
				var index: int = op[1]
				if _mips != null and index >= 0 and index < _layer_storage:
					if colours == null: colours = {}
					colours[index] = true
			"sheet", "layer":
				var native: bool = op[0] == "sheet"
				var index: int = op[1]
				if index < 0 or index >= (sheets if native else layers):
					push_warning("Path tracing: texture index outside the configured budget")
					continue
				if index >= (_sheet_storage if native else _layer_storage):
					if not _grow_textures(ops, native):
						_fail("could not grow the texture array")
						return
					limits_changed = true
				if _rd.texture_update(_sheets if native else _albedo, index, op[2]) != OK:
					push_warning("Path tracing: texture upload failed")
				elif not native and _mips != null:
					# Multiple submissions can reach one render callback. Use
					# the role of the final successful upload of each layer.
					if op.size() > 3 and op[3]:
						if colours == null: colours = {}
						colours[index] = true
					elif colours != null: colours.erase(index)
			"define":
				_define(op)
				limits_changed = true
				if _ready_state == FAILED: return
			"material": _update_material(op[1], op[2])
			"uv": _update_uv(op[1], op[2])
			"stir":
				if _slots.has(op[1]): _stir(op[1])
			"pose": _pose(op[1], op[2])
			"deform": _deform(op[1], op[2])
			"glow":
				_glow(op)
				limits_changed = true
				if _ready_state == FAILED: return
			"skin":
				_skin(op)
				if _ready_state == FAILED: return
			"skin_pose":
				_skin_pose(op[1], op[2])
				if _ready_state == FAILED: return
			"bones": _bones(op[1], op[2])
			"free":
				limits_changed = true
				if _free_slot(op[1], true): _capacity_released = true
				_skipped.erase(op[1])
				_capacity_skips.erase(op[1])
	if colours != null and not colours.is_empty():
		if not _mips.correct(_albedo, _sampler, PackedInt32Array(colours.keys())): _disable_mips()
	# Something went: does anything left out fit now?
	if _capacity_released:
		_capacity_released = false
		if not _rebuild_wanted and _slots.size() < object_capacity:
			for size: Vector2i in _capacity_skips.values():
				if _vertex_ranges.fits_packed(size.x) and _corner_ranges.fits_packed(size.y):
					_rebuild_wanted = true
					break
	_callbacks += 1
	if _rebuild_wanted and _callbacks - _last_rebuild >= REBUILD_INTERVAL:
		_rebuild_wanted = false
		_last_rebuild = _callbacks
		_rebuilds += 1
		limits_changed = true
		_mutex.lock()
		_overflow = true
		_mutex.unlock()
	if limits_changed: _publish_stats()

func _clear_scene(full := true) -> void:
	for id: int in _slots.keys(): _free_slot(id)
	_group_lists.clear()
	_held_ids.clear()
	_steady_count = 0
	_scene_list.clear()
	_steady_for = []
	# (a new scene may count its versions from the start again)
	_statics = []
	_static_version = -1
	_changed.clear()
	_scene_stale = true
	_last_instances = []
	_dynamic_pool.clear()
	_moving_kept.clear()
	_vertex_ranges.clear()
	_corner_ranges.clear()
	_glow_ranges.clear()
	_next_slot = 0
	_free_indices.clear()
	_dirty.clear()
	_expanded.clear()
	_new_geometry.clear()
	_pose_jobs = 0
	_upload_base = 0
	_expand_count = 0
	_skin_dirty.clear()
	_stirring.clear()
	_skipped.clear()
	_capacity_skips.clear()
	_capacity_released = false
	_rebuild_wanted = false
	if full: history_reset = true

# The BLAS references _corners directly, so that buffer stays at its final
# address. Storage buffers can grow without rebuilding any BLAS.
func _larger_buffer(old: RID, bytes: int, wanted: int) -> RID:
	var fail := (test_failure == "grow" and old == _indices) or (test_failure == "glow_grow" and old == _glows)
	if test_failure == "jobs" and old == _jobs: fail = true
	var made := RID() if fail else _rd.storage_buffer_create(wanted)
	if made.is_valid() and bytes > 0 and not _slots.is_empty() and _rd.buffer_copy(old, made, 0, 0, bytes) != OK:
		_rd.free_rid(made)
		made = RID()
	# Failure retires the effect as well, so always release the old RID.
	_rd.free_rid(old)
	return made

func _grow_geometry(vertices: int, corners: int) -> bool:
	if vertices > _vertex_storage:
		var count := mini(_vertex_capacity, nearest_po2(vertices))
		# Freeing the old source also invalidates the skin bindings.
		_source = _larger_buffer(_source, _vertex_storage * 12, count * 12)
		if not _source.is_valid(): return false
		_source_uv = _larger_buffer(_source_uv, _vertex_storage * 8, count * 8)
		if not _source_uv.is_valid(): return false
		_vertex_storage = count
		for slot: Dictionary in _slots.values():
			if not slot.skin.is_empty():
				_bind_skin(slot)
				if not slot.skin.set.is_valid(): return false
	if corners > _corner_storage:
		var count := mini(_corner_capacity, nearest_po2(corners))
		_indices = _larger_buffer(_indices, _corner_storage * 4, count * 4)
		if not _indices.is_valid(): return false
		_corner_uv = _larger_buffer(_corner_uv, _corner_storage * 8, count * 8)
		if not _corner_uv.is_valid(): return false
		_corner_storage = count
		_sets.clear()
	_expand_set = RID()
	return true

func _define(op: Array) -> void:
	var id: int = op[1]
	if _free_slot(id, true): _capacity_released = true
	_skipped.erase(id)
	_capacity_skips.erase(id)
	var positions: PackedByteArray = op[2]
	var vertices: int = op[3]
	var index_bytes: PackedByteArray = op[4]
	var uv_bytes: PackedByteArray = op[5]
	var dynamic: bool = op.size() > 6 and op[6]
	var corners := index_bytes.size() / 4
	if corners == 0 or corners % 3 != 0 or vertices <= 0: return
	var slot_room := not _free_indices.is_empty() or _next_slot < object_capacity
	var vertex := _vertex_ranges.allocate(vertices) if slot_room else -1
	var corner := _corner_ranges.allocate(corners) if vertex >= 0 else -1
	if corner < 0:
		if vertex >= 0: _vertex_ranges.release(vertex, vertices)
		var packed := slot_room and _vertex_ranges.fits_packed(vertices) and _corner_ranges.fits_packed(corners)
		if packed: _rebuild_wanted = true
		_capacity_skips[id] = Vector2i(vertices, corners)
		_skip(id, not packed)
		return
	if vertex + vertices > _vertex_storage or corner + corners > _corner_storage:
		if not _grow_geometry(vertex + vertices, corner + corners):
			_fail("could not grow the geometry buffers")
			return
	var recycled := not _free_indices.is_empty()
	var slot_index: int = _free_indices.pop_back() if recycled else _next_slot
	# The previous frame may still refer to the former occupant. Keep the
	# movement flag through the first draw (_settle runs before tracing).
	if recycled: _stirring[id] = _stir_clock + 2
	if slot_index == _next_slot: _next_slot += 1
	# The slot's last holder may have left its own.
	if _deform_vec4 > 0: _rd.buffer_clear(_deforms, slot_index * _deform_vec4 * 16, _deform_vec4 * 16)
	var groups := (corners + 63) / 64
	var jobs := PackedInt32Array()
	jobs.resize(groups * 4)
	for g in groups:
		jobs[g * 4] = vertex
		jobs[g * 4 + 1] = corner + g * 64   # the indices sit at the slot's corner range
		jobs[g * 4 + 2] = corner + g * 64
		jobs[g * 4 + 3] = mini(64, corners - g * 64) | slot_index << 7
	var slot := {"index": slot_index, "vertex": vertex, "vertices": vertices, "corner": corner, "corners": corners,
		"jobs": jobs, "dynamic": dynamic, "rest": positions if dynamic else PackedByteArray(), "skin": {}, "blas": RID(),
		"facing": DOUBLE_SIDED, "cut": false, "posed": false, "box": op[7] if op.size() > 7 else AABB()}
	_slots[id] = slot
	_rd.buffer_update(_source, vertex * 12, mini(positions.size(), vertices * 12), positions)
	_rd.buffer_update(_source_uv, vertex * 8, mini(uv_bytes.size(), vertices * 8), uv_bytes)
	_rd.buffer_update(_indices, corner * 4, index_bytes.size(), index_bytes)
	var geometry := RDAccelerationStructureGeometry.new()
	geometry.flags = RenderingDevice.ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT
	# (the hook may count what a ray passes)
	if _open_hook: geometry.flags |= RenderingDevice.ACCELERATION_STRUCTURE_GEOMETRY_NO_DUPLICATE_ANY_HIT_INVOCATION_BIT
	geometry.vertex_buffer = _corners
	geometry.vertex_offset = corner * 12
	geometry.vertex_stride = 12
	geometry.vertex_count = corners
	geometry.vertex_format = RenderingDevice.DATA_FORMAT_R32G32B32_SFLOAT
	var geometries: Array[RDAccelerationStructureGeometry] = [geometry]
	slot.blas = _rd.blas_create(geometries, RenderingDevice.ACCELERATION_STRUCTURE_PREFER_FAST_BUILD_BIT if dynamic
		else RenderingDevice.ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT)
	if not slot.blas.is_valid():
		_free_slot(id)
		_skip(id, true)
		return
	_dirty[id] = true
	_new_geometry[id] = true

func _skip(id: int, for_good: bool) -> void:
	if not _skipped.has(id): _skipped_total += 1
	_skipped[id] = for_good
	if for_good and not _warned:
		_warned = true
		push_warning("Path tracing: the scene is larger than the traced geometry budget (vertices %d/%d, corners %d/%d, objects %d/%d); what does not fit keeps raster light" % [
			_vertex_ranges.used, _vertex_ranges.capacity, _corner_ranges.used, _corner_ranges.capacity, _slots.size(), object_capacity])

func _publish_stats() -> void:
	# Only count live allocations that failed even with packed buffers.
	# Fragmentation waits and BLAS creation failures are separate reasons.
	var over_budget := 0
	for id: int in _capacity_skips:
		if _skipped[id]: over_budget += 1
	var stats := {"vertices": _vertex_ranges.used, "vertex_capacity": _vertex_ranges.capacity, "corner_capacity": _corner_ranges.capacity, "corners": _corner_ranges.used, "slots": _slots.size(),
		"vertex_storage": _vertex_storage, "corner_storage": _corner_storage, "job_storage": _job_storage,
		"glow_storage": _glow_storage, "glow_triangles": _glow_ranges.used,
		"layer_storage": _layer_storage, "sheet_storage": _sheet_storage,
		"skipped": _skipped.size(), "skipped_over_budget": over_budget, "skipped_total": _skipped_total, "rebuilds": _rebuilds}
	_mutex.lock()
	_stats = stats
	_mutex.unlock()

## The record's flags pick the instance facing.
func _update_material(id: int, record: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty(): return
	var flags := record.decode_u32(8)
	# A different frame in an alpha atlas can change the entire silhouette.
	# Set the bit as part of this upload, without a second buffer update.
	if not _new_geometry.has(id) and ((flags | int(slot.get("flags", 0))) & SURFACE_ALPHA) != 0:
		_stirring[id] = _stir_clock + STIR_FOR
	# Vulkan's ray-facing test sees Godot's raster fronts with reversed winding.
	var facing := RenderingDevice.ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FLIP_FACING_BIT if (flags & SURFACE_PRIMARY_CULL_BACK) != 0 else DOUBLE_SIDED
	var cut := _all_open or (flags & _open_flags) != 0
	if cut: _cut[id] = true
	else: _cut.erase(id)
	if (flags & SURFACE_GLASS) != 0: _glass_slots[id] = true
	else: _glass_slots.erase(id)
	if slot.facing != facing or slot.cut != cut: _changed[id] = true
	slot.facing = facing
	slot.cut = cut
	record = record.duplicate()
	if record.size() < SLOT_BYTES: record.append_array(PackedInt32Array([-1, -1, 0, 0]).to_byte_array())
	record.encode_u32(0, slot.corner)
	slot.flags = flags & ~SURFACE_PRIMARY_CULL_BACK
	record.encode_u32(8, slot.flags | (STIRS if _stirring.has(id) else 0))
	_rd.buffer_update(_slot_buffer, slot.index * SLOT_BYTES, SLOT_BYTES, record)

func _update_uv(id: int, bytes: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if not slot.has("flags") or bytes.size() != 16: return
	_rd.buffer_update(_slot_buffer, slot.index * SLOT_BYTES + 48, 16, bytes)
	if slot.cut: _stir(id)

## Something moved or bent: the light under its shadow keeps up with it (pt_shaders.gd STIR_HISTORY).
func _stir(id: int) -> void:
	var known := _stirring.has(id)
	_stirring[id] = _stir_clock + STIR_FOR
	if not known: _mark_stirring(id, true)

func _mark_stirring(id: int, on: bool) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty() or not slot.has("flags"): return
	_rd.buffer_update(_slot_buffer, slot.index * SLOT_BYTES + 8, 4, PackedInt32Array([int(slot.flags) | (STIRS if on else 0)]).to_byte_array())

## Once a frame: what has come to rest.
func _settle() -> void:
	_stir_clock += 1
	# The clock advances one frame at a time. While the same objects keep
	# moving, no deadline is due and we can skip copying and visiting every ID.
	if _stirring.find_key(_stir_clock) == null: return
	for id: int in _stirring.keys():
		if _stirring[id] > _stir_clock: continue
		_stirring.erase(id)
		_mark_stirring(id, false)

func _pose(id: int, positions: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty(): return
	if not positions.is_empty():
		if positions.size() != slot.vertices * 12: return
		_rd.buffer_update(_source, slot.vertex * 12, positions.size(), positions)
	_stir(id)
	_dirty[id] = true

## Sampling tables occupy dense ranges independent of the BLAS corners.
## Repack only when fragmentation prevents an otherwise valid allocation.
func _reserve_glow(slot: Dictionary, count: int) -> bool:
	if slot.has("glow_start"): return true
	var start := _glow_ranges.allocate(count)
	var repack := start < 0
	var needed := _glow_ranges.used + count if repack else _glow_ranges.high
	if needed > _glow_ranges.capacity: return false
	if repack or needed > _glow_storage:
		var capacity := mini(_glow_ranges.capacity, nearest_po2(maxi(64, needed)))
		if repack:
			var buffer := _rd.storage_buffer_create(capacity * 8)
			if not buffer.is_valid(): return false
			var packed := Ranges.new(_glow_ranges.capacity)
			var moved := {}
			for id: int in _slots:
				var live: Dictionary = _slots[id]
				if not live.has("glow_start"): continue
				var size: int = live.corners / 3
				var offset := packed.allocate(size)
				if _rd.buffer_copy(_glows, buffer, live.glow_start * 8, offset * 8, size * 8) != OK:
					_rd.free_rid(buffer)
					return false
				moved[id] = offset
			for id: int in moved: _slots[id].glow_start = moved[id]
			_glow_ranges = packed
			start = _glow_ranges.allocate(count)
			_rd.free_rid(_glows)
			_glows = buffer
		else:
			_glows = _larger_buffer(_glows, _glow_storage * 8, capacity * 8)
			if not _glows.is_valid(): return false
		_glow_storage = capacity
		_sets.clear()
		_glow_set = RID()
	slot.glow_start = start
	return true

func _glow(op: Array) -> void:
	if not _with_glows: return
	var slot: Dictionary = _slots.get(op[1], {})
	if slot.is_empty(): return
	var table: PackedByteArray = op[2]
	slot.area = float(op[3])
	slot.bounds = op[4]
	var count: int = slot.corners / 3
	# Larger posed meshes draw uniformly and never access the table.
	if slot.dynamic and count > SHADERS.POSED_LIMIT: return
	if not _reserve_glow(slot, count):
		_fail("could not grow the emissive triangle tables")
		return
	if slot.dynamic: return
	if table.size() < count * 8 or _rd.buffer_update(_glows, slot.glow_start * 8, count * 8, table) != OK:
		_fail("could not upload the emissive triangle table")

## Light records of the glowing surfaces (pt_shaders.gd is_glow), and as many
## of their transforms.
func _glow_records(glows: Array) -> Array[PackedFloat32Array]:
	# Each light and its transform take four rows apiece. Pack only the
	# first valid pairs that fit, before making room for them among lamps.
	var rows := mini(glows.size(), light_limit / 2) * 4
	var records := PackedVector4Array()
	var turns := PackedVector4Array()
	records.resize(rows)
	turns.resize(rows)
	var row := 0
	for glow: Array in glows:
		if row == rows: break
		var slot: Dictionary = _slots.get(glow[0], {})
		if slot.is_empty() or not slot.has("area") or (not slot.posed and not _dirty.has(glow[0])): continue
		var place: Transform3D = glow[1]
		var radiance: Color = glow[2]
		var x := place.basis.x
		var y := place.basis.y
		var z := place.basis.z
		var o := place.origin
		if slot.get("dynamic", false):
			# Stable CPU record for colour history. The GPU fills in the
			# actual centre, radius, padded reach and current world area.
			records[row] = Vector4(o.x, o.y, o.z, 0.0)
			records[row + 1] = Vector4(radiance.r, radiance.g, radiance.b, glow[3])
			records[row + 2] = Vector4(slot.index, slot.corners / 3, 0.0, -4.5)
			records[row + 3] = Vector4(0.0, 0.0, glow[3], -1.0)
			_posed_glows.append(Vector3i(slot.corner, slot.corners / 3, row / 4))
			if _dirty.has(glow[0]): _refresh_glows = true
		else:
			var bounds: AABB = place * (slot.bounds as AABB)
			var at := bounds.get_center()
			var radius := bounds.size.length() * 0.5
			var scale := absf(place.basis.determinant()) ** (2.0 / 3.0)
			records[row] = Vector4(at.x, at.y, at.z, radius)
			records[row + 1] = Vector4(radiance.r, radiance.g, radiance.b, float(glow[3]) + radius)
			records[row + 2] = Vector4(slot.index, slot.corners / 3, slot.area * scale, -4.0)
			records[row + 3] = Vector4(slot.area, 0.0, 0.0, -1.0)
		turns[row] = Vector4(x.x, y.x, z.x, o.x)
		turns[row + 1] = Vector4(x.y, y.y, z.y, o.y)
		turns[row + 2] = Vector4(x.z, y.z, z.z, o.z)
		# Fourth transform row is free. Two halves keep the offset exact
		# even for a custom budget above the integer range of float32.
		var start: int = slot.get("glow_start", 0)
		turns[row + 3] = Vector4(start & 65535, start >> 16, 0, 0)
		row += 4
	records.resize(row)
	turns.resize(row)
	return [records.to_byte_array().to_float32_array(), turns.to_byte_array().to_float32_array()]

func _deform(id: int, bytes: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty() or _deform_vec4 == 0 or bytes.size() != _deform_vec4 * 16: return
	_rd.buffer_update(_deforms, slot.index * bytes.size(), bytes.size(), bytes)
	# Wind can move a shadow without changing either pose or transform.
	# The initial constants only establish the shape of a new mesh.
	if not _new_geometry.has(id): _stir(id)
	_dirty[id] = true

func _skin(op: Array) -> void:
	var slot: Dictionary = _slots.get(op[1], {})
	if slot.is_empty(): return
	_skin_dirty.erase(op[1])
	_free_skin(slot)
	var bones: PackedByteArray = op[2]
	var weights: PackedByteArray = op[3]
	var binds: int = op[4]
	var rest: PackedByteArray = slot.rest
	if binds <= 0 or rest.size() != slot.vertices * 12 or weights.size() != bones.size(): return
	if bones.size() != slot.vertices * 16 and bones.size() != slot.vertices * 32: return
	var token: RefCounted = op[5] if op.size() > 5 else null
	var shared: Dictionary = _skin_inputs.get(token, {})
	# A collector can apply one surface's weights to custom rest geometry.
	# Never share a different rest pose or a changed set of weights.
	if not shared.is_empty() and (shared.rest != rest or shared.bones != bones or shared.weights != weights):
		token = null
		shared = {}
	if shared.is_empty():
		var buffers: Array[RID] = [_rd.storage_buffer_create(rest.size(), rest), _rd.storage_buffer_create(bones.size(), bones),
			_rd.storage_buffer_create(weights.size(), weights)]
		shared = {"rest": rest, "bones": bones, "weights": weights, "buffers": buffers, "users": 0}
		if token != null: _skin_inputs[token] = shared
	shared.users += 1
	# Matrices and output vertices belong to the instance, even for
	# two characters that happen to be in the same pose this frame.
	slot.skin = {"inputs": shared, "matrices": _rd.storage_buffer_create(binds * 48), "binds": binds,
		"groups": bones.size() / (slot.vertices * 16), "set": RID(), "token": token, "morph": RID()}
	if not slot.skin.matrices.is_valid():
		_fail("could not allocate the skin matrices")
		return
	for rid: RID in shared.buffers:
		if not rid.is_valid():
			_fail("could not allocate the skin inputs")
			return
	_bind_skin(slot)
	if not slot.skin.set.is_valid(): _fail("could not bind the skin inputs")

func _bind_skin(slot: Dictionary) -> void:
	var made: Array[RID] = slot.skin.inputs.buffers
	var rest: RID = slot.skin.morph if slot.skin.morph.is_valid() else made[0]
	var uniforms: Array[RDUniform] = [_storage(0, rest), _storage(1, made[1]), _storage(2, made[2]), _storage(3, slot.skin.matrices), _storage(4, _source)]
	slot.skin.set = _rd.uniform_set_create(uniforms, _skin_shader, 0)

func _skin_pose(id: int, positions: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty() or slot.skin.is_empty(): return
	if not positions.is_empty() and positions.size() != slot.vertices * 12: return
	# Only instances with an active blend need their own rest input.
	var morph: RID = slot.skin.morph
	if positions.is_empty() and not morph.is_valid(): return
	if morph.is_valid() and not positions.is_empty():
		if _rd.buffer_update(morph, 0, positions.size(), positions) != OK:
			_fail("could not update the skin pose")
			return
	else:
		if _rd.uniform_set_is_valid(slot.skin.set): _rd.free_rid(slot.skin.set)
		if morph.is_valid(): _rd.free_rid(morph)
		slot.skin.morph = RID() if positions.is_empty() else _rd.storage_buffer_create(positions.size(), positions)
		if not positions.is_empty() and not slot.skin.morph.is_valid():
			_fail("could not allocate the skin pose")
			return
		_bind_skin(slot)
		if not slot.skin.set.is_valid():
			_fail("could not bind the skin pose")
			return
	_stir(id)
	_skin_dirty[id] = true
	_dirty[id] = true

func _bones(id: int, matrices: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty() or slot.skin.is_empty() or matrices.size() != slot.skin.binds * 48: return
	_rd.buffer_update(slot.skin.matrices, 0, matrices.size(), matrices)
	_stir(id)
	_skin_dirty[id] = true
	_dirty[id] = true

func _free_skin(slot: Dictionary) -> void:
	if slot.skin.is_empty(): return
	if _rd.uniform_set_is_valid(slot.skin.set): _rd.free_rid(slot.skin.set)
	if slot.skin.matrices.is_valid(): _rd.free_rid(slot.skin.matrices)
	if slot.skin.morph.is_valid(): _rd.free_rid(slot.skin.morph)
	var shared: Dictionary = slot.skin.inputs
	shared.users -= 1
	if shared.users == 0:
		if slot.skin.token != null: _skin_inputs.erase(slot.skin.token)
		for rid: RID in shared.buffers:
			if rid.is_valid(): _rd.free_rid(rid)
	slot.skin = {}

func _free_slot(id: int, notify_shadow := false) -> bool:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty(): return false
	# A vacated slot can be the last blocker of a now unshadowed pixel.
	if notify_shadow and not _stirring.has(id) and not _new_geometry.has(id):
		_mark_stirring(id, true)
	_changed[id] = true
	_cut.erase(id)
	_glass_slots.erase(id)
	_posed_tables.erase(slot.corner)
	_free_skin(slot)
	if slot.blas.is_valid(): _rd.free_rid(slot.blas)
	_vertex_ranges.release(slot.vertex, slot.vertices)
	_corner_ranges.release(slot.corner, slot.corners)
	if slot.has("glow_start"): _glow_ranges.release(slot.glow_start, slot.corners / 3)
	_free_indices.append(slot.index)
	_slots.erase(id)
	_dirty.erase(id)
	_new_geometry.erase(id)
	_skin_dirty.erase(id)
	_stirring.erase(id)
	return true

func _run_skins() -> void:
	if _skin_dirty.is_empty(): return
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _skin_pipeline)
	for id: int in _skin_dirty:
		var slot: Dictionary = _slots[id]
		if not slot.skin.set.is_valid(): continue
		var push := PackedInt32Array([slot.vertex, slot.vertices, slot.skin.binds, slot.skin.groups]).to_byte_array()
		_rd.compute_list_bind_uniform_set(list, slot.skin.set, 0)
		_rd.compute_list_set_push_constant(list, push, push.size())
		var groups := (int(slot.vertices) + 63) / 64
		var rows := (groups + MAX_GROUPS - 1) / MAX_GROUPS
		_rd.compute_list_dispatch(list, (groups + rows - 1) / rows, rows, 1)
	_rd.compute_list_end()
	_skin_dirty.clear()

## Keep recurring pose jobs at the start of the buffer. Append new
## definitions after them so a streamed object needs just one upload.
func _expansion_jobs() -> PackedByteArray:
	# _write_frame has already checked _dirty for animated emitters.
	# A reused ID must leave the cached prefix before using its new ranges.
	if not _new_geometry.is_empty():
		if _new_geometry.size() == _dirty.size(): _dirty.clear()
		else:
			for id: int in _new_geometry: _dirty.erase(id)
	var jobs := PackedInt32Array()
	if _expanded == _dirty:
		_upload_base = _pose_jobs
	else:
		_upload_base = 0
		for id: int in _dirty: jobs.append_array(_slots[id].jobs)
		_pose_jobs = jobs.size() / 4
		var previous := _expanded
		_expanded = _dirty
		_dirty = previous
	for id: int in _new_geometry: jobs.append_array(_slots[id].jobs)
	_expand_count = _upload_base + jobs.size() / 4
	return jobs.to_byte_array()

func _expansion_set(index: int, uniforms: Array[RDUniform]) -> RID:
	return UniformSetCacheRD.get_cache(_expand_shader, index, uniforms)

## New and posed objects: indexed vertices to corners (GPU), then their BLAS.
func _expand() -> void:
	if _dirty.is_empty(): return
	var bytes := _expansion_jobs()
	if _expand_count > _job_storage:
		# At most one partial group per surface. Only the reusable prefix
		# survives growth, as the remaining jobs are about to be uploaded.
		_job_storage = mini(nearest_po2(_expand_count), _corner_capacity / 64 + object_capacity)
		_jobs = _larger_buffer(_jobs, _upload_base * 16, _job_storage * 16)
		if not _jobs.is_valid():
			_fail("could not grow the geometry job buffer")
			return
		_expand_set = RID()
		_publish_stats()
	if not bytes.is_empty() and _rd.buffer_update(_jobs, _upload_base * 16, bytes.size(), bytes) != OK:
		_fail("could not upload the geometry jobs")
		return
	if not _rd.uniform_set_is_valid(_expand_set) or not _rd.uniform_set_is_valid(_expand_frame_set):
		var uniforms: Array[RDUniform] = [_storage(0, _source), _storage(1, _indices), _storage(2, _corners), _storage(3, _source_uv), _storage(4, _corner_uv), _storage(5, _jobs), _storage(6, _deforms)]
		_expand_set = _expansion_set(0, uniforms)
		_expand_frame_set = _expansion_set(1, [frame_uniform()])
	var base := 0
	while base < _expand_count:
		var groups := mini(_expand_count - base, MAX_GROUPS)
		var push := PackedInt32Array([base, _pose_jobs, 0, 0]).to_byte_array()
		var list := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(list, _expand_pipeline)
		_rd.compute_list_bind_uniform_set(list, _expand_set, 0)
		_rd.compute_list_bind_uniform_set(list, _expand_frame_set, 1)
		_rd.compute_list_set_push_constant(list, push, push.size())
		_rd.compute_list_dispatch(list, groups, 1, 1)
		_rd.compute_list_end()
		base += groups
	_build_geometry(_expanded)
	if not _new_geometry.is_empty():
		_build_geometry(_new_geometry)
		_new_geometry.clear()
	_dirty.clear()
	_scene_stale = true

func _build_geometry(ids: Dictionary) -> void:
	for id: int in ids:
		var slot: Dictionary = _slots[id]
		if not _posed_tables.is_empty(): _posed_tables.erase(slot.corner)
		if _rd.blas_build(slot.blas) == OK and not slot.posed:
			slot.posed = true
			_changed[id] = true

## A changed pose needs a TLAS build, but its instance descriptions can
## stay. Only revisit held groups for a version, reach or member change.
func _refresh_instances(instances: Array, frame: Dictionary) -> void:
	var reach: AABB = frame.get("reach", AABB())
	var steady := [_static_version, int(frame.get("held_list", -1)), reach]
	var fresh := not _changed.is_empty()
	var refresh := steady != _steady_for
	if refresh:
		_held_ids.clear()
	elif fresh:
		# Build the index only if this layout survives a slot change.
		# Groups include IDs that are outside reach or still waiting for a BLAS.
		if _held_ids.is_empty():
			for held: Array in _group_lists.values(): _held_ids.merge(held[3])
		for id: int in _changed:
			if _held_ids.has(id):
				refresh = true
				break
	if refresh:
		_steady_for = steady
		_scene_list = _held_instances(frame.get("groups", []), reach)
		_steady_count = _scene_list.size()
	if not refresh and instances == _last_instances:
		if not fresh: return
		var affected := false
		for entry: Array in instances:
			if _changed.has(entry[0]):
				affected = true
				break
		if not affected:
			_changed.clear()
			return
	# Only the render thread owns this array. Keep the held prefix in
	# place when a moving instance changes or leaves the scene.
	if _scene_list.size() != _steady_count: _scene_list.resize(_steady_count)
	if not instances.is_empty():
		_moving_list(instances, reach, fresh, _scene_list)
	_last_instances = instances
	_changed.clear()
	_scene_stale = true

func _build_scene(instances: Array, frame: Dictionary) -> bool:
	_refresh_instances(instances, frame)
	# Nothing built, moved, come or gone: last frame's stands.
	if not _scene_stale: return _tlas.is_valid()
	var list := _scene_list
	if list.is_empty():
		_scene_stale = true
		return false
	if list.size() > _tlas_capacity:
		if _tlas.is_valid(): _rd.free_rid(_tlas)
		_tlas_capacity = maxi(1024, nearest_po2(list.size()))
		_tlas = _rd.tlas_create(_tlas_capacity, RenderingDevice.ACCELERATION_STRUCTURE_PREFER_FAST_BUILD_BIT)
	_scene_stale = not _tlas.is_valid() or _rd.tlas_build(_tlas, list) != OK
	return not _scene_stale

## The statics and the held groups, each described again only when its version
## or something in it changed; those within reach.
func _held_instances(groups: Array, reach: AABB) -> Array[RDAccelerationStructureInstance]:
	var list: Array[RDAccelerationStructureInstance] = []
	var described := {}
	var bounded := reach.has_volume()
	for group: Array in [[&"", _static_version, _statics]] + groups:
		var held: Array = _group_lists.get(group[0], [])
		var stale: bool = held.is_empty() or held[1] != group[1]
		# A streamed chunk can change hundreds of slots at once. Check the
		# smaller set so each small group only visits its own surfaces then.
		if not stale and not _changed.is_empty():
			var members: Dictionary = held[3]
			var fewer := members.size() < _changed.size()
			var other := _changed if fewer else members
			for id: int in (members if fewer else _changed):
				if other.has(id):
					stale = true
					break
		# Unbounded scenes need no world-space boxes. Build them on the
		# first bounded frame even if the group version hasn't changed.
		if not stale and bounded and held[4].size() != held[2].size(): stale = true
		if stale:
			var ids := {}
			var made: Array[RDAccelerationStructureInstance] = []
			var around: Array[AABB] = []
			for entry: Array in group[2]:
				ids[entry[0]] = true
				var slot: Dictionary = _slots.get(entry[0], {})
				if slot.is_empty() or not slot.posed: continue
				made.append(_describe(entry, slot, RDAccelerationStructureInstance.new()))
				if bounded: around.append(entry[1] * slot.box if slot.box.has_surface() else EVERYWHERE)
			held = [group[0], group[1], made, ids, around]
		described[group[0]] = held
		if not bounded:
			list.append_array(held[2])
			continue
		var boxes: Array[AABB] = held[4]
		for i in boxes.size():
			if reach.intersects(boxes[i]): list.append(held[2][i])
	_group_lists = described
	return list

## The moving objects. One as it was last frame keeps its description: making
## it anew costs more than all the rest here.
func _moving_list(entries: Array, reach: AABB, fresh: bool, list: Array[RDAccelerationStructureInstance] = []) -> Array[RDAccelerationStructureInstance]:
	var known := 0 if reach != _moving_reach else mini(_last_instances.size(), _moving_kept.size())
	_moving_reach = reach
	var bounded := reach.has_volume()
	for i in entries.size():
		var entry: Array = entries[i]
		var cached := i < known and (not fresh or not _changed.has(entry[0]))
		if cached and entry == _last_instances[i]:
			if _moving_kept[i]: list.append(_dynamic_pool[i])
			continue
		if i == _dynamic_pool.size():
			_dynamic_pool.append(RDAccelerationStructureInstance.new())
			_moving_kept.append(0)
		var reuse := false
		if i < _last_instances.size():
			var before: Array = _last_instances[i]
			if entry[0] == before[0]:
				if entry[1] != before[1]: _stir(entry[0])
				reuse = cached and _moving_kept[i] and entry[2] == before[2] \
					and entry.size() == before.size() and (entry.size() == 3 or entry[3] == before[3])
		var instance := _dynamic_pool[i]
		# A move alone cannot hide an instance unless this frame has a reach.
		if not reuse or bounded:
			var slot: Dictionary = _slots.get(entry[0], {})
			if slot.is_empty() or not slot.posed or (bounded and slot.box.has_surface() and not reach.intersects(entry[1] * slot.box)):
				_moving_kept[i] = 0
				continue
			if not reuse: _describe(entry, slot, instance)
			_moving_kept[i] = 1
		if reuse: instance.transform = entry[1]
		list.append(instance)
	return list

func _describe(entry: Array, slot: Dictionary, instance: RDAccelerationStructureInstance) -> RDAccelerationStructureInstance:
	instance.transform = entry[1]
	instance.id = slot.index | (int(entry[3]) << 16 if entry.size() > 3 else 0)
	instance.mask = entry[2]
	instance.flags = slot.facing | (RenderingDevice.ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT if slot.cut else 0)
	instance.blas = slot.blas
	instance.hit_sbt_range = _hit_range
	return instance

# -- passes ---------------------------------------------------------------------

## The frame block, in pt_shaders.gd FRAME's order. The frame's keys:
##   sun_direction, sun_color, ambient    required, as the block documents them
##   lights          PackedFloat32Array, 16 a light (pt_scene.gd light records)
##   track_lamp_colour  false if the lamp history hook ignores all lamps this frame
##   tracked_lamps   optional PackedInt32Array of lamp indices the hook can track
##   history         the most frames of light a pixel keeps
##   samples         passes a frame (default 1): each costs as much as the first
##   bounces
##   fog, tuning, sky_top, sky_horizon, limits, view_flags, user   optional
##   sky_image       Image of the sky all round (pt_scene.gd sky_image), linear;
##                   a new Image object is uploaded, the same one is not
##   sky_strength    its brightness (default 1)
##   glows           glowing surfaces that give light: [id, Transform3D, mean
##                   radiance (Color), reach in metres]
##   textures        the game's Texture2Ds (user_textures of them)
##   filter_passes   smoothing steps, each twice as wide as the last (default 4)
##   scale           pixels a lighting sample covers each way: 1 (default) to 4
func _write_frame(scene: RenderSceneData, frame: Dictionary, size: Vector2i, moves: bool) -> void:
	var camera := scene.get_cam_transform()
	# The camera projection carries the renderer's depth correction
	# (get_ray_projection lacks it, and every primary ray would miss).
	var projection := scene.get_cam_projection()
	var view_projection := projection * Projection(camera.affine_inverse())
	_update_sky(frame.get("sky_image"))   # may reset history on this frame
	var flags := (1 if history_reset else 0) | int(frame.get("view_flags", 0)) | (16 if moves else 0) | (0 if _cut.is_empty() else 32)
	if view_projection == _previous_view_projection and camera.origin == _previous_camera:
		flags |= 64
	# Match view writes diagnostic colours and no usable lighting history.
	history_reset = (flags & VIEW_MATCH) != 0
	var head := PackedVector4Array()
	for matrix: Projection in [projection.inverse(), Projection(camera), _previous_view_projection]:
		head.append_array([matrix.x, matrix.y, matrix.z, matrix.w])
	head.append_array([Vector4(camera.origin.x, camera.origin.y, camera.origin.z, 1.0), Vector4(_previous_camera.x, _previous_camera.y, _previous_camera.z, 1.0),
		frame.sun_direction, frame.sun_color, frame.ambient])
	var lights: PackedFloat32Array = frame.lights
	var light_count := lights.size() / LIGHT_FLOATS
	var had_poses := not _posed_glows.is_empty()
	_posed_glows.clear()
	_refresh_glows = false
	_grid_pending = false
	if _with_glows and frame.has("glows") and (not frame.glows.is_empty() or light_count > light_limit):
		# A copy: the packet's own must stay as it came.
		lights = lights.duplicate()
		# They come first: one without a record gives no light at all.
		var glowing := _glow_records(frame.glows)
		var glow_lights := glowing[0]
		var turns := glowing[1]
		var room := light_limit * LIGHT_FLOATS - 2 * glow_lights.size()
		if lights.size() > room: lights.resize(room)
		_first_glow = lights.size() / LIGHT_FLOATS
		light_count = (lights.size() + glow_lights.size()) / LIGHT_FLOATS
		for i in glow_lights.size() / LIGHT_FLOATS: glow_lights[i * LIGHT_FLOATS + 13] = light_count + i
		lights.append_array(glow_lights)
		lights.append_array(turns)
	light_count = mini(light_count, light_limit)
	# Combined intensity need not reach zero when a lamp disappears.
	if light_count != _light_count: flags |= 256
	var light_bytes := lights.to_byte_array()
	var recoloured := PackedByteArray()
	if not lights.is_empty() and (light_bytes != _lights_sent or light_count != _light_count):
		_grid_changed = light_count != _light_count
		var grid := _lamp_pipeline.is_valid() and light_count > SHADERS.FEW_LAMPS
		var track := (flags & 1) == 0 and bool(frame.get("track_lamp_colour", true))
		if _light_count > 0 and (track or (grid and not _grid_changed)):
			var subset: PackedInt32Array = frame.get("tracked_lamps", PackedInt32Array())
			recoloured = _lamp_changes(light_bytes, light_count, track, subset)
			if not recoloured.is_empty(): flags |= 128
		_rd.buffer_update(_light_buffer, 0, mini(light_bytes.size(), light_limit * LIGHT_FLOATS * 4), light_bytes)
		# Uploading any lamp overwrites the GPU measurements too.
		_refresh_glows = not _posed_glows.is_empty()
		_grid_pending = grid and (_grid_changed or had_poses)
	if _refresh_glows and _lamp_pipeline.is_valid() and light_count > SHADERS.FEW_LAMPS:
		_grid_pending = true
	_lights_sent = light_bytes
	_light_count = light_count
	var samples := maxi(int(frame.get("samples", 1)), 1)
	# (the images' half floats lose the small steps of a very long average)
	var history := maxi(int(frame.history), mini(int(frame.history) * samples, 256))
	var numbers := PackedInt32Array([_sample_number, size.x, size.y, flags, light_count, history, samples, int(frame.bounces)])
	var limits: Vector4 = frame.get("limits", Vector4.ZERO)
	limits.y = _scale
	limits.z = float(frame.get("sky_strength", 1.0)) if _sky.is_valid() else 0.0
	var tail := PackedVector4Array([frame.get("fog", Vector4.ZERO), frame.get("tuning", Vector4(1.0, 0.0, 0.5, 1.0)),
		frame.get("sky_top", Vector4.ZERO), frame.get("sky_horizon", Vector4(0.0, 0.0, 0.0, 1.0)), limits])
	var user: Array = frame.get("user", [])
	for i in _user_vec4: tail.append(user[i] if i < user.size() else Vector4.ZERO)
	tail.append(_previous_projection_origin)
	var data := head.to_byte_array()
	data.append_array(numbers.to_byte_array())
	data.append_array(tail.to_byte_array())
	assert(data.size() == SHADERS.FRAME_BYTES + _user_vec4 * 16)
	# Without flag 128 the previous mask is never read.
	data.append_array(recoloured)
	_rd.buffer_update(_frame_buffer, 0, data.size(), data)
	_frame_data = data
	_previous_view_projection = view_projection
	_previous_projection_origin = projection.w
	_previous_camera = camera.origin
	_frame_number += 1

## Build this lookup only for displaced records. Stationary lamps in the
## same slot have already found a match. Keep slot order for ambiguous pairs.
static func _displaced_lamps(before: PackedVector4Array, after: PackedVector4Array, start: int, old_count: int, count: int) -> Dictionary[Vector4, int]:
	var displaced: Dictionary[Vector4, int] = {}
	for j in range(start, old_count * 4, 4):
		var key := before[j]
		key.w = 0.0
		if j < count * 4:
			var current := after[j]
			current.w = 0.0
			if current == key: continue
		displaced[key] = -1 if displaced.has(key) else j
	return displaced

static func _colour_cut(a: Vector4, b: Vector4) -> bool:
	# Reach is independent of colour.
	a.w = 0.0
	b.w = 0.0
	return (a.normalized() - b.normalized()).length_squared() > 0.09

## A few flashes among many untracked lamps. Keep the search linear in
## the total light count by limiting the number of native searches.
func _selected_colours(before: PackedVector4Array, after: PackedVector4Array, count: int, subset: PackedInt32Array) -> PackedByteArray:
	var bits := PackedByteArray()
	var centres := PackedVector3Array()
	for i in subset:
		if i < 0 or i >= count: continue
		var at := i * 4
		var old := at
		var centre := after[at]
		centre.w = 0.0
		var prior := before[at] if i < _light_count else Vector4.INF
		prior.w = 0.0
		if prior != centre:
			if centres.is_empty():
				centres.resize(_light_count)
				for j in _light_count:
					var p := before[j * 4]
					# Ignore lamps already matched by slot, and only use a
					# unique match. Overlapping centres fall back to slot order.
					var current := after[j * 4] if j < count else Vector4.INF
					current.w = 0.0
					p.w = 0.0
					centres[j] = Vector3.INF if p == current else Vector3(p.x, p.y, p.z)
			var xyz := Vector3(centre.x, centre.y, centre.z)
			var pos := centres.find(xyz)
			if pos >= 0 and centres.find(xyz, pos + 1) == -1: old = pos * 4
			elif i >= _light_count: continue
		var a := before[old + 1]
		var b := after[at + 1]
		if a == b or not _colour_cut(a, b): continue
		if bits.is_empty(): bits.resize(((light_limit + 31) / 32) * 4)
		bits[i >> 3] |= 1 << (i & 7)
	return bits

## Only a centre, reach or count change needs a new grid. Compare hue
## independently of energy. The per-pixel brightness test handles flicker.
func _lamp_changes(lights: PackedByteArray, count: int, track_colour: bool, subset := PackedInt32Array()) -> PackedByteArray:
	var before := _lights_sent.to_vector4_array()
	var after := lights.to_vector4_array()
	var bits := PackedByteArray()
	if not track_colour or (not subset.is_empty() and subset.size() <= 32):
		# Grid bounds still depend on every lamp, even untracked ones.
		_grid_changed = count != _light_count
		if not _grid_changed:
			for j in range(0, count * 4, 4):
				if before[j] != after[j]:
					var a := before[j]
					var b := after[j]
					if a.x != b.x or a.y != b.y or a.z != b.z:
						_grid_changed = true
						break
				if before[j + 1].w != after[j + 1].w:
					_grid_changed = true
					break
		return _selected_colours(before, after, count, subset) if track_colour else bits
	var displaced: Dictionary[Vector4, int] = {}
	var indexed := false
	var centres := PackedVector3Array()
	var small := maxi(_light_count, count) <= 64
	for i in count:
		var at := i * 4
		var old := at
		if i >= _light_count or before[at] != after[at]:
			var centre := after[at]
			centre.w = 0.0
			var prior := before[at] if i < _light_count else Vector4.INF
			prior.w = 0.0
			if prior != centre:
				_grid_changed = true
				# Most moving lights have no exact match. For small packets
				# a native scan costs less than building a dictionary. Only
				# check for stationary slots and ambiguity on a hit.
				var matched := -1
				if small:
					if centres.is_empty():
						centres.resize(_light_count)
						for j in _light_count:
							var p := before[j * 4]
							centres[j] = Vector3(p.x, p.y, p.z)
					var xyz := Vector3(centre.x, centre.y, centre.z)
					var pos := centres.find(xyz)
					while pos >= 0:
						var current := after[pos * 4] if pos < count else Vector4.INF
						current.w = 0.0
						if current != centre:
							if matched >= 0:
								matched = -1
								break
							matched = pos * 4
						pos = centres.find(xyz, pos + 1)
				else:
					if not indexed:
						displaced = _displaced_lamps(before, after, at, _light_count, count)
						indexed = true
					matched = displaced.get(centre, -1)
				if matched >= 0: old = matched
				elif i >= _light_count: continue
		var a := before[old + 1]
		var b := after[at + 1]
		if a == b: continue
		if a.w != b.w: _grid_changed = true
		if not _colour_cut(a, b): continue
		if bits.is_empty(): bits.resize(((light_limit + 31) / 32) * 4)
		bits[i >> 3] |= 1 << (i & 7)
	return bits

func _measure_glows() -> void:
	if not _rd.uniform_set_is_valid(_glow_set):
		var buffers: Array[RDUniform] = [_storage(0, _corners), _storage(1, _light_buffer), _storage(2, _glows)]
		_glow_set = UniformSetCacheRD.get_cache(_glow_shader, 0, buffers)
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _glow_pipeline)
	_rd.compute_list_bind_uniform_set(list, _glow_set, 0)
	# All instances of one surface share a local area table. Only one
	# workgroup may write it. Light uploads and rigid motion leave the
	# table intact, while expanding new corners invalidates it.
	for job in _posed_glows:
		var first := ~job.x if _posed_tables.has(job.x) else job.x
		_posed_tables[job.x] = true
		var push := PackedInt32Array([first, job.y, _first_glow + job.z, _light_count + job.z]).to_byte_array()
		_rd.compute_list_set_push_constant(list, push, push.size())
		_rd.compute_list_dispatch(list, 1, 1, 1)
	_rd.compute_list_end()

# Which lamps reach where, for the rays.
func _sort_lamps(count: int) -> void:
	if not _rd.uniform_set_is_valid(_lamp_set):
		var lamp_set: Array[RDUniform] = [_storage(0, _light_buffer), _storage(1, _lamp_cells)]
		_lamp_set = UniformSetCacheRD.get_cache(_lamp_shader, 0, lamp_set)
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _lamp_pipeline)
	_rd.compute_list_bind_uniform_set(list, _lamp_set, 0)
	var push := PackedInt32Array([count, 0, 0, 0]).to_byte_array()
	_rd.compute_list_set_push_constant(list, push, push.size())
	_rd.compute_list_dispatch(list, SHADERS.MAX_LAMP_CELLS / 64, 1, 1)
	_rd.compute_list_end()
	_lamp_sorts += 1

## The same frame's next sample: new numbers, over what the one before it left.
func _next_sample() -> void:
	var at := 128
	for column: Vector4 in [_previous_view_projection.x, _previous_view_projection.y, _previous_view_projection.z, _previous_view_projection.w]:
		at = _put4(_frame_data, at, column)
	_put4(_frame_data, 208, Vector4(_previous_camera.x, _previous_camera.y, _previous_camera.z, 1.0))
	_put4(_frame_data, SHADERS.FRAME_BYTES - 16 + _user_vec4 * 16, _previous_projection_origin)
	_frame_data.encode_u32(272, _frame_data.decode_u32(272) + 1)
	_frame_data.encode_u32(284, (_frame_data.decode_u32(284) & ~(1 | 16 | 128 | 256)) | 64)
	_rd.buffer_update(_frame_buffer, 0, _frame_data.size(), _frame_data)

func _update_sky(image: Image) -> void:
	if image == _sky_image: return
	_sky_image = image
	if _sky.is_valid(): _rd.free_rid(_sky)
	_sky = RID()
	history_reset = true
	if image == null: return
	var picture: Image = image.duplicate()
	if picture.is_compressed(): picture.decompress()
	picture.clear_mipmaps()
	picture.convert(Image.FORMAT_RGBAF)
	picture.generate_mipmaps()
	picture.convert(Image.FORMAT_RGBAH)
	var format := RDTextureFormat.new()
	format.width = picture.get_width()
	format.height = picture.get_height()
	format.mipmaps = picture.get_mipmap_count() + 1
	format.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	_sky = _rd.texture_create(format, RDTextureView.new(), [picture.get_data()])

## The uniform sets of a frame: [trace's two, the smoothing's and the composite's
## frame block, the composite's, each smoothing pass's]. Making them anew each
## frame cost more than the rest of the recording.
func _bindings(parity: int, key: Array, passes: int, textures: Array[RID]) -> Array[RID]:
	var all := [parity, passes, _tlas, _sky] + key + textures
	var kept: Array[RID] = _sets.get(all, [] as Array[RID])
	var usable := not kept.is_empty()
	for rid in kept: usable = usable and _rd.uniform_set_is_valid(rid)
	if usable: return kept
	if _sets.size() >= 8: _sets.clear()
	var depth: RID = key[0]
	var color: RID = key[2]
	var was := str(1 - parity)
	var now := str(parity)
	var surface: RID = _images["guide" + now] if _scale == 1 else _images.surface
	var tlas := RDUniform.new()
	tlas.uniform_type = RenderingDevice.UNIFORM_TYPE_ACCELERATION_STRUCTURE
	tlas.binding = 1
	tlas.add_id(_tlas)
	var frame_only: Array[RDUniform] = [frame_uniform()]
	var common: Array[RDUniform] = [frame_only[0], tlas, _storage(2, _corners), _storage(3, _corner_uv), _storage(4, _slot_buffer), _sampled(5, _albedo, _sampler),
		_storage(6, _light_buffer), _storage(9, _glows), _storage(11, _lamp_cells), _sampled(7, _sky if _sky.is_valid() else _black, _smooth)]
	if sheets > 0: common.append(_sampled(10, _sheets, _sampler))
	if not textures.is_empty():
		var given := RDUniform.new()
		given.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		given.binding = 8
		for rid in textures:
			given.add_id(_smooth)
			given.add_id(rid)
		common.append(given)
	var trace_set: Array[RDUniform] = [_sampled(0, depth, _nearest), _sampled(1, key[1], _nearest), _image(2, _images["light" + was]), _image(3, _images["guide" + was]),
		_image(4, _images["light" + now]), _image(5, _images["guide" + now]), _image(6, _images.primary),
		_image(7, _images["sun" + was]), _image(8, _images["sun" + now]), _image(9, color),
		_image(10, _images["specular" + was]), _image(11, _images["specular" + now]), _image(12, surface),
		_sampled(13, key[3], _nearest)]
	var pixel_mark := RID()
	if _marks:
		pixel_mark = _images["mark" + now] if _scale == 1 else _images.mark_surface
		trace_set.append(_image(14, _images["mark" + was]))
		trace_set.append(_image(15, _images["mark" + now]))
	if _guides: trace_set.append(_image(16, _images.material))
	if _marks: trace_set.append(_image(17, pixel_mark))
	var light: RID = _images["light" + now]
	var smoothing: Array[RID] = []
	for pass_index in passes:
		# Only the final sample is filtered. Its previous light and guide
		# are dead until the next trace overwrites both, so use them as scratch.
		var target: RID = _images[("light" if pass_index % 2 == 0 else "guide") + was]
		var filter_set: Array[RDUniform] = [_image(0, light), _image(1, _images["guide" + now]), _image(2, target), _image(3, _images["sun" + now])]
		if _marks: filter_set.append(_image(4, _images["mark" + now]))
		smoothing.append(UniformSetCacheRD.get_cache(_filter_shader, 1, filter_set))
		light = target
	var composite_set: Array[RDUniform] = [_image(0, light), _image(1, _images["guide" + now]), _image(2, surface), _image(3, color), _image(4, _images.primary), _image(5, _images["specular" + now])]
	if _marks:
		composite_set.append(_image(6, _images["mark" + now]))
		composite_set.append(_image(7, pixel_mark))
	kept = [UniformSetCacheRD.get_cache(_trace_shader, 0, common), UniformSetCacheRD.get_cache(_trace_shader, 1, trace_set),
		UniformSetCacheRD.get_cache(_filter_shader, 0, frame_only), UniformSetCacheRD.get_cache(_composite_shader, 0, frame_only), UniformSetCacheRD.get_cache(_composite_shader, 1, composite_set)]
	kept.append_array(smoothing)
	_sets[all] = kept
	return kept

func _trace(buffers: RenderSceneBuffersRD, scene: RenderSceneData, frame: Dictionary, size: Vector2i, moves: bool) -> void:
	var textures: Array[RID] = []
	var given: Array = frame.get("textures", []) if _user_textures > 0 else []
	for i in _user_textures:
		var texture: Texture2D = given[i] if i < given.size() else null
		var rid := RenderingServer.texture_get_rd_texture(texture.get_rid()) if texture != null else RID()
		textures.append(rid if rid.is_valid() else _black)
	var depth := buffers.get_depth_layer(0)
	var key := [depth, buffers.get_texture("forward_clustered", "normal_roughness"), buffers.get_color_layer(0), buffers.get_velocity_layer(0) if moves else depth]
	var passes := int(frame.get("filter_passes", 4))
	var sets: Array[RID] = []
	var samples := maxi(int(frame.get("samples", 1)), 1)
	var pipeline := _mirror_pipeline if _mirror_pipeline.is_valid() and _glass_slots.is_empty() else _trace_pipeline
	for sample in samples:
		if sample > 0: _next_sample()
		_parity = 1 - _parity
		sets = _bindings(_parity, key, passes, textures)
		_compute(pipeline, sets[0], sets[1], size)
	_sample_number = (_sample_number + samples) & 0xffffffff
	_rd.capture_timestamp("PT traced")

	if _denoiser != null and _denoiser.denoise(self, buffers, scene, size): return
	var cells := (size + Vector2i(_scale - 1, _scale - 1)) / _scale
	for pass_index in passes:
		_compute(_filter_pipeline, sets[2], sets[5 + pass_index], cells, [1 << pass_index, 1 if pass_index == 0 else 0, 0, 0])
	_rd.capture_timestamp("PT smoothed")
	_compute(_composite_pipeline, sets[3], sets[4], size)

func _compute(pipeline: RID, set0: RID, set1: RID, size: Vector2i, push := []) -> void:
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, set0, 0)
	_rd.compute_list_bind_uniform_set(list, set1, 1)
	if not push.is_empty():
		var bytes := PackedInt32Array(push).to_byte_array()
		_rd.compute_list_set_push_constant(list, bytes, bytes.size())
	_rd.compute_list_dispatch(list, (size.x + 7) / 8, (size.y + 7) / 8, 1)
	_rd.compute_list_end()

## For a denoiser of the game's: the images by name ("light", "guide", "sun",
## "specular" of this frame; "primary", "surface", and with "guides" "material").
func image(image_name: String) -> RID:
	if not _specular and image_name == "specular": return RID()
	if image_name == "surface" and _scale == 1: image_name = "guide"
	return _images.get(image_name, _images.get(image_name + str(_parity), RID()))

## And the frame block (set 0, binding 0 in pt_shaders.gd FRAME).
func frame_uniform() -> RDUniform:
	return _storage(0, _frame_buffer)

static func _put4(data: PackedByteArray, at: int, v: Vector4) -> int:
	data.encode_float(at, v.x)
	data.encode_float(at + 4, v.y)
	data.encode_float(at + 8, v.z)
	data.encode_float(at + 12, v.w)
	return at + 16

static func _sampled(binding: int, texture: RID, sampler: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(sampler)
	uniform.add_id(texture)
	return uniform

static func _storage(binding: int, buffer: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	uniform.binding = binding
	uniform.add_id(buffer)
	return uniform

static func _image(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture)
	return uniform

func _free_all() -> void:
	if _rd == null: return
	_clear_scene()
	if _mips != null:
		_mips.clear()
		_mips = null
	_expand_set = RID()
	_expand_frame_set = RID()
	var owned: Array[RID] = [_tlas, _sbt, _expand_pipeline, _skin_pipeline, _lamp_pipeline, _mirror_pipeline, _trace_pipeline, _hit_pipeline, _filter_pipeline, _composite_pipeline,
		_expand_shader, _skin_shader, _lamp_shader, _glow_pipeline, _glow_shader, _mip_shader, _trace_shader, _hit_shader, _filter_shader, _composite_shader,
		_source, _source_uv, _indices, _corner_uv, _jobs, _corners, _slot_buffer, _frame_buffer, _light_buffer, _lamp_cells, _albedo, _sheets, _sampler, _nearest, _smooth, _black, _sky, _deforms, _glows]
	_sky_image = null
	_free_images()
	for rid in owned:
		if rid.is_valid(): _rd.free_rid(rid)
	_tlas = RID()
	_mirror_pipeline = RID()
	_sbt = RID()
	_tlas_capacity = 0
	_light_count = -1
	_glow_shader = RID()
	_mip_shader = RID()
	_glow_pipeline = RID()
	_glow_set = RID()
	_lamp_set = RID()
	_lamp_sorts = 0
	_lights_sent = PackedByteArray()
	for rid_name: StringName in [&"_expand_shader", &"_expand_pipeline", &"_skin_shader", &"_skin_pipeline", &"_lamp_shader", &"_lamp_pipeline", &"_lamp_cells", &"_trace_shader", &"_trace_pipeline", &"_hit_shader", &"_hit_pipeline",
			&"_filter_shader", &"_filter_pipeline", &"_composite_shader", &"_composite_pipeline", &"_source", &"_source_uv", &"_indices", &"_corners", &"_corner_uv", &"_jobs",
			&"_slot_buffer", &"_frame_buffer", &"_light_buffer", &"_albedo", &"_sheets", &"_sampler", &"_nearest", &"_smooth", &"_black", &"_sky", &"_deforms", &"_glows"]:
		set(rid_name, RID())
	_mutex.lock()
	_ready_state = UNTRIED
	_mutex.unlock()
