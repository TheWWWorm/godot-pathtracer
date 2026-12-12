# Path tracing addon

The raster still draws every surface; the tracer replaces its lighting. Per
pixel it finds the drawn surface in a ray traced copy of the scene, traces sun
shadow, lamps, bounce light and reflections, smooths the result over time, and
relights the picture.

| File | What it is |
| --- | --- |
| `pt_tracer.gd` | A node that traces an ordinary scene. Start here |
| `pt_effect.gd` | The GPU half: a `CompositorEffect` that takes a snapshot each frame |
| `pt_compositor.gd` | Attaches the tracer to one camera while preserving existing effects. Call `attach(camera, effect)` while active and `detach()` before releasing the effect. |
| `pt_scene.gd` | Meshes, materials, textures and lights turned into what the GPU half takes |
| `pt_mips.gd` | GPU filtering of colour textures in linear light at upload time |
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
`StandardMaterial3D`s or `ORMMaterial3D`s, omni and spot lights and one sun. Skinned meshes are
skinned on the GPU with four or eight weights per vertex. Instances of the
same surface share rest positions, bone indices and weights. Each keeps its
own bind matrices and animated vertices. Active blend shapes are baked
before skinning, using a private input buffer until the weights return to
zero. A node with the meta `pt_skip` keeps its raster light, as
does anything that cannot be traced.

    tracer.quality = "medium"            # low, medium, high, ultra; "" leaves the values below alone
    tracer.resolution_scale = 2          # light one pixel of each 2 x 2 a frame
    tracer.glowing_lights = false        # before start(): emissive surfaces light by chance only (noisier, faster)
    tracer.read_time = 6.0               # milliseconds a frame for reading new meshes, so that none stalls it long
    tracer.refresh_sky()                 # after changing the environment's sky
    tracer.refresh_materials()           # after editing a mesh, material or override
    tracer.update_cutout(sprite)         # after changing the atlas frame on an alpha-scissored mesh
    tracer.reset_history()               # after a cut to somewhere else

For an animated sprite, use a single-surface `MeshInstance3D` with its own
non-emissive alpha-scissor material override. Call `update_cutout` after
setting `uv1_scale` and `uv1_offset`. Once the mask is private, frame changes
send only the four UV values. Shared surfaces use a material refresh.

The fifth argument to `tracer.start` is a setup dictionary. Along with the
effect settings below, the ordinary scene collector accepts these keys.

| Key | What it does |
| --- | --- |
| `sun_radius` | Sun angular radius in radians. Defaults to 0.02. |
| `keep_layers` | Bit mask of layers that still receive raster light, for example on sprites. Defaults to zero. |
| `light_gain_meta` | Optional name of a numeric metadata field on omni and spot lights. The tracer multiplies the light's energy by this value. Missing values default to 1. Zero or negative values leave the traced light slot free. |

The collector also checks materials when its camera becomes current again.
If a texture changes its pixels without emitting `changed`, call
`texture.emit_changed()` before `tracer.refresh_materials()`.
While tracing, the raster uses temporary material values such as zero roughness
and black glass. To author one of those exact values, replace the resource or
edit it while tracing is paused so the collector can distinguish the edit.

