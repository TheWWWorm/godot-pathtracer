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
| `pt_quality.gd` | Quality levels: low, medium, high, ultra |
| `pt_overlay.gd` | A panel with each pass's time, for tuning |
| `pt_ranges.gd` | A range allocator |

Nothing registers a global class or an autoload: `preload` what you need.

## An ordinary scene

    const Tracer := preload("res://addons/godot_pathtracer/pt_tracer.gd")

    var tracer := Tracer.new()
    add_child(tracer)
    tracer.failed.connect(func(reason: String) -> void: print(reason))
    tracer.start(world, camera, environment, sun)   # stop() puts the raster light back

It traces `MeshInstance3D`s with lit, opaque, cutout or glass
`StandardMaterial3D`s, omni and spot lights and one sun. Skinned meshes are
skinned on the GPU. A node with the meta `pt_skip` keeps its raster light, as
does anything that cannot be traced.

    tracer.quality = "medium"            # low, medium, high, ultra; "" leaves the values below alone
    tracer.resolution_scale = 2          # light one pixel of each 2 x 2 a frame
    tracer.glowing_lights = false        # before start(): emissive surfaces light by chance only (noisier, faster)
    tracer.read_time = 6.0               # milliseconds a frame for reading new meshes, so that none stalls it long
    tracer.refresh_sky()                 # after changing the environment's sky
    tracer.reset_history()               # after a cut to somewhere else

| In the scene | Traced as |
| --- | --- |
| Emission | Glow; the first `glow_limit` surfaces also as lamps, with little noise |
| Normal, roughness and metallic maps | The same, in what reflections show too |
| A sky in the environment | What escaping rays and mirrors see |
| The material meta `pt_glass` | Glass or water of that refractive index (1.5, 1.33); 0 is a flat pane. Its albedo colours what is behind it. Refraction switched on in a transparent material does the same |
| The material meta `pt_native` | Its textures kept at their own size rather than resized to `layer_size`; the setup needs `sheets` |
| An orthographic camera | Works as any other |
| A mesh that casts no shadow | Seen by bounces and mirrors, but throws no traced shadow either; one for shadows only does the opposite |
| Vertex colours used as albedo | Their mean, in what bounces and mirrors see |
| Lit materials that blend (smoke, ghosts) | Drawn by the raster, in about the light of the sky and sun when tracing began |

## A game with its own rules

Write a gatherer on `pt_effect.gd` and `pt_scene.gd`; `pt_tracer.gd` is the
worked example. Its own lit shaders must follow the contract while tracing:
write albedo and emission, with roughness and specular 0.

The look is changed from outside, by the setup given to `Effect.new(setup)`:

| Key | What it does |
| --- | --- |
| `hooks` | GLSL replacing any hook of the ray program below |
| `composite_hooks` | The same for the two hooks of the composite |
| `deform` | GLSL with the hook that bends geometry |
| `defines` | GLSL `#define`s overriding the tuning macros in `pt_shaders.gd` |
| `user_vec4` | How many `vec4`s of the game's own arrive as `frame.user[]` |
| `user_textures` | How many textures of its own arrive as `user_textures[]` |
| `deform_vec4` | How many `vec4`s a surface the deform hook reads from `deforms[]` |
| `open_flags` | Which surfaces (`SURFACE_*` bits) `pt_hook_open` may open |
| `denoiser` | An object that smooths the picture in the addon's place |
| `guides` | `true` to leave a denoiser that wants guides (DLSS Ray Reconstruction) the image `material`: roughness, metal, f0 and the reflection ray's length a pixel. With `view_flags` 1 and `filter_passes` 0 the light reaches the composite as traced |
| `motion` | `false` to do without motion vectors |
| `vertices`, `corners`, `objects`, `lights`, `layers`, `layer_size` | Budgets |
| `glows` | `true` to light the scene from glowing surfaces (`frame.glows`). `pt_tracer.gd` asks for it itself |
| `sheets`, `sheet_size` | Room for that many textures kept at their own size (sprite sheets) |
| `nearest` | Nearest texels, for pixel art |

A game defines a hook's macro, `PT_HOOK_` and its name, and its function:

