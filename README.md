# Godot Pathtracer

A shared hardware path tracer for Godot 4.8 games. It uses Forward+ and
Vulkan ray queries. Games keep their ordinary lighting when the renderer
or graphics card cannot trace.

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

To check camera precision and spotlight brightness in isolation, run

    godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features --precision

The gallery compares ray directions and reprojected lighting near the
origin and 32,768 metres away. It pans both perspective and orthographic
cameras. The spotlight test checks that soft shadows preserve the centre
brightness of a narrow, unobstructed beam.

To check sprite animations and shadows from moving objects, run

    godot --headless --path . --script res://lab/probe_cards.gd
    godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features --deform-shadow

The first check measures the work to update 64 sprite masks. The second
measures how quickly a shadow arrives and clears when a mesh bends or a
sprite changes frames, hides, moves or leaves the scene.

To check the arrival and departure of bright lights, run

    godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features --flash-trail

The gallery checks for lingering diffuse and specular light, including
overlapping lamps. It also checks that a dim flash and a distant flash
preserve the accumulated samples.

To measure the reflected light from a dielectric at seven specular settings
and check the direction of reflected normals at five normal-map strengths, run

    godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features --material-finish

To verify linear-light filtering of generated colour mipmaps, run

    godot --path . --script res://lab/probe_mips.gd
    godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features --colour-mips

The probe checks layer reuse, array growth and preservation of data, alpha
and untouched mip levels. The gallery measures the light returned by a
black and white texture used for both colour and data.

To compare the lighting filter with a scalar reference, run

    godot --path . --script res://lab/probe_filter.gd

This checks all four smoothing passes, including the switch from spatial
to temporal variance, thin images, partial workgroups and surface boundaries.

To time a change fairly on a busy graphics card, put one side of it behind a
macro and let the lab time both by turns:

    godot --path . --disable-vsync res://lab/bench.tscn -- --ab=MY_MACRO:0 --picture

The benchmark renders a street with hundreds of objects and 48 lamps at
1920x1080. Each turn replays the same motion and flicker in 1/60-second
simulation steps while measuring elapsed time. Add `--pan` to test reprojection
as the camera moves three metres either side of its starting point while
tracking the same target. `--picture` freezes the scene and camera for the
image comparison and says whether the two look the same and which is the
noisier. `-- --bench` just times it. Run it twice: the first start of a changed
shader is slower, as the driver goes on improving it for the next.
Add `--textured` for repeating brickwork on the street and objects.
To compare linear and encoded mip filtering, run

    godot --path . --disable-vsync res://lab/bench.tscn -- --textured --picture --ab=linear_mips:0

Noise is measured against each variant's own converged picture. The
separate image comparison includes intentional changes in brightness.

Use `--scale=2` to benchmark lighting at half resolution, as in the low and
medium presets. The pictures also use that scale. To compare grouped lighting
work with the original pixel order, run

    godot --path . --disable-vsync res://lab/bench.tscn -- --scale=2 --ab=PT_GROUP_CELLS:0 --picture

To compare secondary hits on self-lit scenery, run

    godot --path . --disable-vsync res://lab/bench.tscn -- --fullbright --ab=PT_STOP_BLACK:1 --picture

This benchmark converts objects above the pavement to pure emission when
a secondary ray hits them. The pavement still reflects light normally.

To measure the cost of rebuilding the lamp grid, move 16 lamps every frame.
The second variant builds the grid but keeps the same direct light loop.
Compare the `all` timings. Some drivers report zero for `expanded` even
when dispatching the grid update.

    godot --path . --disable-vsync res://lab/bench.tscn -- --moving-lamps --ab=PT_LAMP_CELLS:0

To measure CPU setup for 128 animated copies of a mesh, run

    godot --path . --script res://lab/probe_skin.gd -- --bench-skin

This reports median time to create skin buffers and bindings across nine
runs. It checks GPU poses with four and eight bone weights, private blend
shapes, and removal of the first instance while another is still moving.

To measure job packing when a prop loads alongside 2,000 animated surfaces
and check GPU output across the 65,535-workgroup dispatch boundary, run

    godot --headless --path . --script res://lab/probe_scene.gd
    godot --path . --script res://lab/probe_expand.gd

For isolated grid checks and timings, run

    godot --path . --script res://lab/probe_grid.gd -- --bench-grid

The probe compares the active cells from shared memory and direct storage
reads, checks coverage at lamp boundaries and tests large world coordinates.
Timings are median elapsed microseconds per rebuild over synchronized batches
of 128 dispatches, including barriers. They cover only the grid work.

To check the sampling weights of animated emitters and time pose updates, run

    godot --path . --script res://lab/probe_glow.gd -- --bench-glow

The probe checks two transforms sharing one mesh, including collapsed triangles
and the 1,024-triangle table limit. Each timing is the median elapsed time per
update over seven synchronized batches of 64 updates. To measure one-sample
noise on a panel with uneven triangles, run

    godot --path . --fixed-fps 60 res://lab/gallery.tscn -- --features --radiance

The street has no glass. To compare automatic reflection selection with
the full refraction pipeline on the same camera paths, run

    godot --path . --disable-vsync res://lab/bench.tscn -- --ab=PT_GLASS:1 --picture

Then put it in a game, and check the game before committing there:

    python tools/vendor.py path/to/game

The installer keeps the game's existing script UIDs and checks for local
source changes before replacing the addon. Run `python tools/test_vendor.py`
to check an upgrade and rollback in a temporary project.

## Licence

Apache-2.0. The tracer began in Demiurges.