| In the scene | Traced as |
| --- | --- |
| Lights with `light_negative` enabled | Ignored by the tracer. Subtractive lighting is unsupported. Negative omni and spot lights leave their lamp slots available to other lights. |
| Emission | Up to `glow_limit` eligible surfaces act as lamps. Samples inside alpha-scissor holes contribute no light. Reach is measured from the sampled point on the surface. Other surfaces still emit light when a ray hits them. |
| Normal, roughness and metallic maps | Reflections use the authored normal strength, including zero and negative values. Materials share the same texture layer at different strengths. |
| Metallic specular | The dielectric reflectance at normal incidence is `0.16 * metallic_specular²`, matching Godot 4.8 Forward+. |
| Packed ORM texture | Roughness comes from green and metallic from blue. The raster uses a temporary neutral texture while tracing. Stopping tracing restores the original map unless the game replaced it. |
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
| `vertices`, `corners`, `objects`, `lights`, `layers`, `layer_size` | Budgets. The 16-bit slot index limits `objects` to 65,536 distinct surfaces. Instances can share a surface. With `lights` set to 16 or fewer, the standard shader visits lights directly. Setups without ray hooks or a `PT_LAMP_CELLS` override also skip grid compilation, 32 KiB of storage and grid updates. |
| `glows` | `true` to sample glowing surfaces as lamps (`frame.glows`). Each uses two entries in the `lights` budget, one for the lamp and one for its transform. `pt_tracer.gd` enables this by default. |
| `specular` | Defaults to `true`. Set to `false` for matte scenes or games that include highlights in their own lighting. This enables `PT_MATTE`, skips the reflection blur and saves 16 bytes per lighting cell. The `specular` image is unavailable and the `SHINE` and `HAZE` hooks cannot be used. |
| `sheets`, `sheet_size` | Room for that many textures kept at their own size (sprite sheets) |
| `nearest` | For pixel art, mirror and diffuse rays read the nearest base-level albedo texel. Hooks can still request coarser mip levels explicitly. |
| `linear_mips` | Defaults to `true`. Filter colour levels 1 and 2 in linear light for reflections and diffuse bounces. Applies to ordinary layers with a side divisible by four and linear sampling. |
| `perceptual_f0` | Pack the square root of the reflectance in bits 12–19 for more precision on dark materials. On by default with `tracer.start` and off with `Effect.new`. The `f0` value in looks and shader hooks stays linear. |

Vertex inputs, indices and UV buffers grow up to the configured budgets.
Their allocated bytes are `20 * vertex_storage + 12 * corner_storage` using
the counts in `tracer.stats()`. They keep their largest size until teardown.
During growth the old and new buffers briefly coexist. The acceleration
structures reference a separate position buffer that stays at its full
size of 12 bytes per budgeted corner.

The expansion job buffer uses `16 * job_storage` bytes. Each job covers
up to 64 corners of one surface. The buffer grows on demand and retains
the jobs for an unchanged set of animated surfaces. Streaming another
surface appends its jobs and writes only that surface's UVs.

The texture arrays start with a 1×1 placeholder each. The first upload
allocates at least eight ordinary layers or one native sheet, subject to
the configured limits. Arrays grow in powers of two up to those limits.
To fit an opaque square texture into a smaller layer, the standard collector
uses box filtering for exact powers of two. It starts at the original base
level. Textures with transparency and other resize ratios use Lanczos.
Nearest sampling keeps its own resize filter.

Existing maps and mip levels stay on the GPU during growth. The old and
new arrays briefly coexist. `layer_storage` and `sheet_storage` in
`tracer.stats()` give allocated counts excluding placeholders.

For custom collectors, `effect.queue_layer(index, bytes)` keeps every mip
as supplied. Pass `true` as a third argument for generated colour chains.
The filter preserves alpha, the base image and levels past 2. Scratch
textures are allocated on the first such upload, up to 1.25 MiB or one
layer's two mip levels, whichever is larger. If filtering is unavailable
the tracer uses the uploaded mipmaps. Native sheets and nearest sampling
skip the filter.

`PtScene` keeps separate layers when one texture provides both filtered
colour and raw data. When only one fits, both use the original chain.
Cutout and soft-card colours use the accepted base texel to avoid bleeding
from transparent neighbours.

For one-sided panels, `PtScene.rect_record` measures reach from each point
on the emitter. Its third row ends in `-3.25` and the second row stores
reach plus the corner radius for grid culling. Raw records tagged `-3`
retain their original centre cutoff. Custom collectors based on
`pt_tracer.gd` must define `PT_RECTS 1` when submitting rectangles.

For glowing meshes, the GPU measures dynamic surfaces after skinning and
deformation, before updating the lamp grid. Up to 1,024 triangles per
dynamic surface, samples follow the current local triangle areas. Instances
share this distribution and correct each sample for world scale. A rigid
transform or light upload reuses the table. Larger dynamic surfaces submitted
by custom collectors use uniform triangle selection with world area weights,
which can produce more noise. The configured reach remains in metres.

Sampling tables use eight bytes per emitting triangle. The buffer starts at
eight bytes and grows in powers of two from 64 entries up to the triangle
budget. Instances share one table per surface. Freed ranges are reused, and
fragmented tables are packed on the GPU if a new surface cannot fit in a
single range. In `tracer.stats()`, `glow_triangles` counts live entries and
`glow_storage` counts allocated entries, including the initial placeholder.

