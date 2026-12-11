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
##   ["pose", id, positions]                 new vertex positions (empty: only
##                                           run the deform hook again)
##   ["glow", id, alias table, area, bounds] it lights its surroundings, see
##                                           frame.glows and pt_scene.gd glow_table
##   ["deform", id, bytes]                   its vec4s for the deform hook
##   ["skin", id, bones, weights, binds]     uint32 x4 and float32 x4 a vertex
##   ["bones", id, matrices]                 three float32 x4 rows a bind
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

const SLOT_BYTES := 80
const STIRS := 1 << 20   # pt_shaders.gd SLOT_STIRS (where the record, until it is sent, has SURFACE_PRIMARY_CULL_BACK)
const STIR_FOR := 20     # frames it stays
const LIGHT_FLOATS := 16
const MAX_GROUPS := 65535
const CELL_IMAGES: Array[String] = ["light0", "light1", "guide0", "guide1", "filter0", "filter1", "sun0", "sun1", "specular0", "specular1", "mark0", "mark1"]
const PIXEL_IMAGES: Array[String] = ["primary", "surface"]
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
## Off: not even where the engine has them (to compare).
static var allow_ray_queries := true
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
var _user_vec4 := 1
var _user_textures := 0
var _deform_vec4 := 0
var _denoiser: Object
var _guides := false   # setup "guides"
var _open_flags := SURFACE_ALPHA | SURFACE_THIN
var _open_hook := false
var _all_open := false
var _with_glows := false
var _frame_bytes := 0
var _sources := {}

# Main-owned staging.
var _pending_ops := []
var _pending_history_reset := true
var _closed := false
# Shared, under _mutex.
var _mutex := Mutex.new()
var _ops := []
var _instances := []
var _frame := {}
var _overflow := false
var _stats := {}
var _timing := {}
var _ready_state := UNTRIED
var _ray_queries := false     # the tracing program is a compute shader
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
var _lamp_pipeline := RID()
var _trace_shader := RID()
var _trace_pipeline := RID()
var _filter_shader := RID()
var _filter_pipeline := RID()
var _composite_shader := RID()
var _composite_pipeline := RID()
var _source := RID()
var _source_uv := RID()
var _indices := RID()
var _corners := RID()
var _corner_uv := RID()
var _jobs := RID()
var _slot_buffer := RID()
var _frame_buffer := RID()
var _light_buffer := RID()
var _lamp_cells := RID()
var _light_count := -1
var _lights_sent := PackedByteArray()
var _albedo := RID()
var _sheets := RID()
var _sampler := RID()
var _nearest := RID()
var _smooth := RID()
var _deforms := RID()
var _black := RID()
var _glows := RID()
var _sky := RID()
var _sky_image: Image
var _tlas := RID()
var _sbt := RID()
var _hit_shader := RID()      # what makes the hit table, where the tracing itself needs none (_ray_queries)
var _hit_pipeline := RID()
var _hit_range := 0
var _tlas_capacity := 0
var _images := {}   # name -> RID: the two frames of each history as name0 and name1
var _size := Vector2i.ZERO
var _scale := 1
var _parity := 0
var _frame_number := 0
var _frame_data := PackedByteArray()
var _previous_view_projection := Projection.IDENTITY
var _previous_camera := Vector3.ZERO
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
var _skin_dirty := {}
var _stirring := {}   # ids of what moved or bent lately -> until which count of _stir_clock
var _stir_clock := 0
var _statics := []
var _static_version := -1
# The held instances as described to the TLAS: key -> [key, version, descriptions, ids].
var _group_lists := {}
var _steady_list: Array[RDAccelerationStructureInstance] = []
var _steady_for := []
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
	object_capacity = int(setup.get("objects", object_capacity))
	light_limit = int(setup.get("lights", light_limit))
	layer_size = int(setup.get("layer_size", layer_size))
	layers = int(setup.get("layers", layers))
	sheet_size = mini(int(setup.get("sheet_size", sheet_size)), 2048)
	sheets = mini(int(setup.get("sheets", sheets)), 255)
	_layer_mipmaps = 1 + int(floor(log(float(layer_size)) / log(2.0) + 0.001))
	nearest_texels = bool(setup.get("nearest", false))
	_user_vec4 = maxi(int(setup.get("user_vec4", 0)), 1)
	_user_textures = int(setup.get("user_textures", 0))
	if String(setup.get("deform", "")) != "": _deform_vec4 = maxi(int(setup.get("deform_vec4", 0)), 1)
	_denoiser = setup.get("denoiser")
	_guides = bool(setup.get("guides", false))
	_with_glows = bool(setup.get("glows", false))
	_open_flags |= int(setup.get("open_flags", 0))
	_open_hook = "PT_HOOK_OPEN" in String(setup.get("hooks", ""))
	_all_open = not setup.has("open_flags") and _open_hook
	_frame_bytes = SHADERS.FRAME_BYTES + _user_vec4 * 16
	var device := RenderingServer.get_rendering_device()
	_ray_queries = allow_ray_queries and device != null and device.has_feature(RenderingDevice.SUPPORTS_RAY_QUERY)
	_sources = SHADERS.sources(setup, _ray_queries)
	# (a checkout with Windows line ends would break the macros that run over several lines)
	for program: String in _sources: _sources[program] = String(_sources[program]).replace("\r", "")
	_vertex_ranges = Ranges.new(_vertex_capacity)
	_corner_ranges = Ranges.new(_corner_capacity)

