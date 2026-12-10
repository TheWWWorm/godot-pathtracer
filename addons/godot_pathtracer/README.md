# Path tracing addon

The raster still draws every surface; the tracer replaces its lighting. Per
pixel it finds the drawn surface in a ray traced copy of the scene, traces sun
shadow, lamps, bounce light and reflections, smooths the result over time, and
relights the picture.

| File | What it is |
| --- | --- |
| `pt_tracer.gd` | A node that traces an ordinary scene. Start here |
| `pt_effect.gd` | The GPU half: a `CompositorEffect` that takes a snapshot each frame |
| `pt_scene.gd` | Meshes, materials, textures and lights turned into what the GPU half takes |
| `pt_contract.gd` | The changes the raster needs while tracing, and undoing them |
| `pt_shaders.gd` | The GLSL, with hooks for a game's own look |
| `pt_ranges.gd` | A range allocator |

Nothing registers a global class or an autoload: `preload` what you need.

## An ordinary scene

    const Tracer := preload("res://addons/godot_pathtracer/pt_tracer.gd")

    var tracer := Tracer.new()
    add_child(tracer)
    tracer.failed.connect(func(reason: String) -> void: print(reason))
    tracer.start(world, camera, environment, sun)   # stop() puts the raster light back

It traces `MeshInstance3D`s with lit, opaque or cutout `StandardMaterial3D`s,
omni and spot lights and one sun. Skinned meshes are skinned on the GPU. A node
with the meta `pt_skip` keeps its raster light, as does anything that cannot be
traced.

## A game with its own rules

Write a gatherer on `pt_effect.gd` and `pt_scene.gd`; `pt_tracer.gd` is the
worked example. Its own lit shaders must follow the contract while tracing:
write albedo and emission, with roughness and specular 0.

The look is changed from outside, by the setup given to `Effect.new(setup)`:

| Key | What it does |
| --- | --- |
| `hooks` | GLSL replacing any hook below |
| `defines` | GLSL `#define`s overriding the tuning macros in `pt_shaders.gd` |
| `user_vec4` | How many `vec4`s of the game's own arrive as `frame.user[]` |
| `vertices`, `corners`, `objects`, `lights`, `layers`, `layer_size` | Budgets |
| `nearest` | Nearest texels, for pixel art |

A game defines a hook's macro and its function:

| Macro | Function | When |
| --- | --- | --- |
| `PT_HOOK_OPEN` | `bool pt_hook_open(Slot look, vec3 p)` | A ray hit `p`: true lets it through |
| `PT_HOOK_SURFACE` | `void pt_hook_surface(inout PtSurface s)` | Change a traced surface's finish before it is lit |
| `PT_HOOK_INDIRECT` | `vec3 pt_hook_indirect(vec3 light)` | Change the bounce light |
| `PT_HOOK_LIGHTING` | `vec3 pt_hook_lighting(PtSurface s, vec3 light)` | Change the lighting before smoothing |
| `PT_HOOK_HAZE` | `vec3 pt_hook_haze(vec3 eye, vec3 direction, float distance, inout uint state)` | Add light along the view ray |

The slot flags `SLOT_USER_A`, `_B` and `_C` are the game's to use.

## Speed

- Objects that hold still go in `frame.groups`, described again only when
  their group's version changes.
- Ask for `dynamic` geometry only where it will be posed or skinned: its
  acceleration structure is rebuilt on every change, as Godot 4.7 cannot
  refit one.
- The `PT ...` GPU timestamps give each pass's time.

## Godot 4.7 to 4.7.2

In these versions the hit, any-hit and miss stages read every buffer and
texture as zero. The ray generation stage therefore does all the shading, and
must keep doing it until the addon stops supporting them. Godot's 4.7 branch
has the fix; `lab/probe_hit_stage.gd` in the addon's repository tests for it.

## Changing it

Change the addon in its own repository, never in a game's copy: the next
update overwrites that copy.

Apache-2.0, see `LICENSE`.
