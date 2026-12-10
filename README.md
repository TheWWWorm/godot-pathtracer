# Godot Pathtracer

A hardware path tracer for Godot 4.7 games, shared as one addon. It runs on
stock Godot (Forward+, Vulkan) and needs a GPU with hardware ray tracing;
anywhere else a game keeps its ordinary lighting.

- [addons/godot_pathtracer](addons/godot_pathtracer) is the addon. Its
  [README](addons/godot_pathtracer/README.md) says how to use it.
- [lab](lab) is the test scene and its checks. Games never need it.
- [tools/vendor.py](tools/vendor.py) copies the addon into a game.

## Working on it

Open the project to look at the lab (F7 switches tracing), or run its checks:

    godot --path . --fixed-fps 60 -- --check          pictures, geometry, animation, switching off
    godot --path . --fixed-fps 60 -- --budget         a scene too big for its budget
    godot --path . --fixed-fps 60 -- --fail=prepare   the fallback (also: resize, compile)

Each prints CHECK lines and exits 0 when all passed. When a change is meant to
alter the picture, look at `lab/out`, then save new references with
`--check --update`.

Then put it in a game, and check the game before committing there:

    python tools/vendor.py path/to/game

## Licence

Apache-2.0. The tracer began in Demiurges.
