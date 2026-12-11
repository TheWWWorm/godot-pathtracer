extends SceneTree
## How long the picture stands still the first time the tracer's program is
## compiled: in the background (as the addon does it), and without that.
##
##   godot --path . --script lab/probe_first_start.gd
##
## Each run compiles a program the driver has never seen.

const Effect := preload("res://addons/godot_pathtracer/pt_effect.gd")

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	await _frames(30)
	for background: bool in [true, false]: await _measure(background)
	quit()

func _frames(count: int) -> void:
	for i in count: await process_frame

func _measure(background: bool) -> void:
	var effect := Effect.new({"defines": "#define BOUNCE_REACH %d.%06d\n" % [randi_range(60, 99), randi() % 1000000]})
	effect.warm_up = background
	effect.prepare_soon()
	var started := Time.get_ticks_usec()
	var last := started
	var longest := 0
	var frames := 0
	while effect.state() == Effect.UNTRIED and last - started < 60000000:
		effect.pump()
		await process_frame
		var now := Time.get_ticks_usec()
		longest = maxi(longest, now - last)
		last = now
		frames += 1
	print("FIRST START %s: ready in %.0f ms over %d frames, the longest %.0f ms (state %d)" % [
		"in the background" if background else "between frames", (last - started) / 1000.0, frames, longest / 1000.0, effect.state()])
	effect.release()
	await _frames(10)