## Why path tracing cannot run here, or "" when it can.
static func unavailable() -> String:
	if DisplayServer.get_name() == "headless": return "headless display"
	if RenderingServer.get_current_rendering_method() != "forward_plus": return "needs the Forward+ renderer"
	if RenderingServer.get_current_rendering_driver_name() != "vulkan": return "needs the Vulkan driver"
	var rd := RenderingServer.get_rendering_device()
	if rd == null or not rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE): return "needs a GPU with hardware ray tracing"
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
	if _closed or state() == FAILED:
		_pending_ops = []
		return
	var pending := _pending_ops
	_pending_ops = []
	pending.append_array(ops)
	var reset := _pending_history_reset
	_pending_history_reset = false
	RenderingServer.call_on_render_thread(_accept_packet.bind(pending, instances, frame, reset))

func reset_history() -> void:
	if not _closed: _pending_history_reset = true

## One sheet: sheet_size square RGBA8.
func queue_sheet(sheet: int, data: PackedByteArray) -> void:
	if not _closed and state() != FAILED: _pending_ops.append(["sheet", sheet, data])

## One texture layer: layer_size square RGBA8 with every mipmap.
func queue_layer(layer: int, data: PackedByteArray) -> void:
	if not _closed and state() != FAILED: _pending_ops.append(["layer", layer, data])

## `full`: everything, history included; otherwise the geometry only (every
## object must be sent again right after it).
func queue_reset(full := true) -> void:
	if _closed or state() == FAILED: return
	var pending := _pending_ops
	_pending_ops = []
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

## A copy of the geometry budget and the last frame's timing.
func limits() -> Dictionary:
	_mutex.lock()
	var result := _stats.duplicate(true)
	result.merge(_timing)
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
	_pending_ops = []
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
		_frame = frame
		if reset: history_reset = true
	_mutex.unlock()

