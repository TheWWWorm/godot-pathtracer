extends CanvasLayer
## What tracing costs, on screen: the frame's GPU time pass by pass and what is
## being traced.
##
##   var overlay := preload("res://addons/godot_pathtracer/pt_overlay.gd").new()
##   add_child(overlay)
##   overlay.watch(effect)          # more lines: overlay.notes = ["..."]

const Effect := preload("pt_effect.gd")
## Seconds each reading is averaged over.
const PERIOD := 0.5

## The game's own lines, below the rest.
var notes := []

var _effect: Effect
var _label := Label.new()
var _sums := {}
var _frames := 0
var _elapsed := 0.0

func _init() -> void:
	layer = 100
	process_mode = Node.PROCESS_MODE_ALWAYS
	_label.position = Vector2(10, 10)
	_label.add_theme_color_override("font_color", Color.WHITE)
	_label.add_theme_color_override("font_outline_color", Color.BLACK)
	_label.add_theme_constant_override("outline_size", 5)
	_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_label)

func watch(effect: Effect) -> void:
	_effect = effect
	_sums.clear()
	_frames = 0
	_elapsed = 0.0

## Pass name -> milliseconds of GPU time in the last finished frame; {} while
## nothing is traced. "total" is the whole of the tracer's.
static func gpu_times() -> Dictionary:
	var device := RenderingServer.get_rendering_device()
	var times := {}
	if device == null: return times
	var first := -1
	var before := -1
	for i in device.get_captured_timestamps_count():
		var label := device.get_captured_timestamp_name(i)
		if not label.begins_with("PT "): continue
		var at := device.get_captured_timestamp_gpu_time(i)
		if label == "PT begin": first = at
		elif before >= 0: times[label.substr(3)] = (at - before) / 1000000.0
		before = at
		if label == "PT end" and first >= 0: times["total"] = (at - first) / 1000000.0
	return times

func _process(delta: float) -> void:
	if _effect == null: return
	var times := gpu_times()
	for label: String in times: _sums[label] = float(_sums.get(label, 0.0)) + times[label]
	_frames += 1
	_elapsed += delta
	if _elapsed < PERIOD: return
	var lines := PackedStringArray()
	lines.append("%d fps" % Engine.get_frames_per_second())
	var state := _effect.state()
	if state == Effect.FAILED: lines.append("Path tracing failed: " + _effect.failure())
	elif not _sums.has("total"): lines.append("Path tracing: off")
	else:
		lines.append("Path tracing %.2f ms" % (_sums.total / _frames))
		for label: String in _sums:
			if label != "total" and _sums[label] / _frames >= 0.005: lines.append("  %s %.2f" % [label, _sums[label] / _frames])
		var limits := _effect.limits()
		lines.append("%d objects, %d vertices, %d triangles" % [limits.get("slots", 0), limits.get("vertices", 0), int(limits.get("corners", 0)) / 3])
		if int(limits.get("skipped", 0)) > 0: lines.append("%d objects over the budget" % limits.skipped)
	for note: Variant in notes: lines.append(str(note))
	_label.text = "\n".join(lines)
	_sums.clear()
	_frames = 0
	_elapsed = 0.0