| Macro | Function | What it decides |
| --- | --- | --- |
| `OPEN` | `bool pt_hook_open(Slot look, vec3 p)` | Whether a ray that hit `p` goes on through, asked before its cutout is tested. From Godot 4.8 on it is asked in no set order, and of what lies beyond where the ray ends as well |
| `SURFACE` | `void pt_hook_surface(inout PtSurface s)` | A visible surface's finish, before it is lit |
| `SHADE` | `bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light)` | The whole light of a surface; true when it did. It may set `pt_seen_sun` and `pt_seen_lamps`, so that old light goes when a shadow or lamp passes |
| `HIT` | `void pt_hook_hit(inout PtHit h)` | The colours of what a bounce or reflection lands on |
| `SKY` | `vec3 pt_hook_sky(vec3 direction, bool mirrored)` | What a ray that escapes sees |
| `COSINE` | `float pt_hook_cosine(float n_dot_l)` | How light falls off with its angle (toon shading) |
| `SUN` | `vec3 pt_hook_sun(float n_dot_l, uint slot)` | The sun on an unshadowed surface |
| `FALLOFF` | `float pt_hook_falloff(uint light, float d)` | A lamp's brightness at a distance |
| `LAMPS` | `vec3 pt_hook_lamps(vec3 received, float level)` | Grading of the lamps' light |
| `INDIRECT` | `vec3 pt_hook_indirect(vec3 light)` | Grading of the bounce light |
| `MIRROR` | `vec3 pt_hook_mirror(PtSurface s, vec3 origin, uint mask, inout uint state)` | A shine of the game's own, for `pt_hook_lighting` to find in `light.mirrored` |
| `LIGHTING` | `vec3 pt_hook_lighting(PtSurface s, PtLight light)` | How sun, lamps and bounces add up |
| `SHINE` | `vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state)` | Light on top, whatever the albedo (rim light) |
| `HAZE` | `vec3 pt_hook_haze(vec3 eye, vec3 direction, float distance, inout uint state)` | Light scattered along the view ray |
| `HISTORY` | `float pt_hook_history(PtSurface s, float history)` | How many frames of light a pixel may keep |
| `GUIDES` | `vec4 pt_hook_guides(PtSurface s, vec4 material)` | What the image `material` tells of a surface (setup `guides`), for hooks that shade otherwise |
| `FOG` (composite) | `vec3 pt_hook_fog(vec3 c, float distance)` | The fog in front of a pixel, traced or not |
| `COMPOSITE` (composite) | `vec3 pt_hook_composite(PtPixel p)` | The final picture of a traced pixel |
| `DEFORM` (deform) | `vec3 pt_hook_deform(vec3 p, vec2 uv, uint slot)` | Where a vertex is, in its mesh's own space |

Their parameters are described where the structs stand in `pt_shaders.gd`.
`PT_PIXEL` is the pixel at hand.
`lab/gallery.gd` in the addon's repository defines every one of them.

### Tuning macros worth knowing

| Macro | Default | |
| --- | --- | --- |
| `METAL_DIFFUSE` | 0.0 | Diffuse light a bare metal shows. A metal has none; 1.0 is how version 0.1 drew it |
| `SPEC_ROLLOFF` | 0.0 | Above 0, highlights roll off instead of burning out. Version 0.1 had 1.5 |
| `INDIRECT_CLAMP` | 1.5 | Brightest light one bounce path brings. Raising it keeps more light and more sparkles |
| `RAY_OFFSET(d)` | 0.02 + 0.001 d | How far above a surface `d` metres away its rays begin, against surfaces that shadow themselves |
| `MOVING_HISTORY` | 4.0 | Frames of light kept on something that moves |
| `STIR_HISTORY` | 3.0 | Frames of light kept where something that moves throws its shadow: more is smoother and trails longer. Godot 4.8 on; before, only the sun's shadows keep up |
| `FILTER_STRENGTH` | 3.0 | How hard noise is smoothed |
| `PT_KEPT_LIGHT` | 1, or 0 with hooks `LIGHTING`, `SHADE` or `HIT` | 1: where a bounce or a reflection lands on something the last frame showed, it takes the light gathered there, for fewer rays. That light is what those hooks made of it, so try it where they add little of their own |
| `PT_SEPARATE_SURFACES` | 0 | 1: light is never smoothed from one object to another, for flat cards that face alike |
| `PT_SOLID_SHADOWS` | 0 | 1: cutouts shade like solid surfaces. Faster where there are many |
| `PT_MATCH_OPEN` | 0 | 1: what `pt_hook_open` opens is open to the camera too, where the raster cuts it away as well |
| `PT_REQUIRE_TAG` | 0 | 1: only pixels whose shader follows the contract are traced |