func _accept_ops(ops: Array, at_once: bool) -> void:
	_mutex.lock()
	if _ready_state not in [FAILED, RELEASED]: _ops.append_array(ops)
	var now := []
	if at_once and _ready_state == READY:
		now = _ops
		_ops = []
	_mutex.unlock()
	if not now.is_empty(): _apply_ops(now)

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
		for program: String in ["expand", "skin", "lamps", "filter", "composite"]:
			var source := RDShaderSource.new()
			source.language = RenderingDevice.SHADER_LANGUAGE_GLSL
			source.source_compute = _sources[program]
			compiled[program] = device.shader_compile_spirv_from_source(source)
		var rays := RDShaderSource.new()
		rays.language = RenderingDevice.SHADER_LANGUAGE_GLSL
		var trace: String = _sources.raygen
		if test_failure == "compile": trace = trace.replace("void main() {", "void main() { this_does_not_compile;")
		if _ray_queries:
			rays.source_compute = trace
			# The engine wants a hit table of every instance, though nothing here looks at it.
			var table := RDShaderSource.new()
			table.language = RenderingDevice.SHADER_LANGUAGE_GLSL
			for stage: RenderingDevice.ShaderStage in RAY_STAGES:
				table.set_stage_source(stage, "#version 460\n#extension GL_EXT_ray_tracing : require\nvoid main() {}\n")
			compiled["hits"] = device.shader_compile_spirv_from_source(table)
		else:
			rays.set_stage_source(RenderingDevice.SHADER_STAGE_RAYGEN, trace)
			rays.set_stage_source(RenderingDevice.SHADER_STAGE_CLOSEST_HIT, _sources.closest_hit)
			rays.set_stage_source(RenderingDevice.SHADER_STAGE_MISS, _sources.miss)
		compiled["trace"] = device.shader_compile_spirv_from_source(rays)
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
	var with_stages := "hits" if _ray_queries else "trace"
	for program: String in compiled:
		for stage: int in (RAY_STAGES if program == with_stages else COMPUTE_STAGE):
			if not (compiled[program] as RDShaderSPIRV).get_stage_compile_error(stage).is_empty(): return
	var own := RenderingServer.create_local_rendering_device()
	if own == null: return
	var made := own.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE)
	if made:
		for program: String in compiled:
			var shader := own.shader_create_from_spirv(compiled[program])
			var pipeline := RID()
			if shader.is_valid(): pipeline = _rays_pipeline(own, shader) if program == with_stages else own.compute_pipeline_create(shader)
			made = made and pipeline.is_valid()
			if pipeline.is_valid(): own.free_rid(pipeline)
			if shader.is_valid(): own.free_rid(shader)
	own.free()
	if not made: return
	known.append(key)
	var file := FileAccess.open(WARM_FILE, FileAccess.WRITE)
	if file != null: file.store_string("\n".join(known.slice(-8)))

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
	if _rd == null or not _rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE): return false
	var programs := _programs()
	_expand_shader = _create(programs.get("expand"), COMPUTE_STAGE, "PT expand")
	_skin_shader = _create(programs.get("skin"), COMPUTE_STAGE, "PT skin")
	_lamp_shader = _create(programs.get("lamps"), COMPUTE_STAGE, "PT lamps")
	_filter_shader = _create(programs.get("filter"), COMPUTE_STAGE, "PT filter")
	_composite_shader = _create(programs.get("composite"), COMPUTE_STAGE, "PT composite")
	_trace_shader = _create(programs.get("trace"), COMPUTE_STAGE if _ray_queries else RAY_STAGES, "PT trace")
	var shaders := [_expand_shader, _skin_shader, _lamp_shader, _filter_shader, _composite_shader, _trace_shader]
	if _ray_queries:
		_hit_shader = _create(programs.get("hits"), RAY_STAGES, "PT hits")
		shaders.append(_hit_shader)
	for shader: RID in shaders:
		if not shader.is_valid(): return false
	_expand_pipeline = _rd.compute_pipeline_create(_expand_shader)
	_skin_pipeline = _rd.compute_pipeline_create(_skin_shader)
	_lamp_pipeline = _rd.compute_pipeline_create(_lamp_shader)
	_filter_pipeline = _rd.compute_pipeline_create(_filter_shader)
	_composite_pipeline = _rd.compute_pipeline_create(_composite_shader)
	_trace_pipeline = _rd.compute_pipeline_create(_trace_shader) if _ray_queries else _rays_pipeline(_rd, _trace_shader)
	if not _trace_pipeline.is_valid(): return false
	if _ray_queries: _hit_pipeline = _rays_pipeline(_rd, _hit_shader)
	_sbt = _rd.hit_sbt_create(_hit_pipeline if _ray_queries else _trace_pipeline, 1)
	if not _sbt.is_valid(): return false
	_hit_range = _rd.hit_sbt_range_alloc(_sbt, 1)
	_rd.hit_sbt_range_update(_sbt, _hit_range, 0, [0])
	_source = _rd.storage_buffer_create(_vertex_capacity * 12)
	_source_uv = _rd.storage_buffer_create(_vertex_capacity * 8)
	_indices = _rd.storage_buffer_create(_corner_capacity * 4)
	_corner_uv = _rd.storage_buffer_create(_corner_capacity * 8)
	_jobs = _rd.storage_buffer_create((_corner_capacity / 64 + object_capacity) * 16)
	_corners = _rd.vertex_buffer_create(_corner_capacity * 12, PackedByteArray(),
		RenderingDevice.BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT |
		RenderingDevice.BUFFER_CREATION_DEVICE_ADDRESS_BIT | RenderingDevice.BUFFER_CREATION_AS_STORAGE_BIT)
	_slot_buffer = _rd.storage_buffer_create(object_capacity * SLOT_BYTES)
	_frame_buffer = _rd.storage_buffer_create(_frame_bytes)
	_light_buffer = _rd.storage_buffer_create(light_limit * LIGHT_FLOATS * 4)
	_lamp_cells = _rd.storage_buffer_create(48 + SHADERS.MAX_LAMP_CELLS * ((light_limit + 31) / 32) * 4)
	var format := RDTextureFormat.new()
	format.texture_type = RenderingDevice.TEXTURE_TYPE_2D_ARRAY
	format.width = layer_size
	format.height = layer_size
	format.array_layers = layers
	format.mipmaps = _layer_mipmaps
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_SRGB
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	_albedo = _rd.texture_create(format, RDTextureView.new())
	if sheets > 0:
		format.width = sheet_size
		format.height = sheet_size
		format.array_layers = sheets
		format.mipmaps = 1
		_sheets = _rd.texture_create(format, RDTextureView.new())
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
	_glows = _rd.storage_buffer_create((_corner_capacity / 3 + 1) * 8)
	_deforms = _rd.storage_buffer_create(maxi(object_capacity * _deform_vec4, 1) * 16)
	for rid: RID in [_expand_pipeline, _skin_pipeline, _lamp_pipeline, _filter_pipeline, _composite_pipeline, _lamp_cells, _source, _source_uv, _indices, _corner_uv, _jobs,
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
	names.append_array(PIXEL_IMAGES)
	if _guides: names.append("material")
	for image_name: String in names:
		var cells := (size + Vector2i(scale - 1, scale - 1)) / scale if image_name in CELL_IMAGES else size
		format.format = RenderingDevice.DATA_FORMAT_R16_SFLOAT if image_name.begins_with("mark") else RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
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
	var ops := _ops
	_ops = []
	var instances := _instances
	var frame := _frame
	_mutex.unlock()
	_apply_ops(ops)
	if frame.is_empty(): return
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
	_rd.capture_timestamp("PT expanded")
	if not _build_scene(instances, frame): return
	if not _stirring.is_empty(): _settle()
	_rd.capture_timestamp("PT scene built")
	_trace(buffers, scene, frame, size, moves)
	_rd.capture_timestamp("PT end")
	_mutex.lock()
	_traced_frames += 1
	_timing = {"render_cpu_us": Time.get_ticks_usec() - started}
	_mutex.unlock()

# -- scene snapshot -------------------------------------------------------------

func _apply_ops(ops: Array) -> void:
	for op: Array in ops:
		match op[0]:
			"reset": _clear_scene(op[1])
			"sheet":
				if _rd.texture_update(_sheets, op[1], op[2]) != OK: push_warning("Path tracing: texture sheet upload failed")
			"layer":
				if _rd.texture_update(_albedo, op[1], op[2]) != OK: push_warning("Path tracing: texture layer upload failed")
			"define": _define(op)
			"material": _update_material(op[1], op[2])
			"pose": _pose(op[1], op[2])
			"deform": _deform(op[1], op[2])
			"glow": _glow(op)
			"skin": _skin(op)
			"bones": _bones(op[1], op[2])
			"free":
				if _free_slot(op[1]): _capacity_released = true
				_skipped.erase(op[1])
				_capacity_skips.erase(op[1])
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
		_mutex.lock()
		_overflow = true
		_mutex.unlock()
	if not ops.is_empty(): _publish_stats()

func _clear_scene(full := true) -> void:
	for id: int in _slots.keys(): _free_slot(id)
	_group_lists.clear()
	_steady_list.clear()
	_steady_for = []
	# (a new scene may count its versions from the start again)
	_statics = []
	_static_version = -1
	_changed.clear()
	_scene_stale = true
	_dynamic_pool.clear()
	_moving_kept.clear()
	_vertex_ranges.clear()
	_corner_ranges.clear()
	_next_slot = 0
	_free_indices.clear()
	_dirty.clear()
	_skin_dirty.clear()
	_stirring.clear()
	_skipped.clear()
	_capacity_skips.clear()
	_capacity_released = false
	_rebuild_wanted = false
	if full: history_reset = true

func _define(op: Array) -> void:
	var id: int = op[1]
	if _free_slot(id): _capacity_released = true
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
	var slot_index: int = _free_indices.pop_back() if not _free_indices.is_empty() else _next_slot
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
		"jobs": jobs, "rest": positions if dynamic else PackedByteArray(), "skin": {}, "blas": RID(),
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

func _skip(id: int, for_good: bool) -> void:
	if not _skipped.has(id): _skipped_total += 1
	_skipped[id] = for_good
	if for_good and not _warned:
		_warned = true
		push_warning("Path tracing: the scene is larger than the traced geometry budget (vertices %d/%d, corners %d/%d, objects %d/%d); what does not fit keeps raster light" % [
			_vertex_ranges.used, _vertex_ranges.capacity, _corner_ranges.used, _corner_ranges.capacity, _slots.size(), object_capacity])

func _publish_stats() -> void:
	var stats := {"vertices": _vertex_ranges.used, "vertex_capacity": _vertex_ranges.capacity, "corner_capacity": _corner_ranges.capacity, "corners": _corner_ranges.used, "slots": _slots.size(),
		"skipped": _skipped.size(), "skipped_total": _skipped_total, "rebuilds": _rebuilds}
	_mutex.lock()
	_stats = stats
	_mutex.unlock()

## The record's flags pick the instance facing.
func _update_material(id: int, record: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty(): return
	var flags := record.decode_u32(8)
	# Vulkan's ray-facing test sees Godot's raster fronts with reversed winding.
	var facing := RenderingDevice.ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FLIP_FACING_BIT if (flags & SURFACE_PRIMARY_CULL_BACK) != 0 else DOUBLE_SIDED
	var cut := _all_open or (flags & _open_flags) != 0
	if cut: _cut[id] = true
	else: _cut.erase(id)
	if slot.facing != facing or slot.cut != cut: _changed[id] = true
	slot.facing = facing
	slot.cut = cut
	record = record.duplicate()
	if record.size() < SLOT_BYTES: record.append_array(PackedInt32Array([-1, -1, 0, 0]).to_byte_array())
	record.encode_u32(0, slot.corner)
	slot.flags = flags & ~SURFACE_PRIMARY_CULL_BACK
	record.encode_u32(8, slot.flags | (STIRS if _stirring.has(id) else 0))
	_rd.buffer_update(_slot_buffer, slot.index * SLOT_BYTES, SLOT_BYTES, record)

## Something moved or bent: the light under its shadow keeps up with it (pt_shaders.gd STIR_HISTORY).
func _stir(id: int) -> void:
	if not _ray_queries: return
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

func _glow(op: Array) -> void:
	var slot: Dictionary = _slots.get(op[1], {})
	if slot.is_empty(): return
	var table: PackedByteArray = op[2]
	slot.area = float(op[3])
	slot.bounds = op[4]
	_rd.buffer_update(_glows, slot.corner / 3 * 8, mini(table.size(), slot.corners / 3 * 8), table)

## Light records of the glowing surfaces (pt_shaders.gd is_glow), and as many
## of their transforms.
func _glow_records(glows: Array) -> Array[PackedFloat32Array]:
	var records := PackedFloat32Array()
	var turns := PackedFloat32Array()
	for glow: Array in glows:
		var slot: Dictionary = _slots.get(glow[0], {})
		if slot.is_empty() or not slot.posed or not slot.has("area"): continue
		var place: Transform3D = glow[1]
		var radiance: Color = glow[2]
		var bounds: AABB = place * (slot.bounds as AABB)
		var at := bounds.get_center()
		var scale := absf(place.basis.determinant()) ** (2.0 / 3.0)
		var x := place.basis.x
		var y := place.basis.y
		var z := place.basis.z
		var o := place.origin
		records.append_array([at.x, at.y, at.z, bounds.size.length() * 0.5, radiance.r, radiance.g, radiance.b, float(glow[3]) + bounds.size.length() * 0.5,
			slot.index, slot.corners / 3, slot.area * scale, -4.0, slot.area, 0.0, 0.0, -1.0])
		turns.append_array([x.x, y.x, z.x, o.x, x.y, y.y, z.y, o.y, x.z, y.z, z.z, o.z, 0.0, 0.0, 0.0, 0.0])
	return [records, turns]

func _deform(id: int, bytes: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty() or _deform_vec4 == 0 or bytes.size() != _deform_vec4 * 16: return
	_rd.buffer_update(_deforms, slot.index * bytes.size(), bytes.size(), bytes)
	_dirty[id] = true

func _skin(op: Array) -> void:
	var slot: Dictionary = _slots.get(op[1], {})
	if slot.is_empty(): return
	_free_skin(slot)
	var bones: PackedByteArray = op[2]
	var weights: PackedByteArray = op[3]
	var binds: int = op[4]
	var rest: PackedByteArray = slot.rest
	if binds <= 0 or rest.size() != slot.vertices * 12 or bones.size() != slot.vertices * 16 or weights.size() != slot.vertices * 16: return
	var made: Array[RID] = [_rd.storage_buffer_create(rest.size(), rest), _rd.storage_buffer_create(bones.size(), bones),
		_rd.storage_buffer_create(weights.size(), weights), _rd.storage_buffer_create(binds * 48)]
	slot.skin = {"buffers": made, "binds": binds, "set": RID()}
	for rid in made:
		if not rid.is_valid():
			_free_skin(slot)
			return
	var uniforms: Array[RDUniform] = [_storage(0, made[0]), _storage(1, made[1]), _storage(2, made[2]), _storage(3, made[3]), _storage(4, _source)]
	slot.skin.set = _rd.uniform_set_create(uniforms, _skin_shader, 0)

func _bones(id: int, matrices: PackedByteArray) -> void:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty() or slot.skin.is_empty() or matrices.size() != slot.skin.binds * 48: return
	_rd.buffer_update(slot.skin.buffers[3], 0, matrices.size(), matrices)
	_stir(id)
	_skin_dirty[id] = true
	_dirty[id] = true

func _free_skin(slot: Dictionary) -> void:
	if slot.skin.is_empty(): return
	if slot.skin.set.is_valid(): _rd.free_rid(slot.skin.set)
	for rid: RID in slot.skin.buffers:
		if rid.is_valid(): _rd.free_rid(rid)
	slot.skin = {}

func _free_slot(id: int) -> bool:
	var slot: Dictionary = _slots.get(id, {})
	if slot.is_empty(): return false
	_changed[id] = true
	_cut.erase(id)
	_free_skin(slot)
	if slot.blas.is_valid(): _rd.free_rid(slot.blas)
	_vertex_ranges.release(slot.vertex, slot.vertices)
	_corner_ranges.release(slot.corner, slot.corners)
	_free_indices.append(slot.index)
	_slots.erase(id)
	_dirty.erase(id)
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
		var push := PackedInt32Array([slot.vertex, slot.vertices, slot.skin.binds, 0]).to_byte_array()
		_rd.compute_list_bind_uniform_set(list, slot.skin.set, 0)
		_rd.compute_list_set_push_constant(list, push, push.size())
		_rd.compute_list_dispatch(list, (int(slot.vertices) + 63) / 64, 1, 1)
	_rd.compute_list_end()
	_skin_dirty.clear()

## New and posed objects: indexed vertices to corners (GPU), then their BLAS.
func _expand() -> void:
	if _dirty.is_empty(): return
	var jobs := PackedInt32Array()
	for id: int in _dirty: jobs.append_array(_slots[id].jobs)
	var count := jobs.size() / 4
	var bytes := jobs.to_byte_array()
	_rd.buffer_update(_jobs, 0, bytes.size(), bytes)
	var uniforms: Array[RDUniform] = [_storage(0, _source), _storage(1, _indices), _storage(2, _corners), _storage(3, _source_uv), _storage(4, _corner_uv), _storage(5, _jobs), _storage(6, _deforms)]
	var set := UniformSetCacheRD.get_cache(_expand_shader, 0, uniforms)
	var frame_only: Array[RDUniform] = [frame_uniform()]
	var frame_set := UniformSetCacheRD.get_cache(_expand_shader, 1, frame_only)
	var base := 0
	while base < count:
		var groups := mini(count - base, MAX_GROUPS)
		var push := PackedInt32Array([base, 0, 0, 0]).to_byte_array()
		var list := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(list, _expand_pipeline)
		_rd.compute_list_bind_uniform_set(list, set, 0)
		_rd.compute_list_bind_uniform_set(list, frame_set, 1)
		_rd.compute_list_set_push_constant(list, push, push.size())
		_rd.compute_list_dispatch(list, groups, 1, 1)
		_rd.compute_list_end()
		base += groups
	for id: int in _dirty:
		var slot: Dictionary = _slots[id]
		if _rd.blas_build(slot.blas) == OK and not slot.posed:
			slot.posed = true
			_changed[id] = true
	_dirty.clear()
	_scene_stale = true

func _build_scene(instances: Array, frame: Dictionary) -> bool:
	var reach: AABB = frame.get("reach", AABB())
	var steady := [_static_version, int(frame.get("held_list", -1)), reach]
	var fresh := not _changed.is_empty()
	if steady != _steady_for or fresh:
		_steady_for = steady
		_steady_list = _held_instances(frame.get("groups", []), reach)
		_changed.clear()
		_scene_stale = true
	# Nothing built, moved, come or gone: last frame's stands.
	if not _scene_stale and instances == _last_instances: return _tlas.is_valid()
	var list := _steady_list.duplicate()
	list.append_array(_moving_list(instances, reach, fresh))
	_last_instances = instances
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
		if not stale:
			for id: int in _changed:
				if held[3].has(id):
					stale = true
					break
		if stale:
			var ids := {}
			var made: Array[RDAccelerationStructureInstance] = []
			var around: Array[AABB] = []
			for entry: Array in group[2]:
				ids[entry[0]] = true
				var slot: Dictionary = _slots.get(entry[0], {})
				if slot.is_empty() or not slot.posed: continue
				made.append(_describe(entry, slot, RDAccelerationStructureInstance.new()))
				around.append(entry[1] * slot.box if slot.box.has_surface() else EVERYWHERE)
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
func _moving_list(entries: Array, reach: AABB, fresh: bool) -> Array[RDAccelerationStructureInstance]:
	var known := 0 if fresh or reach != _moving_reach else mini(_last_instances.size(), _moving_kept.size())
	_moving_reach = reach
	var bounded := reach.has_volume()
	var list: Array[RDAccelerationStructureInstance] = []
	for i in entries.size():
		var entry: Array = entries[i]
		if i < known and entry == _last_instances[i]:
			if _moving_kept[i]: list.append(_dynamic_pool[i])
			continue
		if i == _dynamic_pool.size():
			_dynamic_pool.append(RDAccelerationStructureInstance.new())
			_moving_kept.append(0)
		if i < _last_instances.size() and entry[0] == _last_instances[i][0] and entry[1] != _last_instances[i][1]: _stir(entry[0])
		var slot: Dictionary = _slots.get(entry[0], {})
		var shown: bool = not slot.is_empty() and slot.posed \
			and (not bounded or not slot.box.has_surface() or reach.intersects(entry[1] * slot.box))
		var instance := _dynamic_pool[i]
		# (most have only moved)
		if shown and i < known and _moving_kept[i] and entry.size() == 3 and _last_instances[i].size() == 3 and entry[0] == _last_instances[i][0] and entry[2] == _last_instances[i][2]:
			instance.transform = entry[1]
		elif shown: _describe(entry, slot, instance)
		_moving_kept[i] = 1 if shown else 0
		if shown: list.append(instance)
	return list

func _describe(entry: Array, slot: Dictionary, instance: RDAccelerationStructureInstance) -> RDAccelerationStructureInstance:
	instance.transform = entry[1]
	instance.id = slot.index | (int(entry[3]) << 16 if entry.size() > 3 else 0)
	instance.mask = entry[2]
	instance.flags = slot.facing | (RenderingDevice.ACCELERATION_STRUCTURE_INSTANCE_FORCE_NO_OPAQUE_BIT if _ray_queries and slot.cut else 0)
	instance.blas = slot.blas
	instance.hit_sbt_range = _hit_range
	return instance

# -- passes ---------------------------------------------------------------------

## The frame block, in pt_shaders.gd FRAME's order. The frame's keys:
##   sun_direction, sun_color, ambient    required, as the block documents them
##   lights          PackedFloat32Array, 16 a light (pt_scene.gd light records)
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
	var flags := (1 if history_reset else 0) | int(frame.get("view_flags", 0)) | (16 if moves else 0) | (0 if _cut.is_empty() else 32)
	history_reset = false
	var head := PackedVector4Array()
	for matrix: Projection in [projection.inverse(), Projection(camera), _previous_view_projection]:
		head.append_array([matrix.x, matrix.y, matrix.z, matrix.w])
	head.append_array([Vector4(camera.origin.x, camera.origin.y, camera.origin.z, 1.0), Vector4(_previous_camera.x, _previous_camera.y, _previous_camera.z, 1.0),
		frame.sun_direction, frame.sun_color, frame.ambient])
	var lights: PackedFloat32Array = frame.lights
	var light_count := lights.size() / LIGHT_FLOATS
	if _with_glows and frame.has("glows"):
		# A copy: the packet's own must stay as it came.
		lights = lights.duplicate()
		# They come first: one without a record gives no light at all.
		var glowing := _glow_records(frame.glows)
		var glow_lights := glowing[0]
		var turns := glowing[1]
		var room := light_limit / 2 * LIGHT_FLOATS
		if glow_lights.size() > room:
			glow_lights.resize(room)
			turns.resize(room)
		room = light_limit * LIGHT_FLOATS - 2 * glow_lights.size()
		if lights.size() > room: lights.resize(room)
		light_count = (lights.size() + glow_lights.size()) / LIGHT_FLOATS
		for i in glow_lights.size() / LIGHT_FLOATS: glow_lights[i * LIGHT_FLOATS + 13] = light_count + i
		lights.append_array(glow_lights)
		lights.append_array(turns)
	light_count = mini(light_count, light_limit)
	var light_bytes := lights.to_byte_array()
	if not lights.is_empty() and (light_bytes != _lights_sent or light_count != _light_count):
		_rd.buffer_update(_light_buffer, 0, mini(light_bytes.size(), light_limit * LIGHT_FLOATS * 4), light_bytes)
		if light_count > SHADERS.FEW_LAMPS: _sort_lamps(light_count)
	_lights_sent = light_bytes
	_light_count = light_count
	var samples := maxi(int(frame.get("samples", 1)), 1)
	# (the images' half floats lose the small steps of a very long average)
	var history := maxi(int(frame.history), mini(int(frame.history) * samples, 256))
	var numbers := PackedInt32Array([_frame_number * samples, size.x, size.y, flags, light_count, history, samples, int(frame.bounces)])
	var limits: Vector4 = frame.get("limits", Vector4.ZERO)
	limits.y = _scale
	_update_sky(frame.get("sky_image"))
	limits.z = float(frame.get("sky_strength", 1.0)) if _sky.is_valid() else 0.0
	var tail := PackedVector4Array([frame.get("fog", Vector4.ZERO), frame.get("tuning", Vector4(1.0, 0.0, 0.5, 1.0)),
		frame.get("sky_top", Vector4.ZERO), frame.get("sky_horizon", Vector4(0.0, 0.0, 0.0, 1.0)), limits])
	var user: Array = frame.get("user", [])
	for i in _user_vec4: tail.append(user[i] if i < user.size() else Vector4.ZERO)
	var data := head.to_byte_array()
	data.append_array(numbers.to_byte_array())
	data.append_array(tail.to_byte_array())
	assert(data.size() == _frame_bytes)
	_rd.buffer_update(_frame_buffer, 0, _frame_bytes, data)
	_frame_data = data
	_previous_view_projection = view_projection
	_previous_camera = camera.origin
	_frame_number += 1

# Which lamps reach where, for the rays.
func _sort_lamps(count: int) -> void:
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _lamp_pipeline)
	var lamp_set: Array[RDUniform] = [_storage(0, _light_buffer), _storage(1, _lamp_cells)]
	_rd.compute_list_bind_uniform_set(list, UniformSetCacheRD.get_cache(_lamp_shader, 0, lamp_set), 0)
	var push := PackedInt32Array([count, 0, 0, 0]).to_byte_array()
	_rd.compute_list_set_push_constant(list, push, push.size())
	_rd.compute_list_dispatch(list, SHADERS.MAX_LAMP_CELLS / 64, 1, 1)
	_rd.compute_list_end()

## The same frame's next sample: new numbers, over what the one before it left.
func _next_sample() -> void:
	var at := 128
	for column: Vector4 in [_previous_view_projection.x, _previous_view_projection.y, _previous_view_projection.z, _previous_view_projection.w]:
		at = _put4(_frame_data, at, column)
	_put4(_frame_data, 208, Vector4(_previous_camera.x, _previous_camera.y, _previous_camera.z, 1.0))
	_frame_data.encode_u32(272, _frame_data.decode_u32(272) + 1)
	_frame_data.encode_u32(284, _frame_data.decode_u32(284) & ~(1 | 16))
	_rd.buffer_update(_frame_buffer, 0, _frame_bytes, _frame_data)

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
		_image(10, _images["specular" + was]), _image(11, _images["specular" + now]), _image(12, _images.surface),
		_sampled(13, key[3], _nearest), _image(14, _images["mark" + was]), _image(15, _images["mark" + now])]
	if _guides: trace_set.append(_image(16, _images.material))
	var light: RID = _images["light" + now]
	var smoothing: Array[RID] = []
	for pass_index in passes:
		var target: RID = _images["filter" + str(pass_index % 2)]
		var filter_set: Array[RDUniform] = [_image(0, light), _image(1, _images["guide" + now]), _image(2, target), _image(3, _images["sun" + now]), _image(4, _images["mark" + now])]
		smoothing.append(UniformSetCacheRD.get_cache(_filter_shader, 1, filter_set))
		light = target
	var composite_set: Array[RDUniform] = [_image(0, light), _image(1, _images["guide" + now]), _image(2, _images.surface), _image(3, color), _image(4, _images.primary), _image(5, _images["specular" + now])]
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
	for sample in maxi(int(frame.get("samples", 1)), 1):
		if sample > 0: _next_sample()
		_parity = 1 - _parity
		sets = _bindings(_parity, key, passes, textures)
		if _ray_queries:
			_compute(_trace_pipeline, sets[0], sets[1], size)
			continue
		var rays := _rd.raytracing_list_begin()
		_rd.raytracing_list_bind_raytracing_pipeline(rays, _trace_pipeline)
		_rd.raytracing_list_bind_uniform_set(rays, sets[0], 0)
		_rd.raytracing_list_bind_uniform_set(rays, sets[1], 1)
		_rd.raytracing_list_trace_rays(rays, 0, _sbt, size.x, size.y, 1)
		_rd.raytracing_list_end()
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
	var owned: Array[RID] = [_tlas, _sbt, _expand_pipeline, _skin_pipeline, _lamp_pipeline, _trace_pipeline, _hit_pipeline, _filter_pipeline, _composite_pipeline,
		_expand_shader, _skin_shader, _lamp_shader, _trace_shader, _hit_shader, _filter_shader, _composite_shader,
		_source, _source_uv, _indices, _corner_uv, _jobs, _corners, _slot_buffer, _frame_buffer, _light_buffer, _lamp_cells, _albedo, _sheets, _sampler, _nearest, _smooth, _black, _sky, _deforms, _glows]
	_sky_image = null
	_free_images()
	for rid in owned:
		if rid.is_valid(): _rd.free_rid(rid)
	_tlas = RID()
	_sbt = RID()
	_tlas_capacity = 0
	_light_count = -1
	for rid_name: StringName in [&"_expand_shader", &"_expand_pipeline", &"_skin_shader", &"_skin_pipeline", &"_lamp_shader", &"_lamp_pipeline", &"_lamp_cells", &"_trace_shader", &"_trace_pipeline", &"_hit_shader", &"_hit_pipeline",
			&"_filter_shader", &"_filter_pipeline", &"_composite_shader", &"_composite_pipeline", &"_source", &"_source_uv", &"_indices", &"_corners", &"_corner_uv", &"_jobs",
			&"_slot_buffer", &"_frame_buffer", &"_light_buffer", &"_albedo", &"_sheets", &"_sampler", &"_nearest", &"_smooth", &"_black", &"_sky", &"_deforms", &"_glows"]:
		set(rid_name, RID())
	_mutex.lock()
	_ready_state = UNTRIED
	_mutex.unlock()