A game defines a hook's macro, `PT_HOOK_` and its name, and its function:

| Macro | Function | What it decides |
| --- | --- | --- |
| `OPEN` | `bool pt_hook_open(Slot look, vec3 p)` | Whether a ray that hit `p` goes on through, asked before its cutout is tested. From Godot 4.8 on it is asked in no set order, and of what lies beyond where the ray ends as well |
| `SURFACE` | `void pt_hook_surface(inout PtSurface s)` | A visible surface's finish, before it is lit |
| `SHADE` | `bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light)` | The whole light of a surface; true when it did. It may set `pt_seen_sun` and `pt_seen_lamps`, so that old light goes when a shadow or lamp passes |
| `HIT` | `void pt_hook_hit(inout PtHit h)` | The colours of what a bounce or reflection lands on. During diffuse tracing, `pt_path_weight` gives the incoming RGB weight including compensation for surviving earlier bounces. |
| `SKY` | `vec3 pt_hook_sky(vec3 direction, bool mirrored)` | What an escaping ray sees. The same `pt_path_weight` is available for diffuse bounces. |
| `COSINE` | `float pt_hook_cosine(float n_dot_l)` | How light falls off with its angle (toon shading) |
| `SUN` | `vec3 pt_hook_sun(float n_dot_l, uint slot)` | The sun on an unshadowed surface |
| `FALLOFF` | `float pt_hook_falloff(uint light, float d)` | Brightness at distance `d` from the lamp centre. Selection, temporal history and shading use the same distance even when soft shadows sample the lamp's extent. |
| `LAMP_HISTORY` | `float pt_hook_lamp_history(vec4 extra, float level)` | Contribution to the temporal change signal for each candidate lamp. Receives the lamp's fourth record row and its unshadowed level. Return zero to ignore flicker and colour changes without changing the light or its selection probability. With `PT_SECONDARY_LAMP_HISTORY` defined, negative contributions track brightness alone wherever the positive sum is at most `EFFECT_FLOOR * EFFECT_CHANGE`. |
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
| `STIR_HISTORY` | 3.0 | Frames of light kept where something that moves throws its shadow. More is smoother and trails longer |
| `PT_STIRS` | 1 | Set to 0 to skip tracking shadows of moving objects, at the cost of longer shadow trails under lamps |
| `PT_LAST_BLOCKER` | `PT_STIRS` | Remember which resting object blocked a lamp so its shadow can clear as soon as it moves. Set to 0 if a custom denoiser reads raw sun visibility and age from the first two channels of the sun history. The fourth channel always holds the second moment. |
| `PT_REUSE_FALLOFF` | 0 | Set to 1 to reuse the selected lamp's falloff during shading. Use this when the falloff hook has no side effects and returns the same value throughout each lamp search. |
| `PT_SPEC_OUTLIERS` | 1 | Limit isolated bright specular samples in the composite. At reduced resolution with `PT_STABLE_CELLS`, the default 3×3 blur checks each cell against its neighbours before reconstruction, preserving narrow highlights. Custom blur radii skip that check on this path. Set to 0 to keep single-cell glints. Raw specular history and guides remain available to custom denoisers. |
| `SPEC_HISTORY` | 12.0 | Maximum accumulated samples for glossy reflections and stationary mirrors |
| `MIRROR_HISTORY` | 4.0 | Maximum accumulated samples for moving mirrors and glass, before angular rejection |
| `FILTER_STRENGTH` | 3.0 | How hard noise is smoothed |
| `PT_KEPT_LIGHT` | 1, or 0 with hooks `LIGHTING`, `SHADE` or `HIT` | 1: where a bounce or a reflection lands on something the last frame showed, it takes the light gathered there, for fewer rays. That light is what those hooks made of it, so try it where they add little of their own |
| `PT_STOP_BLACK` | 0 | Set to 1 to keep emission and skip lighting when a secondary hit has zero remaining RGB weight. Useful when `HIT` converts unlit surfaces to pure emission. Skipped lamp hooks and random draws can affect custom hooks that rely on them. |
| `PT_REFLECTED_DIFFUSE_LIMIT` | undefined | Optional positive float limiting the peak RGB contribution of a freshly sampled light on a reflected surface. Reduces sparkle near emitters at the cost of darker reflected diffuse highlights. Leaves emission and sky intact. |
| `PT_STABLE_CELLS` | 0 | 1 fixes the primary sample at each lighting cell's centre, including partial cells. Reduces flicker on thin reflective geometry at the cost of subsampling small details. Uses bounded HDR reflection filtering and quadratic reconstruction with the default reduced-resolution blur. Secondary rays still vary. |
| `PT_SEPARATE_SURFACES` | 0 | 1 keeps light on matching slot and instance-byte pairs during reprojection, filtering, reflection blur and upsampling. Useful for adjacent flat cards. Instances sharing both values are treated as one surface. |
| `PT_SOLID_SHADOWS` | 0 | 1: cutouts shade like solid surfaces. Faster where there are many |
| `PT_MATCH_OPEN` | 0 | 1: what `pt_hook_open` opens is open to the camera too, where the raster cuts it away as well |
| `PT_REQUIRE_TAG` | 0 | 1: only pixels whose shader follows the contract are traced |

