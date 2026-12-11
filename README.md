# Godot Pathtracer

A hardware path tracer for Godot 4.8 games, shared as one addon (4.7 runs it
too, slower). It needs stock Godot (Forward+, Vulkan) and a GPU with hardware ray tracing;
anywhere else a game keeps its ordinary lighting.

Its checks pass on NVIDIA (RTX 3090 and 3090 Ti) and AMD (RX 7900 XTX) cards. It
has not been tried on Intel.

- [addons/godot_pathtracer](addons/godot_pathtracer) is the addon. Its
  [README](addons/godot_pathtracer/README.md) says how to use it.
- [lab](lab) is the test scene and its checks. Games never need it.
- [tools/vendor.py](tools/vendor.py) copies the addon into a game.

## Working on it

Open the project to look at the lab (F7 switches tracing), or run every check:

    python tools/check.py --godot path/to/godot     (--all-gpus: on each graphics card)

They compare pictures with references, measure noise and speed, show each
feature doing what it should (`lab/gallery.gd`), overflow the geometry budget
and fail on purpose. When a change is meant to alter the picture, look at
`lab/out`, then save new references with `--only pictures --update`.

To time a change fairly on a busy graphics card, put one side of it behind a
macro and let the lab time both by turns:

    godot --path . --disable-vsync res://lab/bench.tscn -- --ab=MY_MACRO:0 --picture

That is the benchmark: a street with hundreds of things and 48 lamps, at
1920x1080. `--picture` also says whether the two look the same and which is the
noisier. `-- --bench` just times it. Run it twice: the first start of a changed
shader is slower, as the driver goes on improving it for the next.

Then put it in a game, and check the game before committing there:

    python tools/vendor.py path/to/game

## Licence

Apache-2.0. The tracer began in Demiurges.