What a game does not use it can leave out of the shader, which makes every ray
cheaper (by a sixth in one game):

| Macro | Default | Meaning |
| --- | --- | --- |
| `PT_MATTE` | 0 | 1: nothing mirrors, shines or is glass, so the code for that is left out: over a tenth of the tracing time in one game. `pt_hook_shine` and `pt_hook_haze` still work |
| `REFLECT_ROUGHNESS` | 0.42 | Surfaces rougher than this reflect nothing but highlights. 0: none reflect |
| `PT_GLASS` | 1 | 0: nothing is glass |
| `PT_FINISH_MAPS` | 1 | 0: no look has normal or roughness maps |
| `PT_RECTS` | 1 | 0: no lamp is a rectangle |
| `PT_WORLD_UV` | 1 | 0: no look has `world_uv` |
| `PT_SOFT_CARDS` | 1 | 0: no look has the flag `SURFACE_THIN` (soft cards) |

The slot flags `SLOT_USER_A`, `_B` and `_C` are the game's to use.

## Speed

- Ask for one sample. Each costs as much as the first, and a longer history is
  the cheaper way to less noise.
- Objects that hold still go in `frame.groups`, described again only when
  their group's version changes.
- Every traced object costs the processor about half a microsecond a frame in
  which anything moves, seen or not: a thousand of them, half a millisecond.
  Leave out what lies far outside the view with `frame.reach`.
  Trace many small things that stay put, such as a chunk's grass, as one:
  `pt_scene.gd` `merged()`.
- Ask for `dynamic` geometry only where it will be posed or skinned: its
  acceleration structure is rebuilt on every change, as Godot 4.7 cannot
  refit one.
- The first start after an install or update compiles for a second or two, in the
  background: the game runs on and tracing comes in when it is ready. Call
  `prepare_soon()` (Effect) or make the tracer early to hide it behind a menu.
  `user://path_tracing_compiled.txt` remembers what is compiled.
- Following motion makes Godot compile its motion vector shaders the first time,
  a freeze of a second or so: switch tracing on behind a loading screen, or set
  `motion` to `false`.
- Reading a mesh back from the card stalls the frame. Ask `PtScene.is_read` first
  and put the others off, a few a frame; `pt_tracer.gd` does.
- Many lamps are cheap where few of them reach the same place: give each the reach
  it needs, no more.
- Glowing lamps cost a shadow ray wherever they reach. A scene full of them
  wants a low `glow_limit`.
- A ray costs by what the shader keeps while it is on its way. A hook that
  traces does so most cheaply in `pt_hook_mirror`, before the rest of the light
  is gathered; a hook's global variables are kept through every ray, so have few.
  Sun through a leaf needs no ray of the game's: set `s.through` in
  `pt_hook_surface`.
- `pt_overlay.gd` shows each pass's time; so do the `PT ...` GPU timestamps.

## Godot 4.7 and 4.8

On Godot 4.8 the addon traces with ray queries, from a compute shader: the same
picture in two fifths less tracing time (RTX 3090). On 4.7 it runs as a ray
tracing program, slower. It finds out by itself which it can do.

From 4.7 to 4.7.2 the hit, any-hit and miss stages read every buffer and
texture as zero, so there the ray generation stage does all the shading, and
must keep doing it until the addon stops supporting them
(`lab/probe_hit_stage.gd` in the addon's repository tests for it).

## Changing it

Change the addon in its own repository, never in a game's copy: the next
update overwrites that copy.

Apache-2.0, see `LICENSE`.