Omit `PT_SEPARATE_SURFACES` to skip its images. Defining it reserves
8 bytes per lighting cell for the current and previous identifiers.
At reduced resolution it also reserves 4 bytes per output pixel to
identify the surface even where a different pixel in the cell was lit.

What a game does not use it can leave out of the shader, which makes every ray
cheaper (by a sixth in one game):

| Macro | Default | Meaning |
| --- | --- | --- |
| `PT_SPOTS` | 1 | Set to 0 when the scene never submits spotlights. Omni lights still cast soft shadows. |
| `PT_MATTE` | 0 | 1: nothing mirrors, shines or is glass, so the code for that is left out: over a tenth of the tracing time in one game. `pt_hook_shine` and `pt_hook_haze` still work |
| `REFLECT_ROUGHNESS` | 0.42 | Surfaces rougher than this reflect nothing but highlights. 0: none reflect |
| `PT_GLASS` | automatic | By default the tracer prepares a second, cheaper reflection pipeline and uses it while no glass slots are registered. Set to 1 to always support refraction with a single pipeline, or 0 for games without glass. Matte setups skip the second pipeline. |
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
- Ask for `dynamic` geometry only where it will be posed or skinned.
  The tracer rebuilds its acceleration structure on every change.
- The first start after an install or update compiles for a second or two, in the
  background: the game runs on and tracing comes in when it is ready. Call
  `prepare_soon()` (Effect) or make the tracer early to hide it behind a menu.
  `user://path_tracing_compiled.txt` remembers what is compiled.
- Following motion makes Godot compile its motion vector shaders the first time,
  a freeze of a second or so: switch tracing on behind a loading screen, or set
  `motion` to `false`.
- Reading a mesh back from the card stalls the frame. Ask `PtScene.is_read` first
  and put the others off, a few a frame; `pt_tracer.gd` does.
- Keep lamp records in a stable order when possible. When culling or sorting
  shifts records, the tracer matches stationary lamps by centre before
  comparing colour. Lamps that move while changing slots or share a centre
  can still cause unnecessary local history resets.
- If `pt_hook_lamp_history` returns zero for every current lamp, set
  `frame.track_lamp_colour` to `false` to skip matching displaced lamps on
  the CPU. The grid still follows movement and changes in reach. The default
  is `true`. Include glowing surfaces when deciding whether to skip.
- When just a few lamps can contribute to `pt_hook_lamp_history`, pass their
  zero-based indices in `frame.tracked_lamps` as a `PackedInt32Array`. Use the
  final order after clipping to the budget and appending glows. This is a CPU
  optimization hint. An omitted or empty list, or more than 32 entries,
  keeps the full comparison. The shader hook still selects contributions.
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

## Engine requirements

The addon requires Godot 4.8, Forward+, Vulkan and hardware ray queries.
The compute shader handles cutouts during traversal. Use `Effect.unavailable()`
to check support before replacing the game's lighting.

## Changing it

Change the addon in its own repository, never in a game's copy: the next
update overwrites that copy.

Apache-2.0, see `LICENSE`.
